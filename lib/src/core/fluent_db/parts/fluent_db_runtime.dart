// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.
// ignore_for_file: avoid_redundant_argument_values

part of '../fluent_db.dart';

// Owns opening and closing one database at run time.

extension _FluentDbRuntime on FluentSpace {
  /// [FluentDbInternals.openDatabase]: opens one more database while the others keep running, the way [_init] opens
  /// each of its groups (checked settings, schema sync, migrations, start-up clean-up, read pool, stored query costs),
  /// then hands it to the engine. Already open: nothing changes. A failure closes what this call opened and leaves the
  /// other databases as they were; with `resetOnSchemaError` the file is deleted and opened once more.
  Future<void> _openDatabase(FluentGroup given) async {
    final FluentGroup plain = given.outOfSpace();
    final FluentGroup requested = given.inSpace(name);
    final String dbName = requested.dbKey.dbName;
    if (!_isInitialized) {
      throw FluentLog.raise(
        FluentConfigException(
          'Database "$dbName" cannot be opened: FluentDb.init has not completed.',
          code: FluentErrorCode.notInitialized,
          hint: 'Call FluentDb.init([...]) first; databases opened while the app runs join the ones it opened.',
        ),
        tag: 'FluentDb:open',
      );
    }
    if (requested is FluentAccountGroup) {
      throw FluentLog.raise(
        FluentConfigException(
          'Account group "${requested.name}" has a database per account, not one of its own, so it cannot be opened as a database.',
          hint: "Open an account's database instead: FluentDbInternals.openAccount(id, group: '${requested.name}').",
        ),
        tag: 'FluentDb:open',
      );
    }
    if (plain is! FluentAccountDatabase) _refuseUnsafeName(plain.dbKey, tag: 'FluentDb:open');
    _refuseReservedName(plain, _accountGroups.values, tag: 'FluentDb:open');
    _refuseMixedZones([requested], _accountGroups.values, tag: 'FluentDb:open');
    if (_groupedRegistry.containsKey(dbName)) {
      FluentLog.debug('Database "$dbName" is already open; nothing changes.', tag: 'FluentDb:open');
      return;
    }
    if (requested.providerList.isEmpty) {
      FluentLog.issue(
        FluentIssueKind.noGroups,
        'Database "$dbName" has no providers, so it was not opened.',
        database: dbName,
        tag: 'FluentDb:open',
        hint: 'Pass the providers of its tables: FluentGroup(dbKey: ..., providerList: [...]).',
      );
      return;
    }
    final FluentGroup group = _checkedGroup(requested);
    _refuseSharedProviders([group], tag: 'FluentDb:open');
    _openingDbs.add(dbName);
    try {
      await runZoned(() => _openDatabaseFiles(group, isRetry: false), zoneValues: {FluentSpace._openingZone: dbName});
    } finally {
      _openingDbs.remove(dbName);
    }
    for (final Future<void> Function(String dbName) hook in List.of(_hooks.afterOpenDatabase)) {
      try {
        await hook(dbName);
      } catch (e, st) {
        FluentLog.report(e, stackTrace: st, tag: 'FluentDb:open');
      }
    }
    if (_accountDbs.contains(dbName)) _signalAccounts(); // pinned watches of a closed account go on
  }

  /// [_openDatabase] of a checked [group]: its files, schema and connections, then the engine. Runs while the name is
  /// in [FluentSpace._openingDbs]; a failure leaves nothing of it behind.
  Future<void> _openDatabaseFiles(FluentGroup group, {required bool isRetry}) async {
    final String name = group.dbKey.dbName;
    final FluentConfig config = _lastFluentConfig;
    FluentEngine().preloadDbConfig(name, group.config);

    Database? opened;
    final ({Map<String, int> relations, List<Map<String, Object?>>? stats}) files;
    try {
      files = await _openGroupFiles(group, config, opened: (db) => opened = db);
    } catch (e, st) {
      final FluentException failure = _initFailure(e, st, name, isRetry: isRetry);
      // Nothing of this database stays: its connection is closed, its providers are forgotten.
      await _forgetOpening(name, opened);
      if (group.resetOnSchemaError && !isRetry && !FluentLifecycleHooks.workerMode && _recreateFixes(failure, group, opened: opened != null) && await _mayDeleteFile(group)) {
        final Object? left = await _deleteDatabaseFile(group);
        if (left != null) {
          FluentLog.issue(
            FluentIssueKind.fileDeleteFailed,
            'The file of database "$name" could not be deleted, so it was not recreated (resetOnSchemaError: true).',
            database: name,
            tag: 'FluentDb:open',
            hint: 'Another process or connection probably holds the file. Close it, or delete the file by hand, and open it again.',
            error: left,
          );
          Error.throwWithStackTrace(failure, st);
        }
        FluentLog.issue(
          FluentIssueKind.databaseRecreated,
          'Recreated database "$name" after an initialization failure (resetOnSchemaError: true). All its data was deleted.',
          database: name,
          tag: 'FluentDb:open',
          hint: 'Only use resetOnSchemaError for data that can be downloaded again (caches).',
          context: {'dbName': name},
        );
        return _openDatabaseFiles(group, isRetry: true);
      }
      Error.throwWithStackTrace(failure, st);
    }

    final Database main = opened!;
    try {
      FluentEngine().attachDatabase(
        name,
        config: group.config,
        relationsCount: files.relations,
        db: main,
        stats: files.stats ?? const [],
        persistStats: files.stats != null,
      );
      if (!FluentLifecycleHooks.workerMode) await FluentTuner().start({name: main});
    } catch (e, st) {
      // Nothing stays half started: the engine lets the database go and its connections are closed again.
      final FluentException failure = e is FluentException
          ? e
          : FluentEngineException('Database "$name" could not be started: ${FluentLog.redact('$e')}', hint: 'Usually a file another process holds. Fix the cause and open it again.', cause: e, stackTrace: st);
      FluentLog.report(failure, tag: 'FluentDb:open');
      await FluentEngine().detachDatabase(name);
      await _forgetOpening(name, main);
      Error.throwWithStackTrace(failure, st);
    }
    // restart() opens it again; deleteDatabases() and purgeArchivedColumns() see it.
    (_lastConfig ??= []).removeWhere((g) => g.dbKey.dbName == name);
    _lastConfig!.add(group);
    FluentLog.info('Database "$name" opened.', tag: 'FluentDb:open');
    // Its read pool opens behind the caller; inactive accounts and an app in the background get none (it opens when
    // they become active / resume). After `_lastConfig` above: the warm-up finds the group there.
    _applyReadersOf(name);
    if (!FluentLifecycleHooks.workerMode) unawaited(_purgeSoftDeletedGlobal(only: name, afterOpen: true));
  }

