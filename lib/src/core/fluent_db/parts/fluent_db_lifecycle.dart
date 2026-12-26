// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

// ignore_for_file: avoid_redundant_argument_values

part of '../fluent_db.dart';

/// What other parts of the library do when a database, an account or a whole space opens or closes. Each space
/// ([FluentSpace]) has its own; the app's are the static lists of [FluentLifecycleHooks], which describe each hook.
final class FluentSpaceHooks {
  /// The hooks of a new space: none yet.
  FluentSpaceHooks(this._space) : beforeClose = [], afterOpenDatabase = [], beforeCloseDatabase = [], beforeRetire = [], afterRetire = [], _accountDeleted = null;

  FluentSpaceHooks._app()
    : beforeClose = FluentLifecycleHooks.beforeClose,
      afterOpenDatabase = FluentLifecycleHooks.afterOpenDatabase,
      beforeCloseDatabase = FluentLifecycleHooks.beforeCloseDatabase,
      beforeRetire = FluentLifecycleHooks.beforeRetire,
      afterRetire = FluentLifecycleHooks.afterRetire,
      _space = '',
      _accountDeleted = FluentLifecycleHooks.accountDeleted;

  /// See [FluentLifecycleHooks.beforeClose].
  final List<Future<void> Function()> beforeClose;

  /// See [FluentLifecycleHooks.afterOpenDatabase].
  final List<Future<void> Function(String dbName)> afterOpenDatabase;

  /// See [FluentLifecycleHooks.beforeCloseDatabase].
  final List<Future<void> Function(String dbName)> beforeCloseDatabase;

  /// See [FluentLifecycleHooks.beforeRetire].
  final List<Future<void> Function(String accountId)> beforeRetire;

  /// See [FluentLifecycleHooks.afterRetire].
  final List<void Function()> afterRetire;

  /// See [FluentLifecycleHooks.accountDeleted].
  List<Future<void> Function(String accountId)> get accountDeleted =>
      _accountDeleted ?? [for (final hook in FluentLifecycleHooks.spaceAccountDeleted) (String accountId) => hook(_space, accountId)];

  final String _space;
  final List<Future<void> Function(String accountId)>? _accountDeleted;
}

/// Hooks of the lifecycle for tests (hidden from the public API).
extension FluentLifecycleHooks on FluentDb {
  /// Deletes the database file at the path (what `deleteDatabases` and `resetOnSchemaError` call). Tests replace it
  /// to simulate a file that cannot be deleted (a lock): the caller then checks that the file is really gone.
  static Future<void> Function(String path) deleteFile = (String path) => databaseFactory.deleteDatabase(path);

  /// The full path of the file of database [dbName] in [directory] (`FluentGroup.directory`): the default is the
  /// databases folder, and a relative folder lies under it, where sqflite opens it. Every path of a group's file comes
  /// from here: `dart:io` would take a relative one from the process folder and miss the file.
  static Future<String> databasePath(String? directory, String dbName) async {
    final String file = '$dbName.db';
    if (directory != null && isAbsolute(directory)) return join(directory, file);
    return join(await getDatabasesPath(), directory ?? '', file);
  }

  /// Called before the databases close (`close`, `restart`, `deleteDatabases`): the sync engine stops there (a started
  /// call is awaited). A hook that fails is reported, never stops the close.
  static final List<Future<void> Function()> beforeClose = [];

  /// Called after one database was opened at run time (`FluentDbInternals.openDatabase`), with its name: its providers
  /// are registered and its connections ready. Not called by `init` / `restart` (their databases open together). A
  /// hook that fails is reported, never fails the open. Also called for the source databases of a failed
  /// `FluentDb.moveAccount`, which take calls and sync again.
  static final List<Future<void> Function(String dbName)> afterOpenDatabase = [];

  /// Called before one database is closed at run time (`FluentDbInternals.closeDatabase`), with its name, while it
  /// still accepts calls (e.g. the sync engine sends what it holds and lets the database go). Not called by `close` /
  /// `restart` / `deleteDatabases`, which run [beforeClose]. Also called for the source databases of
  /// `FluentDb.moveAccount` before their rows are read (they stay open; nothing of them may be sent while they move). A
  /// hook that fails is reported, never stops the close.
  static final List<Future<void> Function(String dbName)> beforeCloseDatabase = [];

  /// Called when an account is signed out with `FluentAccountData.delete`, with its id, before its unsent changes are
  /// counted (its databases are open): the sync engine drops there the changes of routes with
  /// `afterSignOut: FluentAfterSignOut.drop`. A hook that fails is reported, never stops the sign-out.
  static final List<Future<void> Function(String accountId)> beforeRetire = [];

  /// Called once a signed-out account is retired: the sync engine runs, so an account with nothing that could send it
  /// is deleted at once (no other event would start that run).
  static final List<void Function()> afterRetire = [];

  /// Called when an account is deleted (its data goes: `signOut` with `delete` / `deleteNow`, `removeAccount`, the end
  /// of a drain, `moveAccount` from it), with its id, once it is marked for deletion: the background package removes the
  /// account's secrets there (`FluentSecrets.account(id)`). Not called in a background worker, which deletes nothing. A
  /// hook that fails is reported, never stops the deletion.
  static final List<Future<void> Function(String accountId)> accountDeleted = [];

  /// [accountDeleted] for the accounts of named spaces: called with the space's name and the account id.
  static final List<Future<void> Function(String space, String accountId)> spaceAccountDeleted = [];

