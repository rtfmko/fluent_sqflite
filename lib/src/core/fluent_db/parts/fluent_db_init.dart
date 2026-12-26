// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.
// ignore_for_file: avoid_redundant_argument_values

part of '../fluent_db.dart';

// Owns `init`: opening the files of each group, start-up checks of the configuration and the failures of opening.

extension _FluentDbInit on FluentSpace {
  /// [FluentDb.init]: opens, syncs and registers every group. A failing group closes every database this call opened;
  /// with `resetOnSchemaError` (and not [isRetry]) its file is deleted and the whole init runs once more.
  Future<void> _init(Iterable<FluentGroup> groups, FluentConfig requested, {required bool isRetry}) async {
    if (_isInitialized) return;

    // The caller's Iterable may be single-use: it is read once, the retry (resetOnSchemaError) reuses this list. Names
    // are checked as the caller wrote them; the space goes in front below.
    final List<FluentGroup> groupList = [for (final FluentGroup g in groups) g.outOfSpace()];
    final Stopwatch stopwatch = Stopwatch()..start();
    final Map<String, FluentGroup> uniqueGroupsMap = {};
    // Account groups open no file here: each account's database is opened when that account is used.
    final Map<String, FluentAccountGroup> accountGroups = {};

    for (final FluentGroup g in groupList) {
      if (g.providerList.isEmpty) continue;
      if (g is FluentAccountGroup) {
        _refuseUnsafeName(g.dbKey, tag: 'FluentDb:init');
        if (accountGroups.containsKey(g.name)) {
          FluentLog.issue(
            FluentIssueKind.duplicateGroup,
            'Found duplicate account group "${g.name}". Only the first will be used.',
            database: g.name,
            tag: 'FluentDb:init',
            hint: 'Declare each FluentGroup.account(name: ...) once.',
          );
        } else {
          accountGroups[g.name] = g;
        }
        continue;
      }

      final String dbName = g.dbKey.dbName;

      _refuseUnsafeName(g.dbKey, tag: 'FluentDb:init');

      if (uniqueGroupsMap.containsKey(dbName)) {
        FluentLog.issue(
          FluentIssueKind.duplicateGroup,
          'Found duplicate FluentGroup for database "$dbName". Only the first will be used.',
          database: dbName,
          tag: 'FluentDb:init',
          hint:
              'Each database name must be unique within the initialization registry. '
              'Multiple FluentGroup instances targeting the same database name are ignored. '
              'Verify your "init" call parameters to ensure each database is defined exactly once.',
          context: {'dbName': dbName},
        );
      } else {
        uniqueGroupsMap[dbName] = g;
      }
    }

    for (final FluentGroup g in uniqueGroupsMap.values) {
      _refuseReservedName(g, accountGroups.values, tag: 'FluentDb:init');
    }
    _refuseMixedZones(uniqueGroupsMap.values, accountGroups.values, tag: 'FluentDb:init');

    if (uniqueGroupsMap.isEmpty && accountGroups.isEmpty) {
      FluentLog.issue(
        FluentIssueKind.noGroups,
        'No active groups with DAOs provided.',
        tag: 'FluentDb:init',
        hint:
            'The initialization registry is empty. Ensure that you are passing a non-empty iterable of FluentGroup instances to FluentDb.init(). '
            'If you intended to start with no databases, ignore this warning; otherwise, check your dependency injection or group provider setup.',
      );
      return;
    }

    final List<FluentGroup> checked = [for (final FluentGroup g in uniqueGroupsMap.values) _checkedGroup(g.inSpace(name))];
    uniqueGroupsMap
      ..clear()
      ..addAll({for (final FluentGroup g in checked) g.dbKey.dbName: g});

    _refuseSharedProviders(uniqueGroupsMap.values, tag: 'FluentDb:init');

    final FluentConfig config = _checkedConfig(requested);
    final List<FluentAccountGroup> ownAccountGroups = [for (final FluentAccountGroup g in accountGroups.values) g.inSpace(name) as FluentAccountGroup];
    _lastConfig = [...uniqueGroupsMap.values, ...ownAccountGroups];
    _lastFluentConfig = config;
    _setAccountGroups(ownAccountGroups);
    await _awaitEngineStop();
    FluentEngine().applyConfig(config, space: name);
    // The settings of every database are known to the engine before the first schema sync and relation graph run: the
    // hints they raise follow the diagnostics of their own database.
    FluentEngine().preloadDbConfigs({for (final FluentGroup g in uniqueGroupsMap.values) g.dbKey.dbName: g.config}, space: name);

    final Map<String, FluentDbConfig> dbConfigs = {};
    final Map<String, Database> dbNameWithDb = {};
    final Map<String, Map<String, int>> dbRelationsCount = {};
    final Map<String, List<Map<String, Object?>>> stats = {};
    final Set<String> persistStats = {};


    if (!isRetry && previousName != null) {
      try {
        await _takePreviousFiles(uniqueGroupsMap.values, ownAccountGroups);
      } catch (_) {
        await _closeAll(dbs: const {}); // nothing is open yet: only what this call registered goes
        FluentEngine().preloadDbConfigs(const {}, space: name);
        rethrow;
      }
    }
    _readAppState(); // read pools are not opened for an app started in the background
    for (final FluentGroup group in uniqueGroupsMap.values) {
      final String currentDbName = group.dbKey.dbName;

      try {
        final ({Map<String, int> relations, List<Map<String, Object?>>? stats}) opened = await _openGroupFiles(
          group,
          config,
          opened: (db) => dbNameWithDb[currentDbName] = db,
        );
        dbConfigs[currentDbName] = group.config;
        dbRelationsCount[currentDbName] = opened.relations;
        if (opened.stats != null) {
          stats[currentDbName] = opened.stats!;
          persistStats.add(currentDbName);
        }
      } catch (e, st) {
        final FluentException failure = _initFailure(e, st, currentDbName, isRetry: isRetry);

        // Only a file whose content is the problem is deleted (see _recreateFixes).
        if (group.resetOnSchemaError && !isRetry && !FluentLifecycleHooks.workerMode && _recreateFixes(failure, group, opened: dbNameWithDb.containsKey(currentDbName)) && await _mayDeleteFile(group)) {
          // Every database this call opened is closed (the retry opens them again), then the failing file is deleted.
          await _closeAll(dbs: {for (final Database db in dbNameWithDb.values) if (db.isOpen) db});
          final Object? left = await _deleteDatabaseFile(group);
          if (left != null) {
            // The file is still there: opening it again would fail the same way, and nothing was recreated.
            FluentLog.issue(
              FluentIssueKind.fileDeleteFailed,
              'The file of database "$currentDbName" could not be deleted, so it was not recreated (resetOnSchemaError: true).',
              database: currentDbName,
              tag: 'FluentDb:init',
              hint: 'Another process or connection probably holds the file. Close it, or delete the file by hand, and start again.',
              error: left,
            );
            FluentEngine().preloadDbConfigs(const {}, space: name); // nothing is open: no settings to follow
            Error.throwWithStackTrace(failure, st);
          }
          FluentLog.issue(
            FluentIssueKind.databaseRecreated,
            'Recreated database "$currentDbName" after an initialization failure (resetOnSchemaError: true). All its data was deleted.',
            database: currentDbName,
            tag: 'FluentDb:init',
            hint: 'Only use resetOnSchemaError for data that can be downloaded again (caches).',
            context: {'dbName': currentDbName},
          );

          uniqueGroupsMap.clear();
          _reset();

          return await _init(groupList, config, isRetry: true);
        } else {
          stopwatch.stop();
          // Nothing stays half open: the databases this call opened before the failure are closed again.
          await _closeAll(dbs: {for (final Database db in dbNameWithDb.values) if (db.isOpen) db});
          FluentEngine().preloadDbConfigs(const {}, space: name); // nothing is open: no settings to follow
          Error.throwWithStackTrace(failure, st);
        }
      }
    }

    FluentLog.debug('Registry: Spawning FluentDb...', tag: 'FluentDb:init');

    try {
      await FluentEngine().initMultiple(
        configs: dbConfigs,
        dbRelationsCount: dbRelationsCount,
        dbNameWithDb: dbNameWithDb,
        stats: stats,
        persistStats: persistStats,
        space: name,
      );
      for (final FluentGroup group in uniqueGroupsMap.values) {
        if (!dbNameWithDb.containsKey(group.dbKey.dbName)) continue;
        FluentLog.debug('Database "${group.dbKey.dbName}" ready', tag: 'FluentDb:init', context: {'diagnostics': '${group.config.diagnostics ?? config.diagnostics}'});
      }
      if (!FluentLifecycleHooks.workerMode) await FluentTuner().start(dbNameWithDb);
    } catch (e, st) {
      // Nothing stays half started: the engine stops and the databases this call opened are closed again.
      final FluentException failure = e is FluentException
          ? e
          : FluentEngineException('The databases could not be started: ${FluentLog.redact('$e')}', hint: 'Usually a file another process holds. Fix the cause and call FluentDb.init again.', cause: e, stackTrace: st);
      FluentLog.report(failure, tag: 'FluentDb:init');
      await _closeAll(dbs: {for (final Database db in dbNameWithDb.values) if (db.isOpen) db});
      FluentEngine().preloadDbConfigs(const {}, space: name); // nothing is open: no settings to follow
      Error.throwWithStackTrace(failure, st);
    }
    if (name.isEmpty && !FluentLifecycleHooks.workerMode) unawaited(_deleteLegacyStatsDb());

    _isInitialized = true;
    // The read pools open behind the caller (about a third of a start on a phone): the first reads use the main
    // connection until they are ready.
    _applyReaders();
    _signalAccounts(); // account databases a restart opened again: their pinned watches go on
    stopwatch.stop();
    FluentLog.info('Registry: Initialization complete in ${stopwatch.elapsedMilliseconds}ms', tag: 'FluentDb:init', context: {'totalGroups': uniqueGroupsMap.length});

    if (!FluentLifecycleHooks.workerMode) {
      FluentBackgroundLink.listen();
      unawaited(_purgeSoftDeletedGlobal(afterOpen: true));
    }
    _restartTimers(config);
  }