  /// Undoes a failed [_openDatabase] of [name]: closes [db] (when it was opened), forgets the providers it registered
  /// and the settings it gave the engine.
  Future<void> _forgetOpening(String name, Database? db) async {
    _groupedRegistry.remove(name);
    _forgetAccountDbs(only: name);
    FluentEngine().forgetDbConfig(name);
    if (db == null || !db.isOpen) return;
    try {
      await db.close();
    } catch (e, st) {
      FluentLog.issue(FluentIssueKind.closeFailed, 'Error closing database "$name" after its open failed', database: name, error: e, stackTrace: st, tag: 'FluentDb:open', hint: 'Harmless: the connection is released with the app process.');
    }
  }

  /// [FluentDbInternals.closeDatabase]: closes one database while the others keep running. The hooks of
  /// [FluentLifecycleHooks.beforeCloseDatabase] run first, then the engine drains it (calls already made finish,
  /// new ones fail with `databaseNotOpen`), then `PRAGMA optimize` runs and its connections close; its providers are
  /// forgotten and [restart] no longer opens it. Returns whether it was open.
  Future<bool> _closeDatabase(String name, {Duration drainTimeout = const Duration(seconds: 5)}) async {
    final _FluentProviderIndex? providers = _groupedRegistry[name];
    if (providers == null) {
      FluentLog.debug('Database "$name" is not open; nothing to close.', tag: 'FluentDb:closeDatabase');
      return false;
    }
    if (_accountDbs.contains(name)) _signalAccounts(closing: name); // its watches stop before it closes
    _closingDbs.add(name);
    // Calls waiting for a file another connection holds stop now (FluentCancelledException): the drain below would
    // wait for them, and no wait outlives its database.
    FluentBusyWait.cancel(name);
    try {
      await _stopWarmUps(only: name);
      return await _closeDatabaseNow(name, providers, drainTimeout);
    } finally {
      FluentBusyWait.closed(name);
      _closingDbs.remove(name);
      _smallCache.remove(name);
      _readerGeneration.remove(name);
      _noReaders.remove(name);      _statusChanged(); // the account is closed now
    }
  }

  /// [_closeDatabase] once its watches stopped: the hooks, the drain, the connections.
  Future<bool> _closeDatabaseNow(String name, _FluentProviderIndex providers, Duration drainTimeout) async {
    for (final Future<void> Function(String dbName) hook in List.of(_hooks.beforeCloseDatabase)) {
      try {
        await hook(name);
      } catch (e, st) {
        FluentLog.report(e, stackTrace: st, tag: 'FluentDb:closeDatabase');
      }
    }
    await FluentEngine().detachDatabase(name, drainTimeout: drainTimeout);
    final Database? main = providers.all.map((p) => p.dbOrNull).whereType<Database>().firstOrNull;
    if (main != null && main.isOpen) {
      try {
        if (!FluentLifecycleHooks.workerMode && !_isReadOnly(name)) await _optimize(main);
        await main.close();
        FluentFileFolder.closed(main);
      } catch (e, st) {
        FluentLog.issue(FluentIssueKind.closeFailed, 'Error closing database "$name"', database: name, error: e, stackTrace: st, tag: 'FluentDb:closeDatabase', hint: 'The connection may have already been closed or became unresponsive during teardown.');
      }
    }
    _groupedRegistry.remove(name);
    _forgetAccountDbs(only: name);
    _lastConfig?.removeWhere((g) => g.dbKey.dbName == name);
    FluentLog.info('Database "$name" closed.', tag: 'FluentDb:closeDatabase');
    return true;
  }
}
