// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.
// ignore_for_file: avoid_redundant_argument_values

part of '../fluent_db.dart';

// Owns `FluentDbInternals`: the hidden members of `FluentDb` that the rest of the library uses.

/// Members the library itself uses (lookups by table / model, task execution, test resets); not part of the public API.
extension FluentDbInternals on FluentDb {
  /// The provider of [tableName] in database [dbName] (any database when `null`); throws when there is none.
  static FluentProvider providerForTable(String tableName, {String? dbName}) => _spaceOf(dbName, table: tableName)._resolve(tableName: tableName, dbName: dbName);

  /// The space of the open database [dbName]; without a name the one that stores [model] / [table].
  static FluentSpace _spaceOf(String? dbName, {Type? model, String? table}) =>
      dbName != null ? FluentSpace._ofDb(dbName) : _FluentSpaceResolve._for(null, null, model: model, table: table);

  /// The provider of [tableName] in database [dbName], or `null` (no error, nothing logged).
  static FluentProvider? lookupByTable(String tableName, String dbName) => FluentSpace._ofDb(dbName)._groupedRegistry[dbName]?.byTable(tableName);

  /// The providers of the open database [dbName] (empty when it is not open).
  static List<FluentProvider> providersOf(String dbName) => FluentSpace._ofDb(dbName)._groupedRegistry[dbName]?.all ?? const [];

  /// The provider of the model type [type] (in database [dbName] when given); throws when there is none.
  static FluentProvider providerForType(Type type, {String? dbName}) => _spaceOf(dbName, model: type)._resolve(modelType: type, dbName: dbName);

  /// The provider of [item] the way `FluentDb.save` / `delete` find it: by its runtime type when that is registered,
  /// else by [T] (the active-record calls on a model use it, so every call of one model reaches the same table).
  static FluentProvider<T> providerForItem<T extends FluentStorable>(T item, {FluentDbKey? dbKey, String? account, FluentSpace? space}) =>
      FluentDb._spaceOfItem<T>(item, space, dbKey)._forItem<T>(item, dbKey, account);

  /// Test seam: how many times `accountStatus` counted a database through its file (closed or closing) instead of its open
  /// connection; the library never resets it.
  static int countedThroughFile = 0;

  /// Test seam: how many closed-file counts of `accountStatus` are kept (see `_FluentDbAccountStatus._closedCounts`).
  static int get closedCountsKept => _FluentDbAccountStatus._closedCounts.length;

  /// Forgets the registered providers, the last groups and the last soft-delete stamp without closing anything (tests).
  static void reset() {
    FluentBusyWait.cancel(); // no wait of a database survives the reset
    FluentBusyWait.closed();
    for (final FluentSpace space in FluentSpace._all) {
      space
        .._reset()
        .._activeAccount = null
        .._knownAccounts.clear()
        .._knownLoaded = false
        .._accountTail = Future<void>.value()
        .._forgetPool()
        .._appInBackground = false
        .._lastFluentConfig = const FluentConfig();
    }
    FluentSpace._named.clear(); // their names are free again
    FluentSpace._placeholders.clear();
    _FluentDbAccountStatus._forgetClosedCounts();
    FluentProviderInternals.forgetSoftDeleteStamp();
    FluentFilesInternals.forgetKept();
  }

  /// The space [name] for a background run (`''`: the app's). When no `FluentSpace(name)` was made yet in this isolate, one
  /// is made here, and the package's own `FluentSpace(name)` later returns the same object instead of failing.
  static FluentSpace spaceForTask(String name) {
    if (name.isEmpty) return FluentSpace.app;
    return FluentSpace._named[name] ??= (() {
      FluentSpace._placeholders.add(name);
      return FluentSpace._(name);
    })();
  }

  /// Whether a file of [groups] in [space] holds changes to send (waiting rows, deletions, entries not refused), read
  /// without opening the databases for work: no provider is set up, no schema looked at, nothing is created. Accounts
  /// come from the registry; the ones that send nothing (signed out with their data kept, being deleted) are left out.
  /// Fails when a file cannot be read.
  static Future<bool> hasUnsentFiles(List<FluentGroup> groups, {required FluentSpace space}) => space._hasUnsentFiles(groups);