  /// Called inside a local write's transaction, before its commit, when the write leaves something to send, with the
  /// database's name: the background package makes sure a system task waits for it, so the app may be killed right
  /// after the commit. Called for every such write while set; a hook that has nothing more to do is taken off (`null`).
  /// It must not throw and not use the database.
  static Future<void> Function(String dbName)? beforeUnsent;

  /// A background worker (`FluentDb.runSync`) is running in this isolate. Its only job is to sync: `init` changes nothing
  /// in the file (no schema sync or migration, no stored-format adoption, no bookkeeping tables, never a recreated file),
  /// nothing deletes on its own (start-up clean-up, trash and archive purges, maintenance timers), and nothing of the
  /// runtime machinery starts: no telemetry (cost model, `__fluent_stats`), hints, tuner, read pool or `PRAGMA optimize`.
  /// A schema that differs from the models fails `init` with `migrationRefused`: the app migrates on its next start.
  static bool workerMode = false;

  /// Fails with `databaseCorrupt` when the file at [path] is not a SQLite database, before anything opens it (the
  /// account registry uses it for `fluent_system.db`; see `_refuseDamagedFile`).
  static Future<void> refuseDamagedFile(String path, String dbName) => _refuseDamagedFile(path, dbName);

  /// Tests only: whether the platform deletes a file SQLite finds damaged, so [openConnection] checks a file before it
  /// opens it writable. `null` (the default) decides by the platform: only Android does.
  static bool? platformDeletesDamaged;

  /// Tests only: whether an insert that stored no row answers -1, as Android's `executeInsert` does; `null` (the
  /// default) decides by the platform.
  static bool? skippedInsertIsMinusOne;

  /// Opens a connection of the library at [path] (every open the library makes goes through here, also the one of
  /// the background package's secrets store), with the settings every one of them needs:
  ///
  /// - `rollbackActiveTransactionOnOpen`: sqflite's default (debug builds roll back a transaction left open on the
  ///   native connection, which recovers a hot restart in the middle of a transaction) only for the app's own
  ///   [singleInstance] connection outside a background worker; `false` for every other one (a worker opening while
  ///   the app commits would otherwise roll back the app's transaction on a shared native connection).
  /// - [singleInstance] `false` by default: a connection of its own, which its [Database.close] alone closes (with
  ///   `true` the plugin hands every isolate of the process the same native connection, and a worker closing it closes
  ///   the app's).
  /// - Android's own connection pool stays off (`androidWalEnabled: false`, which wins over the app's manifest and over the
  ///   default options of its factory). With it Android runs a statement outside a transaction on any connection of the
  ///   pool: `PRAGMA foreign_keys` and temporary tables of the library's connection are missing there (a migration then
  ///   deleted child rows). Parallel reads go through the library's own read connections.
  /// - [keepWal] (Android): a file in WAL mode stays in it. Without its pool Android switches every file it opens
  ///   writable to `truncate`, which deletes the `-wal` file; SQLite refuses that while another connection has the file
  ///   open, so the connection of the check below stays open until the writable one is ready. `false` for a database
  ///   that wants another journal mode.
  /// - [busyKey] (the database the connection belongs to): the connection waits for a file another connection holds
  ///   ([FluentBusyWait]): the open is one operation with the total wait [busyTimeout] (`null`: no limit), tried again
  ///   as a whole when the native open itself fails busy (Android gives up inside the open of a rollback-journal file
  ///   another connection writes); `PRAGMA busy_timeout` is set first (short, [FluentBusyWait.nativeTimeoutFor]), and
  ///   [onConfigure] runs its statements through [FluentBusyWait.retry] within the same deadline. The connection
  ///   returned waits the same way for each of its later calls. Without [busyKey] the connection is the plain one.
  /// - [apart]: the file is no database of `FluentDb` (the secrets store): closing all databases does not stop its waits.
  ///
  /// On Android an existing file is checked first through a read-only connection ([_openChecked]), every page of it with
  /// [fullCheck] (`FluentConfig.fullFileCheck`): a damaged one fails here and stays on disk, as a `databaseCorrupt` [FluentConfigException] (without [busyKey] as SQLite's own
  /// [DatabaseException]: the secrets store sets the file aside itself).
  static Future<Database> openConnection(String path, {bool readOnly = false, bool singleInstance = false, OnDatabaseConfigureFn? onConfigure, bool keepWal = true, bool fullCheck = true, String? busyKey, Duration? busyTimeout, bool apart = false}) async {
    final bool waits = busyKey != null && path != inMemoryDatabasePath;
    if (apart && busyKey != null) FluentBusyWait.apart.add(busyKey);
    final Duration native = FluentBusyWait.nativeTimeoutFor(busyTimeout);
    final OpenDatabaseOptions options = OpenDatabaseOptions(
      readOnly: readOnly,
      singleInstance: singleInstance,
      onConfigure: !waits
          ? onConfigure
          : (db) async {
              await FluentBusyWait.retry(() => db.rawQuery('PRAGMA busy_timeout = ${native.inMilliseconds}'));
              await onConfigure?.call(db);
            },
      rollbackActiveTransactionOnOpen: singleInstance && !workerMode ? null : false,
    );
    // Sent on Android only, whatever factory of sqflite the app uses (the plugin registers another instance than
    // `databaseFactorySqflitePlugin`); it wins over the options of the factory it wraps.
    final DatabaseFactory factory = readOnly ? databaseFactory : databaseFactory.withDefaultOpenOptions(const DefaultOpenDatabaseOptionsSqflitePlugin(androidWalEnabled: false));
    final bool check = !readOnly && path != inMemoryDatabasePath && (platformDeletesDamaged ?? Platform.isAndroid);
    bool pages = fullCheck; // read once: an open tried again (a busy file) checks only the schema again
    Future<Database> open() async {
      final Database? checked = check ? await _openChecked(factory, path, native, pages: pages) : null;
      pages = false;
      try {
        if (checked != null && !(keepWal && await _isWal(checked))) await checked.close();
        return await factory.openDatabase(path, options: options);
      } finally {
        if (checked != null && checked.isOpen) await checked.close();
      }
    }

    if (busyKey == null) return open();
    if (!waits) {
      final Database memory = await open();
      return FluentBusyWait.wrap(memory, busyKey, busyTimeout, silentWindow: await FluentSilentWindow.needed(memory));
    }
    final Database db;
    try {
      // A read-only open (the read pool warming up behind `init`) that a close finds between two statements is let
      // finish: stopping it there makes sqflite print the error, and the warm-up closes what it opened anyway.
      db = await FluentBusyWait.run(busyKey, busyTimeout, (_) => open(), path: path, what: 'open', isOpen: true, cancelsWaitsOnly: readOnly);
    } on _DamagedPages catch (e, st) {
      throw _damagedFile(busyKey, 'SQLite finds damaged pages in it.', cause: e, stackTrace: st);
    } on DatabaseException catch (e, st) {
      if (!check || !TableHelper.isCorrupt(e)) rethrow;
      throw _damagedFile(busyKey, FluentLog.redact('$e'), cause: e, stackTrace: st);
    }
    return FluentBusyWait.wrap(db, busyKey, busyTimeout, silentWindow: await FluentSilentWindow.needed(db));
  }

