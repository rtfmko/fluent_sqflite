// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../fluent_db.dart';

/// The databases of one package, apart from those of the app and of other packages: its own folder, providers, queue,
/// accounts, settings, sync and [close]. Nothing of one space is seen or changed by another.
///
/// A package that keeps data uses one, so it never meets the databases of the app it runs in. The app itself uses
/// [FluentDb] as always and needs no space.
///
/// ```dart
/// // lib/src/db.dart of the package acme_analytics (not exported)
/// final FluentSpace db = FluentSpace('acme_analytics');
///
/// await db.init([FluentGroup(dbKey: AcmeDb.main, providerList: [EventProvider()])]);
/// await event.save(); // finds the space by the model class, like FluentDb.save(event) and FluentDb.find<Event>()
/// ```
///
/// * The name is the name of the Dart package. It is taken once until the app starts again ([close] does not free it): a
///   second `FluentSpace` of the same name fails, so nobody opens the databases of a package behind its back.
/// * The files lie in a folder of that name: `<databases folder>/acme_analytics/main.db`. Each file carries the name of
///   its space; a file of another space is never opened, changed or deleted.
/// * `private: true` leaves only the calls of this object: `event.save()` and `FluentDb.find<Event>()` fail for its
///   models then.
/// * `previousName:` takes over the files of a package that was renamed (`''`: of a version that used [FluentDb]).
/// * A model class stored in several places needs `space:` in the calls that find the database by the class.
///
/// In events, issues and `provider.dbName` a database of a space is named `<space>/<name>`.
final class FluentSpace extends _FluentCalls {
  /// Takes the space [name] (lowercase letters, digits and `_`: the name of the Dart package). Keep the object in one
  /// place, e.g. a top-level `final` in `lib/src/`. Fails with a [FluentConfigException] when the name is taken already
  /// or cannot be a package name. Nothing is opened before [init].
  ///
  /// With [private] the models of this space work only through this object. [previousName] is the name the package had
  /// before (`''`: it called `FluentDb.init` itself): the first [init] moves its files, accounts included.
  factory FluentSpace(String name, {bool private = false, String? previousName}) {
    for (final String n in [name, if (previousName != null && previousName.isNotEmpty) previousName]) {
      if (_packageName.hasMatch(n)) continue;
      throw FluentLog.raise(
        FluentConfigException(
          'Invalid space name "$n": it is the name of a Dart package and of a folder, so only lowercase letters, digits and _ are allowed (a letter first).',
          code: FluentErrorCode.invalidDatabaseName,
          hint: "Use the package name from pubspec.yaml: FluentSpace('acme_analytics').",
        ),
        tag: 'FluentSpace',
      );
    }
    if (name == previousName) {
      throw FluentLog.raise(FluentArgumentException('previousName', 'it is the name of the space itself.', hint: 'Pass the old name of the package, or leave previousName out.'), tag: 'FluentSpace');
    }
    // A background run opened the space before the package's own code (a top-level final) was touched: the same object.
    if (_placeholders.remove(name)) {
      return _named[name]!
        .._isPrivate = private
        .._previousName = previousName;
    }
    if (_named.containsKey(name)) {
      throw FluentLog.raise(
        FluentConfigException(
          'The space "$name" is taken: a FluentSpace of this name was made before in this run of the app.',
          code: FluentErrorCode.spaceTaken,
          hint: 'Make it once and keep it, e.g. a top-level final in lib/src/db.dart: final FluentSpace db = FluentSpace(\'$name\'). close() does not free the name.',
        ),
        tag: 'FluentSpace',
      );
    }
    assert(() {
      _warnOtherPackage(name, StackTrace.current);
      return true;
    }());
    return _named[name] = FluentSpace._(name, private, previousName);
  }

  FluentSpace._(this.name, [this._isPrivate = false, this._previousName]);

  /// The app's own databases, the ones [FluentDb] works with: `space: FluentSpace.app` picks them when a model class is
  /// stored by the app and by a space.
  static final FluentSpace app = FluentSpace._('');

  /// The spaces made in this run by name; none is ever removed (tests reset them).
  static final Map<String, FluentSpace> _named = {};

  /// The names of [_named] a background run took for a space whose own object is not made yet
  /// ([FluentDbInternals.spaceForTask]): the first [FluentSpace.new] of the name gets that object.
  static final Set<String> _placeholders = {};

  static final RegExp _packageName = RegExp(r'^[a-z][a-z0-9_]*$');

  /// The name of the space (`''` for [app]).
  final String name;

  /// Whether its models work only through this object (`FluentSpace(private: true)`).
  bool get isPrivate => _isPrivate;
  bool _isPrivate;

  /// The name its files were kept under before; see [FluentSpace.new].
  String? get previousName => _previousName;
  String? _previousName;

  @override
  FluentSpace get _space => this;

  @override
  String? get _account => null;

  /// The space that holds the database [dbName] (its full name, `<space>/<name>`).
  static FluentSpace _ofDb(String dbName) => _named.isEmpty ? app : _named[fluentSpaceOf(dbName)] ?? app;

  /// The full name of the database [dbName] of this space (given with or without the space).
  String _nameOf(String dbName) => name.isEmpty || dbName.startsWith('$name/') ? dbName : '$name/$dbName';

  /// Every space of this run, the app's first.
  static List<FluentSpace> get _all => [app, ..._named.values];

  /// Its hooks (the sync engine and the secrets of this space).
  late final FluentSpaceHooks _hooks = name.isEmpty ? FluentSpaceHooks._app() : FluentSpaceHooks(name);

  /// The engine reports a database idle: its space looks at its accounts.
  static void _databaseIdle(String dbName, bool wrote, bool used) => _ofDb(dbName)._onDatabaseIdle(dbName, wrote, used);

  /// The hook that puts account databases opened at run time in the background (one object, so it is added once).
  late final Future<void> Function(String dbName) _priorityHook = _onDatabaseOpened;

  /// Its account registry: a `fluent_system.db` of its own.
  late final FluentAccountRegistry _registry = name.isEmpty ? FluentAccountRegistry.instance : FluentAccountRegistry.inSpace(name);

  /// Model classes a second `init` could not add, with the database it named: calls of them say so.
  final Map<Type, String> _refused = {};

  /// The settings of the accounts given to `init`.
  FluentAccountsConfig _accountsConfig = const FluentAccountsConfig();

  /// The stop of the whole engine that runs now (the app closes and no other space exists yet).
  static Future<void>? _engineStop;

  /// Its running auto sync ([autoSync]).
  FluentSyncEngine? _sync;


  /// The groups of the last [init] (kept for [restart], [deleteDatabases] and [purgeArchivedColumns]).
  List<FluentGroup>? _lastConfig;

  /// The global settings of the last `init` (kept for [restart]).
  FluentConfig _lastFluentConfig = const FluentConfig();

  /// Internal storage mapping database group names (dbName) to their respective
  /// provider registries.
  ///
  /// This multi-level registry ensures strict isolation between different
  /// database contexts and enables both strict-context resolution and system-wide "smart" lookups.
  final Map<String, _FluentProviderIndex> _groupedRegistry = {};