  /// Every space made in this run, the app's first.
  static List<FluentSpace> get spaces => FluentSpace._all;

  /// The space that holds the open database [dbName].
  static FluentSpace spaceOfDb(String dbName) => FluentSpace._ofDb(dbName);

  /// The full name of the database [dbName] in [space] (`<space>/<name>`; the app's keep their name).
  static String dbNameIn(FluentSpace space, String dbName) => space._nameOf(dbName);

  /// The hooks of [space]: those of the app are [FluentLifecycleHooks]' own.
  static FluentSpaceHooks hooksOf(FluentSpace space) => space._hooks;

  /// The account registry of [space].
  static FluentAccountRegistry registryOf(FluentSpace space) => space._registry;

  /// The running auto sync of [space], kept by the sync engine.
  static FluentSyncEngine? syncOf(FluentSpace space) => space._sync;

  /// See [syncOf].
  static void setSync(FluentSpace space, FluentSyncEngine? engine) => space._sync = engine;

  /// A space other than the one of [dbName] that stores the model class [type], if any.
  static FluentSpace? otherSpaceOf(Type type, String dbName) {
    if (FluentSpace._named.isEmpty) return null;
    final FluentSpace own = FluentSpace._ofDb(dbName);
    if (own._stores(null, model: type)) return null; // another database of its own space: the ordinary hint
    return FluentSpace._all.where((s) => !identical(s, own) && s._stores(null, model: type)).firstOrNull;
  }

  /// Whether a space other than [space] has open databases in this isolate.
  static bool othersOpen(FluentSpace space) => FluentSpace._all.any((s) => !identical(s, space) && s._isInitialized);

  /// Opens the database of [group] while the app runs, next to the databases already open (e.g. the database of an
  /// account at sign-in): the same steps as [FluentDb.init] for one group (checked settings, schema sync, migrations,
  /// start-up clean-up, read pool, stored query costs). The other databases keep working meanwhile. Already open:
  /// nothing changes. Runs in call order with the other lifecycle calls (`init`, `close`, `restart`,
  /// `deleteDatabases`, [closeDatabase]); [FluentDb.restart] opens it again until [closeDatabase] closes it.
  ///
  /// Fails like `init` for that group (typed error, the file untouched; `resetOnSchemaError` recreates it once), and
  /// with `notInitialized` before `init` completed. Called from inside a task or transaction it fails with
  /// [FluentErrorCode.deadlock]: it waits for the lifecycle calls before it, and a `close` among them waits for that task.
  static Future<void> openDatabase(FluentGroup group, {FluentSpace? space}) {
    final FluentSpace db = space ?? FluentSpace.app;
    if (FluentEngine().isInsideTask) {
      return Future<void>.error(
        FluentLog.raise(
          FluentConfigException(
            'Database "${group.dbKey.dbName}" cannot be opened from inside a running task or transaction.',
            code: FluentErrorCode.deadlock,
            hint: 'Opening waits for the lifecycle calls made before it, and a close among them waits for this task. Open it before the transaction or callback.',
          ),
          tag: 'FluentDb:open',
        ),
      );
    }
    return db._serialized(() => db._openDatabase(group));
  }

  /// Closes the database [dbKey] while the app runs; the other databases keep working. Calls already made to it
  /// finish first (queued ones at most [drainTimeout], a started one is never abandoned); calls made later fail with
  /// [FluentErrorCode.databaseNotOpen]. `PRAGMA optimize` runs, its query costs are written, its connections (main and
  /// read pool) close, its providers are forgotten. The hooks of `FluentLifecycleHooks.beforeCloseDatabase` run first.
  ///
  /// Completes with whether it was open (`false`: nothing to do). Called from inside a task or transaction it would
  /// wait for itself: it is ignored (an `ignoredCall` issue) and completes with `false`.
  static Future<bool> closeDatabase(FluentDbKey dbKey, {Duration drainTimeout = const Duration(seconds: 5), FluentSpace? space}) {
    final FluentSpace db = space ?? FluentSpace.app;
    if (db._insideTask('closeDatabase')) return Future<bool>.value(false);
    final String name = db._nameOf(dbKey.dbName);
    // Calls waiting for a busy file of it stop first (an open waiting in the lifecycle queue too): no wait outlives it.
    FluentBusyWait.cancel(name);
    return db._serialized(() => db._closeDatabase(name, drainTimeout: drainTimeout)).whenComplete(() => FluentBusyWait.closed(name));
  }