  /// Opens, checks and syncs the file of one [group] (the part of [FluentDb.init] that is the same for every database,
  /// also for one opened at run time): registers its providers, builds the relation graph, opens the main connection
  /// ([opened] gets it at once, so a failure later can close it), then syncs the schema and runs the start-up clean-up
  /// (a read-only file and a background worker only check it). Returns the relations per table and, when the cost model
  /// keeps its measurements in the file, the stored query costs. Throws what failed (the caller maps it).
  Future<({Map<String, int> relations, List<Map<String, Object?>>? stats})> _openGroupFiles(
    FluentGroup group,
    FluentConfig config, {
    required void Function(Database db) opened,
  }) async {
    final String currentDbName = group.dbKey.dbName;
    List<Map<String, Object?>>? loadedStats;
    FluentLog.debug('Initializing database group: $currentDbName', tag: 'FluentDb:init');

    for (final FluentProvider dao in group.providerList) {
      dao.setDbName(currentDbName);
      dao.registerSelf(_register);
    }
    _warnSharedModelTypes(group);

    final List<String> tableNames = [];
    final Map<String, int> relationsManifest = {};

    // Resolve relations once for the whole group: columns, link tables, delete rules.
    buildFluentRelationGraph(
      group.providerList,
      foreignKeysEnabled: group.config.enableForeignKeys,
      autoFallback: group.autoRelationFallback,
      indexReferences: group.config.indexReferences ?? config.indexReferences,
      autoRelations: group.config.autoRelations ?? config.autoRelations,
    );

    for (final FluentProvider dao in group.providerList) {
      dao.refreshSchema();
      tableNames.add(dao.tableName);
      relationsManifest[dao.tableName] = dao.relationLinks.length;
    }

    group.providerList.forEach(FluentAnalyzer().onSchema);

    final List<FluentProvider> sortedDaos = _getSortedProviders(group.providerList);
    FluentLog.debug('Group "$currentDbName": Relations established and sorted.', tag: 'FluentDb:init');

    final String path = await group.resolvePath();

    if (group.inMemory && group.readOnly) {
      FluentLog.issue(
        FluentIssueKind.configFallback,
        'Database "$currentDbName" is in memory and read-only; it is opened writable (an empty read-only database is useless).',
        database: currentDbName,
        tag: 'FluentDb:init',
        hint: 'Remove readOnly: true, or drop inMemory: true to open a prebuilt file read-only.',
      );
    }
    final bool readOnly = group.readOnly && !group.inMemory;

    if (readOnly && !await databaseFactory.databaseExists(path)) {
      throw FluentConfigException(
        'Read-only database "$currentDbName" does not exist${FluentLog.showSqlArguments ? ' at $path' : ''}.',
        code: FluentErrorCode.databaseNotFound,
        hint: 'Copy the prebuilt database file to FluentGroup.resolvePath() before init, or set readOnly: false to create it.',
      );
    }

    if ((group.directory != null || name.isNotEmpty) && !group.inMemory) {
      await Directory(path).parent.create(recursive: true);
    }

    Future<Database> open() async {
      if (!group.inMemory) {
        _refuseOpenElsewhere(path, currentDbName);
        await _refuseDamagedFile(path, currentDbName);
      }
      // One native connection per path for the app (a second open of it in this isolate gets the same one), except:
      // every in-memory group is its own database (a shared instance would mix the groups), and a background worker
      // opens a connection of its own, since the plugin would hand it the app's (another isolate of the same process)
      // and its close at the end of the run would close the app's connection.
      final bool singleInstance = !group.inMemory && !FluentLifecycleHooks.workerMode;
      final bool fullCheck = group.config.fullFileCheck ?? config.fullFileCheck;
      if (!fullCheck && !readOnly && !group.inMemory && !FluentLifecycleHooks.workerMode && (FluentLifecycleHooks.platformDeletesDamaged ?? Platform.isAndroid)) {
        FluentLog.issue(
          FluentIssueKind.fileCheckOff,
          'The full check of the file of "$currentDbName" is off (fullFileCheck: false): Android deletes the whole file when a call meets a damaged page.',
          database: currentDbName,
          tag: 'FluentDb:init',
          hint: 'Turn it on unless the start of a very large database gets too slow (1 to 10 ms per MB); keep a backup of such a '
              "database. To keep it off without this warning: FluentDb.setupLogging(mute: {'fileCheckOff:*'}).",
        );
      }
      final Database db = FluentStatementCounter.track(readOnly
          ? await FluentLifecycleHooks.openConnection(path, readOnly: true, singleInstance: singleInstance, busyKey: currentDbName, busyTimeout: group.config.busyTimeout, onConfigure: (db) async {
              await _refuseForeignFile(db, currentDbName);
              await _applyPerformanceConfig(db, group.config);
            })
          : await FluentLifecycleHooks.openConnection(
        path,
        singleInstance: singleInstance,
        // Waits for a file another connection holds within busyTimeout (the open, then every later call: FluentBusyWait).
        busyKey: currentDbName,
        busyTimeout: group.config.busyTimeout,
        keepWal: group.config.journalMode == FluentJournalMode.wal,
        fullCheck: fullCheck,
        // Tables are created by the schema sync below (no separate onCreate pass). No `version:`: sqflite would read and
        // write the version after onConfigure, outside the busy retry; onConfigure stamps it (`_stampVersion`).
        onConfigure: (db) async {
          // First of all: the statements after it change the file (journal mode, version).
          if (!group.inMemory) await FluentBusyWait.retry(() => _refuseForeignFile(db, currentDbName));
          await _applyPerformanceConfig(db, group.config, isFullConfig: true);
        },
      ));

      opened(db);
      try {
        for (final FluentProvider dao in group.providerList) {
          dao.setDb(db);
        }
        if (!readOnly && !group.inMemory && !FluentLifecycleHooks.workerMode) await _claimFile(db, group);
        if (group is FluentAccountDatabase) await _claimAccountFile(db, group);
      } catch (_) {
        await db.close(); // before another space may open the file
        rethrow;
      }
      return db;
    }

    final Database db = group.inMemory ? await open() : await _FluentSpaceFiles._alone(path, open);

    if (readOnly) {
      FluentLog.info('Database "$currentDbName" opened read-only: schema sync, migrations and maintenance skipped.', tag: 'FluentDb:init');
      await FluentRelationSchema.keepOneToOneSides(db, group.providerList);
      await checkFluentTimeUnits(db, group.providerList);
      // The full-text index the file was built with is used as it is (it cannot be created here).
      for (final FluentProvider dao in group.providerList) {
        await dao.adoptFullText(db, group.config.fullText);
      }
      await FluentProviderInternals.detectRowFlagsOf(db, group.providerList);
    } else if (FluentLifecycleHooks.workerMode) {
      // A background worker only syncs: the file is used as the app left it, or not at all.
      final FluentSchemaSyncContext ctx = await _schemaContext(db, group, null);
      if (!await fluentSchemaUpToDate(db, sortedDaos, ctx)) {
        throw FluentSchemaException(
          'The schema of "$currentDbName" differs from the models; a background worker never migrates.',
          code: FluentErrorCode.migrationRefused,
          hint: 'The app migrates it on its next start (an app update not opened yet); the worker syncs after that.',
        );
      }
      // Only what saving the server's rows needs (relation sides); no full-text or row-flag probes (their defaults
      // are the safe ones), no stats, no maintenance.
      await FluentRelationSchema.keepOneToOneSides(db, group.providerList);
    } else {
      FluentLog.debug('Syncing schema and maintenance for $currentDbName', tag: 'FluentDb:init');
      final bool danglingReferences = await _syncSchema(db, group, sortedProviders: sortedDaos);
      // The probes come first: the maintenance cleans only the tables that hold rows with an expiry (a start of an
      // unchanged database wrote a BEGIN, a DELETE and a COMMIT per table for nothing).
      await FluentProviderInternals.detectRowFlagsOf(db, group.providerList);
      if (!FluentLifecycleHooks.workerMode) await _runInitialMaintenance(group, cleanOrphans: danglingReferences || !group.config.enableForeignKeys);
      // What the probes saw: a commit of another connection later (a worker isolate) is noticed by the version.
      if (!group.inMemory) FluentEngine().noteDataVersion(currentDbName, Sqflite.firstIntValue(await db.rawQuery('PRAGMA data_version')) ?? 0);
      if (!group.inMemory && (group.config.diagnostics ?? config.diagnostics).costModel) loadedStats = await _loadStats(db, currentDbName);
    }
    return (relations: relationsManifest, stats: loadedStats);
  }