  /// The account groups of the last [init] by name ([FluentGroup.account]): shapes only, a database is opened per
  /// account. Their template providers (never opened) are indexed in [_accountTemplates], each mapped to its group in
  /// [_templateGroup]: a call by type finds its account group in O(1).
  final Map<String, FluentAccountGroup> _accountGroups = {};
  _FluentProviderIndex _accountTemplates = _FluentProviderIndex();
  final Map<FluentProvider, FluentAccountGroup> _templateGroup = Map<FluentProvider, FluentAccountGroup>.identity();

  /// The open account databases (their account is in `FluentOutboxCore.accountsByDb`, set when the file is claimed).
  final Set<String> _accountDbs = {};

  /// Lifecycle calls queued or running now ([_serialized]). An account database opened from inside a task skips the
  /// queue only while it is empty: a queued `close` could be waiting for that task.
  int _lifecycleRunning = 0;

  /// The active account of this app run ([account]); `null` while nobody is signed in.
  String? _activeAccount;

  /// [accountChanges].
  final StreamController<String?> _accountChanges = StreamController<String?>.broadcast();

  /// The signals the watches of account group tables follow ([_FluentDbAccountWatch]); synchronous, see
  /// [_FluentDbAccountWatch._signalAccounts].
  final StreamController<_AccountSignal> _accountSignals = StreamController<_AccountSignal>.broadcast(sync: true);

  /// The end of the last account operation ([signIn], [switchTo], [signOut]): they run one after another.
  Future<void> _accountTail = Future<void>.value();

  /// The account ids this run knows (from the registry; deleted ones left out), once [_knownLoaded].
  final Set<String> _knownAccounts = {};
  bool _knownLoaded = false;

  /// Retired accounts (signed out with unsent changes, still draining): id -> when they were signed out (epoch ms).
  final Map<String, int> _retiredAccounts = {};

  /// Accounts with a split of their last sign-out that could not finish yet ([_FluentDbAccountRemoval._splitRetired]): the
  /// next sign-in settles it first. `true`: its files (some of them) are at the copy's names already, so nothing opens the account:
  /// that would make empty files at its own names.
  final Map<String, bool> _waitingSplits = {};

  /// Accounts whose files are being deleted now (a call that would open them fails) or renamed (it waits).
  final Set<String> _deletingAccounts = {};
  final Map<String, Completer<void>> _movingFiles = {};

  /// How often an account was retired in this run: a drain check that began before a later sign-out is not about it.
  final Map<String, int> _retirements = {};

  /// The ones of [_retiredAccounts] whose data stays when their drain ends (`FluentAccountData.sendAndKeep`).
  final Set<String> _keptRetired = {};

  /// Accounts signed out with their data kept: nothing of them is synced until they are active again.
  final Set<String> _signedOutKept = {};

  /// Accounts whose data [moveAccount] is moving now: calls into them fail with `accountBusy` (they would be lost).
  final Set<String> _movingAccounts = {};

  /// Moves that did not finish (source → target, from the registry): their sources stay in [_movingAccounts] until a
  /// `moveAccount` call or the next start finishes them.
  final Map<String, String> _pendingMoves = {};

  /// [FluentAccountsConfig.drainFor] of the last `init`.
  Duration? _drainFor = const Duration(days: 7);

  /// [FluentAccountsConfig.maxOpen] and [FluentAccountsConfig.closeIdleAfter] of the last `init`, clamped (zero: close
  /// as soon as idle).
  int _maxOpen = 4;
  Duration _closeIdleAfter = const Duration(minutes: 5);

  /// When each open account was last used (library clock, epoch ms): its last call ended, it opened or it stopped being
  /// active. The idle close and the open limit close the one used longest ago first.
  final Map<String, int> _lastUsed = {};

  /// Watches reading each database now ([_FluentDbAccountWatch._accountStream]): a watched account is never idle.
  final Map<String, int> _watchedDbs = {};

  /// The next idle check ([_FluentDbAccountPool._scheduleIdleCheck]).
  FluentClockAlarm? _idleAlarm;

  /// Whether the app is in the background (paused / hidden): no read pools then.
  bool _appInBackground = false;

  /// Per database: bumped by every reader change, so a warm-up that finishes late sees it is no longer wanted.
  final Map<String, int> _readerGeneration = {};

  /// Account databases running with the small page cache of an inactive account.
  final Set<String> _smallCache = {};

  /// Accounts with unsent changes: not looked at by the idle close before this time (epoch ms).
  final Map<String, int> _recheckAt = {};

  /// Per database: the read pool change running now (an open in the background or a close; one after another), and the
  /// databases that get no pool (not configured, in memory, no WAL, or the open failed).
  final Map<String, Future<void>> _readerJobs = {};
  final Set<String> _noReaders = {};

  /// Databases being closed now: a call into one waits for the close and opens it again.
  final Set<String> _closingDbs = {};

  /// Databases being opened now (files, schema, engine): listed as open accounts before the engine accepts their calls,
  /// so the account pool leaves them alone until the open completes.
  final Set<String> _openingDbs = {};

  /// The zone key under which an open runs (its value: the database name): calls its own callbacks make must not wait for it.
  static final Object _openingZone = Object();

  /// Whether database [name] takes calls now: open, not closing, and its open is over (or the caller is part of it).
  bool _takesCalls(String name) =>
      _groupedRegistry.containsKey(name) && !_closingDbs.contains(name) && (!_openingDbs.contains(name) || Zone.current[_openingZone] == name);

  /// [accountStatusChanges] ([_FluentDbAccountStatus]): its listeners, the last map emitted (while listened), the
  /// accounts to count again (all of them: [_statusAllDirty]) and whether a count runs.
  final StreamController<Map<String, FluentAccountStatus>> _statusOut = StreamController<Map<String, FluentAccountStatus>>.broadcast();
  int _statusListeners = 0;
  Map<String, FluentAccountStatus>? _statusMap;
  final Set<String> _statusDirty = {};
  bool _statusAllDirty = false;
  bool _statusRunning = false;

  /// Tracks the initialization status of the registry.
  bool _isInitialized = false;

  /// Periodic trash purge while the app runs (`FluentConfig.trashPurgeInterval`).
  FluentClockTimer? _trashPurgeTimer;

  /// Periodic `PRAGMA optimize` while the app runs (`FluentConfig.optimizeInterval`).
  FluentClockTimer? _optimizeTimer;

  /// The [init] in progress: concurrent calls wait for it instead of registering every provider again.
  Future<void>? _pendingInit;

  /// The number of lifecycle calls made so far, and the number at the moment [_pendingInit] was queued: a later
  /// [init] shares the pending one only while no other lifecycle call was queued after it.
  int _lifecycleCalls = 0;
  int _pendingInitCall = 0;

  /// Counts the calls of [FluentDb.configure]: an [FluentDb.init] that was called before one does not overwrite it.
  int _configEpoch = 0;