  /// Opens the file at [path] read-only and fails with a [DatabaseException] SQLite counts as corrupt when it is damaged,
  /// before the platform opens it writable. Android gives every writable connection an error handler that deletes the file
  /// as soon as SQLite reports `SQLITE_CORRUPT` (at the open the app then gets a new empty database without any error); a
  /// read-only connection of sqflite ignores the damage and leaves the file alone.
  ///
  /// Opening it and reading the schema finds a damaged first page, a damaged schema and a truncated file. With [pages]
  /// every page of the tables and indexes is read too (`PRAGMA quick_check`): without it, damage there is found when a
  /// statement meets it, and on a writable connection Android deletes the file then.
  ///
  /// Only damage stops the open. A busy file fails as busy (the caller waits); anything else a read-only connection
  /// cannot do (a journal left by a crash has to be rolled back first) is left to the writable open: `null`, like for a
  /// new database. The caller closes the connection returned.
  static Future<Database?> _openChecked(DatabaseFactory factory, String path, Duration busyTimeout, {required bool pages}) async {
    final String file = isAbsolute(path) ? path : join(await getDatabasesPath(), path);
    // The size only: opening the file here would drop SQLite's locks on it when it is closed again.
    if (FileStat.statSync(file).size <= 0) return null; // a new database
    Database? db;
    try {
      db = await factory.openDatabase(
        path,
        options: OpenDatabaseOptions(
          readOnly: true,
          singleInstance: false,
          rollbackActiveTransactionOnOpen: false,
          onConfigure: (db) => db.rawQuery('PRAGMA busy_timeout = ${busyTimeout.inMilliseconds}'),
        ),
      );
      await db.rawQuery('SELECT COUNT(*) FROM sqlite_master');
      for (final Map<String, Object?> row in pages ? await db.rawQuery('PRAGMA quick_check(1)') : const <Map<String, Object?>>[]) {
        final String text = '${row.values.first}';
        if (isPageDamage(text)) throw _DamagedPages(text);
      }
      return db;
    } on DatabaseException catch (e) {
      await db?.close();
      if (TableHelper.isCorrupt(e) || fluentIsBusy(e)) rethrow;
      FluentLog.debug('A file could not be checked before it was opened: ${FluentLog.redact('$e')}', tag: 'FluentDb:check');
      return null;
    }
  }

  static Future<bool> _isWal(Database db) async => '${(await db.rawQuery('PRAGMA journal_mode')).first.values.first}'.toLowerCase() == 'wal';

  /// Whether [text], a row of `PRAGMA quick_check`, says that pages are damaged (reading them fails with
  /// `SQLITE_CORRUPT`). SQLite puts those under a `*** in database` heading. Not damage: `ok`, a row that breaks a
  /// `CHECK` or `NOT NULL` rule, a full-text index out of step, and a page nothing uses (lost space only).
  static bool isPageDamage(String text) =>
      text.startsWith('*** in database') && text.split('\n').skip(1).any((line) => line.trim().isNotEmpty && !line.contains('never used'));
}

/// The first 16 bytes of every SQLite database file.
const List<int> _sqliteHeader = [83, 81, 76, 105, 116, 101, 32, 102, 111, 114, 109, 97, 116, 32, 51, 0]; // "SQLite format 3\0"

