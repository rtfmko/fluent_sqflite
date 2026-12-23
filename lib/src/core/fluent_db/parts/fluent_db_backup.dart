// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../fluent_db.dart';

/// [FluentDb.checkpoint] and [FluentDb.backup]: merging the write-ahead log into the database file, and copying that
/// file while the queue is paused.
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
    final String partial = '$to.partial';
    // A pause the caller already holds stays theirs: backup neither pauses again nor resumes it at the end.
    final bool callerPaused = FluentEngine().isQueuePaused(dbName);
    if (!callerPaused) await FluentDb.pauseQueue(dbKey: FluentDbKey(dbName)); // drains the running calls, holds the later ones
    try {
      // Without the checkpoint the newest rows are only in the -wal file, and a copy of the .db file lacks them.
      await _checkpointNow(database, dbName);
      await File(database.path).copy(partial);
      await File(partial).rename(to); // a half-written backup never has the final name
    } finally {
      if (!callerPaused) FluentDb.resumeQueue(dbKey: FluentDbKey(dbName));
      final File left = File(partial);
      if (left.existsSync()) left.deleteSync();
    }
    FluentLog.info('Database "$dbName" backed up.', tag: 'FluentDb:backup');
  });
}