  /// The end of the last lifecycle call ([init], [close], [restart], [deleteDatabases]): they run one after another.
  Future<void> _lifecycleTail = Future<void>.value();

  /// Runs [action] after every lifecycle call made before it (its error goes to its caller only).
  Future<R> _serialized<R>(Future<R> Function() action, {bool counts = true}) {
    if (counts) _lifecycleCalls++;
    _lifecycleRunning++;
    final Future<R> result = _lifecycleTail.then((_) => action());
    _lifecycleTail = result.then<void>((_) {}, onError: (Object _) {}).whenComplete(() => _lifecycleRunning--);
    return result;
  }

  /// Opens the databases of this space, like [FluentDb.init] those of the app. Called again with the same databases it
  /// changes nothing; other databases are refused with an error in the log (open them with [addGroups]).
  Future<void> init(Iterable<FluentGroup> groups, {FluentConfig? config, FluentAccountsConfig accounts = const FluentAccountsConfig()}) {
    final Future<void>? running = _pendingInit;
    // Shared only while nothing was queued after the pending init: else a close() / restart() in between would
    // drop this call (and its groups) for good. Databases only this call names open after it.
    if (running != null && _pendingInitCall == _lifecycleCalls) return running.then((_) => _initAgain(groups, accounts));
    final int configEpoch = _configEpoch;
    bool first = false;
    // The start account opens after init, outside the lifecycle queue (opening an account queues there itself).
    final Future<void> started = _serialized(() {
      if (_isInitialized) return Future<void>.value();
      first = true;
      final FluentConfig? given = configEpoch == _configEpoch ? config : null;
      return _init(groups, given ?? _lastFluentConfig, isRetry: false);
    }).then((_) => first ? _startAccounts(accounts) : _initAgain(groups, accounts));
    _pendingInit = started;
    _pendingInitCall = _lifecycleCalls;
    return started.whenComplete(() {
      if (identical(_pendingInit, started)) _pendingInit = null;
    });
  }

  /// Opens the databases of [groups] while the app runs, next to the ones already open: the same steps as [init]
  /// (schema sync, migrations, start-up clean-up). An account group opens the active account's database. A database
  /// that is open already stays as it is; [restart] opens them all again. Fails like [init] for the first group that
  /// cannot be opened (the ones before it stay open), and before [init] has completed.
  ///
  /// Give the same groups to the `setup` of a background worker when it syncs them.
  Future<void> addGroups(Iterable<FluentGroup> groups) => Future.sync(() => _addGroups(groups, null));

  /// Adds [providers] to the open database [dbKey] (the only one without it): their tables are created or migrated and
  /// the relations of the database are built again. Calls made before finish first; later calls into this database wait
  /// until it is done. Watches go on. A provider whose table is there already is left out; when one cannot be added
  /// nothing changes and the call fails like [init].
  ///
  /// Give the same providers to the `setup` of a background worker when it opens this database: a worker without them
  /// leaves their unsent rows waiting.
  Future<void> addProviders(Iterable<FluentProvider> providers, {FluentDbKey? dbKey}) => _addProviders(providers, dbKey);

  /// [FluentDb.planMigrations] for the databases of this space.
  Future<List<FluentMigrationPlan>> planMigrations(Iterable<FluentGroup> groups, {FluentConfig? config, bool runCode = false}) =>
      _serialized(() => _planMigrations(groups, config ?? _lastFluentConfig, runCode: runCode));

  /// The active account of this space ([FluentDb.account]): its accounts are its own, the app never sees them.
  String? get account => _activeAccount;

  /// [FluentDb.accountChanges] of this space.
  Stream<String?> get accountChanges => _accountChanges.stream;

  /// [FluentDb.signIn] in this space.
  Future<void> signIn(String accountId, {Map<String, Object?>? meta, bool fresh = false}) => Future<void>.sync(() => _signIn(accountId, meta, fresh: fresh));

  /// [FluentDb.switchTo] in this space.
  Future<void> switchTo(String accountId) => Future<void>.sync(() => _switchTo(accountId));

  /// [FluentDb.signOut] in this space.
  Future<void> signOut({String? account, FluentAccountData data = FluentAccountData.delete}) => Future<void>.sync(() => _signOut(account, data));

  /// [FluentDb.accountStatus] in this space.
  Future<FluentAccountStatus> accountStatus(String accountId) => Future<FluentAccountStatus>.sync(() => _accountStatus(accountId));

  /// [FluentDb.accountStatusChanges] of this space.
  Stream<Map<String, FluentAccountStatus>> get accountStatusChanges => _accountStatusStream();

  /// [FluentDb.removeAccount] in this space.
  Future<void> removeAccount(String accountId) => signOut(account: accountId, data: FluentAccountData.deleteNow);

  /// [FluentDb.moveAccount] in this space.
  Future<FluentMoveReport> moveAccount({required String from, required String to, FluentMoveConflicts? onConflict}) =>
      Future<FluentMoveReport>.sync(() => _moveAccount(from, to, onConflict));

  /// [FluentDb.accounts] of this space.
  Future<List<FluentAccount>> accounts() => Future<List<FluentAccount>>.sync(_accounts);

  /// [FluentDb.of] for an account of this space.
  FluentAccountDb of(String accountId) => FluentAccountDb._(this, accountId);

  /// [FluentDb.isOpen] for this space.
  bool isOpen({FluentDbKey? dbKey}) {
    if (dbKey == null) return _isInitialized;
    return _groupedRegistry[_nameOf(dbKey.dbName)]?.all.any((p) => p.dbOrNull?.isOpen ?? false) ?? false;
  }

  /// [FluentDb.close] for the databases of this space; the others stay open. Its name stays taken.
  Future<void> close() {
    if (_insideTask('close')) return Future<void>.value();
    // Calls waiting for a file another connection holds stop now (FluentCancelledException), before the close waits
    // for them: no wait outlives its database.
    FluentBusyWait.cancelSpace(name);
    return _serialized(_closeAll).whenComplete(() => FluentBusyWait.closedSpace(name)).then((_) async {
      // Nobody is active until the next init (its start account) or signIn; the registry file closes too.
      _knownLoaded = false;
      _setActive(null);
      _forgetPool();
      await _registry.closeFile();
    });
  }

  /// [FluentDb.restart] for the databases of this space.
  Future<void> restart({List<FluentGroup> Function(List<FluentGroup> groups)? update}) {
    if (_insideTask('restart')) return Future<void>.value();
    FluentBusyWait.cancelSpace(name); // waits for a busy file stop before the databases close (see close)
    return _serialized(() => _restart(update)).whenComplete(() => FluentBusyWait.closedSpace(name)).then((_) => _accountOp(_reopenAccounts));
  }