/// Fails with `databaseCorrupt` when the file at [path] has content that does not start with the SQLite header, before
/// sqflite opens it, on every platform. (Android would delete such a file; damage behind the header is found by
/// [FluentLifecycleHooks.openConnection].) A missing or empty file is a new database. A file that cannot be read is left to SQLite (its error says why). A relative path is
/// read under the databases path, as sqflite opens it. One open and one read, nothing blocking.
Future<void> _refuseDamagedFile(String path, String dbName) async {
  List<int> head;
  try {
    final File file = File(isAbsolute(path) ? path : join(await getDatabasesPath(), path));
    final RandomAccessFile r = await file.open(); // a missing file throws: a new database
    try {
      head = await r.read(_sqliteHeader.length);
    } finally {
      await r.close();
    }
  } on FileSystemException {
    return;
  }
  if (head.isEmpty) return; // an empty file is a new database
  bool same = head.length == _sqliteHeader.length;
  for (int i = 0; same && i < _sqliteHeader.length; i++) {
    same = head[i] == _sqliteHeader[i];
  }
  if (same) return;
  throw _damagedFile(
    dbName,
    'the file does not start with the SQLite header.',
    cause: FormatException('not a SQLite database file (${head.length} bytes read, header expected)'),
  );
}

/// The `databaseCorrupt` error of a file refused before it was opened ([why] says what is wrong with it).
FluentConfigException _damagedFile(String dbName, String why, {required Object cause, StackTrace? stackTrace}) => FluentConfigException(
  'Database "$dbName" is damaged or not a database: $why',
  code: FluentErrorCode.databaseCorrupt,
  hint:
      'Restore the file from a backup, or start with an empty database: FluentGroup(resetOnSchemaError: true) recreates it '
      '(all data in the file is lost then; the library never deletes the file on its own).',
  cause: cause,
  stackTrace: stackTrace,
);

/// Damage `PRAGMA quick_check` reported as a result row, as the error SQLite gives when a statement meets it
/// (`SQLITE_CORRUPT`).
class _DamagedPages extends DatabaseException {
  _DamagedPages(String report) : super('database disk image is malformed (code 11 SQLITE_CORRUPT): ${report.replaceAll('\n', ' ')}');

  @override
  int? getResultCode() => 11;

  @override
  Object? get result => null;
}

/// The lifecycle of [FluentDb]: [FluentDb.planMigrations], [FluentDb.init], [FluentDb.restart], [FluentDb.close] and
/// [FluentDb.deleteDatabases] (the public statics serialize them), plus the maintenance timers, the read pool and the
/// SQLite pragmas of each connection.
extension _FluentDbLifecycle on FluentSpace {
  /// [FluentDb.planMigrations]: plans every group on its own connection (an open database gets an empty plan).
  Future<List<FluentMigrationPlan>> _planMigrations(Iterable<FluentGroup> groups, FluentConfig config, {required bool runCode}) async {
    if (_isInitialized) return _planGroups(groups, config, runCode: runCode);
    // The settings are the plan's own: the ones of the library stay as they were (nothing is initialized).
    final FluentConfig before = this.config;
    FluentEngine().applyConfig(config, space: name);
    try {
      return await _planGroups(groups, config, runCode: runCode);
    } finally {
      if (identical(this.config, config)) FluentEngine().applyConfig(before, space: name);
    }
  }

  /// The account databases of [groups] that exist, one per known account and group kept in a file.
  Future<List<FluentGroup>> _accountPlanGroups(List<FluentAccountGroup> groups) async {
    final FluentAccountRegistry registry = _registry;
    if (groups.isEmpty || !await registry.exists()) return const [];
    final List<FluentAccount> accounts = await registry.list();
    final List<FluentGroup> found = [];
    for (final FluentAccountGroup g in groups) {
      if (g.inMemory || g.providerList.isEmpty) continue;
      for (final FluentAccount a in accounts) {
        if (a.state == FluentAccountState.deleting) continue;
        final FluentAccountDatabase db = g.forAccount(a.id);
        if (await databaseFactory.databaseExists(await db.resolvePath())) found.add(db);
      }
    }
    return found;
  }