  /// The account groups of the last `init` ([FluentGroup.account]), in the order given.
  static List<FluentAccountGroup> get accountGroups => List<FluentAccountGroup>.unmodifiable(FluentSpace.app._accountGroups.values);

  /// The account group that stores the model type [modelType] (or the provider class [providerType], or the table
  /// [tableName]); `null` when no account group does (a shared group may). One lookup, no scan: calls by type use it
  /// to find the account database they belong to.
  static FluentAccountGroup? accountGroupOf({Type? modelType, Type? providerType, String? tableName, FluentSpace? space}) =>
      (space ?? FluentSpace.app)._accountGroupOf(modelType: modelType, providerType: providerType, tableName: tableName);

  /// The provider of [provider]'s table in [account]'s database (opened first when closed), for a provider call made
  /// with `account:`; `null` when the call runs on [provider] itself: [account] is `null`, the table is not in an account
  /// group (the shared zone ignores `account:`), or [provider] already belongs to that account. Fails like the
  /// `FluentDb` calls (`unknownAccount`, `invalidArgument` for an empty id).
  static Future<FluentProvider<T>?> providerInAccount<T extends FluentStorable>(FluentProvider<T> provider, String? account) async {
    if (account == null) return null;
    FluentAccountIds.check(account, tag: 'FluentDb:resolve');
    final FluentSpace db = FluentSpace._ofDb(provider.dbNameOrNull ?? '');
    final FluentAccountGroup? group = db._accountGroupOf(tableName: provider.tableName);
    if (group == null) return null;
    final String name = db._accountDbName(group, account, provider.tableName);
    if (!db._takesCalls(name)) {
      await openAccount(account, group: group.name, space: db);
      db._applyAccountPriority();
    }
    // A provider held from before its database closed is not the one of the reopened database.
    final _FluentProviderIndex? open = db._groupedRegistry[name];
    if (open == null) throw db._databaseNotOpen(name, 'FluentDb:resolve'); // closed again right after the open
    final FluentProvider<T> current = open.byTable(provider.tableName)! as FluentProvider<T>;
    return identical(current, provider) ? null : current;
  }

  /// Throws when [account] is known not to be on this device (it was removed, or never signed in).
  static void checkKnownAccount(String account, FluentSpace db) {
    if (db._knownLoaded && !db._knownAccounts.contains(account)) throw db._unknownAccount(account);
  }

  /// The trash of [T], or of [item]'s table: each call finds the provider when it runs (a closed account database is
  /// opened first).
  static FluentTrash<T> lazyTrash<T extends FluentSoftDeletable>({FluentDbKey? dbKey, String? account, T? item, FluentSpace? space}) => fluentLazyTrash<T>(
    (String? other) => (item == null ? _FluentSpaceResolve._for(space, dbKey, model: T) : FluentDb._spaceOfItem<T>(item, space, dbKey))._providerOpening<T>(dbKey, other ?? account, item),
    <R>(Stream<R> Function(FluentProvider<T> p) open, R Function()? empty) => FluentDb._callStream<T, R>(space, dbKey, account, open, empty: empty),
  );

  /// The zone key of a stream that already follows its account.
  static const Symbol followedKey = #fluentFollowedAccount;

