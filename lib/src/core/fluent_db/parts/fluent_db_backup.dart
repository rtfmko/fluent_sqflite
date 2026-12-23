// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../fluent_db.dart';

/// [FluentDb.checkpoint] and [FluentDb.backup]: merging the write-ahead log into the database file, and copying the
/// database while the queue is paused.
extension _FluentDbBackup on FluentDb {
  /// `PRAGMA wal_checkpoint(TRUNCATE)` on the main connection of [dbName]: merges the log into the file and empties
  /// it. `true` when the whole log was merged (also without a log: not WAL, in memory), `false` when a reader of
  /// another connection held it back (`busy`).
  static Future<bool> _checkpointNow(Database database, String dbName) async {
    final List<Map<String, Object?>> rows = await database.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
    final bool complete = rows.isEmpty || (rows.first.values.first as num?) == 0;
    FluentLog.debug('Checkpoint of "$dbName": ${complete ? 'complete' : 'held back by a reader'}', tag: 'FluentDb:checkpoint');
    return complete;
  }

  /// The main connection of the open database group [dbName].
  static Database _mainOf(String dbName) => FluentDb._instance._groupedRegistry[dbName]!.all.first.db;

  /// [FluentDb.checkpoint]: queued as a barrier, so it runs after every earlier call and nothing later overtakes it.
  static Future<bool> _checkpoint(FluentDbKey? dbKey) => Future.sync(() async {
    final String dbName = FluentDb._transactionDbName(dbKey);
    if (FluentTransactionScope.of(dbName) != null || FluentEngine().holdsDatabase(dbName)) {
      throw FluentLog.raise(
        FluentArgumentException(
          'dbKey',
          'checkpoint was called inside a transaction or a running task of "$dbName"; a checkpoint cannot finish while a transaction is open, and queued it would wait for that task.',
          hint: 'Call FluentDb.checkpoint after the transaction or task completed.',
        ),
        tag: 'FluentDb:checkpoint',
      );
    }
    final Object? complete = await FluentEngine().dispatch(
      FluentTask(action: FluentDbAction.transaction, dbName: dbName, data: () async => _checkpointNow(_mainOf(dbName), dbName)),
    );
    return complete! as bool;
  });

  /// Writes a copy of the open database of [database] to [partial]. SQLite writes it (`VACUUM INTO`): opening the
  /// live file for a plain copy and closing it again drops the locks SQLite holds on it in the whole process, and a
  /// copy of a WAL file cannot be opened read-only on iOS. SQLite before 3.27 (Android 10 and older) has no
  /// `VACUUM INTO`: the file is copied there and switched to a rollback journal.
  static Future<void> _copyDatabase(Database database, String dbName, String partial) async {
    bool vacuumed = true;
    try {
      await database.execute('VACUUM INTO ?', [partial]);
    } on DatabaseException catch (e) {
      if (!'$e'.contains('syntax error')) throw FileSystemException('The backup of "$dbName" could not be written: ${FluentLog.redact('$e')}', partial);
      vacuumed = false;
      await File(database.path).copy(partial);
    }
    // `VACUUM` may renumber the rowids of tables without an INTEGER PRIMARY KEY: their indexes are rebuilt in the copy.
    final List<String> rebuild = [
      if (vacuumed)
        for (final FluentProvider p in FluentDbInternals.providersOf(dbName))
          if (p.fullTextNeedsRebuildAfterVacuum) '__fluent_fts_${p.tableName}'.quotedIdentifier,
    ];
    if (vacuumed && rebuild.isEmpty) return;
    await database.execute('ATTACH DATABASE ? AS __fluent_backup', [partial]);
    try {
      if (!vacuumed) await database.rawQuery('PRAGMA __fluent_backup.journal_mode = DELETE');
      for (final String fts in rebuild) {
        await database.execute("INSERT INTO __fluent_backup.$fts($fts) VALUES ('rebuild')");
      }
    } finally {
      await database.execute('DETACH DATABASE __fluent_backup');
    }
  }

  /// [FluentDb.backup].
  static Future<void> _backup(String to, FluentDbKey? dbKey) => Future.sync(() async {
    final String dbName = FluentDb._transactionDbName(dbKey);
    final Database database = _mainOf(dbName);
    if (database.path == inMemoryDatabasePath) {
      throw FluentLog.raise(
        FluentArgumentException('dbKey', 'database "$dbName" is in memory: there is no file to copy.', hint: 'Back up a database with a file, or read the rows you need (findAll) and store them yourself.'),
        tag: 'FluentDb:backup',
      );
    }
    if (FluentTransactionScope.of(dbName) != null || FluentEngine().holdsDatabase(dbName)) {
      throw FluentLog.raise(
        FluentArgumentException('to', 'backup was called inside a transaction or a running task of "$dbName"; the queue cannot be paused from there.', hint: 'Call FluentDb.backup after the transaction or task completed.'),
        tag: 'FluentDb:backup',
      );
    }
    if (File(to).absolute.path == File(database.path).absolute.path) {
      throw FluentLog.raise(FluentArgumentException('to', 'the backup path is the database file itself.', hint: 'Pass another path, e.g. join(await getTemporaryDirectory(), "backup.db").'), tag: 'FluentDb:backup');
    }
    final String partial = File('$to.partial').absolute.path;
    if (!File(partial).parent.existsSync()) throw FileSystemException('The folder of the backup does not exist', to);
    // A pause the caller already holds stays theirs: backup neither pauses again nor resumes it at the end.
    final bool callerPaused = FluentEngine().isQueuePaused(dbName);
    if (!callerPaused) await FluentDb.pauseQueue(dbKey: FluentDbKey(dbName)); // drains the running calls, holds the later ones
    try {
      final File stale = File(partial); // left by a crash: VACUUM INTO refuses an existing file
      if (stale.existsSync()) stale.deleteSync();
      // Keeps the log small, and the plain copy of old SQLite needs every row in the file.
      await _checkpointNow(database, dbName);
      await _copyDatabase(database, dbName, partial);
      await File(partial).rename(to); // a half-written backup never has the final name
    } finally {
      if (!callerPaused) FluentDb.resumeQueue(dbKey: FluentDbKey(dbName));
      final File left = File(partial);
      if (left.existsSync()) left.deleteSync();
    }
    FluentLog.info('Database "$dbName" backed up.', tag: 'FluentDb:backup');
  });
}