  Future<List<FluentMigrationPlan>> _planGroups(Iterable<FluentGroup> given, FluentConfig config, {required bool runCode}) async {
    final List<FluentGroup> groups = [for (final FluentGroup g in given) g.inSpace(name)];
    // An account group has no file of its own: the files of the accounts the registry knows are planned.
    final List<FluentGroup> groupList = [
      for (final FluentGroup g in groups) if (g is! FluentAccountGroup) g,
      ...await _accountPlanGroups(groups.whereType<FluentAccountGroup>().toList()),
    ];
    _refuseSharedProviders([for (final FluentGroup g in groupList) if (g.providerList.isNotEmpty) g], tag: 'FluentDb:planMigrations');
    final List<FluentMigrationPlan> plans = [];
    for (final FluentGroup group in groupList) {
      if (group.providerList.isEmpty) continue;
      final String dbName = group.dbKey.dbName;
      if (_groupedRegistry.containsKey(dbName)) {
        FluentLog.issue(
          FluentIssueKind.ignoredCall,
          'planMigrations: database "$dbName" is already open, so its schema is already applied; the plan is empty.',
          database: dbName,
          tag: 'FluentDb:planMigrations',
          hint: 'Plan before FluentDb.init (or after FluentDb.close).',
        );
        plans.add(FluentMigrationPlan(database: dbName, changes: const [], issues: const []));
        continue;
      }
      if (group.readOnly && !group.inMemory) {
        // A read-only file is never synced (init skips the schema), so there is nothing to plan: it is not even opened,
        // which keeps the file and its journal untouched.
        plans.add(FluentMigrationPlan(database: dbName, changes: const [], issues: const []));
        continue;
      }
      for (final FluentProvider dao in group.providerList) {
        dao.setDbName(dbName);
      }
      buildFluentRelationGraph(
        group.providerList,
        foreignKeysEnabled: group.config.enableForeignKeys,
        autoFallback: group.autoRelationFallback,
        indexReferences: group.config.indexReferences ?? config.indexReferences,
        autoRelations: group.config.autoRelations ?? config.autoRelations,
      );
      for (final FluentProvider dao in group.providerList) {
        dao.refreshSchema();
      }
      final String path = await _planPath(group);
      // A file that does not exist is planned in memory: planning never creates it.
      final bool isNew = group.inMemory || !await databaseFactory.databaseExists(path);
      if (!isNew) await _refuseDamagedFile(path, dbName);
      // A connection of its own, with the busy wait of the group (a worker may write to the file meanwhile). The
      // journal mode is the file's own (a plan changes nothing in the file; init sets the group's later).
      try {
        final Database db = isNew
            ? await FluentLifecycleHooks.openConnection(inMemoryDatabasePath)
            : await _openOwnConnection(path, busyKey: dbName, ownTimeout: false, busyTimeout: group.config.busyTimeout, fullCheck: group.config.fullFileCheck ?? config.fullFileCheck);
        try {
          if (!isNew) await _refuseForeignFile(db, dbName);
          await db.execute('PRAGMA foreign_keys = ${group.config.enableForeignKeys ? 'ON' : 'OFF'}');
          plans.add(await _planSchema(db, group, _getSortedProviders(group.providerList), runCode: runCode, isNewDatabase: isNew));
        } finally {
          await db.close();
        }
      } on DatabaseException catch (e, st) {
        // A file another connection held past busyTimeout: busy, not a problem of the models.
        if (!fluentIsBusy(e)) {
          throw TableHelper.isCorrupt(e)
              ? _damagedFile(dbName, FluentLog.redact('$e'), cause: e, stackTrace: st)
              : FluentConfigException(
                  'planMigrations: database "$dbName" could not be read: ${FluentLog.redact('$e')}',
                  hint: 'Usually a file that cannot be opened or a full disk. The file was left untouched.',
                  cause: e,
                  stackTrace: st,
                );
        }
        throw FluentLog.raise(FluentBusyWait.busyError(dbName, e, st, what: 'planMigrations'), tag: 'FluentDb:planMigrations');
      }
    }
    return plans;
  }

  /// [FluentDb.restart]: closes everything and opens the groups of the last init again (changed by [updateConfig]).
  Future<void> _restart(List<FluentGroup> Function(List<FluentGroup> groups)? updateConfig) async {
    if ((_lastConfig?.isEmpty ?? true)) {
      FluentLog.issue(
        FluentIssueKind.ignoredCall,
        'Restart failed: No previous configuration found.',
        tag: 'FluentDb:restart',
        hint: 'Ensure that init() has been called successfully at least once before requesting a restart.',
      );
      return;
    }
    FluentLog.info('Restarting database engine...', tag: 'db:registry');

    // The app's callback runs first: when it throws, the databases stay open as they were.
    final List<FluentGroup> configToUse;
    // Account databases are not reopened from here: [_reopenAccounts] opens the ones that are needed.
    final List<FluentGroup> last = [for (final FluentGroup g in _lastConfig ?? const <FluentGroup>[]) if (g is! FluentAccountDatabase) g.outOfSpace()];
    try {
      configToUse = updateConfig != null ? updateConfig(List.of(last)) : last;
    } catch (e, st) {
      throw FluentLog.raise(
        FluentConfigException('restart: the update callback threw: ${FluentLog.redact('$e')}', hint: 'The databases were left open as they were; fix the callback and call restart again.', cause: e, stackTrace: st),
        tag: 'FluentDb:restart',
      );
    }
    await _closeAll();
    await _init(configToUse, _lastFluentConfig, isRetry: false);
  }

  /// [FluentDb.close]: stops the timers and the engine (calls already made finish first), runs `PRAGMA optimize` and
  /// closes [dbs] (every open database of the registry without it), then forgets the registered providers.
  Future<void> _closeAll({Set<Database>? dbs}) async {
    FluentLog.debug('Closing all database connections...', tag: 'FluentDb:close');
    for (final String name in List.of(_accountDbs)) {
      _signalAccounts(closing: name); // watches of account databases stop first (silent until they open again)
    }
    // Read pools stop changing (none opens on a file about to close); the engine shutdown closes them.
    _closingDbs.addAll(_groupedRegistry.keys);
    await _stopWarmUps();
    for (final Future<void> Function() hook in List.of(_hooks.beforeClose)) {
      try {
        await hook();
      } catch (e, st) {
        FluentLog.report(e, stackTrace: st, tag: 'FluentDb:close');
      }
    }
    _trashPurgeTimer?.cancel();
    _trashPurgeTimer = null;
    _optimizeTimer?.cancel();
    _optimizeTimer = null;
    // Stop the engine first: calls already made finish, later ones fail clearly; then the files are closed.
    await _stopEngine();

    final Set<Database> uniqueDbs = dbs ?? _groupedRegistry.values.expand((group) => group.all).map((p) => p.dbOrNull).whereType<Database>().where((db) => db.isOpen).toSet();

    for (final Database db in uniqueDbs) {
      try {
        final String dbPath = db.path;
        if (!FluentLifecycleHooks.workerMode) await _optimize(db);
        await db.close();
        FluentFileFolder.closed(db);
        // The path only appears when the log may show it (showSqlArguments).
        FluentLog.debug('Database closed successfully', tag: 'FluentDb:close', context: FluentLog.showSqlArguments ? {'path': dbPath} : null);
      } catch (e, st) {
        FluentLog.issue(FluentIssueKind.closeFailed, 'Error closing database', error: e, stackTrace: st, tag: 'FluentDb:close', hint: 'The database connection may have already been closed or became unresponsive during teardown.');
      }
    }
    _groupedRegistry.clear();
    _closingDbs.clear();
    _noReaders.clear(); // the next open looks again: its settings or the file may differ
    _FluentDbAccountStatus._forgetClosedCounts(); // the counts of closed files are forgotten with the databases
    _setAccountGroups(const []);
    _forgetAccountDbs();
    _refused.clear();
    _isInitialized = false;
    FluentBusyWait.closedSpace(name); // the waits were stopped by the caller (FluentDb.close / restart / deleteDatabases); an open after this waits again
    FluentLog.info('Registry reset: All connections closed and providers cleared.', tag: 'FluentDb:close');
  }