  /// A stream of [provider]'s table made with `account:` (a provider call): pinned to [account] like [FluentDb.watch]
  /// with `account:` (silent while that account's database is closed, an `accountRemoved` error when it is deleted).
  /// [open] gets the provider of that account's database, or `null` to run on [provider] itself (a shared table, which
  /// ignores `account:`).
  static Stream<R> accountStream<T extends FluentStorable, R>(FluentProvider<T> provider, String account, Stream<R> Function(FluentProvider<T>? other) open) {
    final FluentSpace db = FluentSpace._ofDb(provider.dbNameOrNull ?? '');
    final FluentAccountGroup? group;
    try {
      FluentAccountIds.check(account, tag: 'FluentDb:resolve');
      group = db._accountGroupOf(tableName: provider.tableName);
    } catch (e, s) {
      return Stream<R>.error(e, s);
    }
    if (group == null) return open(null);
    return db._accountStream<R>(
      group,
      account,
      // The provider of the open database now: a reopened account has new provider objects.
      (String id) => Stream.fromFuture(providerInAccount(provider, id)).asyncExpand((_) => open(db._groupedRegistry[group!.dbNameOf(id)]?.byTable(provider.tableName) as FluentProvider<T>?)),
    );
  }

  /// The app's lifecycle [state] as the Flutter binding reports it (tests): read pools close in the background and open
  /// again after a resume.
  static void appLifecycle(AppLifecycleState state) {
    for (final FluentSpace space in FluentSpace._all) {
      space._onAppLifecycle(state);
    }
  }

  /// The system's memory warning (tests): every idle account that is not active closes; completes when they did.
  static Future<void> memoryPressure() => Future.wait([for (final FluentSpace space in FluentSpace._all) space._onMemoryPressure()]);

  /// The accounts with an open database.
  static Set<String> get openAccounts => FluentSpace.app._openAccounts();

  /// The accounts of [space] with an open database.
  static Set<String> openAccountsIn(FluentSpace space) => space._openAccounts();

  /// The connections the library holds now (main connections, read pools and the reserve).
  static int get connectionCount => FluentSpace.app._connectionCount();

  /// Waits until no read pool of a database opens or closes in the background (tests).
  static Future<void> readersSettled() async {
    for (final FluentSpace space in FluentSpace._all) {
      while (space._readerJobs.isNotEmpty) {
        await Future.wait(List.of(space._readerJobs.values));
      }
    }
  }

  /// Waits until every account operation queued so far (sign-ins, switches, idle closes) has finished (tests).
  static Future<void> accountsSettled({FluentSpace? space}) async {
    Future<void> tail;
    do {
      tail = (space ?? FluentSpace.app)._accountTail;
      await tail;
    } while (!identical(tail, (space ?? FluentSpace.app)._accountTail));
  }

  /// The page cache of an inactive account's database (KiB).
  static int get smallCacheKib => _FluentDbAccountPool.smallCacheKib;

  /// Whether [dbName] runs with the small page cache of an inactive account.
  static bool hasSmallCache(String dbName) => FluentSpace._ofDb(dbName)._smallCache.contains(dbName);

  /// The account the open database [dbName] belongs to, or `null` (a shared database, or not open).
  static String? accountOf(String dbName) => FluentOutboxCore.accountsByDb[dbName];

  /// Whether [accountId] is retired: signed out with unsent changes that the sync engine still sends (push only).
  static bool isRetired(String accountId, {FluentSpace? space}) => (space ?? FluentSpace.app)._retiredAccounts.containsKey(accountId);

  /// Whether the retired [accountId] keeps its data when its drain ends (`FluentAccountData.sendAndKeep`).
  static bool drainKeeps(String accountId, {FluentSpace? space}) => isRetired(accountId, space: space) && (space ?? FluentSpace.app)._keptRetired.contains(accountId);

  /// Whether [accountId] signed out with its data kept: nothing of it is synced until it is active again.
  static bool isSignedOutKept(String accountId, {FluentSpace? space}) => (space ?? FluentSpace.app)._signedOutKept.contains(accountId);

  /// Whether the drain of the retired [accountId] has run out (`FluentAccountsConfig.drainFor` passed since its
  /// sign-out, by the library's clock); `false` when it is not retired or drains without a limit.
  static bool drainExpired(String accountId, {FluentSpace? space}) {
    final int? since = (space ?? FluentSpace.app)._retiredAccounts[accountId];
    final Duration? limit = (space ?? FluentSpace.app)._drainFor;
    return since != null && limit != null && FluentClock.millis >= since + limit.inMilliseconds;
  }