  /// The typed error of a database that failed to open (in [FluentDb.init] or at run time), logged once as an
  /// `initFailed` issue: a [FluentException] stays as it is, a damaged file becomes `databaseCorrupt`, anything else a
  /// [FluentConfigException] that keeps the original as its cause.
  FluentException _initFailure(Object e, StackTrace st, String dbName, {required bool isRetry}) {
    const String keepHint =
        'The database file was left untouched. Fix the cause and start again; for throw-away caches '
        'FluentGroup(resetOnSchemaError: true) recreates a file that is damaged or whose schema cannot be applied.';
    final bool corrupt = TableHelper.isCorrupt(e);
    final FluentException failure = e is FluentException && (!corrupt || e.code == FluentErrorCode.databaseCorrupt)
        ? e
        : corrupt
        ? FluentConfigException(
            'Database "$dbName" is damaged or not a database: ${FluentLog.redact('${e is FluentException ? e.cause ?? e : e}')}',
            code: FluentErrorCode.databaseCorrupt,
            hint:
                'Restore the file from a backup, or start with an empty database: FluentGroup(resetOnSchemaError: true) recreates it '
                '(all data in the file is lost then; the library never deletes the file on its own).',
            cause: e is FluentException ? e.cause ?? e : e,
            stackTrace: st,
          )
        : FluentConfigException(
            'Database "$dbName" could not be opened: ${FluentLog.redact('$e')}',
            hint: 'Usually a locked or read-only file, a full disk, or a constraint the existing data violates. $keepHint',
            cause: e,
            stackTrace: st,
          );
    // A background worker that finds the file held by another connection skips its run (`FluentSyncSkip.appActive`):
    // nothing failed, so no initFailed warning on every such run, only a debug line.
    if (FluentLifecycleHooks.workerMode && _isInUse(failure)) {
      FluentLog.debug('Database "$dbName" is held by another connection while a background worker opens it; the run is skipped.', tag: 'FluentDb:init');
      return failure;
    }
    // A file the platform does not open at all (iOS before the first unlock): the worker asks to run again later
    // (`FluentSyncEngine.isOpenFailed`), without an initFailed warning on every such run.
    if (FluentLifecycleHooks.workerMode && FluentSyncEngine.isOpenFailed(failure)) {
      FluentLog.debug('Database "$dbName" could not be opened by a background worker (open_failed); the run is tried again later.', tag: 'FluentDb:init');
      return failure;
    }
    // Logged once, as the issue: it carries the error, so nothing logs the exception again on its way to the caller.
    FluentLog.issue(
      FluentIssueKind.initFailed,
      'Initialization of database "$dbName" failed (${failure.code.name}).',
      database: dbName,
      tag: 'FluentDb:init',
      hint: failure.hint ?? keepHint,
      context: {'isRetry': isRetry},
      error: failure,
      stackTrace: st,
    );
    return failure;
  }