  /// [FluentDb.deleteDatabases]: tells watchers the tables are empty, closes everything, deletes the files of
  /// [dbName] (all without it) and, with [reopen], opens the groups again.
  Future<void> _deleteDatabases(String? dbName, {required bool reopen}) async {
    // Only open databases: groups of the last init that are closed (or were deleted before) have no files to delete.
    // Account groups have no file of their own; they are kept (and declared again by the reopening init).
    // Without a dbName the accounts were deleted before ([FluentDb.deleteDatabases]), so their databases are gone.
    final List<FluentGroup> groups = [
      for (final FluentGroup g in _lastConfig ?? const <FluentGroup>[])
        if (g is FluentAccountGroup || (_groupedRegistry.containsKey(g.dbKey.dbName) && !(dbName == null && g is FluentAccountDatabase))) g,
    ];
    final List<FluentGroup> requested = [for (final FluentGroup g in groups) if (g is! FluentAccountGroup && (dbName == null || g.dbKey.dbName == dbName)) g];
    if (requested.isEmpty) {
      if (dbName == null && _isInitialized && _accountGroups.isNotEmpty) return; // only accounts: they are gone
      throw FluentLog.raise(
        FluentConfigException(
          dbName == null ? 'No database is open, so none can be deleted.' : 'Database "$dbName" is not open, so it cannot be deleted.',
          code: FluentErrorCode.databaseNotOpen,
          hint: 'Use the dbKey of a group passed to FluentDb.init([...]).',
        ),
        tag: 'FluentDb:delete',
      );
    }
    // A read-only (prebuilt) file is not the library's data: it is kept, and the group stays open as it is.
    final List<FluentGroup> deleted = [];
    for (final FluentGroup g in requested) {
      if (g.readOnly && !g.inMemory) {
        FluentLog.info('Database "${g.dbKey.dbName}" is read-only (prebuilt), so its file was kept.', tag: 'FluentDb:delete');
      } else {
        deleted.add(g);
      }
    }
    if (deleted.isEmpty) return;
    FluentLog.info('Deleting database files: ${deleted.map((g) => g.dbKey.dbName).join(', ')}', tag: 'FluentDb:delete');

    final Map<String, List<FluentProvider<FluentStorable>>> watched = {
      for (final FluentGroup group in deleted) group.dbKey.dbName: [...?_groupedRegistry[group.dbKey.dbName]?.all],
    };
    void tellEmpty(FluentGroup group) {
      for (final FluentProvider<FluentStorable> provider in watched[group.dbKey.dbName]!) {
        FluentEngine().broadcastSystemAction(FluentDbAction.wipeAll, provider);
      }
    }

    deleted.forEach(tellEmpty);

    await _closeAll();
    // Stats of deleted databases must not be written back to the new files.
    for (final FluentGroup g in deleted) {
      FluentTableStatsTracker().discard(g.dbKey.dbName);
    }
    // The delete is checked: sqflite does not report a file it could not delete (a lock), and the old rows would stay.
    final List<FluentGroup> failed = [];
    Object? firstCause;
    for (final FluentGroup g in deleted) {
      final Object? left = await _deleteDatabaseFile(g);
      if (left == null) continue;
      failed.add(g);
      firstCause ??= left;
      if (!reopen) {
        FluentLog.issue(
          FluentIssueKind.fileDeleteFailed,
          'The file of database "${g.dbKey.dbName}" could not be deleted; it keeps its data.',
          database: g.dbKey.dbName,
          tag: 'FluentDb:delete',
          hint: 'Another process or connection probably holds the file. Close it and call FluentDb.deleteDatabases again.',
          error: left,
        );
      }
    }

    // reopen: every group except the ones whose file stayed (they would show the old rows). Without reopen: the groups
    // that were not deleted, plus the ones whose delete failed (they still hold their data, nothing is lost).
    final List<FluentGroup> reopened = reopen ? [for (final FluentGroup g in groups) if (!failed.contains(g)) g] : [for (final FluentGroup g in groups) if (!deleted.contains(g) || failed.contains(g)) g];
    if (reopened.isNotEmpty) await _init(reopened, _lastFluentConfig, isRetry: false);
    // The first event lets a read the closed database refuses show the empty table (`watch`, `cleared`). A close that takes
    // longer than a frame lets that read still find the old rows, so the watchers look again now that they are gone.
    deleted.where((g) => !failed.contains(g)).forEach(tellEmpty);
    // A later restart() opens what stayed open: a deleted database is not created again behind the app's back.
    _lastConfig = reopen ? groups : reopened;
    if (reopen && failed.isNotEmpty) {
      throw FluentLog.raise(
        FluentConfigException(
          'The file of database ${failed.map((g) => '"${g.dbKey.dbName}"').join(', ')} could not be deleted, so ${failed.length == 1 ? 'it was' : 'they were'} not opened again (the old data is still there).',
          hint: 'Another process or connection probably holds the file. Close it, then call FluentDb.deleteDatabases() or FluentDb.restart() again.',
          cause: firstCause,
        ),
        tag: 'FluentDb:delete',
      );
    }
    if (failed.isEmpty) FluentLog.info('Database files deleted${reopen ? ' and opened again' : ''}.', tag: 'FluentDb:delete');
  }