  /// The retired accounts.
  static List<String> retiredAccountIdsOf(FluentSpace space) => List.of(space._retiredAccounts.keys);

  /// Removes the secrets of accounts deleted while no hook could ([FluentLifecycleHooks.accountDeleted]): the secrets
  /// store calls it once it is open.
  static Future<void> runPendingAccountRemovals({FluentSpace? space}) => (space ?? FluentSpace.app)._accountOp((space ?? FluentSpace.app)._runPendingRemovals);

  /// Whether `init` declared an account group.
  static bool hasAccountGroupsIn(FluentSpace space) => space._accountGroups.isNotEmpty;

  /// A background worker's accounts to sync (`FluentDb.runSync`): the registry read again (a worker may run in an isolate
  /// whose memory of the accounts is old), the deleting ones, the ones signed out with their data kept and sources of unfinished moves left out; the last active one first, then the retired ones
  /// (still sending), then the others, most recently used first. Empty without account groups.
  static Future<List<FluentAccount>> workerAccounts({FluentSpace? space}) async {
    final FluentSpace db = space ?? FluentSpace.app;
    if (db._accountGroups.isEmpty) return const [];
    db._knownLoaded = false;
    await db._accountOp(db._loadKnownAccounts);
    // A source of an unfinished move is left out too: its data is (partly) the target's now.
    final List<FluentAccount> all = [
      for (final FluentAccount a in await db._registry.list())
        if (a.state != FluentAccountState.deleting && !db._movingAccounts.contains(a.id) && !db._signedOutKept.contains(a.id)) a,
    ];
    final String? last = await db._registry.activeId();
    return [
      ...all.where((a) => a.id == last),
      ...all.where((a) => a.id != last && db._retiredAccounts.containsKey(a.id)),
      ...all.where((a) => a.id != last && !db._retiredAccounts.containsKey(a.id)),
    ];
  }

  /// Opens the existing files of [accountId] (a background worker: an account group kept in memory, or one whose file
  /// was never made, is left out; nothing is created) and completes with their database names. Fails like
  /// [openAccount]: a file the app has not migrated yet fails a worker with `migrationRefused`.
  static Future<List<String>> openAccountFiles(String accountId, {FluentSpace? space}) async {
    final FluentSpace db = space ?? FluentSpace.app;
    final List<String> names = [];
    for (final MapEntry<String, FluentAccountGroup> e in List.of(db._accountGroups.entries)) {
      if (e.value.inMemory) continue;
      final String path = await FluentLifecycleHooks.databasePath(e.value.directory, e.value.dbNameOf(accountId));
      if (!File(path).existsSync()) continue;
      names.add(await openAccount(accountId, group: e.key, space: db));
    }
    return names;
  }

  /// Called by the app's sync engine after every run: the account statuses are counted again (pulls change no row they
  /// would see).
  static void syncRunEnded({FluentSpace? space}) => (space ?? FluentSpace.app)._statusChanged();

  /// Whether the retired [accountId] holds nothing unsent (its databases are opened for the count: a closed one
  /// would count as empty).
  static Future<bool> hasNothingUnsent(String accountId, {FluentSpace? space}) => (space ?? FluentSpace.app)._accountOp(() async {
    if (!(space ?? FluentSpace.app)._retiredAccounts.containsKey(accountId)) return false;
    if ((space ?? FluentSpace.app)._waitingSplits[accountId] ?? false) return false;
    await (space ?? FluentSpace.app)._openAccountDbs(accountId);
    return await (space ?? FluentSpace.app)._unsentOf(accountId) == 0;
  });

  /// The changes the open databases of [accountId] still hold unsent.
  static Future<int> unsentOf(String accountId, {FluentSpace? space}) => (space ?? FluentSpace.app)._unsentOf(accountId);