  /// [FluentDb.clear] in this space.
  Future<void> clear({FluentDbKey? dbKey}) async {
    if (dbKey != null && !_groupedRegistry.containsKey(_nameOf(dbKey.dbName))) {
      throw _databaseNotOpen(dbKey.dbName, 'FluentDb:clear', what: 'Database "${dbKey.dbName}" is not open, so it cannot be cleared.');
    }
    if (dbKey == null && _groupedRegistry.isEmpty) {
      throw FluentLog.raise(
        FluentConfigException(
          'No database is open, so nothing can be cleared.',
          code: FluentErrorCode.notInitialized,
          hint: 'Call FluentDb.init([...]) first (FluentDb.close() closes every database).',
        ),
        tag: 'FluentDb:clear',
      );
    }
    for (final String dbName in [if (dbKey != null) _nameOf(dbKey.dbName) else ..._groupedRegistry.keys]) {
      // Inside a transaction of this database: run in it (queued, the clear would wait for the transaction, and the
      // transaction for the clear). Its events follow the commit; a rollback keeps the rows.
      final FluentTransactionScope? open = FluentTransactionScope.of(dbName);
      if (open != null) {
        try {
          await open.serialized(() => FluentEngine().clearInTransaction(open, _groupedRegistry[dbName]?.all ?? const <FluentProvider>[]));
        } on FluentException catch (e) {
          throw FluentLog.raise(e, tag: 'FluentDb:clear');
        }
        FluentTransactionScope.whenCommitted(dbName, () => unawaited(_dropFiles(dbName)));
        FluentLog.info('All rows of database "$dbName" deleted (committed with the transaction).', tag: 'FluentDb:clear');
        continue;
      }
      if (_heldByTask(dbName, 'clear')) continue;
      final Object? cleared = await FluentEngine().dispatch(FluentTask(action: FluentDbAction.clearDatabase, dbName: dbName));
      if (cleared != true) {
        throw FluentLog.raise(
          FluentConfigException(
            'Database "$dbName" is closed, so it was not cleared.',
            code: FluentErrorCode.databaseNotOpen,
            hint: 'Open the database again (FluentDb.init or FluentDb.restart) before clearing it.',
          ),
          tag: 'FluentDb:clear',
        );
      }
      for (final FluentProvider<FluentStorable> provider in _groupedRegistry[dbName]?.all ?? const <FluentProvider>[]) {
        FluentEngine().broadcastSystemAction(FluentDbAction.clearTable, provider);
      }
      await _dropFiles(dbName);
      FluentLog.info('All rows of database "$dbName" deleted.', tag: 'FluentDb:clear');
    }
  }

  /// The kept files of the rows [clear] deleted.
  Future<void> _dropFiles(String dbName) async {
    try {
      await _groupedRegistry[dbName]?.all.firstOrNull?.purgeFiles(all: true);
    } catch (e, st) {
      FluentLog.report(e, stackTrace: st, tag: 'FluentDb:clear'); // the maintenance deletes them later
    }
  }

  /// [FluentDb.deleteDatabases] for the files and accounts of this space.
  Future<void> deleteDatabases({FluentDbKey? dbKey, bool reopen = true}) {
    if (_insideTask('deleteDatabases')) return Future<void>.value();
    FluentBusyWait.cancelSpace(name); // every database closes: waits for a busy file stop first (see close)
    Future<void> delete() => _serialized(() => _deleteDatabases(dbKey == null ? null : _nameOf(dbKey.dbName), reopen: reopen));
    // Everything: the accounts go first, outside the lifecycle queue (closing one queues there itself).
    if (dbKey != null || !_isInitialized || _accountGroups.isEmpty) return delete().whenComplete(() => FluentBusyWait.closedSpace(name));
    return _deleteAllAccounts().then((_) => delete()).whenComplete(() => FluentBusyWait.closedSpace(name));
  }

  /// [FluentDb.transaction] on a database of this space.
  Future<R> transaction<R>(Future<R> Function() action, {FluentDbKey? dbKey, String? account}) => Future.sync(() async {
    // With account groups and no dbKey, the transaction runs in the account's database ([account], else the active
    // account's; the only account group); it is opened first when closed.
    if (dbKey == null && (account != null || _activeAccount != null) && _accountGroups.length == 1) {
      final FluentAccountGroup group = _accountGroups.values.single;
      final String name = _accountDbName(group, account, 'transaction');
      if (!_groupedRegistry.containsKey(name)) {
        await FluentDbInternals.openAccount(account ?? _activeAccount!, group: group.name, space: this);
        _applyAccountPriority();
      }
      return _transactionOn(_transactionDbName(FluentDbKey(name)), action);
    }
    return _transactionOn(_transactionDbName(dbKey), action);
  });

  /// [FluentDb.schemaReport] of this space.
  Future<List<FluentSchemaReport>> schemaReport({FluentDbKey? dbKey}) async {
    if (dbKey != null && !_groupedRegistry.containsKey(_nameOf(dbKey.dbName))) throw _databaseNotOpen(dbKey.dbName, 'FluentDb:schemaReport');
    final List<FluentSchemaReport> reports = [];
    for (final MapEntry<String, _FluentProviderIndex> entry in List.of(_groupedRegistry.entries)) {
      if (dbKey != null && entry.key != _nameOf(dbKey.dbName)) continue;
      final Database? db = entry.value.all.map((p) => p.dbOrNull).whereType<Database>().firstOrNull;
      if (db == null || !db.isOpen) continue;
      // Read only: a database without the bookkeeping tables (read-only file, never synced) reports nothing yet.
      Future<FluentSchemaReport> read(DatabaseExecutor ex) async {
        final Set<String> present = {
          for (final Map<String, Object?> r in await ex.rawQuery("SELECT name FROM sqlite_master WHERE type = 'table' AND name IN (?, ?)", [fluentSchemaTable, fluentSchemaHistoryTable])) r['name']! as String,
        };
        return FluentSchemaReport(
          database: entry.key,
          tables: present.contains(fluentSchemaTable) ? await readFluentSchemaSnapshots(ex) : const [],
          history: present.contains(fluentSchemaHistoryTable) ? await readFluentSchemaHistory(ex) : const [],
        );
      }

      final FluentTransactionScope? open = FluentTransactionScope.of(entry.key);
      if (open != null) {
        reports.add(await read(open.txn));
        continue;
      }
      // Queued as a barrier: it starts after every earlier call and nothing later overtakes it.
      reports.add(
        await FluentEngine().dispatch(
              FluentTask(action: FluentDbAction.transaction, dbName: entry.key, data: () => read(db)),
            )
            as FluentSchemaReport,
      );
    }
    return reports;
  }