  /// Whether deleting the file of [group] is what `resetOnSchemaError` was set for: [failure] says that the content of
  /// the file is the problem. A list of the causes that count, so an unknown one keeps the data:
  ///
  /// * the file is damaged or not a database;
  /// * its schema or rows do not take the models' schema: a SQL error or a constraint while the schema was applied
  ///   (also inside a migration step), or a step that does not fit the table.
  ///
  /// Everything else keeps the file, because a new file fails the same way or the cause passes: a full disk, an I/O
  /// error, a file that is read-only, busy or cannot be opened now (`open_failed`, an iPhone before the first unlock),
  /// any other error the app's `onMigrate` throws (a failed download, its own bug), settings or models refused before
  /// the file was [opened], a refused plan, another account's file.
  bool _recreateFixes(FluentException failure, FluentGroup group, {required bool opened}) {
    if (failure is _FluentAccountMismatch || failure is _FluentForeignFile) return false; // another account's or space's data: never deleted
    if (group.inMemory || group.readOnly) return false; // no file to recreate, or a prebuilt one
    if (failure.code == FluentErrorCode.migrationRefused || failure.code == FluentErrorCode.databaseNotFound) return false;
    if (TableHelper.isCorrupt(failure)) return true;
    if (!opened) return false;
    Object? e = failure;
    for (int i = 0; i < 8 && e is FluentException && e.cause != null; i++) {
      e = e.cause;
    }
    if (e is DatabaseException) return _isContentError(e);
    // A schema error of the library is its own cause; what `onMigrate` threw is wrapped in one and keeps the file.
    return e is FluentSchemaException;
  }