  /// Called by the sync engine after a run of the retired [accountId]: [drained] (nothing left to send) deletes it now
  /// (closes it when its data stays);
  /// otherwise it is deleted once `FluentAccountsConfig.drainFor` has passed (with a warning). Completes with whether the
  /// drain ended; runs in turn with the account operations.
  /// With [retirement] ([retirementOf], read before the caller looked) nothing happens when it signed out again since.
  static Future<bool> drainCheck(String accountId, {required bool drained, int? retirement, FluentSpace? space}) =>
      (space ?? FluentSpace.app)._accountOp(() => (space ?? FluentSpace.app)._drainCheck(accountId, drained: drained, retirement: retirement));

  /// The number of the sign-out [accountId] drains from, in this run.
  static int retirementOf(String accountId, {required FluentSpace space}) => space._retirements[accountId] ?? 0;

  /// Opens [accountId]'s database of the account group [group] (the only account group when `null`) and completes
  /// with its database name. The first use creates the file; a later one migrates it when the app's models changed
  /// (the schema fingerprint skips the sync when they did not). It joins the open databases like [openDatabase] and
  /// stays open until [closeAccount] / [closeDatabase] / `close`; `restart` opens it again.
  ///
  /// Already open: completes at once, without waiting for other lifecycle calls (every call into an account passes
  /// here). From inside a task or transaction it opens only while no lifecycle call is queued (a queued `close` may be
  /// waiting for that task); otherwise it fails with [FluentErrorCode.deadlock]. Fails with
  /// [FluentErrorCode.invalidArgument] for an empty id, [FluentErrorCode.invalidConfiguration] for an unknown group (or
  /// none declared) and a file that belongs to another account, [FluentErrorCode.notInitialized] before `init`, and
  /// like `init` when the file cannot be opened.
  static Future<String> openAccount(String accountId, {String? group, FluentSpace? space}) => Future<String>.sync(() {
    final FluentSpace db = space ?? FluentSpace.app;
    if (db._isInitialized) {
      final String name = db._accountGroup(group).dbNameOf(accountId);
      if (db._takesCalls(name)) return name;
    }
    // The files are being deleted: nobody makes them again. Being renamed: the call waits, then opens what is there.
    Future<String> open() async {
      while (true) {
        await db._movingFiles[accountId]?.future;
        final String? opened = await db._serialized(() async {
          if (db._deletingAccounts.contains(accountId)) throw db._unknownAccount(accountId);
          if (db._movingFiles.containsKey(accountId)) return null;
          if (db._waitingSplits[accountId] ?? false) throw db._splitBusy(accountId);
          final FluentAccountGroup target = db._accountGroup(group);
          final String name = target.dbNameOf(accountId);
          // Opened by an earlier call meanwhile: no new providers.
          if (!db._groupedRegistry.containsKey(name)) await db._openDatabase(target.forAccount(accountId));
          return name;
        });
        if (opened != null) return opened;
      }
    }

    if (!FluentEngine().isInsideTask) return open();
    if (db._lifecycleRunning > 0 || db._movingFiles.containsKey(accountId)) {
      throw FluentLog.raise(
        FluentConfigException(
          'An account database cannot be opened from inside a running task or transaction while a lifecycle call (close, restart, deleteDatabases) is queued.',
          code: FluentErrorCode.deadlock,
          hint: 'The queued call may wait for this task, and the open would wait for it. Use the account before the transaction or callback, or after the lifecycle call completed.',
        ),
        tag: 'FluentAccounts:open',
      );
    }
    // Nothing queued: the open takes the lifecycle slot now. It runs outside the task's zone, so it neither joins the
    // caller's transaction nor counts as part of its task.
    return Zone.root.run(open);
  });

  /// Closes every open database of [accountId] (one per account group) like [closeDatabase]; completes with whether one
  /// was open. Called from inside a task or transaction it would wait for itself: ignored (`ignoredCall`), `false`.
  static Future<bool> closeAccount(String accountId, {Duration drainTimeout = const Duration(seconds: 5), FluentSpace? space}) {
    final FluentSpace db = space ?? FluentSpace.app;
    if (db._insideTask('closeAccount')) return Future<bool>.value(false);
    return Future<bool>.sync(() async {
      FluentAccountIds.check(accountId, tag: 'FluentAccounts:close');
      final List<String> names = [for (final FluentAccountGroup g in List.of(db._accountGroups.values)) g.dbNameOf(accountId)];
      // Calls waiting for a busy file of the account stop first (sign-out, removal, the pool closing it).
      names.forEach(FluentBusyWait.cancel);
      try {
        bool closed = false;
        for (final String name in names) {
          if (await db._serialized(() => db._closeDatabase(name, drainTimeout: drainTimeout))) closed = true;
        }
        return closed;
      } finally {
        names.forEach(FluentBusyWait.closed);
      }
    });
  }