  /// Applies the pragmas of [cfg] to [db] when it is opened (`onConfigure`, after [FluentLifecycleHooks.openConnection]
  /// set `busy_timeout`): `synchronous`, `cache_size`, `temp_store`. [isFullConfig] (the main writable connection only,
  /// not read-only ones or the read pool) also sets `foreign_keys`, `journal_mode` and the file's `user_version`
  /// ([_stampVersion]). Every statement is tried again while the file is busy ([FluentBusyWait.retry]), all of them
  /// within the one deadline of the open (`busyTimeout`).
  Future<void> _applyPerformanceConfig(Database db, FluentDbConfig cfg, {bool isFullConfig = false}) async {
    FluentLog.debug('Applying SQLite performance pragmas', tag: 'FluentDb:cfg', context: {'synchronous': cfg.synchronous.value, 'cacheSize': cfg.cacheSize.rawValue, 'isFullConfig': isFullConfig});
    await FluentBusyWait.retry(() => db.execute('PRAGMA synchronous = ${cfg.synchronous.value};'));
    await FluentBusyWait.retry(() => db.execute('PRAGMA cache_size = ${cfg.cacheSize.rawValue};'));

    if (cfg.tempStoreInMemory) {
      await FluentBusyWait.retry(() => db.execute('PRAGMA temp_store = MEMORY;'));
    }

    if (isFullConfig) {
      await FluentBusyWait.retry(() => db.execute('PRAGMA foreign_keys = ${cfg.enableForeignKeys ? "ON" : "OFF"};'));
      await _setJournalMode(db, cfg);
      await _stampVersion(db);

      FluentLog.debug('Applied structural PRAGMAs (FKs and Journal Mode)', tag: 'FluentDb:cfg');
    }
  }

  /// Sets the journal mode of [cfg]. The mode is kept in the file (WAL), so a connection that finds it set changes
  /// nothing (read first: a file in WAL needs no lock); changing it needs the file for itself, and SQLite does not
  /// wait (`busy_timeout`) for that: another connection writing, or opening the same new file at the same moment (a
  /// background worker, another isolate), makes it fail with "database is locked". It is tried again within the
  /// open's deadline ([FluentBusyWait.retry]).
  Future<void> _setJournalMode(Database db, FluentDbConfig cfg) {
    final String wanted = cfg.journalMode.value.toLowerCase();
    return FluentBusyWait.retry(() async {
      final List<Map<String, Object?>> now = await db.rawQuery('PRAGMA journal_mode');
      if ('${now.first.values.first}'.toLowerCase() == wanted) return;
      await db.rawQuery('PRAGMA journal_mode = ${cfg.journalMode.value};');
    });
  }

  /// Stamps `PRAGMA user_version = 1` into the file of the main connection when it holds 0 (a new file), what
  /// sqflite's `openDatabase(version: 1)` did before. Done here, within the open's deadline ([FluentBusyWait.retry]),
  /// because sqflite reads and writes that version after `onConfigure`, where nothing retried a busy file. The library
  /// keeps its schema in `__fluent_schema`; the version only marks the file as initialized. Any other value is the
  /// app's (its own versioning, a file it prepared) and is left alone.
  Future<void> _stampVersion(Database db) => FluentBusyWait.retry(() async {
    if ((Sqflite.firstIntValue(await db.rawQuery('PRAGMA user_version')) ?? 0) != 0) return;
    await db.execute('PRAGMA user_version = 1');
  });

  /// Fails with [FluentErrorCode.invalidDatabaseName] when [dbKey] cannot be a file name (letters, digits and `_` only).
  void _refuseUnsafeName(FluentDbKey dbKey, {required String tag}) {
    if (_isSafeDbName(dbKey)) return;
    final String name = dbKey.dbName;
    throw FluentLog.raise(
      FluentConfigException(
        'Invalid database name "$name": it is used as the file name, so only letters, digits and _ are allowed.',
        code: FluentErrorCode.invalidDatabaseName,
        hint: "Rename it, e.g. FluentDbKey('${name.replaceAll(RegExp(r'[^A-Za-z0-9_]'), '_')}').",
      ),
      tag: tag,
    );
  }

  /// Refuses a shared group named like a database of one of [accountGroups] (`<name>_<short hash>`): it would open an
  /// account's file as shared data.
  void _refuseReservedName(FluentGroup group, Iterable<FluentAccountGroup> accountGroups, {required String tag}) {
    if (group is FluentAccountDatabase) return;
    final String name = group.dbKey.dbName;
    if (name.toLowerCase() == 'fluent_system') {
      throw FluentLog.raise(
        FluentConfigException(
          'Database name "$name" is taken by the library: fluent_system.db holds the account registry.',
          code: FluentErrorCode.invalidDatabaseName,
          hint: "Give the group another name, e.g. FluentDbKey('app_system').",
        ),
        tag: tag,
      );
    }
    final FluentAccountGroup? owner = accountGroups.where((a) => a.ownsDbName(name)).firstOrNull;
    if (owner == null) return;
    throw FluentLog.raise(
      FluentConfigException(
        'Database name "$name" has the shape of a database of account group "${owner.name}" (<name>_<short hash>), so it could open an account\'s file.',
        code: FluentErrorCode.invalidDatabaseName,
        hint: "Give the group another name, e.g. FluentDbKey('${name}_data').",
      ),
      tag: tag,
    );
  }