  /// Whether [e] is SQLite refusing a statement because of the schema or the rows of the file: `SQLITE_ERROR` (1: no such
  /// table, a syntax error), `SQLITE_CONSTRAINT` (19), `SQLITE_MISMATCH` (20). An error without a result code
  /// (`open_failed`, `transaction_closed`) is none. Neither is a transaction that is gone: SQLite ends it itself on a full
  /// or failing disk, and the statements after that report only its absence, as `SQLITE_ERROR`.
  static bool _isContentError(DatabaseException e) =>
      const {1, 19, 20}.contains((e.getResultCode() ?? 0) & 0xff) && !e.isOpenFailedError() && !'$e'.contains('no transaction is active');

  /// Whether [failure] says another connection holds the file (busy / locked), in its message or its cause.
  static bool _isInUse(FluentException failure) => _inUse.hasMatch('${failure.message} ${failure.cause ?? ''}');

  static final RegExp _inUse = RegExp(r'database is locked|database table is locked|SQLITE_BUSY|SQLITE_LOCKED|database is busy', caseSensitive: false);

  /// (Re)starts the periodic trash purge and `PRAGMA optimize` of [config] (only while initialized).
  void _restartTimers(FluentConfig config) {
    _trashPurgeTimer?.cancel();
    _optimizeTimer?.cancel();
    _trashPurgeTimer = _optimizeTimer = null;
    if (!_isInitialized || FluentLifecycleHooks.workerMode) return;
    final Duration? purgeEvery = config.trashPurgeInterval;
    // Library time (FluentClock): tests move them with the clock instead of waiting.
    if (purgeEvery != null) _trashPurgeTimer = FluentClockTimer(purgeEvery, _purgeSoftDeletedGlobal, tag: 'FluentDb:purge');
    final Duration? optimizeEvery = config.optimizeInterval;
    if (optimizeEvery != null) _optimizeTimer = FluentClockTimer(optimizeEvery, _optimizeAll, tag: 'FluentDb:optimize');
  }