  /// [FluentDb.purgeArchivedColumns] in this space.
  Future<void> purgeArchivedColumns({required Duration olderThan, FluentDbKey? dbKey}) async {
    if (dbKey != null && !_groupedRegistry.containsKey(_nameOf(dbKey.dbName))) throw _databaseNotOpen(dbKey.dbName, 'FluentDb:purgeArchivedColumns');
    for (final FluentGroup group in [...?_lastConfig]) {
      if (dbKey != null && group.dbKey.dbName != _nameOf(dbKey.dbName)) continue;
      if (group.readOnly) continue;
      final Database? db = _groupedRegistry[group.dbKey.dbName]?.all.map((p) => p.dbOrNull).whereType<Database>().firstOrNull;
      if (db == null || !db.isOpen) continue;
      // Never inside a transaction of this database: a rebuild needs foreign keys off, which SQLite ignores inside a
      // transaction (rebuilding a parent would delete its children), and queued it would wait for the transaction. It
      // runs once the transaction committed instead (dropped when it rolls back).
      if (FluentTransactionScope.of(group.dbKey.dbName) != null) {
        FluentTransactionScope.whenCommitted(group.dbKey.dbName, () {
          _purgeQueued(group, olderThan).catchError((Object e, StackTrace s) => FluentLog.report(e, stackTrace: s, tag: 'FluentDb:purgeArchivedColumns'));
        });
        continue;
      }
      if (_heldByTask(group.dbKey.dbName, 'purgeArchivedColumns')) continue;
      await _purgeQueued(group, olderThan);
    }
  }

  /// [FluentDb.cleanOrphans] in this space.
  Future<void> cleanOrphans({FluentDbKey? dbKey}) async {
    if (dbKey != null && !_groupedRegistry.containsKey(_nameOf(dbKey.dbName))) throw _databaseNotOpen(dbKey.dbName, 'FluentDb:cleanOrphans');
    for (final MapEntry<String, _FluentProviderIndex> entry in List.of(_groupedRegistry.entries)) {
      if (dbKey != null && entry.key != _nameOf(dbKey.dbName)) continue;
      await _cleanOrphans(entry.key, entry.value.all);
    }
  }

  /// [FluentDb.config] of this space.
  FluentConfig get config => FluentEngine().configOf(name);

  /// [FluentDb.configure] for this space.
  void configure(FluentConfig config) {
    _configEpoch++;
    final FluentConfig safe = _checkedConfig(config);
    _lastFluentConfig = safe;
    FluentEngine().applyConfig(safe, space: name);
    _restartTimers(safe);
    // A running init (or restart) ends with the timers of the config it started with: afterwards the timers follow the
    // latest stored config again, so the stored settings and the timers always agree.
    unawaited(_serialized(() async => _restartTimers(_lastFluentConfig), counts: false).catchError((Object _) {}));
  }

  /// [FluentDb.checkpoint] of a database of this space.
  Future<bool> checkpoint({FluentDbKey? dbKey}) => _checkpoint(dbKey);

  /// [FluentDb.backup] of a database of this space.
  Future<void> backup(String to, {FluentDbKey? dbKey}) => _backup(to, dbKey);

  /// [FluentDb.pauseQueue] for this space.
  Future<void> pauseQueue({FluentDbKey? dbKey}) => FluentEngine().pauseQueue(dbName: dbKey == null ? null : _nameOf(dbKey.dbName), space: name);

  /// [FluentDb.resumeQueue] for this space.
  void resumeQueue({FluentDbKey? dbKey}) => FluentEngine().resumeQueue(dbName: dbKey == null ? null : _nameOf(dbKey.dbName), space: name);

  /// [FluentDb.queryStats] of this space.
  FluentQueryStats queryStats({FluentDbKey? dbKey, String? table}) => FluentQueryStats(
    dbKey != null || FluentSpace._named.isEmpty
        ? FluentTableStatsTracker().costs(db: dbKey == null ? null : _nameOf(dbKey.dbName), table: table)
        : [for (final c in FluentTableStatsTracker().costs(table: table)) if (fluentSpaceOf(c.database) == name) c],
  );

  /// [FluentDb.forgetQueryStats] for this space.
  void forgetQueryStats({FluentDbKey? dbKey, String? table}) {
    if (dbKey == null && FluentSpace._named.isEmpty) return FluentTableStatsTracker().forget(table: table);
    for (final String db in dbKey != null ? [_nameOf(dbKey.dbName)] : List.of(_groupedRegistry.keys)) {
      FluentTableStatsTracker().forget(db: db, table: table);
    }
  }

  /// [FluentDb.onEvent] for the changes in this space.
  Stream<FluentChangeEvent<T>> onEvent<T extends FluentStorable>({Object? tag, Set<FluentChangeKind>? kinds}) => FluentDb.onEvent<T>(tag: tag, kinds: kinds, space: this);

  /// [FluentDb.autoSync] for this space.
  Future<FluentAutoSync> autoSync(FluentSyncSetup Function() setup) => FluentSyncEngine.startApp(setup, space: this);

  /// [FluentDb.runSync] for this space.
  Future<FluentSyncRunReport> runSync(FluentSyncSetup Function() setup, {Duration? budget, FluentCancelToken? cancel}) => FluentSyncEngine.runWorker(setup, budget: budget, cancel: cancel, space: this);

  /// The purge of one database, queued as a write: it holds the database alone, so switching foreign keys off for a
  /// rebuild affects no other call. `close` / `restart` await it when it started (the engine drains running tasks) and
  /// fail it with the engine's typed error when it did not. The connection is looked up when the task runs, not when it
  /// was queued: a purge queued after a commit may start after a restart opened a new connection, and one whose
  /// database closed meanwhile fails with a typed [FluentCancelledException] instead of a raw "database closed".
  Future<void> _purgeQueued(FluentGroup group, Duration olderThan) => FluentEngine().dispatch(
    FluentTask(
      action: FluentDbAction.transaction,
      dbName: group.dbKey.dbName,
      data: () async {
        final Database? db = _groupedRegistry[group.dbKey.dbName]?.all.map((p) => p.dbOrNull).whereType<Database>().firstOrNull;
        if (db == null || !db.isOpen) {
          throw FluentLog.raise(
            FluentCancelledException(
              'purgeArchivedColumns of "${group.dbKey.dbName}" did not run: the database was closed before it started.',
              hint: 'Call FluentDb.purgeArchivedColumns again once the database is open.',
            ),
            tag: 'FluentDb:purgeArchivedColumns',
          );
        }
        try {
          await _purgeArchivedColumns(db, group, olderThan);
        } on DatabaseException catch (e, s) {
          throw FluentLog.raise(FluentTransactionScope.sqlError(group.dbKey.dbName, e, s), tag: 'FluentDb:purgeArchivedColumns'); // typed, the original is the cause
        }
        return null;
      },
    ),
  );