  /// Refuses a model type stored both by a shared group (of [shared]) and an account group, or by two account groups:
  /// a call by type could not tell which database it means. Account databases opened before are not shared groups.
  void _refuseMixedZones(Iterable<FluentGroup> shared, Iterable<FluentAccountGroup> accountGroups, {required String tag}) {
    if (accountGroups.isEmpty) return;
    final Map<Type, String> zoneOf = {};
    for (final FluentGroup g in shared) {
      if (g is FluentAccountDatabase) continue;
      for (final FluentProvider p in g.providerList) {
        final Type? type = _modelTypeOrNull(p);
        if (type != null) zoneOf[type] ??= 'shared database "${g.dbKey.dbName}"';
      }
    }
    for (final FluentAccountGroup a in accountGroups) {
      final String zone = 'account group "${a.name}"';
      for (final FluentProvider p in a.providerList) {
        final String? other = zoneOf[p.modelType];
        if (other != null && other != zone) {
          throw FluentLog.raise(
            FluentConfigException(
              '${p.modelType} is stored by $other and by $zone; one model type belongs to one of them.',
              hint: 'Keep ${p.modelType} in one group. Data every account sees goes into a shared group; data of one user into the account group (give the other copy its own model type).',
            ),
            tag: tag,
          );
        }
        zoneOf[p.modelType] = zone;
      }
    }
  }

  /// The model type of [p], or `null` when the provider cannot give it (its model sample throws): opening its group
  /// reports that as a typed error.
  Type? _modelTypeOrNull(FluentProvider p) {
    try {
      return p.modelType;
    } catch (_) {
      return null;
    }
  }

  /// Ties the file of an account database to its account: the first open stores the id in `__fluent_account`, every
  /// later open compares it, so a file copied or renamed to another account's file name is refused (its data belongs
  /// to someone else; a [_FluentAccountMismatch], never recreated). A background worker only compares. Then the outbox
  /// learns the account of the database (`FluentOutboxCore.accountsByDb`).
  Future<void> _claimAccountFile(Database db, FluentAccountDatabase group) async {
    final String name = group.dbKey.dbName;
    const String table = '__fluent_account';
    final bool exists = (await db.rawQuery("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?", [table])).isNotEmpty;
    final String? stored = exists ? ((await db.rawQuery('SELECT "id" FROM "$table" LIMIT 1')).firstOrNull?['id'] as String?) : null;
    if (stored != null && stored != group.accountId) {
      throw _FluentAccountMismatch(
        'The file of database "$name" belongs to another account (the account stored in it differs).',
        hint: 'The file was probably copied or renamed. Move it back, or delete it to start this account empty (its data is lost).',
      );
    }
    if (stored == null && !FluentLifecycleHooks.workerMode) {
      await db.transaction((txn) async {
        await txn.execute('CREATE TABLE IF NOT EXISTS "$table" ("id" TEXT NOT NULL)');
        await txn.rawInsert('INSERT INTO "$table" ("id") VALUES (?)', [group.accountId]);
      });
    }
    FluentOutboxCore.accountsByDb[name] = group.accountId;
    _accountDbs.add(name);
    for (final FluentProvider p in group.providerList) {
      p.ownerAccount = group.accountId;
    }
  }

  /// Whether the name of [dbKey] is safe as a file name: only `a-z`, `A-Z`, `0-9` and `_` (no path separators, dots,
  /// spaces or other characters).
  bool _isSafeDbName(FluentDbKey dbKey) {
    final RegExp safeNameRegex = RegExp(r'^[a-zA-Z0-9_]+$');
    return safeNameRegex.hasMatch(dbKey.dbName);
  }

  /// Lets SQLite refresh the statistics of its query planner (cheap; it only analyzes what needs it).
  Future<void> _optimize(Database db) async {
    if (!db.isOpen) return; // already closed; on a read-only database the statement fails and is ignored below
    try {
      await db.execute('PRAGMA optimize');
    } catch (e) {
      FluentLog.debug('PRAGMA optimize skipped: $e', tag: 'FluentDb:optimize');
    }
  }

  /// [_optimize] for every open database, queued like a write so it never overlaps the app's own work.
  Future<void> _optimizeAll() async {
    for (final MapEntry<String, _FluentProviderIndex> entry in List.of(_groupedRegistry.entries)) {
      final _FluentProviderIndex group = entry.value;
      if (group.all.isEmpty || _isReadOnly(entry.key) || FluentTuner().defersMaintenance(entry.key)) continue;
      try {
        await group.all.first.execute('PRAGMA optimize', policy: ExecutionPolicy.background);
      } catch (e) {
        FluentLog.debug('PRAGMA optimize skipped: $e', tag: 'FluentDb:optimize');
      }
    }
  }
}

/// The file of an account database holds another account's id (copied or renamed): refused, and never deleted by
/// `resetOnSchemaError`, since its data belongs to that other account.
class _FluentAccountMismatch extends FluentConfigException {
  _FluentAccountMismatch(super.message, {super.hint});
}