  /// [group] with every setting that cannot work replaced by a safe value (a `configFallback` warning each): a negative
  /// `archiveRetention` would purge every archived column at once, a negative `historyLimit` / `busyTimeout` /
  /// `readConnections` has no meaning.
  FluentGroup _checkedGroup(FluentGroup group) {
    final String name = group.dbKey.dbName;
    void fixed(String setting, String message, String hint) => FluentLog.issue(FluentIssueKind.configFallback, message, database: name, subject: setting, tag: 'FluentDb:config', hint: hint);

    Duration? archive = group.archiveRetention;
    int history = group.historyLimit;
    FluentDbConfig cfg = group.config;
    if (archive != null && archive.isNegative) {
      archive = const Duration(days: 30);
      fixed('archiveRetention', 'FluentGroup.archiveRetention of "$name" is negative; the default (${archive.inDays} days) is used instead of purging every archived column at once.', 'Use a positive Duration, or null to keep archived columns until purgeArchivedColumns.');
    }
    if (history < 1) {
      history = 100;
      fixed('historyLimit', 'FluentGroup.historyLimit of "$name" is ${group.historyLimit}; at least one history entry per table is kept, the default (100) is used.', 'Use a positive number, e.g. FluentGroup(historyLimit: 100).');
    }
    final Duration? busy = cfg.busyTimeout;
    final int? readers = cfg.readConnections;
    final bool badBusy = busy != null && busy.isNegative;
    final bool badReaders = readers != null && readers < 0;
    if (badBusy || badReaders) {
      if (badBusy) fixed('busyTimeout', 'FluentDbConfig.busyTimeout of "$name" is negative; the default (no limit: a call waits as long as another connection holds the file) is used.', 'Use a positive Duration (the longest wait of one call), Duration.zero to fail at once, or null to wait without a limit.');
      if (badReaders) fixed('readConnections', 'FluentDbConfig.readConnections of "$name" is $readers; a pool cannot be smaller than 0, so 0 is used.', 'Set FluentDbConfig(readConnections: n) with n from 0.');
      cfg = cfg.withLimits(busyTimeout: badBusy ? null : busy, readConnections: badReaders ? 0 : readers);
    }
    if (identical(cfg, group.config) && identical(archive, group.archiveRetention) && history == group.historyLimit) return group;
    return group.copyWith(config: cfg, archiveRetention: archive, historyLimit: history);
  }