  /// [transaction] on the database group [dbName].
  Future<R> _transactionOn<R>(String dbName, Future<R> Function() action) async {
    final FluentTransactionScope? open = FluentTransactionScope.of(dbName);
    if (open != null) return open.serialized(() => open.savepoint(action)); // in call order with the other calls of the transaction

    final Database database = _groupedRegistry[dbName]!.all.first.db;
    FluentTransactionScope? scope;
    final Object? result;
    try {
      result = await FluentEngine().dispatch(
        FluentTask(
          action: FluentDbAction.transaction,
          dbName: dbName,
          // The connection waits for a busy file before the body starts ([FluentBusyWait]), never after.
          data: () => database.transaction((txn) {
            final FluentTransactionScope open = scope = FluentTransactionScope(dbName, txn);
            final Timer? watchdog = FluentEngine().watchTransaction(open);
            return open.run(action).whenComplete(() => watchdog?.cancel());
          }),
        ),
      );
    } on DatabaseException catch (e, s) {
      scope?.rolledBack();
      throw FluentLog.raise(FluentTransactionScope.sqlError(dbName, e, s), tag: 'FluentDb.transaction'); // a failed COMMIT / BEGIN
    } catch (_) {
      scope?.rolledBack(); // keys its inserts gave the models are taken back: SQLite reuses the rowids
      rethrow;
    }
    scope?.committed();
    for (final (FluentTask task, FluentProvider provider, Object? written) in scope?.pendingEvents ?? const <(FluentTask, FluentProvider, Object?)>[]) {
      FluentEngine().publishChange(task, provider, written);
    }
    for (final (FluentTask task, FluentProvider provider, List<FluentTouchedTable> touched) in scope?.pendingTouched ?? const <(FluentTask, FluentProvider, List<FluentTouchedTable>)>[]) {
      FluentEngine().publishTouched(task, provider, touched);
    }
    return result as R;
  }

  /// The database group of a transaction: [dbKey], or the only open group.
  String _transactionDbName(FluentDbKey? dbKey) {
    final Iterable<String> open = _groupedRegistry.entries.where((e) => e.value.all.isNotEmpty).map((e) => e.key);
    final String? name = (dbKey == null ? null : _nameOf(dbKey.dbName)) ?? (open.length == 1 ? open.single : null);
    if (name != null && open.contains(name)) return name;

    if (dbKey != null) throw _databaseNotOpen(dbKey.dbName, 'FluentDb.transaction', what: 'Database "${dbKey.dbName}" is not open, so a transaction cannot run on it.');
    throw FluentLog.raise(
      FluentArgumentException(
        'dbKey',
        'several database groups are open (${open.join(', ')}), the transaction does not know which one to use',
        hint: 'Pass dbKey of the group whose models the transaction changes. A transaction covers one database file.',
      ),
      tag: 'FluentDb.transaction',
    );
  }

  /// [config] with every interval that cannot work replaced by its default (a `configFallback` warning each).
  FluentConfig _checkedConfig(FluentConfig config) => config.withSafeIntervals(
    onReaders: (int bad, int used) => FluentLog.issue(
      FluentIssueKind.configFallback,
      'FluentConfig.readConnections is $bad; a pool cannot be smaller than 0, so $used is used.',
      subject: 'readConnections',
      tag: 'FluentDb:config',
      hint: 'Set FluentConfig(readConnections: n) with n from 0, or null to let the library choose.',
    ),
    (String name, Duration bad, Duration fallback) {
    if (bad > Duration.zero) {
      FluentLog.issue(
        FluentIssueKind.configFallback,
        'FluentConfig.$name is ${bad.inMicroseconds / 1000} ms; the job would run again as soon as it ends and the library would never be idle, so ${fallback.inSeconds} s is used.',
        subject: name,
        tag: 'FluentDb:config',
        hint: 'Use an interval of at least ${FluentConfig.minMaintenanceInterval.inSeconds} s (the default suits apps), or null to switch it off. '
            'Tests move the library clock instead of waiting: db.clock.advance(...) runs a due timer at once.',
      );
      return;
    }
    FluentLog.issue(
      FluentIssueKind.configFallback,
      'FluentConfig.$name is ${bad.inMilliseconds} ms; a zero or negative interval would run its job without waiting, so the default (${fallback.inSeconds} s) is used.',
      subject: name,
      tag: 'FluentDb:config',
      hint: 'Use a positive Duration, or null to switch it off: FluentConfig($name: null).',
    );
  });

  /// Whether the caller runs inside a task or transaction of [dbName]: a queued [call] (a write of the whole database)
  /// would wait for it, and it for the call. The call is skipped for that database and reported (`ignoredCall`).
  bool _heldByTask(String dbName, String call) {
    if (FluentTransactionScope.of(dbName) == null && !FluentEngine().holdsDatabase(dbName)) return false;
    FluentLog.issue(
      FluentIssueKind.ignoredCall,
      'FluentDb.$call was called from inside a running task or transaction of "$dbName"; nothing was done there.',
      database: dbName,
      subject: call,
      tag: 'FluentDb:$call',
      hint: call == 'clear'
          ? 'Queued, it would wait for the running task, which waits for it. Call FluentDb.$call inside FluentDb.transaction '
              '(it then runs in the transaction) or after the task completed.'
          : 'It may rebuild tables, which needs foreign keys off: impossible inside a transaction. Call FluentDb.$call '
              'after the transaction or callback completed.',
    );
    return true;
  }

  /// Whether the caller runs inside a database task or transaction: closing waits for it, so the call would wait for itself.
  /// It is ignored and reported (`ignoredCall`); the databases stay as they were.
  bool _insideTask(String call) {
    if (!FluentEngine().isInsideTask) return false;
    FluentLog.issue(
      FluentIssueKind.ignoredCall,
      'FluentDb.$call was called from inside a running database task or transaction; the call is ignored.',
      tag: 'FluentDb:$call',
      hint: 'Closing waits for the running tasks, including the one that asked for it, so it could never finish. '
          'Call FluentDb.$call after the transaction or callback completed.',
    );
    return true;
  }
}

/// Which space a call belongs to, and which provider in it: the calls by model class of [FluentDb], the model
/// extensions and the handles end here.
extension _FluentSpaceResolve on FluentSpace {
  /// The space of a call by class: [space] when it was given, else the one that stores [model] (else [base], the type
  /// the call was written with), [provider] or [table]; the app's when none does (its error says what is missing).
  /// [dbKey] leaves the spaces that have this database open. Inside a transaction its own space comes first. Several
  /// that fit fail with `ambiguousProvider`, a private one with `providerNotFound`.
  static FluentSpace _for(FluentSpace? space, FluentDbKey? dbKey, {Type? model, Type? base, Type? provider, String? table}) {
    if (space != null) return space;
    if (FluentSpace._named.isEmpty) return FluentSpace.app;
    for (final Type? type in [model, if (base != null && base != model) base]) {
      final List<FluentSpace> found = [
        for (final FluentSpace s in FluentSpace._all)
          if (s._stores(dbKey, model: type, provider: provider, table: table)) s,
      ];
      final List<FluentSpace> open = [for (final FluentSpace s in found) if (!s.isPrivate) s];
      if (open.length == 1) return open.single;
      final String target = '${type ?? provider ?? table}';
      if (open.length > 1) {
        final FluentTransactionScope? inside = FluentTransactionScope.current;
        final FluentSpace? own = inside == null ? null : FluentSpace._ofDb(inside.dbName);
        if (open.contains(own)) return own!;
        final Iterable<String> names = open.map((s) => s.name.isEmpty ? 'the app' : 'the space "${s.name}"');
        throw FluentLog.raise(
          FluentConfigException(
            '"$target" is stored in several places: ${names.join(', ')}; a call by class cannot choose.',
            code: FluentErrorCode.ambiguousProvider,
            hint: 'Name one of them: FluentDb.find<$target>(space: db) or model.save(space: db), where db is its FluentSpace object'
                '${open.first.name.isEmpty ? ' (the app: space: FluentSpace.app)' : ''}, or call it directly: db.find<$target>().',
          ),
          tag: 'FluentDb:resolve',
        );
      }
      if (found.isNotEmpty) {
        throw FluentLog.raise(
          FluentConfigException(
            '"$target" belongs to the space "${found.first.name}", which is private: its models work only through its FluentSpace object.',
            code: FluentErrorCode.providerNotFound,
            hint: 'Inside its package call the object: db.find<$target>(), db.save(model), or model.save(space: db). An app uses what the package offers.',
          ),
          tag: 'FluentDb:resolve',
        );
      }
    }
    return FluentSpace.app;
  }