  /// Which maintenance timers run now (the trash purge and `PRAGMA optimize` of `FluentConfig`; tests).
  static ({bool purge, bool optimize}) get maintenanceTimers => (purge: FluentSpace.app._trashPurgeTimer != null, optimize: FluentSpace.app._optimizeTimer != null);

  /// Fails with [FluentErrorCode.accountClosed] when [dbName] belongs to a retired account: it takes reads only. The
  /// sync engine's runs (and the route callbacks in them) write as before: they drain the account.
  static void refuseRetiredWrite(String dbName) {
    final FluentSpace db = FluentSpace._ofDb(dbName);
    if (db._retiredAccounts.isEmpty) return;
    final String? owner = FluentOutboxCore.accountsByDb[dbName];
    if (owner == null || !db._retiredAccounts.containsKey(owner) || FluentSyncEngine.insideRun) return;
    throw FluentLog.raise(
      FluentConfigException(
        '${FluentAccountIds.label(owner)} is signed out and still sending its changes, so nothing can be written to it.',
        code: FluentErrorCode.accountClosed,
        hint: 'Sign it in again to write (await FluentDb.signIn(id) takes the database back); reads work meanwhile.',
      ),
      tag: 'FluentDb:write',
    );
  }

  /// Runs [task]: resolves its provider when [provider] is missing or the task names no table, merges the policies
  /// (call → provider → global default) and queues it in the `FluentEngine`, or, inside an open
  /// `FluentDb.transaction` of that database, runs it right away in the transaction.
  static Future<R> executeTask<T, R>({required FluentTask task, FluentProvider? provider}) async {
    // Resolve the provider when the task does not name its table.
    if (provider == null || task.table.isEmpty) {
      if (task.data is FluentStorable) provider = providerForType(task.data.runtimeType, dbName: task.dbName);
      provider ??= providerForType(T, dbName: task.dbName);
    }
    // Policy: call → provider → global default → defaults. One copy of the task carries everything.
    final ExecutionPolicy effectivePolicy = task.policy.merge(provider.policy).merge(FluentEngine().configFor(provider.dbName).defaultPolicy).flatten();
    final FluentTask effectiveData = task.copyWith(table: provider.tableName, dbName: provider.dbName, policy: effectivePolicy);
    FluentEngine().observe('onSql', () => FluentAnalyzer().onSql(effectiveData));
    // App writes into a retired account are refused; `relationWrite` (sync marks, bookkeeping) goes through, and
    // attach / detach check by themselves.
    if (effectiveData.action.isWriteOp && effectiveData.action != FluentDbAction.relationWrite && effectiveData.action != FluentDbAction.transaction) {
      refuseRetiredWrite(provider.dbName);
    }

    // Inside FluentDb.transaction the task runs right away in the open transaction: the transaction holds the
    // database's write slot, so queueing would wait for itself. Change events wait for the commit.
    final FluentTransactionScope? scope = FluentTransactionScope.of(provider.dbName);
    final dynamic result;
    if (scope != null) {
      final List<FluentTouchedTable> touched = [];
      final FluentProvider target = provider;
      result = await scope.serialized(() => scope.working(() => FluentEngine.collectingTouched(touched, () => target.internalExecute(effectiveData)))); // in call order (G7)
      if (effectiveData.isStreamOp) scope.pendingEvents.add((effectiveData, provider, result));
      if (touched.isNotEmpty) scope.pendingTouched.add((effectiveData, provider, touched));
    } else {
      result = await FluentEngine().dispatch(effectiveData);
    }

    return result as R;
  }
}