  /// Opens the read pool of [group] (`readConnections` of the group, else of `FluentConfig`): only for a database
  /// file in WAL mode. Any problem leaves the pool empty (reads use the main connection) with a warning.
  ///
  /// Nothing here uses the main connection: the pool opens behind `init` / an account open, where a transaction of the
  /// app may hold that connection, and a close waits for the warm-up.
  Future<List<Database>> _openReadConnections(FluentGroup group, FluentConfig config) async {
    final FluentDbConfig cfg = group.config;
    // A background worker reads little: no extra connections.
    final int count = FluentLifecycleHooks.workerMode ? 0 : math.max(0, cfg.readConnections ?? config.readConnections ?? FluentTuner.readConnections(group, config));
    // A writable group sets its journal mode on every start: without WAL there is nothing to look at.
    if (group.inMemory || count == 0 || (!group.readOnly && cfg.journalMode != FluentJournalMode.wal)) return const [];
    // Android runs every database of the app on one worker thread: a third reader there only holds memory.
    final int useful = Platform.isAndroid ? 2 : 4;
    if (count > useful) {
      FluentLog.issue(
        FluentIssueKind.costlySetting,
        'The read pool of "${group.dbKey.dbName}" has $count connections; more than $useful rarely makes reads faster on this platform.',
        database: group.dbKey.dbName,
        subject: 'readConnections',
        tag: 'FluentDb:readers',
        hint: 'Each costs a connection and its page cache; measured, 2 to 4 readers added 1 to 3 %. Set readConnections: $useful or less.',
      );
    }
    final List<Database> readers = [];
    try {
      final String path = await group.resolvePath();
      for (int i = 0; i < count; i++) {
        readers.add(FluentStatementCounter.track(await FluentLifecycleHooks.openConnection(path, readOnly: true, busyKey: group.dbKey.dbName, busyTimeout: cfg.busyTimeout, onConfigure: (db) => _applyPerformanceConfig(db, cfg))));
        // The first one says what the file's journal mode is (a prebuilt or changed file may not be in WAL).
        if (i == 0) {
          final List<Map<String, Object?>> mode = await readers.first.rawQuery('PRAGMA journal_mode');
          if (mode.isEmpty || mode.first.values.first.toString().toLowerCase() != 'wal') {
            FluentLog.debug('No read pool for "${group.dbKey.dbName}": the database is not in WAL mode', tag: 'FluentDb:readers');
            await readers.removeLast().close();
            return const [];
          }
        }
      }
      return readers;
    } catch (e, st) {
      for (final Database r in readers) {
        await r.close();
      }
      // The database closed while a reader waited for the file: no problem of the pool, the next open tries again.
      if (e is FluentCancelledException) rethrow;
      FluentLog.issue(
        FluentIssueKind.readPoolFallback,
        'Read connections of "${group.dbKey.dbName}" could not be opened; reads run on the main connection.',
        database: group.dbKey.dbName,
        tag: 'FluentDb:readers',
        hint: 'Everything keeps working, only reads do not run in parallel. Set FluentDbConfig(readConnections: 0) to skip them.',
        error: e,
        stackTrace: st,
      );
      return const [];
    }
  }

  /// The measured query costs kept in [db] (its `__fluent_stats` table, created when missing). A failure only means the
  /// costs are measured again.
  Future<List<Map<String, Object?>>> _loadStats(Database db, String dbName) async {
    try {
      try {
        return await db.query(FluentTableStatsTracker.table);
      } on DatabaseException {
        // First start: no measurements yet.
        await db.execute(FluentTableStatsTracker.createTableSql);
        return const [];
      }
    } catch (e) {
      FluentLog.debug('Query stats of "$dbName" not loaded (measured again): $e', tag: 'FluentDb:stats');
      return const [];
    }
  }

  /// Deletes the telemetry file of earlier versions (`fluent_system.db`); it only held measurements. The name now
  /// belongs to the account registry, so a file that holds accounts is kept (`FluentAccountRegistry.deleteLegacyFile`).
  /// Earlier versions only ever wrote it to the default databases folder; no group can have that name.
  Future<void> _deleteLegacyStatsDb() async {
    try {
      await FluentAccountRegistry.instance.deleteLegacyFile();
    } catch (e) {
      FluentLog.debug('Old telemetry file not deleted: ${FluentLog.redact('$e')}', tag: 'FluentDb:stats');
    }
  }

  /// Refuses a provider instance listed in two groups (in [groups], or already registered in another open database):
  /// it holds one database name and connection, so the last group would silently win.
  void _refuseSharedProviders(Iterable<FluentGroup> groups, {required String tag}) {
    final Map<FluentProvider, String> owner = Map<FluentProvider, String>.identity();
    for (final MapEntry<String, _FluentProviderIndex> e in [for (final FluentSpace s in FluentSpace._all) ...s._groupedRegistry.entries]) {
      for (final FluentProvider p in e.value.all) {
        owner[p] = e.key;
      }
    }
    for (final FluentGroup g in groups) {
      final String name = g.dbKey.dbName;
      for (final FluentProvider p in g.providerList) {
        final String? other = owner[p];
        if (other != null && other != name) {
          throw FluentLog.raise(
            FluentConfigException(
              'The provider ${p.runtimeType} (table "${p.tableName}") is listed in two databases ("$other" and "$name"); one instance can only belong to one.',
              hint: 'Create one provider instance per group, e.g. CacheNotes() and MainNotes(), or two instances of the same class.',
            ),
            tag: tag,
          );
        }
        owner[p] = name;
      }
    }
  }