  /// Whether this space stores the model class [model] (the provider class [provider], the table [table]), in its
  /// database [dbKey] when given.
  bool _stores(FluentDbKey? dbKey, {Type? model, Type? provider, String? table}) {
    bool has(_FluentProviderIndex? index) => index != null && index._has(model: model, provider: provider, table: table);
    if (dbKey != null) return has(_groupedRegistry[_nameOf(dbKey.dbName)]);
    return (_accountGroups.isNotEmpty && has(_accountTemplates)) || _groupedRegistry.values.any(has);
  }

  /// The account group of this space that stores [modelType] (the provider class [providerType], the table
  /// [tableName]); `null` when none does. One lookup, no scan.
  FluentAccountGroup? _accountGroupOf({Type? modelType, Type? providerType, String? tableName}) {
    final _FluentProviderIndex index = _accountTemplates;
    final FluentProvider? template = modelType != null
        ? index.allByModel(modelType).firstOrNull
        : providerType != null
        ? index.allByProvider(providerType).firstOrNull
        : tableName != null
        ? index.byTable(tableName)
        : null;
    return template == null ? null : _templateGroup[template];
  }

  /// The error of a call of the model [target], whose providers a second `init` could not add to [dbName] ([_refused]).
  FluentConfigException _refusedModel(Object target, String dbName) => FluentLog.raise(
    FluentConfigException(
      '"$target" has no database: a second init named "$dbName" for it, and the first one was kept.',
      code: FluentErrorCode.providerNotFound,
      hint: name.isEmpty
          ? "The code that made that call (a package, often) needs a space of its own: final db = FluentSpace('package_name'); await db.init([...])."
          : 'Call init once with every database, or add providers with addProviders([...]) and databases with addGroups([...]).',
    ),
    tag: 'FluentDb:resolve',
  );

  /// The error of a call that names database [dbName], which is not open ([action] is the log tag).
  FluentConfigException _databaseNotOpen(String dbName, String tag, {String? what}) => FluentLog.raise(
    FluentConfigException(
      what ?? 'Database "$dbName" is not open.',
      code: FluentErrorCode.databaseNotOpen,
      hint: 'Check the dbKey (open: ${_groupedRegistry.keys.isEmpty ? 'none' : _groupedRegistry.keys.join(', ')}); call FluentDb.init([FluentGroup(dbKey: ..., ...)]) first, or FluentDb.restart() if the database was closed.',
    ),
    tag: tag,
  );

  /// The provider of [modelType], [providerType] or [tableName]: only in database [dbName] when given, else in every
  /// open database.
  ///
  /// Every caller passes at least one criterion. Throws [FluentConfigException] ([FluentErrorCode.providerNotFound] /
  /// [FluentErrorCode.databaseNotOpen] / [FluentErrorCode.ambiguousProvider] / [FluentErrorCode.notInitialized])
  /// when there is not exactly one match.
  FluentProvider _resolve({Type? modelType, Type? providerType, String? tableName, String? dbName, String? account}) {
    final String target = modelType?.toString() ?? providerType?.toString() ?? tableName!;

    // A table of an account group lives in one database per account: the call runs in [account]'s, else the active
    // account's (the shared zone never holds these types, init refuses that).
    if (dbName == null && _accountGroups.isNotEmpty) {
      final FluentAccountGroup? group = _accountGroupOf(modelType: modelType, providerType: providerType, tableName: tableName);
      if (group != null) {
        final String name = _accountDbName(group, account, target);
        if (!_groupedRegistry.containsKey(name)) {
          throw _databaseNotOpen(
            name,
            'FluentDb:resolve',
            what: 'The database of ${FluentAccountIds.label(account ?? _activeAccount!)} in account group "${group.name}" is not open.',
          );
        }
        dbName = name;
      }
    }

    // Index lookup by the requested criterion. One model stored in several tables of a database cannot be found by
    // its model type: the call has to name the provider.
    FluentProvider? lookup(_FluentProviderIndex index) {
      if (tableName != null && modelType == null && providerType == null) return index.byTable(tableName);
      final List<FluentProvider> all = modelType != null ? index.allByModel(modelType) : index.allByProvider(providerType!);
      if (all.length > 1) {
        final bool sameClass = all.map((p) => p.runtimeType).toSet().length == 1;
        throw FluentLog.raise(
          FluentConfigException(
            '$target is used for several tables: ${all.map((p) => '${p.tableName} (${p.runtimeType})').join(', ')}; a call by type cannot choose.',
            code: FluentErrorCode.ambiguousProvider,
            hint: sameClass
                ? 'Keep a reference to each provider instance and call it directly, or FluentDb.providerOf<$target>(table: \'${all.first.tableName}\').'
                : 'Call the provider itself: FluentDb.provider<${all.first.runtimeType}>().find(...), or keep a reference to it.',
          ),
          tag: 'FluentDb:resolve',
        );
      }
      return all.firstOrNull;
    }

    // Strict Search: Search only within the specified database group.
    if (dbName != null) {
      dbName = _nameOf(dbName);
      final _FluentProviderIndex? group = _groupedRegistry[dbName];
      if (group == null) throw _databaseNotOpen(dbName, 'FluentDb:resolve');
      final FluentProvider? found = lookup(group);
      if (found != null) return found;
      if (_refused[modelType] case final String refused when _nameOf(refused) == dbName) throw _refusedModel(target, refused);
      throw FluentLog.raise(
        FluentConfigException(
          'No provider for "$target" is registered in database "$dbName".',
          code: FluentErrorCode.providerNotFound,
          hint: 'Add its provider to the FluentGroup of "$dbName" in FluentDb.init([...]).',
        ),
        tag: 'FluentDb:resolve',
      );
    }

    // Smart Search: Scan all registered database groups.
    final Map<String, FluentProvider> matches = {};
    for (final MapEntry<String, _FluentProviderIndex> entry in _groupedRegistry.entries) {
      final FluentProvider? found = lookup(entry.value);
      if (found != null) matches[entry.key] = found;
    }

    if (matches.isEmpty) {
      if (_refused[modelType] case final String refused) throw _refusedModel(target, refused);
      throw FluentLog.raise(
        FluentConfigException(
          _groupedRegistry.isEmpty ? 'No database is open, so "$target" has no provider.' : 'No provider for "$target" is registered in any open database.',
          code: _groupedRegistry.isEmpty ? FluentErrorCode.notInitialized : FluentErrorCode.providerNotFound,
          hint: _groupedRegistry.isEmpty
              ? 'Call `await FluentDb.init([...])` before using the database.'
              : 'Add its provider to a group: FluentDb.init([FluentGroup(dbKey: ..., providerList: [..., ${target}Provider()])]).',
        ),
        tag: 'FluentDb:resolve',
      );
    }

    // Handle Success: Single match found (the ideal scenario).
    if (matches.length == 1) {
      final String resolvedDbName = matches.keys.first;
      if (FluentLog.isOn(FluentLogLevel.debug)) FluentLog.debug('Successfully resolved "$target" to database "$resolvedDbName"', tag: 'fluentdb:resolve', context: {'target': target, 'dbName': resolvedDbName});
      return matches.values.first;
    }

    // Handle Collision: Same model found in multiple databases (Ambiguity).
    throw FluentLog.raise(
      FluentConfigException(
        '"$target" is registered in several databases: ${matches.keys.join(', ')}.',
        code: FluentErrorCode.ambiguousProvider,
        hint: 'Say which one to use: pass dbKey: ... to the FluentDb call (or call the provider directly).',
      ),
      tag: 'FluentDb:resolve',
    );
  }