  /// Deletes the file of [group] and checks that it is really gone (sqflite swallows delete errors). Returns `null`
  /// when it is gone, else the error (or a description) of why it stayed. An in-memory group has no file.
  Future<Object?> _deleteDatabaseFile(FluentGroup group) async {
    if (group.inMemory) return null;
    Object? error;
    String? path;
    try {
      path = await group.resolvePath();
      await FluentLifecycleHooks.deleteFile(path);
    } catch (e) {
      error = e;
    }
    if (path == null) return error;
    try {
      if (await _fileStillThere(path)) return error ?? 'the file is still there after the delete';
      if (!FluentFileFolder.deleteOf(path)) return 'kept files of its rows are still there after the delete';
    } catch (e) {
      return error ?? e;
    }
    return null;
  }

  /// Whether a file exists at [path] (any content: a damaged file is not a database for sqflite, but it is a file).
  Future<bool> _fileStillThere(String path) async {
    if (await databaseFactory.databaseExists(path)) return true;
    final RegExp separator = RegExp(r'[\\/]');
    final String name = path.split(separator).last;
    final Directory folder = Directory(path).parent;
    if (!folder.existsSync()) return false;
    await for (final entity in folder.list()) {
      if (entity.path.split(separator).last == name) return true;
    }
    return false;
  }

  /// One model type stored by several providers (in different tables) works through the providers themselves, but not
  /// through calls that find the provider by model type (`FluentDb.find<T>()`, relations to `T`): warn once at init.
  void _warnSharedModelTypes(FluentGroup group) {
    final Map<Type, List<FluentProvider>> byType = {};
    for (final FluentProvider p in group.providerList) {
      byType.putIfAbsent(p.modelType, () => []).add(p);
    }
    for (final MapEntry<Type, List<FluentProvider>> e in byType.entries.where((e) => e.value.length > 1)) {
      final String providers = e.value.map((p) => '${p.runtimeType} → ${p.tableName}').join(', ');
      FluentLog.issue(
        FluentIssueKind.sharedModelType,
        '${e.key} is stored in ${e.value.length} tables of "${group.dbKey.dbName}" ($providers).',
        database: group.dbKey.dbName,
        tag: 'FluentDb:init',
        hint: 'This works through each provider, or FluentDb.providerOf<${e.key}>(table: \'${e.value.last.tableName}\').find(...). Calls by model type '
            '(FluentDb.find<${e.key}>(), model.save(), relations to ${e.key}) cannot choose a table and fail. If that is not intended, '
            'give each table its own model type (class Archived${e.key} extends ${e.key}).',
      );
    }
  }

  /// [providers] ordered so that referenced tables come before the tables referencing them (depth-first). A cycle is
  /// reported (`circularReference`) and broken where it is found.
  List<FluentProvider> _getSortedProviders(Set<FluentProvider> providers) {
    final List<FluentProvider> sorted = [];
    final Set<FluentProvider> visited = {};
    final Set<FluentProvider> visiting = {};

    void visit(FluentProvider provider) {
      if (visited.contains(provider)) return;

      if (visiting.contains(provider)) {
        FluentLog.issue(
          FluentIssueKind.circularReference,
          'Circular dependency detected for table "${provider.tableName}"',
          table: provider.tableName,
          tag: 'FluentDb:getSorted',
          hint: 'The model graph contains a cycle. Ensure that foreign key constraints are not mutually dependent.',
          context: {'table': provider.tableName},
        );
        return;
      }

      visiting.add(provider);
      FluentLog.debug('Visiting provider', tag: 'FluentDb:getSorted', context: {'table': provider.tableName});

      // Referenced tables first (Article.author → people is created before articles).
      for (final FluentRelationLink link in provider.relationLinks) {
        if (!link.isReference || identical(link.target, provider)) continue;
        if (providers.contains(link.target)) visit(link.target);
      }

      visiting.remove(provider);
      visited.add(provider);
      sorted.add(provider);

      FluentLog.debug('Sorted provider appended', tag: 'FluentDb:getSorted', context: {'table': provider.tableName});
    }

    FluentLog.debug('Starting topological sort of providers', tag: 'FluentDb:getSorted', context: {'count': providers.length});
    providers.forEach(visit);
    FluentLog.debug('Topological sort completed', tag: 'FluentDb:getSorted');
    return sorted;
  }
}