  /// Runs [run] with the provider of [T] for a call with [dbKey] / [account]. A table of an account group whose
  /// database is closed opens it first (an open one runs at once, so calls keep their order). Errors arrive through
  /// the future.
  Future<R> _call<T extends FluentStorable, R>(FluentDbKey? dbKey, String? account, Future<R> Function(FluentProvider<T> provider) run) =>
      Future.sync(() {
        final Future<void>? opening = _openForCall(modelType: T, dbKey: dbKey, account: account);
        return opening == null ? run(_typed<T>(dbKey, account)) : opening.then((_) => run(_typed<T>(dbKey, account)));
      });

  /// Like [_call] for a stream: a closed account database is opened before the stream starts. A table of an account
  /// group follows the active account, or stays on [account] (see [_FluentDbAccountWatch._accountStream]).
  /// [empty] is what a following stream emits when its account signs out (see there).
  Stream<R> _callStream<T extends FluentStorable, R>(FluentDbKey? dbKey, String? account, Stream<R> Function(FluentProvider<T> provider) open, {R Function()? empty}) {
    final FluentAccountGroup? group = dbKey == null && _accountGroups.isNotEmpty ? _accountGroupOf(modelType: T) : null;
    if (group == null) return _callStreamIn<T, R>(dbKey, account, open);
    if (account != null) {
      try {
        FluentAccountIds.check(account, tag: 'FluentDb:resolve');
      } catch (e, s) {
        return Stream<R>.error(e, s);
      }
    }
    return _accountStream<R>(group, account, (String accountId) => _callStreamIn<T, R>(null, accountId, open), empty: empty);
  }

  /// [_callStream] in one database: [dbKey]'s, [account]'s or the active account's.
  Stream<R> _callStreamIn<T extends FluentStorable, R>(FluentDbKey? dbKey, String? account, Stream<R> Function(FluentProvider<T> provider) open) =>
      FluentDb._safeStream(() {
        final Future<void>? opening = _openForCall(modelType: T, dbKey: dbKey, account: account);
        return opening == null ? open(_typed<T>(dbKey, account)) : Stream<void>.fromFuture(opening).asyncExpand((_) => open(_typed<T>(dbKey, account)));
      });

  /// The provider of a call by type ([item]'s when given), after its closed account database was opened.
  FutureOr<FluentProvider<T>> _providerOpening<T extends FluentStorable>(FluentDbKey? dbKey, String? account, [T? item]) {
    final Type type = item != null && item.runtimeType != T ? item.runtimeType : T;
    final Future<void>? opening = _openForCall(modelType: type, dbKey: dbKey, account: account);
    FluentProvider<T> get() => item == null ? _typed<T>(dbKey, account) : _forItem<T>(item, dbKey, account);
    return opening == null ? get() : opening.then((_) => get());
  }

  /// Opens the closed account database a call by type needs ([_FluentDbAccounts._accountToOpen]); `null` when there
  /// is nothing to open. The database of an account that is not active starts in the background.
  Future<void>? _openForCall({Type? modelType, Type? providerType, String? tableName, FluentDbKey? dbKey, String? account}) {
    final ({String accountId, FluentAccountGroup group})? target = _accountToOpen(modelType: modelType, providerType: providerType, tableName: tableName, dbKey: dbKey, account: account);
    if (target == null) return null;
    return FluentDbInternals.openAccount(target.accountId, group: target.group.name, space: this).then((_) => _applyAccountPriority());
  }

  /// The provider of [item]: the one of its runtime type when that is registered (a `SpecialPost` held in a `Post`
  /// variable belongs to its own table), else by [T].
  FluentProvider<T> _forItem<T extends FluentStorable>(T item, FluentDbKey? dbKey, [String? account]) {
    final Type runtime = item.runtimeType;
    if (T == FluentStorable || runtime != T) {
      final List<FluentProvider> own = [
        for (final MapEntry<String, _FluentProviderIndex> e in _groupedRegistry.entries)
          if (dbKey == null || e.key == _nameOf(dbKey.dbName)) ...e.value.allByModel(runtime),
      ];
      if (own.isNotEmpty || T == FluentStorable || _accountGroupOf(modelType: runtime) != null) {
        return _resolve(modelType: runtime, dbName: dbKey?.dbName, account: account) as FluentProvider<T>;
      }
    }
    return _typed<T>(dbKey, account);
  }

  /// Runs [run] with the provider of [item] ([_forItem]); a closed account database of its type is opened first.
  Future<R> _callItem<T extends FluentStorable, R>(T item, FluentDbKey? dbKey, String? account, Future<R> Function(FluentProvider<T> provider) run) =>
      Future.sync(() {
        final Type type = T == FluentStorable || item.runtimeType != T ? item.runtimeType : T;
        final Future<void>? opening = _openForCall(modelType: type, dbKey: dbKey, account: account) ?? (type == T ? null : _openForCall(modelType: T, dbKey: dbKey, account: account));
        return opening == null ? run(_forItem<T>(item, dbKey, account)) : opening.then((_) => run(_forItem<T>(item, dbKey, account)));
      });

  /// [FluentDb.providerOf] in this space.
  FluentProvider<T> _typed<T extends FluentStorable>(FluentDbKey? dbKey, [String? account, String? table]) {
    final FluentProvider found = _resolve(modelType: table == null ? T : null, tableName: table, dbName: dbKey?.dbName, account: account);
    if (found is FluentProvider<T>) return found;
    throw FluentLog.raise(
      FluentConfigException(
        'Table "$table" stores ${found.modelType}, not $T.',
        code: FluentErrorCode.providerNotFound,
        hint: 'Ask for providerOf<${found.modelType}>(table: \'$table\'), or name a table of $T.',
      ),
      tag: 'FluentDb:resolve',
    );
  }
}
