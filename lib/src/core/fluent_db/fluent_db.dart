// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

// ignore_for_file: avoid_redundant_argument_values

import 'dart:async';
import 'dart:io' show Directory, File, FileStat, FileSystemException, Platform, RandomAccessFile;
import 'dart:math' as math;

import 'package:flutter/widgets.dart' show AppLifecycleState, WidgetsBinding, WidgetsBindingObserver;
import 'package:path/path.dart' show isAbsolute, join;
import 'package:sqflite/sqflite.dart';

import '../../internal.dart';

part 'parts/fluent_account_db.dart';
part 'parts/fluent_db_account_pool.dart';
part 'parts/fluent_db_account_status.dart';
part 'parts/fluent_db_account_watch.dart';
part 'parts/fluent_db_accounts.dart';
part 'parts/fluent_db_lifecycle.dart';
part 'parts/fluent_db_locator.dart';
part 'parts/fluent_db_maintenance.dart';
part 'parts/fluent_db_schema.dart';
part 'parts/fluent_provider_index.dart';
part 'parts/fluent_db_internals.dart';
part 'parts/fluent_db_init.dart';
part 'parts/fluent_db_runtime.dart';
part 'parts/fluent_db_account_removal.dart';
part 'parts/fluent_db_account_move.dart';
part 'parts/fluent_db_backup.dart';

/// The entry point of the library; every member is static.
///
/// * **Lifecycle:** [init] opens the databases of the given [FluentGroup]s (schema sync, migrations, start-up
///   clean-up); [close], [restart], [deleteDatabases] and [clear] end or reset them.
/// * **Calls by model type:** `FluentDb.find<User>()`, `FluentDb.save(user)`, ... mirror the [FluentProvider] API and
///   resolve the provider from the model type ([providerOf], [provider]); `dbKey:` picks the database when a model is
///   stored in several.
/// * **Transactions, events, diagnostics:** [transaction], [onEvent], [onIssue], [report], [queryStats],
///   [schemaReport], [planMigrations].
/// * **Settings:** `init(config:)` and [configure] hold the global [FluentConfig]; [setupLogging] the log.
///
/// ```dart
/// await FluentDb.init([FluentGroup(dbKey: AppDatabases.main, providerList: [UserProvider()])]);
/// final List<User> admins = await FluentDb.find<User>(where: FluentFilter.eq('role', 'admin'));
/// ```
class FluentDb {
  /// Singleton instance of the registry.
  static final FluentDb _instance = FluentDb._internal();

  /// The groups of the last [init] (kept for [restart], [deleteDatabases] and [purgeArchivedColumns]).
  static List<FluentGroup>? _lastConfig;

  /// The global settings of the last `init` (kept for [restart]).
  static FluentConfig _lastFluentConfig = const FluentConfig();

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

  /// [accountStatusChanges] ([_FluentDbAccountStatus]): its listeners, the last map emitted (while listened), the
  /// accounts to count again (all of them: [_statusAllDirty]) and whether a count runs.
  final StreamController<Map<String, FluentAccountStatus>> _statusOut = StreamController<Map<String, FluentAccountStatus>>.broadcast();
  int _statusListeners = 0;
  Map<String, FluentAccountStatus>? _statusMap;
  final Set<String> _statusDirty = {};
  bool _statusAllDirty = false;
  bool _statusRunning = false;

  /// The engine's idle callback ([_FluentDbAccountPool._onDatabaseIdle]; one object, so it is set once).
  static void _idleHook(String dbName, bool wrote) => _instance._onDatabaseIdle(dbName, wrote);

  /// The hook that puts other accounts' databases in the background when they open (one object, so it is added once).
  static Future<void> _priorityHook(String dbName) => _instance._onDatabaseOpened(dbName);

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
  static int _configEpoch = 0;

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

  /// Every member is static: `FluentDb.init(...)`, `FluentDb.find<User>()`.
  FluentDb._internal();

  /// The provider of model [T] (in database [dbKey] when [T] is stored in several databases).
  ///
  /// Throws a [FluentConfigException]: [FluentErrorCode.providerNotFound] when no open database stores [T],
  /// [FluentErrorCode.databaseNotOpen] when [dbKey] names a database that is not open,
  /// [FluentErrorCode.ambiguousProvider] when several do and [dbKey] is missing.
  ///
  /// [table] picks the table when one model is stored in several of them.
  ///
  /// ```dart
  /// final FluentProvider<User> users = FluentDb.providerOf<User>();
  /// final FluentProvider<Note> archive = FluentDb.providerOf<Note>(table: 'archived_notes');
  /// ```
  ///
  /// A model of an account group ([FluentGroup.account]) resolves to the provider of [account]'s database, else of the
  /// active account's; that database must be open (the async calls open it themselves).
  static FluentProvider<T> providerOf<T extends FluentStorable>({FluentDbKey? dbKey, String? account, String? table}) {
    final FluentProvider found = _resolveProvider(modelType: table == null ? T : null, tableName: table, dbName: dbKey?.dbName, account: account);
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

  /// The registered provider of class [P], to call methods you added to it.
  ///
  /// Throws like [providerOf] ([FluentErrorCode.ambiguousProvider] also when one class serves several tables).
  ///
  /// ```dart
  /// final UserProvider users = FluentDb.provider<UserProvider>();
  /// await users.findAdmins();
  /// ```
  static P provider<P extends FluentProvider>({FluentDbKey? dbKey, String? account}) => _resolveProvider(providerType: P, dbName: dbKey?.dbName, account: account) as P;

  /// The error of a call that names database [dbName], which is not open ([action] is the log tag).
  static FluentConfigException _databaseNotOpen(String dbName, String tag, {String? what}) => FluentLog.raise(
    FluentConfigException(
      what ?? 'Database "$dbName" is not open.',
      code: FluentErrorCode.databaseNotOpen,
      hint: 'Check the dbKey (open: ${_instance._groupedRegistry.keys.isEmpty ? 'none' : _instance._groupedRegistry.keys.join(', ')}); call FluentDb.init([FluentGroup(dbKey: ..., ...)]) first, or FluentDb.restart() if the database was closed.',
    ),
    tag: tag,
  );

  /// The provider of [modelType], [providerType] or [tableName]: only in database [dbName] when given, else in every
  /// open database.
  ///
  /// Every caller passes at least one criterion. Throws [FluentConfigException] ([FluentErrorCode.providerNotFound] /
  /// [FluentErrorCode.databaseNotOpen] / [FluentErrorCode.ambiguousProvider] / [FluentErrorCode.notInitialized])
  /// when there is not exactly one match.
  static FluentProvider _resolveProvider({Type? modelType, Type? providerType, String? tableName, String? dbName, String? account}) {
    final String target = modelType?.toString() ?? providerType?.toString() ?? tableName!;

    // A table of an account group lives in one database per account: the call runs in [account]'s, else the active
    // account's (the shared zone never holds these types, init refuses that).
    if (dbName == null && _instance._accountGroups.isNotEmpty) {
      final FluentAccountGroup? group = FluentDbInternals.accountGroupOf(modelType: modelType, providerType: providerType, tableName: tableName);
      if (group != null) {
        final String name = _instance._accountDbName(group, account, target);
        if (!_instance._groupedRegistry.containsKey(name)) {
          throw _databaseNotOpen(
            name,
            'FluentDb:resolve',
            what: 'The database of ${FluentAccountIds.label(account ?? _instance._activeAccount!)} in account group "${group.name}" is not open.',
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
      final _FluentProviderIndex? group = _instance._groupedRegistry[dbName];
      if (group == null) throw _databaseNotOpen(dbName, 'FluentDb:resolve');
      final FluentProvider? found = lookup(group);
      if (found != null) return found;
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
    for (final MapEntry<String, _FluentProviderIndex> entry in _instance._groupedRegistry.entries) {
      final FluentProvider? found = lookup(entry.value);
      if (found != null) matches[entry.key] = found;
    }

    if (matches.isEmpty) {
      throw FluentLog.raise(
        FluentConfigException(
          _instance._groupedRegistry.isEmpty ? 'No database is open, so "$target" has no provider.' : 'No provider for "$target" is registered in any open database.',
          code: _instance._groupedRegistry.isEmpty ? FluentErrorCode.notInitialized : FluentErrorCode.providerNotFound,
          hint: _instance._groupedRegistry.isEmpty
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

  /// Change events of model [T] (of every model with `onEvent<FluentStorable>()`), optionally only those made by
  /// calls with [tag] and only of the given [kinds]. Writes inside a [transaction] publish after the commit.
  ///
  /// ```dart
  /// FluentDb.onEvent<Profile>(tag: 'api', kinds: {FluentChangeKind.save, FluentChangeKind.delete}).listen((event) {
  ///   debugPrint('${event.kind.name}: ${event.items.length} profiles');
  /// });
  /// ```
  static Stream<FluentChangeEvent<T>> onEvent<T extends FluentStorable>({Object? tag, Set<FluentChangeKind>? kinds}) {
    Stream<FluentChangeEvent<dynamic>> stream = FluentEngine().changeStream;

    if (T != FluentStorable) {
      stream = stream.where((event) => event.modelType == T);
    }

    if (tag != null) {
      stream = stream.where((event) => event.tag == tag);
    }

    if (kinds != null && kinds.isNotEmpty) {
      stream = stream.where((event) => kinds.contains(event.kind));
    }

    return stream.map((event) => FluentChangeEvent<T>(modelType: event.modelType, table: event.table, dbName: event.dbName, kind: event.kind, items: event.items.cast<T>(), tag: event.tag));
  }

  /// What the library tells you, as it happens: hints, automatic changes, warnings and errors nobody received (see
  /// [FluentIssue]), optionally only some [types] or [kinds]. Muted keys ([setupLogging] `mute`) are left out; the
  /// log level does not apply.
  ///
  /// Errors your code receives as exceptions are not issues: catch them where you call.
  ///
  /// ```dart
  /// // Crash reporting: only what is wrong.
  /// FluentDb.onIssue(types: {FluentIssueType.warning, FluentIssueType.error}).listen((i) {
  ///   Sentry.captureMessage('${i.key}: ${i.title}');
  /// });
  /// // A debug panel: hints and automatic changes.
  /// FluentDb.onIssue(types: {FluentIssueType.hint, FluentIssueType.autoFix}).listen(panel.add);
  /// ```
  static Stream<FluentIssue> onIssue({Set<FluentIssueType>? types, Set<FluentIssueKind>? kinds}) {
    Stream<FluentIssue> stream = FluentLog.issues;
    if (types != null) stream = stream.where((i) => types.contains(i.type));
    if (kinds != null) stream = stream.where((i) => kinds.contains(i.kind));
    return stream;
  }

  // ---------------------------------------------------------------------------
  // CRUD — the same API as FluentProvider (see FluentRead / FluentWrite / FluentRemove), resolved by model type.
  //
  // [dbKey] picks the database group when a model is registered in several; [tag] marks the change events
  // (FluentDb.onEvent(tag: ...)). Collections may mix model types: each type goes to its own provider.
  // ---------------------------------------------------------------------------

  static FluentProvider<T> _typed<T extends FluentStorable>(FluentDbKey? dbKey, [String? account]) => providerOf<T>(dbKey: dbKey, account: account);

  /// Runs [run] with the provider of [T] for a call with [dbKey] / [account]. A table of an account group whose
  /// database is closed opens it first (an open one runs at once, so calls keep their order). Errors arrive through
  /// the future.
  static Future<R> _call<T extends FluentStorable, R>(FluentDbKey? dbKey, String? account, Future<R> Function(FluentProvider<T> provider) run) =>
      Future.sync(() {
        final Future<void>? opening = _openForCall(modelType: T, dbKey: dbKey, account: account);
        return opening == null ? run(_typed<T>(dbKey, account)) : opening.then((_) => run(_typed<T>(dbKey, account)));
      });

  /// Like [_call] for a stream: a closed account database is opened before the stream starts. A table of an account
  /// group follows the active account, or stays on [account] (see [_FluentDbAccountWatch._accountStream]).
  /// [empty] is what a following stream emits when its account signs out (see there).
  static Stream<R> _callStream<T extends FluentStorable, R>(FluentDbKey? dbKey, String? account, Stream<R> Function(FluentProvider<T> provider) open, {R Function()? empty}) {
    final FluentAccountGroup? group = dbKey == null && _instance._accountGroups.isNotEmpty ? FluentDbInternals.accountGroupOf(modelType: T) : null;
    if (group == null) return _callStreamIn<T, R>(dbKey, account, open);
    if (account != null) {
      try {
        FluentAccountIds.check(account, tag: 'FluentDb:resolve');
      } catch (e, s) {
        return Stream<R>.error(e, s);
      }
    }
    return _instance._accountStream<R>(group, account, (String accountId) => _callStreamIn<T, R>(null, accountId, open), empty: empty);
  }

  /// [_callStream] in one database: [dbKey]'s, [account]'s or the active account's.
  static Stream<R> _callStreamIn<T extends FluentStorable, R>(FluentDbKey? dbKey, String? account, Stream<R> Function(FluentProvider<T> provider) open) =>
      _safeStream(() {
        final Future<void>? opening = _openForCall(modelType: T, dbKey: dbKey, account: account);
        return opening == null ? open(_typed<T>(dbKey, account)) : Stream<void>.fromFuture(opening).asyncExpand((_) => open(_typed<T>(dbKey, account)));
      });

  /// The provider of a call by type ([item]'s when given), after its closed account database was opened.
  static FutureOr<FluentProvider<T>> _providerOpening<T extends FluentStorable>(FluentDbKey? dbKey, String? account, [T? item]) {
    final Type type = item != null && item.runtimeType != T ? item.runtimeType : T;
    final Future<void>? opening = _openForCall(modelType: type, dbKey: dbKey, account: account);
    FluentProvider<T> get() => item == null ? _typed<T>(dbKey, account) : _forItem<T>(item, dbKey, account);
    return opening == null ? get() : opening.then((_) => get());
  }

  /// Opens the closed account database a call by type needs ([_FluentDbAccounts._accountToOpen]); `null` when there
  /// is nothing to open. The database of an account that is not active starts in the background.
  static Future<void>? _openForCall({Type? modelType, Type? providerType, String? tableName, FluentDbKey? dbKey, String? account}) {
    final ({String accountId, FluentAccountGroup group})? target = _instance._accountToOpen(modelType: modelType, providerType: providerType, tableName: tableName, dbKey: dbKey, account: account);
    if (target == null) return null;
    return FluentDbInternals.openAccount(target.accountId, group: target.group.name).then((_) => _instance._applyAccountPriority());
  }

  // The statics never throw synchronously: a lookup error (no / ambiguous provider) becomes a failed future or an
  // error event, so `.catchError` / `onError` see it like every other database error.
  static Stream<R> _safeStream<R>(Stream<R> Function() open) {
    try {
      return open();
    } catch (e, s) {
      return Stream<R>.error(e, s);
    }
  }

  /// The provider of [item]: the one of its runtime type when that is registered (a `SpecialPost` held in a `Post`
  /// variable belongs to its own table), else by [T].
  static FluentProvider<T> _forItem<T extends FluentStorable>(T item, FluentDbKey? dbKey, [String? account]) {
    final Type runtime = item.runtimeType;
    if (T == FluentStorable || runtime != T) {
      final List<FluentProvider> own = [
        for (final MapEntry<String, _FluentProviderIndex> e in _instance._groupedRegistry.entries)
          if (dbKey == null || e.key == dbKey.dbName) ...e.value.allByModel(runtime),
      ];
      if (own.isNotEmpty || T == FluentStorable || FluentDbInternals.accountGroupOf(modelType: runtime) != null) {
        return _resolveProvider(modelType: runtime, dbName: dbKey?.dbName, account: account) as FluentProvider<T>;
      }
    }
    return providerOf<T>(dbKey: dbKey, account: account);
  }

  /// Runs [run] with the provider of [item] ([_forItem]); a closed account database of its type is opened first.
  static Future<R> _callItem<T extends FluentStorable, R>(T item, FluentDbKey? dbKey, String? account, Future<R> Function(FluentProvider<T> provider) run) =>
      Future.sync(() {
        final Type type = T == FluentStorable || item.runtimeType != T ? item.runtimeType : T;
        final Future<void>? opening = _openForCall(modelType: type, dbKey: dbKey, account: account) ?? (type == T ? null : _openForCall(modelType: T, dbKey: dbKey, account: account));
        return opening == null ? run(_forItem<T>(item, dbKey, account)) : opening.then((_) => run(_forItem<T>(item, dbKey, account)));
      });

  /// Runs [action] once per provider of [items] (indexes into [items] given along) and returns the results.
  ///
  /// Several model types of one database run in one transaction: the whole collection is written or nothing.
  /// Types spread over several database files cannot share a transaction; each file is written on its own.
  static Future<List<R>> _perProvider<T extends FluentStorable, R>(Iterable<T> items, FluentDbKey? dbKey, String? account, Future<R> Function(FluentProvider provider, List<FluentStorable> group, List<int> indexes) action) async {
    final List<T> list = items.toList(growable: false);
    // Closed account databases of the item types are opened first (none is opened when all are open: order kept).
    final List<Future<void>> opening = [
      for (final Type type in {for (final T item in list) item.runtimeType, if (list.isEmpty) T})
        ?_openForCall(modelType: type, dbKey: dbKey, account: account) ?? (type == T ? null : _openForCall(modelType: T, dbKey: dbKey, account: account)),
    ];
    if (opening.isNotEmpty) await Future.wait(opening);
    final Map<FluentProvider, List<int>> groups = {};
    for (int i = 0; i < list.length; i++) {
      groups.putIfAbsent(_forItem<T>(list[i], dbKey, account), () => []).add(i);
    }
    Future<List<R>> runAll() async => [
      for (final MapEntry<FluentProvider, List<int>> g in groups.entries) await action(g.key, [for (final int i in g.value) list[i]], g.value),
    ];
    if (groups.length < 2) return runAll();
    final Set<String> databases = {for (final FluentProvider p in groups.keys) p.dbName};
    if (databases.length == 1) return _transactionOn(databases.single, runAll);
    FluentLog.issue(
      FluentIssueKind.crossDatabase,
      'The collection spans several databases (${databases.join(', ')}); each database is written in its own transaction.',
      tag: 'FluentDb:collection',
      hint: 'Keep models that must change together in one database group, or save each group separately.',
    );
    return runAll();
  }

  /// See [FluentRead.findById].
  static Future<T?> findById<T extends FluentStorable>(Object? id, {bool includeExpired = false, FluentLoad relations = FluentLoad.eager, int maxDepth = 1, ExecutionPolicy policy = const ExecutionPolicy(), FluentDbKey? dbKey, String? account}) =>
      _call(dbKey, account, (FluentProvider<T> p) => p.findById(id, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy));

  /// See [FluentRead.findByIds]: the models with the keys [ids], in their order.
  static Future<List<T>> findByIds<T extends FluentStorable>(
    Iterable<Object?> ids, {
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
    FluentDbKey? dbKey,
    String? account,
  }) => _call(dbKey, account, (FluentProvider<T> p) => p.findByIds(ids, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy));

  /// See [FluentRead.find].
  ///
  /// ```dart
  /// final List<Order> open = await FluentDb.find<Order>(where: FluentFilter.eq('status', 'open'), orderBy: 'created_at DESC', limit: 20);
  /// ```
  static Future<List<T>> find<T extends FluentStorable>({
    FluentFilter? where,
    String? orderBy,
    int? limit,
    int? offset,
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
    FluentDbKey? dbKey,
    String? account,
  }) => _call(dbKey, account, (FluentProvider<T> p) => p.find(where: where, orderBy: orderBy, limit: limit, offset: offset, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy));

  /// See [FluentRead.findPage]: one page of models after the cursor of the previous page (keyset pagination).
  static Future<FluentPage<T>> findPage<T extends FluentStorable>({
    FluentFilter? where,
    String? orderBy,
    bool descending = false,
    int limit = 50,
    FluentCursor? after,
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
    FluentDbKey? dbKey,
    String? account,
  }) => _call(
    dbKey,
    account,
    (FluentProvider<T> p) => p.findPage(
      where: where,
      orderBy: orderBy,
      descending: descending,
      limit: limit,
      after: after,
      includeExpired: includeExpired,
      relations: relations,
      maxDepth: maxDepth,
      policy: policy,
    ),
  );

  /// See [FluentWatch.watch]: the matching models now and after every change.
  ///
  /// A table of an account group ([FluentGroup.account]) follows the active account: after [switchTo] / [signIn] the
  /// stream emits the new account's result at once (an empty list too), so the old user's rows never stay on screen;
  /// when the active account signs out it emits an empty list ([watchById]: `null`; [watchValue], [watchSyncStatus]
  /// and [watchRemote] have no empty value and emit nothing), then stays open and silent until someone signs in. With [account] it is pinned to that account: it keeps
  /// showing it while another one is active, is silent while its database is closed (signed out) and goes on when it
  /// opens again, and ends with an `accountRemoved` error when that account is deleted. The same holds for every
  /// stream of a call by type ([watchById], [watchValue], [watchSyncStatus], [watchRemote]).
  static Stream<List<T>> watch<T extends FluentStorable>({
    FluentFilter? where,
    String? orderBy,
    int? limit,
    int? offset,
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
    Duration coalesce = const Duration(milliseconds: 16),
    FluentDbKey? dbKey,
    String? account,
  }) => _callStream(dbKey, account, (FluentProvider<T> p) => p.watch(where: where, orderBy: orderBy, limit: limit, offset: offset, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy, coalesce: coalesce), empty: () => <T>[]);

  /// See [FluentWatch.watchById]: one model now and whenever it changes.
  static Stream<T?> watchById<T extends FluentStorable>(
    Object? id, {
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
    Duration coalesce = const Duration(milliseconds: 16),
    FluentDbKey? dbKey,
    String? account,
  }) => _callStream(dbKey, account, (FluentProvider<T> p) => p.watchById(id, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy, coalesce: coalesce), empty: () => null);

  /// See [FluentRead.findFirst].
  static Future<T?> findFirst<T extends FluentStorable>({
    FluentFilter? where,
    String? orderBy,
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
    FluentDbKey? dbKey,
    String? account,
  }) => _call(dbKey, account, (FluentProvider<T> p) => p.findFirst(where: where, orderBy: orderBy, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy));

  /// See [FluentRead.findLast].
  static Future<T?> findLast<T extends FluentStorable>({
    FluentFilter? where,
    String? orderBy,
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
    FluentDbKey? dbKey,
    String? account,
  }) => _call(dbKey, account, (FluentProvider<T> p) => p.findLast(where: where, orderBy: orderBy, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy));

  /// See [FluentRead.findOne]: the only model matching [where].
  static Future<T?> findOne<T extends FluentStorable>(
    FluentFilter where, {
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
    FluentDbKey? dbKey,
    String? account,
  }) => _call(dbKey, account, (FluentProvider<T> p) => p.findOne(where, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy));

  /// See [FluentRead.findAll].
  static Future<List<T>> findAll<T extends FluentStorable>({
    String? orderBy,
    int? limit,
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
    FluentDbKey? dbKey,
    String? account,
  }) => _call(dbKey, account, (FluentProvider<T> p) => p.findAll(orderBy: orderBy, limit: limit, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy));

  /// See [FluentRead.count].
  static Future<int> count<T extends FluentStorable>({FluentFilter? where, bool includeExpired = false, ExecutionPolicy policy = const ExecutionPolicy(), FluentDbKey? dbKey, String? account}) =>
      _call(dbKey, account, (FluentProvider<T> p) => p.count(where: where, includeExpired: includeExpired, policy: policy));

  /// See [FluentRead.exists].
  static Future<bool> exists<T extends FluentStorable>(Object? id, {bool includeExpired = false, ExecutionPolicy policy = const ExecutionPolicy(), FluentDbKey? dbKey, String? account}) =>
      _call(dbKey, account, (FluentProvider<T> p) => p.exists(id, includeExpired: includeExpired, policy: policy));

  /// See [FluentRead.existsWhere].
  static Future<bool> existsWhere<T extends FluentStorable>(FluentFilter where, {bool includeExpired = false, ExecutionPolicy policy = const ExecutionPolicy(), FluentDbKey? dbKey, String? account}) =>
      _call(dbKey, account, (FluentProvider<T> p) => p.existsWhere(where, includeExpired: includeExpired, policy: policy));

  /// See [FluentRead.findMaps]: rows as maps of Dart values, optionally only some [columns].
  static Future<List<Map<String, dynamic>>> findMaps<T extends FluentStorable>({
    FluentFilter? where,
    List<String>? columns,
    bool distinct = false,
    String? orderBy,
    int? limit,
    int? offset,
    bool includeExpired = false,
    ExecutionPolicy policy = const ExecutionPolicy(),
    FluentDbKey? dbKey,
    String? account,
  }) => _call(
    dbKey,
    account,
    (FluentProvider<T> p) => p.findMaps(where: where, columns: columns, distinct: distinct, orderBy: orderBy, limit: limit, offset: offset, includeExpired: includeExpired, policy: policy),
  );

  /// See [FluentRead.pluck]: the values of one column.
  static Future<List<V>> pluck<T extends FluentStorable, V>(
    String column, {
    FluentFilter? where,
    bool distinct = false,
    String? orderBy,
    int? limit,
    int? offset,
    bool includeExpired = false,
    ExecutionPolicy policy = const ExecutionPolicy(),
    FluentDbKey? dbKey,
    String? account,
  }) => _call(
    dbKey,
    account,
    (FluentProvider<T> p) => p.pluck<V>(column, where: where, distinct: distinct, orderBy: orderBy, limit: limit, offset: offset, includeExpired: includeExpired, policy: policy),
  );

  /// See [FluentRead.search]: full-text search, best matches first.
  static Future<List<T>> search<T extends FluentStorable>(
    String text, {
    FluentFilter? where,
    bool prefix = true,
    String? orderBy,
    int? limit,
    int? offset,
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
    FluentDbKey? dbKey,
    String? account,
  }) => _call(
    dbKey,
    account,
    (FluentProvider<T> p) => p.search(
      text,
      where: where,
      prefix: prefix,
      orderBy: orderBy,
      limit: limit,
      offset: offset,
      includeExpired: includeExpired,
      relations: relations,
      maxDepth: maxDepth,
      policy: policy,
    ),
  );

  /// See [FluentAggregates.sum].
  static Future<num> sum<T extends FluentStorable>(String column, {FluentFilter? where, bool includeExpired = false, ExecutionPolicy policy = const ExecutionPolicy(), FluentDbKey? dbKey, String? account}) =>
      _call(dbKey, account, (FluentProvider<T> p) => p.sum(column, where: where, includeExpired: includeExpired, policy: policy));

  /// See [FluentAggregates.avg].
  static Future<double?> avg<T extends FluentStorable>(String column, {FluentFilter? where, bool includeExpired = false, ExecutionPolicy policy = const ExecutionPolicy(), FluentDbKey? dbKey, String? account}) =>
      _call(dbKey, account, (FluentProvider<T> p) => p.avg(column, where: where, includeExpired: includeExpired, policy: policy));

  /// See [FluentAggregates.min].
  static Future<V?> min<T extends FluentStorable, V>(String column, {FluentFilter? where, bool includeExpired = false, ExecutionPolicy policy = const ExecutionPolicy(), FluentDbKey? dbKey, String? account}) =>
      _call(dbKey, account, (FluentProvider<T> p) => p.min<V>(column, where: where, includeExpired: includeExpired, policy: policy));

  /// See [FluentAggregates.max].
  static Future<V?> max<T extends FluentStorable, V>(String column, {FluentFilter? where, bool includeExpired = false, ExecutionPolicy policy = const ExecutionPolicy(), FluentDbKey? dbKey, String? account}) =>
      _call(dbKey, account, (FluentProvider<T> p) => p.max<V>(column, where: where, includeExpired: includeExpired, policy: policy));

  /// See [FluentAggregates.countDistinct].
  static Future<int> countDistinct<T extends FluentStorable>(String column, {FluentFilter? where, bool includeExpired = false, ExecutionPolicy policy = const ExecutionPolicy(), FluentDbKey? dbKey, String? account}) =>
      _call(dbKey, account, (FluentProvider<T> p) => p.countDistinct(column, where: where, includeExpired: includeExpired, policy: policy));

  /// See [FluentAggregates.aggregate]: a grouped report.
  static Future<List<Map<String, dynamic>>> aggregate<T extends FluentStorable>({
    required Map<String, FluentAggregate> values,
    List<String> groupBy = const [],
    FluentFilter? where,
    FluentFilter? having,
    String? orderBy,
    int? limit,
    bool includeExpired = false,
    ExecutionPolicy policy = const ExecutionPolicy(),
    FluentDbKey? dbKey,
    String? account,
  }) => _call(
    dbKey,
    account,
    (FluentProvider<T> p) => p.aggregate(values: values, groupBy: groupBy, where: where, having: having, orderBy: orderBy, limit: limit, includeExpired: includeExpired, policy: policy),
  );

  /// See [FluentWatch.watchValue]: [query] now and after every change of [T]'s table (and of the tables of the model
  /// types in [alsoOn]).
  ///
  /// ```dart
  /// FluentDb.watchValue<Order, num>(() => FluentDb.sum<Order>('total')).listen((total) => debugPrint('$total'));
  /// ```
  static Stream<R> watchValue<T extends FluentStorable, R>(Future<R> Function() query, {List<Type> alsoOn = const [], Duration coalesce = const Duration(milliseconds: 16), FluentDbKey? dbKey, String? account}) =>
      _callStream(dbKey, account, (FluentProvider<T> p) => p.watchValue<R>(query, alsoOn: [for (final Type type in alsoOn) _resolveProvider(modelType: type, dbName: dbKey?.dbName)], coalesce: coalesce));

  /// See [FluentRead.rawQuery]. [T] selects the database the query runs on.
  static Future<List<Map<String, dynamic>>> rawQuery<T extends FluentStorable>(String sql, {List<Object?>? arguments, ExecutionPolicy policy = const ExecutionPolicy(), FluentDbKey? dbKey, String? account}) =>
      _call(dbKey, account, (FluentProvider<T> p) => p.rawQuery(sql, arguments: arguments, policy: policy));

  /// See [FluentRead.execute]. [T] selects the database the statement runs on.
  static Future<int> execute<T extends FluentStorable>(String sql, {List<Object?>? arguments, Object? tag, ExecutionPolicy policy = const ExecutionPolicy(), FluentDbKey? dbKey, String? account}) =>
      _call(dbKey, account, (FluentProvider<T> p) => p.execute(sql, arguments: arguments, tag: tag, policy: policy));

  /// See [FluentWrite.save].
  static Future<FluentSaveResult> save<T extends FluentStorable>(
    T item, {
    FluentSaveStrategy strategy = FluentSaveStrategy.upsert,
    List<String>? conflictOn,
    FluentRelationSyncMode? relationSync,
    Object? tag,
    ExecutionPolicy policy = const ExecutionPolicy(),
    FluentDbKey? dbKey,
    String? account,
  }) => _callItem(item, dbKey, account, (FluentProvider<T> p) => p.save(item, strategy: strategy, conflictOn: conflictOn, relationSync: relationSync, tag: tag, policy: policy));

  /// See [FluentWrite.saveAll]. Items of several model types are saved by their own providers.
  static Future<FluentSaveResult> saveAll<T extends FluentStorable>(
    Iterable<T> items, {
    FluentSaveStrategy strategy = FluentSaveStrategy.upsert,
    List<String>? conflictOn,
    FluentRelationSyncMode? relationSync,
    Object? tag,
    ExecutionPolicy policy = const ExecutionPolicy(),
    FluentDbKey? dbKey,
    String? account,
  }) async {
    final List<T> list = items.toList(growable: false);
    final List<FluentRowOutcome> outcomes = List<FluentRowOutcome>.filled(list.length, FluentRowOutcome.skipped);
    await _perProvider<T, void>(list, dbKey, account, (provider, group, indexes) async {
      final FluentSaveResult result = await provider.saveAll(group, strategy: strategy, conflictOn: conflictOn, relationSync: relationSync, tag: tag, policy: policy);
      for (int k = 0; k < indexes.length; k++) {
        outcomes[indexes[k]] = result.outcomes[k];
      }
    });
    return FluentSaveResult(outcomes);
  }

  /// See [FluentWrite.update].
  static Future<int> update<T extends FluentStorable>(
    T item, {
    bool withRelations = false,
    FluentRelationSyncMode syncMode = FluentRelationSyncMode.preserveLocal,
    Object? tag,
    ExecutionPolicy policy = const ExecutionPolicy(),
    FluentDbKey? dbKey,
    String? account,
  }) => _callItem(item, dbKey, account, (FluentProvider<T> p) => p.update(item, withRelations: withRelations, syncMode: syncMode, tag: tag, policy: policy));

  /// See [FluentWrite.updateAll].
  static Future<int> updateAll<T extends FluentStorable>(
    Iterable<T> items, {
    bool withRelations = false,
    FluentRelationSyncMode syncMode = FluentRelationSyncMode.preserveLocal,
    Object? tag,
    ExecutionPolicy policy = const ExecutionPolicy(),
    FluentDbKey? dbKey,
    String? account,
  }) async => _sum(await _perProvider<T, int>(items, dbKey, account, (p, group, _) => p.updateAll(group, withRelations: withRelations, syncMode: syncMode, tag: tag, policy: policy)));

  /// See [FluentWrite.updateById].
  static Future<int> updateById<T extends FluentStorable>(Object? id, Map<String, Object?> fields, {bool includeExpired = false, Object? tag, ExecutionPolicy policy = const ExecutionPolicy(), FluentDbKey? dbKey, String? account}) =>
      _call(dbKey, account, (FluentProvider<T> p) => p.updateById(id, fields, includeExpired: includeExpired, tag: tag, policy: policy));

  /// See [FluentWrite.updateWhere].
  static Future<int> updateWhere<T extends FluentStorable>(FluentFilter where, Map<String, Object?> fields, {bool includeExpired = false, Object? tag, ExecutionPolicy policy = const ExecutionPolicy(), FluentDbKey? dbKey, String? account}) =>
      _call(dbKey, account, (FluentProvider<T> p) => p.updateWhere(where, fields, includeExpired: includeExpired, tag: tag, policy: policy));

  /// See [FluentRemove.delete].
  static Future<int> delete<T extends FluentStorable>(T item, {Object? tag, ExecutionPolicy policy = const ExecutionPolicy(), FluentDbKey? dbKey, String? account}) =>
      _callItem(item, dbKey, account, (FluentProvider<T> p) => p.delete(item, tag: tag, policy: policy));

  /// See [FluentRemove.deleteAll].
  static Future<int> deleteAll<T extends FluentStorable>(Iterable<T> items, {Object? tag, ExecutionPolicy policy = const ExecutionPolicy(), FluentDbKey? dbKey, String? account}) async =>
      _sum(await _perProvider<T, int>(items, dbKey, account, (p, group, _) => p.deleteAll(group, tag: tag, policy: policy)));

  /// See [FluentRemove.deleteById].
  static Future<int> deleteById<T extends FluentStorable>(Object? id, {Object? tag, ExecutionPolicy policy = const ExecutionPolicy(), FluentDbKey? dbKey, String? account}) =>
      _call(dbKey, account, (FluentProvider<T> p) => p.deleteById(id, tag: tag, policy: policy));

  /// See [FluentRemove.deleteWhere].
  static Future<int> deleteWhere<T extends FluentStorable>(FluentFilter where, {Object? tag, ExecutionPolicy policy = const ExecutionPolicy(), FluentDbKey? dbKey, String? account}) =>
      _call(dbKey, account, (FluentProvider<T> p) => p.deleteWhere(where, tag: tag, policy: policy));

  /// The trash of [T] (see [FluentTrashAccess.trash]): `await FluentDb.trash<Note>().restore(note)`, `.find()`,
  /// `.empty()`.
  static FluentTrash<T> trash<T extends FluentSoftDeletable>({FluentDbKey? dbKey, String? account}) => FluentDbInternals.lazyTrash<T>(dbKey: dbKey, account: account);

  /// Reads of [T] that also see the trashed rows (see [FluentTrashAccess.withTrash]): `FluentDb.withTrash<Note>().findById(id)`.
  static FluentWithTrash<T> withTrash<T extends FluentSoftDeletable>({FluentDbKey? dbKey, String? account}) => fluentLazyWithTrash<T>(
    (String? _) => FluentDb._providerOpening<T>(dbKey, account),
    <R>(Stream<R> Function(FluentProvider<T> p) open, R Function()? empty) => FluentDb._callStream<T, R>(dbKey, account, open, empty: empty),
  );

  /// See [FluentRemove.clearExpired].
  static Future<int> clearExpired<T extends FluentStorable>({Object? tag, ExecutionPolicy policy = const ExecutionPolicy(), FluentDbKey? dbKey, String? account}) =>
      _call(dbKey, account, (FluentProvider<T> p) => p.clearExpired(tag: tag, policy: policy));

  /// See [FluentRemove.clearTable].
  static Future<int> clearTable<T extends FluentStorable>({Object? tag, ExecutionPolicy policy = const ExecutionPolicy(), FluentDbKey? dbKey, String? account}) =>
      _call(dbKey, account, (FluentProvider<T> p) => p.clearTable(tag: tag, policy: policy));

  static int _sum(List<int> values) => values.fold(0, (a, b) => a + b);

  /// Returns a fresh copy of [item] with its relations loaded (see [FluentRelationOps.loadRelations]); [names] limits
  /// it to some relations (lazy ones included), empty loads all.
  ///
  /// ```dart
  /// final Article full = await FluentDb.loadRelations(article, names: ['comments']);
  /// ```
  static Future<T> loadRelations<T extends FluentRelations>(T item, {List<String> names = const [], int maxDepth = 1, FluentDbKey? dbKey, String? account}) =>
      _call(dbKey, account, (FluentProvider<T> p) => p.loadRelations(item, names: names, maxDepth: maxDepth));

  /// See [FluentRelationOps.countRelated]: the number of models related to [item] through relation [name], without
  /// loading them.
  static Future<int> countRelated<T extends FluentRelations>(T item, String name, {FluentDbKey? dbKey, String? account}) => _call(dbKey, account, (FluentProvider<T> p) => p.countRelated(item, name));

  /// See [FluentRelationOps.findRelated]: the models of relation [name] of [item], queried with filters and paging.
  static Future<List<R>> findRelated<T extends FluentRelations, R extends FluentStorable>(
    T item,
    String name, {
    FluentFilter? where,
    String? orderBy,
    int? limit,
    int? offset,
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
    FluentDbKey? dbKey,
    String? account,
  }) => _call(
    dbKey,
    account,
    (FluentProvider<T> p) => p.findRelated<R>(
      item,
      name,
      where: where,
      orderBy: orderBy,
      limit: limit,
      offset: offset,
      includeExpired: includeExpired,
      relations: relations,
      maxDepth: maxDepth,
      policy: policy,
    ),
  );

  /// See [FluentParentOps.findParents]: the models [P] whose relation points to [item].
  static Future<List<P>> findParents<P extends FluentRelations>(
    FluentStorable item, {
    String? via,
    FluentFilter? where,
    String? orderBy,
    int? limit,
    int? offset,
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
    FluentDbKey? dbKey,
    String? account,
  }) => _callItem(
    item,
    dbKey,
    account,
    (FluentProvider<FluentStorable> p) => p.findParents<P>(
      item,
      via: via,
      where: where,
      orderBy: orderBy,
      limit: limit,
      offset: offset,
      includeExpired: includeExpired,
      relations: relations,
      maxDepth: maxDepth,
      policy: policy,
    ),
  );

  /// See [FluentRelationOps.attach]: adds [related] to relation [name] of [item] without rewriting the whole list
  /// (many-to-many: links; owned lists: saves them as children; `through`: [link] builds each link model).
  ///
  /// ```dart
  /// await FluentDb.attach(user, 'groups', [admins], link: (group) => Membership(role: 'admin'));
  /// ```
  static Future<void> attach<T extends FluentRelations>(T item, String name, List<FluentStorable> related, {FluentStorable Function(FluentStorable related)? link, FluentDbKey? dbKey, String? account}) =>
      _call(dbKey, account, (FluentProvider<T> p) => p.attach(item, name, related, link: link));

  /// See [FluentRelationOps.detach]: removes [related] from relation [name] of [item]
  /// (many-to-many: only the links; owned lists: deletes the children).
  static Future<void> detach<T extends FluentRelations>(T item, String name, List<FluentStorable> related, {FluentDbKey? dbKey, String? account}) =>
      _call(dbKey, account, (FluentProvider<T> p) => p.detach(item, name, related));

  /// Schema state and migration history of every open database (or only [dbKey]).
  ///
  /// It only reads: a database without the bookkeeping tables (read-only file, never synced) reports no tables.
  /// The reads are queued like a write: calls made before it finish first, calls made after it wait, so the report
  /// never shows a schema sync or a write half done. Inside [transaction] it reads through that transaction.
  ///
  /// ```dart
  /// for (final report in await FluentDb.schemaReport()) {
  ///   debugPrint(report.toString()); // tables, revisions, archived columns, pending NOT NULL, history
  /// }
  /// ```
  static Future<List<FluentSchemaReport>> schemaReport({FluentDbKey? dbKey}) async {
    if (dbKey != null && !_instance._groupedRegistry.containsKey(dbKey.dbName)) throw _databaseNotOpen(dbKey.dbName, 'FluentDb:schemaReport');
    final List<FluentSchemaReport> reports = [];
    for (final MapEntry<String, _FluentProviderIndex> entry in List.of(_instance._groupedRegistry.entries)) {
      if (dbKey != null && entry.key != dbKey.dbName) continue;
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

  /// Deletes archived columns (data of fields removed from models) older than [olderThan] right away,
  /// in every open database or only in [dbKey] (read-only databases are skipped). Pass `Duration.zero` to delete all
  /// archives. Full-text indexes of the changed tables are updated too.
  ///
  /// Archives are also purged automatically at start-up after `FluentGroup.archiveRetention`.
  ///
  /// It is a write like any other (it may rebuild tables): calls made before it finish first, calls made after it
  /// wait for it, and nothing runs beside it. A rebuild needs foreign keys off, which SQLite ignores inside a
  /// transaction, so inside a [transaction] of a database the purge of that database is queued to run right after the
  /// commit (not awaited: the call returns at once; nothing runs when the transaction rolls back; a failure is
  /// reported like any other). Inside a task of a database (a callback that holds it) it skips that database
  /// (reported as an `ignoredCall` issue).
  ///
  /// ```dart
  /// await FluentDb.purgeArchivedColumns(olderThan: const Duration(days: 7));
  /// ```
  static Future<void> purgeArchivedColumns({required Duration olderThan, FluentDbKey? dbKey}) async {
    if (dbKey != null && !_instance._groupedRegistry.containsKey(dbKey.dbName)) throw _databaseNotOpen(dbKey.dbName, 'FluentDb:purgeArchivedColumns');
    for (final FluentGroup group in [...?_lastConfig]) {
      if (dbKey != null && group.dbKey.dbName != dbKey.dbName) continue;
      if (group.readOnly) continue;
      final Database? db = _instance._groupedRegistry[group.dbKey.dbName]?.all.map((p) => p.dbOrNull).whereType<Database>().firstOrNull;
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

  /// The purge of one database, queued as a write: it holds the database alone, so switching foreign keys off for a
  /// rebuild affects no other call. `close` / `restart` await it when it started (the engine drains running tasks) and
  /// fail it with the engine's typed error when it did not. The connection is looked up when the task runs, not when it
  /// was queued: a purge queued after a commit may start after a restart opened a new connection, and one whose
  /// database closed meanwhile fails with a typed [FluentCancelledException] instead of a raw "database closed".
  static Future<void> _purgeQueued(FluentGroup group, Duration olderThan) => FluentEngine().dispatch(
    FluentTask(
      action: FluentDbAction.transaction,
      dbName: group.dbKey.dbName,
      data: () async {
        final Database? db = _instance._groupedRegistry[group.dbKey.dbName]?.all.map((p) => p.dbOrNull).whereType<Database>().firstOrNull;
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
          await _instance._purgeArchivedColumns(db, group, olderThan);
        } on DatabaseException catch (e, s) {
          throw FluentLog.raise(FluentTransactionScope.sqlError(group.dbKey.dbName, e, s), tag: 'FluentDb:purgeArchivedColumns'); // typed, the original is the cause
        }
        return null;
      },
    ),
  );

  // ---------------------------------------------------------------------------
  // Lifecycle
  // ---------------------------------------------------------------------------

  /// Opens the databases of [groups]: creates or updates every table from its model, runs the pending migrations and
  /// the start-up clean-up (expired rows, trash past its retention). Call it once, before any other call.
  ///
  /// [config] holds the settings of the whole library ([FluentConfig]); each group adds its own
  /// ([FluentGroup.config]), and each model its table settings (`FluentStorable.tableConfig`).
  ///
  /// When a database fails to start, every database this call opened is closed again and the error is thrown
  /// (typed, e.g. [FluentSchemaException], or [FluentConfigException] with [FluentErrorCode.invalidDatabaseName] /
  /// [FluentErrorCode.databaseNotFound] for a missing read-only file); the file is left untouched. With
  /// `FluentGroup.resetOnSchemaError` a file that is damaged, or whose schema cannot be applied, is deleted and the
  /// whole init runs once more (never for a full disk, an I/O error, a file that is read-only, busy or cannot be opened
  /// now, or a plan refused by `onMigrationPlan`).
  ///
  /// ```dart
  /// await FluentDb.init([
  ///   FluentGroup(dbKey: AppDatabases.main, providerList: [UserProvider(), PostProvider()]),
  ///   FluentGroup(dbKey: AppDatabases.cache, providerList: [ImageProvider()], resetOnSchemaError: true),
  /// ]);
  /// ```
  ///
  /// Concurrent calls share one initialization (that of the first call; like a call after [init] completed, a later
  /// call changes nothing), unless a [close], [restart] or [deleteDatabases] was called after the pending [init]: then
  /// this call runs in call order, after it. [init], [close], [restart] and [deleteDatabases] run one after another,
  /// in call order.
  ///
  /// Without [config] the settings in use stay (the last [configure] or `init(config:)`, else the defaults). A
  /// [configure] called after this call (before it starts) wins over [config].
  static Future<void> init(Iterable<FluentGroup> groups, {FluentConfig? config, FluentAccountsConfig accounts = const FluentAccountsConfig()}) {
    final Future<void>? running = _instance._pendingInit;
    // Shared only while nothing was queued after the pending init: else a close() / restart() in between would
    // drop this call (and its groups) for good.
    if (running != null && _instance._pendingInitCall == _instance._lifecycleCalls) return running;
    final int configEpoch = _configEpoch;
    // The start account opens after init, outside the lifecycle queue (opening an account queues there itself).
    final Future<void> started = _instance._serialized(() {
      final FluentConfig? given = configEpoch == _configEpoch ? config : null;
      return _instance._init(groups, given ?? _lastFluentConfig, isRetry: false);
    }).then((_) => _instance._startAccounts(accounts));
    _instance._pendingInit = started;
    _instance._pendingInitCall = _instance._lifecycleCalls;
    return started.whenComplete(() {
      if (identical(_instance._pendingInit, started)) _instance._pendingInit = null;
    });
  }

  /// What [init] would change in the databases of [groups], without changing them: one [FluentMigrationPlan] per
  /// database with every schema change (typed, [FluentSchemaChange]), the issues it would report and whether data
  /// would be lost.
  ///
  /// Call it before [init] (in a debug screen, a test, a release check): the files are opened, the sync runs in a
  /// transaction that is rolled back, and the files are closed. A database that does not exist yet is planned in
  /// memory (every table created) and not created. The `onMigrate` code of steps runs only with [runCode] (it may do
  /// things outside the database a rollback cannot undo); its changes are missing from the plan otherwise. An account
  /// group ([FluentGroup.account]) gets one plan per account file that exists (accounts the registry knows), since each
  /// is migrated when it is opened.
  ///
  /// ```dart
  /// for (final FluentMigrationPlan plan in await FluentDb.planMigrations(groups)) {
  ///   debugPrint('$plan');
  ///   assert(!plan.losesData, 'This release would drop data of ${plan.database}');
  /// }
  /// ```
  static Future<List<FluentMigrationPlan>> planMigrations(Iterable<FluentGroup> groups, {FluentConfig? config, bool runCode = false}) =>
      _instance._serialized(() => _instance._planMigrations(groups, config ?? _lastFluentConfig, runCode: runCode));

  /// The id of the active account: the one calls without `account:` use for the tables of account groups
  /// ([FluentGroup.account]); `null` while nobody is signed in.
  static String? get account => _instance._activeAccount;

  /// The active account's id ([account]) each time it changes: after [signIn], [switchTo], [signOut] of the active
  /// account, the start account of [init], and `null` after [close].
  static Stream<String?> get accountChanges => _instance._accountChanges.stream;

  /// Signs [accountId] in and makes it the active account: its databases (one per account group) are opened, created
  /// the first time; the account active before stays open in the background. [meta] (JSON values, e.g. a role)
  /// replaces the stored meta when given. Ids are compared exactly (case-sensitive) and never logged.
  ///
  /// Account operations run one at a time, in call order. A first sign-in that fails (no disk space, a failing
  /// migration) leaves no file and no record behind, and the account active before stays active. Fails with
  /// [FluentErrorCode.invalidArgument] for an empty id or meta that is not JSON, [FluentErrorCode.accountBusy] while the
  /// account's data is being deleted, and [FluentErrorCode.invalidConfiguration] when `init` declared no account group.
  ///
  /// Signing in an account that is still sending the changes of an earlier sign-out (retired) takes that database back:
  /// its changes go on as this sign-in's. With [fresh] the account starts empty instead: that database is set aside and
  /// keeps sending its changes on its own (push only, the same `drainFor` from the same sign-out, `onDrained` with this
  /// id), then it is deleted; [removeAccount] drops it with the account. It fails with [FluentErrorCode.accountBusy]
  /// while a background worker syncs it, or when its files cannot be moved (another process holds them); nothing
  /// changes then. For an account that is not retired [fresh] changes nothing.
  ///
  /// ```dart
  /// await FluentDb.signIn(user.id, meta: {'role': 'admin'});
  /// await Order(total: 10).save(); // into this user's database
  /// ```
  static Future<void> signIn(String accountId, {Map<String, Object?>? meta, bool fresh = false}) => Future<void>.sync(() => _instance._signIn(accountId, meta, fresh: fresh));

  /// Makes the known account [accountId] active (opening its databases when closed). Nothing is closed or deleted: the
  /// account active before stays open in the background until it is idle. Fails with [FluentErrorCode.unknownAccount]
  /// for an id that never signed in (or was removed) and [FluentErrorCode.accountBusy] while it is being deleted.
  ///
  /// ```dart
  /// await FluentDb.switchTo('u42');
  /// ```
  static Future<void> switchTo(String accountId) => Future<void>.sync(() => _instance._switchTo(accountId));

  /// Signs [account] out (the active account when left out); calls made before finish first. Signing out the active
  /// account leaves nobody active; nobody signed in and no [account]: nothing happens (an `ignoredCall` issue).
  ///
  /// * [FluentAccountData.delete] (default): without unsent changes its files are deleted at once. With some, the
  ///   account is retired: its database stays open so auto sync sends them (push only; routes with
  ///   `afterSignOut: FluentAfterSignOut.drop` drop theirs), then it is deleted and `FluentSyncSetup.onDrained` is
  ///   called; after [FluentAccountsConfig.drainFor] it is deleted with what still waits (a warning). Signing the same
  ///   id in again meanwhile takes the database back.
  /// * [FluentAccountData.keep]: its databases close, its data stays for the next sign-in.
  /// * [FluentAccountData.deleteNow]: its files are deleted at once, unsent changes dropped.
  ///
  /// Files are deleted only after every connection closed; a crash in the middle, or a background worker syncing the
  /// account at that moment, leaves the deletion to the next start.
  ///
  /// ```dart
  /// await FluentDb.signOut(data: FluentAccountData.keep);
  /// ```
  static Future<void> signOut({String? account, FluentAccountData data = FluentAccountData.delete}) => Future<void>.sync(() => _instance._signOut(account, data));

  /// The known accounts, the most recently used first: id, meta, state (active / open / closed / retired / deleting)
  /// and times. Reads the library's registry file (`fluent_system.db`).
  static Future<List<FluentAccount>> accounts() => Future<List<FluentAccount>>.sync(_instance._accounts);

  /// The work of the known account [accountId] now ([FluentAccountStatus]): calls queued or running in its databases,
  /// changes not on the server yet (pending / sending / failed), listed sent and refused entries, its last sync, and
  /// whether it is signed out and still sending (draining). Counts in its open databases only (a closed account is not
  /// opened: its counts are 0). Fails with [FluentErrorCode.unknownAccount] for an id that never signed in (or was
  /// removed) and [FluentErrorCode.invalidConfiguration] when `init` declared no account group.
  ///
  /// ```dart
  /// final s = await FluentDb.accountStatus('u7');
  /// if (s.isBusy) showBadge('u7: ${s.unsent} to send, ${s.queued} queued');
  /// ```
  static Future<FluentAccountStatus> accountStatus(String accountId) => Future<FluentAccountStatus>.sync(() => _instance._accountStatus(accountId));

  /// The status of every known account ([accountStatus]), by id: the current map first, then a new one whenever a
  /// status changed. It counts again when a write ended on an account's database (once the database is idle, not after
  /// every write of a burst), on a switch, sign-in, sign-out, open, close or deletion, and after every auto sync run;
  /// nothing is counted while nobody listens. An account removed is left out of the next map.
  ///
  /// ```dart
  /// FluentDb.accountStatusChanges.listen((Map<String, FluentAccountStatus> all) {
  ///   for (final MapEntry(key: id, value: s) in all.entries) progressOf(id, s.sent, s.pending, s.failed);
  /// });
  /// ```
  static Stream<Map<String, FluentAccountStatus>> get accountStatusChanges => _instance._accountStatusStream();

  /// Deletes the account [accountId] now, signed in or not, retired or not: unsent changes are dropped (like
  /// `signOut(account: accountId, data: FluentAccountData.deleteNow)`).
  ///
  /// ```dart
  /// await FluentDb.removeAccount('old-user');
  /// ```
  static Future<void> removeAccount(String accountId) => signOut(account: accountId, data: FluentAccountData.deleteNow);

  /// Moves the data of the account [from] into the account [to] (both known, e.g. a guest's cart into the user who just
  /// signed in), then deletes [from] like [removeAccount]. Rows both accounts hold are settled by [onConflict]: the
  /// target's row is kept unless a rule of its model returns another one.
  ///
  /// Rows are the same in both accounts when their server key (`FluentTableConfig.serverKey`) matches, else their
  /// primary key, except a key the database makes (`AUTOINCREMENT`, the default `id`): equal values there are a
  /// coincidence, so those rows are added with the next free key and every reference to them (relations, link
  /// tables, event payloads) follows. Soft-deleted and expired rows move as they are. Moved rows count as unsent
  /// changes of [to] (its sync sends them to its server); unsent event entries of [from] are carried over with the same
  /// idempotency key; deletions [from] did not push yet are dropped.
  ///
  /// Each account group moves in one transaction of [to]'s database; [from] is deleted only after all of them
  /// committed, and a move repeated after a crash in between changes nothing in [to]. While it runs, calls into [from]
  /// fail with [FluentErrorCode.accountBusy]. When [from] was the active account, nobody is active afterwards.
  ///
  /// Fails with [FluentErrorCode.invalidArgument] for an empty id, `from == to` or a rule of a model that belongs to
  /// no account group; [FluentErrorCode.unknownAccount] for an id that never signed in; [FluentErrorCode.accountBusy]
  /// when either account is signed out and still sending (retired) or a background worker syncs [from] now. A failure
  /// leaves [from] as it was.
  ///
  /// ```dart
  /// await FluentDb.signIn('u42');
  /// final FluentMoveReport report = await FluentDb.moveAccount(
  ///   from: 'guest',
  ///   to: 'u42',
  ///   onConflict: FluentMoveConflicts()..on<CartItem>((moved, kept) => kept.copyWith(qty: kept.qty + moved.qty)),
  /// );
  /// ```
  static Future<FluentMoveReport> moveAccount({required String from, required String to, FluentMoveConflicts? onConflict}) =>
      Future<FluentMoveReport>.sync(() => _instance._moveAccount(from, to, onConflict));

  /// A handle bound to the account [accountId]: the same calls as these statics, each run in that account without
  /// switching (like passing `account: accountId`).
  ///
  /// ```dart
  /// final FluentAccountDb u7 = FluentDb.of('u7');
  /// await u7.save(Order(total: 5));
  /// final int n = await u7.count<Order>();
  /// ```
  static FluentAccountDb of(String accountId) => FluentAccountDb._(accountId);

  /// Whether the database [dbKey] is open (without [dbKey]: whether [init] has completed).
  static bool isOpen({FluentDbKey? dbKey}) {
    if (dbKey == null) return _instance._isInitialized;
    return _instance._groupedRegistry[dbKey.dbName]?.all.any((p) => p.dbOrNull?.isOpen ?? false) ?? false;
  }

  /// Closes every database (after `PRAGMA optimize`). Calls made before finish first. Later calls through `FluentDb`
  /// (which look the provider up) fail with [FluentConfigException] ([FluentErrorCode.notInitialized]); calls on a
  /// provider you still hold fail with [FluentCancelledException] ([FluentErrorCode.engineClosed]); both until [init]
  /// runs again.
  static Future<void> close() {
    if (_insideTask('close')) return Future<void>.value();
    // Calls waiting for a file another connection holds stop now (FluentCancelledException), before the close waits
    // for them: no wait outlives its database.
    FluentBusyWait.cancel();
    return _instance._serialized(_instance._closeAll).whenComplete(FluentBusyWait.closed).then((_) async {
      // Nobody is active until the next init (its start account) or signIn; the registry file closes too.
      _instance._knownLoaded = false;
      _instance._setActive(null);
      _instance._forgetPool();
      await FluentAccountRegistry.instance.closeFile();
    });
  }

  /// Closes the databases and opens them again with the groups and settings of the last [init] (or [configure]);
  /// [update] may change the groups (add a provider, another setting). Without an earlier [init] nothing happens
  /// (reported as an `ignoredCall` issue).
  ///
  /// ```dart
  /// await FluentDb.restart(update: (groups) => [for (final g in groups) g.copyWith(historyLimit: 20)]);
  /// ```
  static Future<void> restart({List<FluentGroup> Function(List<FluentGroup> groups)? update}) {
    if (_insideTask('restart')) return Future<void>.value();
    FluentBusyWait.cancel(); // waits for a busy file stop before the databases close (see close)
    return _instance._serialized(() => _instance._restart(update)).whenComplete(FluentBusyWait.closed).then((_) => _instance._accountOp(_instance._reopenAccounts));
  }

  /// Deletes every row of every table of [dbKey] (of all databases without it); the files, tables and schema stay.
  /// Watchers receive an empty result right away.
  ///
  /// It is a write like any other: calls made before it finish first, calls made after it see the empty tables.
  /// Inside [transaction] it runs in that transaction (a rollback keeps the rows; watchers hear of it after the
  /// commit); inside another task of the database (a callback) it skips that database (an `ignoredCall` issue).
  /// Throws [FluentConfigException] ([FluentErrorCode.databaseNotOpen]) when [dbKey] is not open, or ([FluentErrorCode.notInitialized]) when no database is open; a table that cannot be emptied (a restricting foreign key, a trigger) fails with a [FluentConstraintException] / [FluentQueryException], and nothing is reported as cleared.
  ///
  /// ```dart
  /// await FluentDb.clear(dbKey: AppDatabases.cache); // free the cache
  /// ```
  static Future<void> clear({FluentDbKey? dbKey}) async {
    if (dbKey != null && !_instance._groupedRegistry.containsKey(dbKey.dbName)) {
      throw _databaseNotOpen(dbKey.dbName, 'FluentDb:clear', what: 'Database "${dbKey.dbName}" is not open, so it cannot be cleared.');
    }
    if (dbKey == null && _instance._groupedRegistry.isEmpty) {
      throw FluentLog.raise(
        FluentConfigException(
          'No database is open, so nothing can be cleared.',
          code: FluentErrorCode.notInitialized,
          hint: 'Call FluentDb.init([...]) first (FluentDb.close() closes every database).',
        ),
        tag: 'FluentDb:clear',
      );
    }
    for (final String dbName in [if (dbKey != null) dbKey.dbName else ..._instance._groupedRegistry.keys]) {
      // Inside a transaction of this database: run in it (queued, the clear would wait for the transaction, and the
      // transaction for the clear). Its events follow the commit; a rollback keeps the rows.
      final FluentTransactionScope? open = FluentTransactionScope.of(dbName);
      if (open != null) {
        try {
          await open.serialized(() => FluentEngine().clearInTransaction(open, _instance._groupedRegistry[dbName]?.all ?? const <FluentProvider>[]));
        } on FluentException catch (e) {
          throw FluentLog.raise(e, tag: 'FluentDb:clear');
        }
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
      for (final FluentProvider<FluentStorable> provider in _instance._groupedRegistry[dbName]?.all ?? const <FluentProvider>[]) {
        FluentEngine().broadcastSystemAction(FluentDbAction.clearTable, provider);
      }
      FluentLog.info('All rows of database "$dbName" deleted.', tag: 'FluentDb:clear');
    }
  }

  /// Deletes the database file of [dbKey]; without it everything: every database file, every account (open, closed,
  /// signed out and still sending) with its secrets (except the app-wide `FluentSecrets.main`) and the account
  /// registry, so nobody is signed in afterwards. To sign one user out use [signOut] / [removeAccount].
  ///
  /// Watchers receive an empty result first; then the databases are closed and the files deleted. With [reopen]
  /// (default) the databases are opened again right away (deleted ones empty, with fresh tables), so the app can go
  /// on; otherwise the deleted databases stay closed (the others are reopened). Throws [FluentConfigException]
  /// ([FluentErrorCode.databaseNotOpen]) when [dbKey] (or, without it, any database) is not open.
  ///
  /// ```dart
  /// Future<void> eraseEverything() => FluentDb.deleteDatabases(); // "delete my data": nothing of anyone is left
  /// ```
  static Future<void> deleteDatabases({FluentDbKey? dbKey, bool reopen = true}) {
    if (_insideTask('deleteDatabases')) return Future<void>.value();
    FluentBusyWait.cancel(); // every database closes: waits for a busy file stop first (see close)
    Future<void> delete() => _instance._serialized(() => _instance._deleteDatabases(dbKey?.dbName, reopen: reopen));
    // Everything: the accounts go first, outside the lifecycle queue (closing one queues there itself).
    if (dbKey != null || !_instance._isInitialized || _instance._accountGroups.isEmpty) return delete().whenComplete(FluentBusyWait.closed);
    return _instance._deleteAllAccounts().then((_) => delete()).whenComplete(FluentBusyWait.closed);
  }

  /// Whether the caller runs inside a task or transaction of [dbName]: a queued [call] (a write of the whole database)
  /// would wait for it, and it for the call. The call is skipped for that database and reported (`ignoredCall`).
  static bool _heldByTask(String dbName, String call) {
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
  static bool _insideTask(String call) {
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

  /// Starts automatic sync in the app: opens the databases of [setup] (unless already open), then sends and fetches on
  /// its own — after local writes (each route's window), when the server can be reached again, when the app comes back
  /// to the foreground, every `pullEvery`, and on [FluentAutoSync.syncNow]. Event routes capture changes from the call
  /// on, so call it before the app writes (instead of [init]).
  ///
  /// While it runs in the foreground the app holds the claim to sync (renewed every `leaseRenewEvery`): a background
  /// worker ([runSync]) started meanwhile does nothing. Stopped by [FluentAutoSync.stop], [close], [restart] and
  /// [deleteDatabases]. Never throws for a sync failure: see [FluentAutoSync.status].
  ///
  /// ```dart
  /// final FluentAutoSync sync = await FluentDb.autoSync(syncSetup); // syncSetup: a top-level function
  /// ```
  static Future<FluentAutoSync> autoSync(FluentSyncSetup Function() setup) => FluentSyncEngine.startApp(setup);

  /// One sync in a background worker (e.g. the callback of a `workmanager` task): opens the databases of [setup] with
  /// nothing that deletes on its own (start-up clean-up, trash and archive purges, timers), syncs every route once
  /// within [budget] unless the app holds the claim (then it does nothing: `skipped: appActive`), and closes them.
  /// Deletions the server sends are kept for the app, which applies them on its next start. Runs that did something
  /// are reported to the app ([FluentAutoSync.backgroundRuns]). Never throws: failures are in the report.
  ///
  /// With accounts ([FluentSyncSetup.accountRoutes]) it syncs the shared routes, then every known account one after
  /// another within [budget]: the last active one, then signed-out ones still sending (push only), then the others.
  /// Each opens, syncs and closes again; an account whose files are missing or were never synced is skipped. The
  /// worker deletes nothing: a drained account is deleted by the app. The report adds up all of them.
  ///
  /// A file another connection holds while the worker opens it (the app, a second worker) also ends the run with
  /// `skipped: appActive`, logged at debug level only. There is no retry within the run: the next one is the worker's
  /// next period. When it was not the app that held the file (e.g. another process keeps it locked), every run skips
  /// until that lock goes away.
  ///
  /// ```dart
  /// @pragma('vm:entry-point')
  /// void callbackDispatcher() => Workmanager().executeTask((task, data) async {
  ///   final FluentSyncRunReport r = await FluentDb.runSync(syncSetup, budget: const Duration(seconds: 25));
  ///   return r.errors.isEmpty;
  /// });
  /// ```
  static Future<FluentSyncRunReport> runSync(FluentSyncSetup Function() setup, {Duration? budget}) => FluentSyncEngine.runWorker(setup, budget: budget);

  /// See [FluentSyncable.syncWithServer]; the provider of [T] must use `with FluentSyncable<T>` (otherwise nothing is
  /// done: an `ignoredCall` issue and a result with `isSuccess: false`).
  static Future<FluentSyncResult<T>> syncWithServer<T extends FluentStorable>({
    FluentSyncStrategy strategy = FluentSyncStrategy.full,
    Future<FluentPushResult<T>> Function(FluentSyncBatch<T> batch)? onPush,
    Future<FluentPullResult<T>> Function(FluentPullRequest request)? onPull,
    FluentFilter? where,
    int? batchSize = 500,
    FluentConflictPolicy<T> conflicts = const FluentConflictPolicy.keepLocal(),
    FluentRemoteDeleteBehavior remoteDeletes = FluentRemoteDeleteBehavior.auto,
    FluentRelationSyncMode? relationSync,
    int retries = 0,
    Duration retryDelay = const Duration(seconds: 1),
    FluentCancelToken? cancel,
    FluentDbKey? dbKey,
    String? account,
  }) async =>
      (await _syncable<T>(dbKey, account, 'syncWithServer'))?.syncWithServer(
        strategy: strategy,
        onPush: onPush,
        onPull: onPull,
        where: where,
        batchSize: batchSize,
        conflicts: conflicts,
        remoteDeletes: remoteDeletes,
        relationSync: relationSync,
        retries: retries,
        retryDelay: retryDelay,
        cancel: cancel,
      ) ??
      FluentSyncResult<T>(strategy: strategy, isSuccess: false, errorMessage: 'The provider of $T does not use FluentSyncable');

  /// See [FluentSyncable.watchSyncStatus]: the sync state of [T]'s table (an error event when [T] does not sync).
  static Stream<FluentSyncStatus> watchSyncStatus<T extends FluentStorable>({Duration coalesce = const Duration(milliseconds: 16), FluentDbKey? dbKey, String? account}) => _callStream(dbKey, account, (FluentProvider<T> provider) {
    if (provider is FluentSyncable) return (provider as FluentSyncable).watchSyncStatus(coalesce: coalesce);
    throw FluentLog.raise(
      FluentConfigException('watchSyncStatus<$T>: ${provider.runtimeType} does not sync.', code: FluentErrorCode.syncNotSupported, hint: 'Add `with FluentSyncable<$T>` to ${provider.runtimeType}.'),
      tag: 'FluentDb.watchSyncStatus',
    );
  });

  /// See [FluentSyncable.pendingChanges]: local changes of [T] waiting to be sent (0 when [T] does not sync).
  static Future<int> pendingChanges<T extends FluentStorable>({FluentFilter? where, FluentDbKey? dbKey, String? account}) async =>
      await (await _syncable<T>(dbKey, account, 'pendingChanges'))?.pendingChanges(where: where) ?? 0;

  static Future<FluentSyncable<T>?> _syncable<T extends FluentStorable>(FluentDbKey? dbKey, String? account, String operation) async {
    final FluentProvider<T> provider = await _call(dbKey, account, (FluentProvider<T> p) async => p);
    if (provider is FluentSyncable<T>) return provider;
    FluentLog.issue(
      FluentIssueKind.ignoredCall,
      '$operation<$T>: ${provider.runtimeType} does not sync, nothing was done.',
      tag: 'FluentDb:$operation',
      hint: 'Add the mixin: class ${provider.runtimeType} extends FluentProvider<$T> with FluentSyncable<$T> { ... }',
    );
    return null;
  }

  /// See [FluentWatchRemote.watchRemote].
  static Stream<FluentRemoteEvent<T>> watchRemote<T extends FluentStorable>({
    Future<FluentRemoteResponse<T>> Function()? fetch,
    Future<FluentRemoteResponse<T>> Function(FluentRemoteRequest request)? fetchPage,
    FluentFilter? where,
    String? orderBy,
    int? limit,
    FluentRemoteStore store = FluentRemoteStore.merge,
    FluentRemoteSource source = FluentRemoteSource.cacheThenRemote,
    Duration? maxAge,
    int retries = 0,
    Duration retryDelay = const Duration(milliseconds: 500),
    Set<int> clearCacheOn = const {},
    bool keepWatching = true,
    bool includeExpired = true,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    FluentRelationSyncMode? relationSync,
    ExecutionPolicy policy = const ExecutionPolicy(),
    FluentDbKey? dbKey,
    String? account,
  }) => _callStream(
    dbKey,
    account,
    (FluentProvider<T> p) => p.watchRemote(
      fetch: fetch,
      fetchPage: fetchPage,
      where: where,
      orderBy: orderBy,
      limit: limit,
      store: store,
      source: source,
      maxAge: maxAge,
      retries: retries,
      retryDelay: retryDelay,
      clearCacheOn: clearCacheOn,
      keepWatching: keepWatching,
      includeExpired: includeExpired,
      relations: relations,
      maxDepth: maxDepth,
      relationSync: relationSync,
      policy: policy,
    ),
  );

  /// A snapshot of the task engine: queue length, running tasks, waiting times, and how many reads / saves the
  /// scheduler collapsed, merged or batched. Useful for tuning and in tests.
  static FluentEngineStats engineStats() => FluentEngine().stats;

  /// Runs [action] atomically: every `FluentDb` / provider call inside it uses one SQLite transaction.
  ///
  /// If [action] throws, all its writes are rolled back and the error is rethrown. Each call inside is atomic on its
  /// own too (a savepoint): a failed call that [action] catches leaves no half-written rows, and the transaction goes
  /// on. Change events of the writes are published after the commit (none on rollback). The transaction waits for
  /// running operations of the database and holds its write slot; calls inside it run immediately. A nested
  /// [transaction] joins the open one in a savepoint: when it throws, only its own writes are rolled back and the
  /// error reaches the caller, so the outer transaction can catch it and go on. Code started inside but running after the end (timers, listeners, unawaited
  /// futures) runs outside it, as ordinary calls.
  ///
  /// Do not await a call made outside the transaction (it is queued behind it): the watchdog
  /// (`FluentConfig.transactionWatchdog`) warns and moves waiting reads into the transaction; writes keep waiting.
  ///
  /// [dbKey] selects the database group; it may be omitted when only one group is open (otherwise a
  /// [FluentArgumentException]). A transaction covers one database file.
  ///
  /// ```dart
  /// await FluentDb.transaction(() async {
  ///   await FluentDb.save<Order>(order);
  ///   await FluentDb.updateById<Stock>(order.stockId, {'reserved': order.quantity});
  /// });
  /// ```
  static Future<R> transaction<R>(Future<R> Function() action, {FluentDbKey? dbKey, String? account}) => Future.sync(() async {
    // With account groups and no dbKey, the transaction runs in the account's database ([account], else the active
    // account's; the only account group); it is opened first when closed.
    if (dbKey == null && (account != null || _instance._activeAccount != null) && _instance._accountGroups.length == 1) {
      final FluentAccountGroup group = _instance._accountGroups.values.single;
      final String name = _instance._accountDbName(group, account, 'transaction');
      if (!_instance._groupedRegistry.containsKey(name)) {
        await FluentDbInternals.openAccount(account ?? _instance._activeAccount!, group: group.name);
        _instance._applyAccountPriority();
      }
      return _transactionOn(_transactionDbName(FluentDbKey(name)), action);
    }
    return _transactionOn(_transactionDbName(dbKey), action);
  });

  /// [transaction] on the database group [dbName].
  static Future<R> _transactionOn<R>(String dbName, Future<R> Function() action) async {
    final FluentTransactionScope? open = FluentTransactionScope.of(dbName);
    if (open != null) return open.serialized(() => open.savepoint(action)); // in call order with the other calls of the transaction

    final Database database = _instance._groupedRegistry[dbName]!.all.first.db;
    FluentTransactionScope? scope;
    final Object? result;
    try {
      result = await FluentEngine().dispatch(
        FluentTask(
          action: FluentDbAction.transaction,
          table: '',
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
  static String _transactionDbName(FluentDbKey? dbKey) {
    final Iterable<String> open = _instance._groupedRegistry.entries.where((e) => e.value.all.isNotEmpty).map((e) => e.key);
    final String? name = dbKey?.dbName ?? (open.length == 1 ? open.single : null);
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

  /// The measured query costs (slowest first), of one database ([dbKey]) and / or one [table], or of everything.
  ///
  /// The library learns how long each query shape takes (and how many rows it returns) from real runs and keeps it
  /// in each database, so it is known right after a restart. Print it while optimizing: `debugPrint('${FluentDb.queryStats()}')`.
  static FluentQueryStats queryStats({FluentDbKey? dbKey, String? table}) => FluentQueryStats(FluentTableStatsTracker().costs(db: dbKey?.dbName, table: table));

  /// Forgets the measured query costs of [dbKey] / [table] (everything without them), e.g. after adding an index, so
  /// the hints and the scheduler start from fresh measurements.
  static void forgetQueryStats({FluentDbKey? dbKey, String? table}) => FluentTableStatsTracker().forget(db: dbKey?.dbName, table: table);

  /// Deletes rows that reference a missing row (dangling references) in [dbKey] (in every database without it).
  ///
  /// Rarely needed: with foreign keys on (the default) SQLite never leaves any; the start-up maintenance cleans them
  /// when foreign keys are off or a check found some.
  static Future<void> cleanOrphans({FluentDbKey? dbKey}) async {
    if (dbKey != null && !_instance._groupedRegistry.containsKey(dbKey.dbName)) throw _databaseNotOpen(dbKey.dbName, 'FluentDb:cleanOrphans');
    for (final MapEntry<String, _FluentProviderIndex> entry in List.of(_instance._groupedRegistry.entries)) {
      if (dbKey != null && entry.key != dbKey.dbName) continue;
      await _instance._cleanOrphans(entry.key, entry.value.all);
    }
  }

  /// What the library found and did in this run: hints grouped by impact (important / medium / small, plus those
  /// derived from the queries measured in earlier runs), automatic changes, warnings and errors nobody received —
  /// each with how to fix it. Muted keys are left out. Print it while optimizing: `debugPrint('${FluentDb.report()}')`.
  static FluentReport report() => FluentAnalyzer().report();

  /// Configures logging; every argument is optional and `null` keeps the current value.
  ///
  /// * [level] — the lowest level shown. Default: [FluentLogLevel.info] in debug / profile builds,
  ///   [FluentLogLevel.warning] in release builds. Use [FluentLogLevel.sql] to see every statement.
  /// * [onRecord] — receives every shown record; issues arrive at the level of their type (`hint`, `autoFix`,
  ///   `warning`, `error`) with `issue` set. To route issues by type use [onIssue].
  /// * [console] — print to the console with `debugPrint` (default `true`).
  /// * [colors] — ANSI colors (default: on for desktop terminals, off on Android / iOS whose consoles print the codes).
  /// * [showSqlArguments] — show SQL arguments and database paths in logs and error texts (default `false`: they
  ///   may contain user data).
  /// * [enabled] — the master switch: `false` silences the log (issues are still published on [onIssue]).
  /// * [mute] — issue keys to drop everywhere (log, [onIssue], [report]); an entry ending in `*` mutes a prefix:
  ///   `{'unordered:*', 'missingIndex:app:logs:*'}`. Every printed issue shows its key. Mute what does not apply to
  ///   your app — the library cannot know everything.
  /// * [removeOnRecord] — `true` removes the [onRecord] sink set earlier (`onRecord: null` keeps it, like every other
  ///   `null`); an [onRecord] given in the same call is set after the removal.
  ///
  /// ```dart
  /// FluentDb.setupLogging(
  ///   level: kDebugMode ? FluentLogLevel.debug : FluentLogLevel.warning,
  ///   onRecord: (r) {
  ///     if (r.level == FluentLogLevel.error) FirebaseCrashlytics.instance.recordError(r.error ?? r.message, r.stackTrace);
  ///   },
  /// );
  /// ```
  static void setupLogging({
    FluentLogLevel? level,
    void Function(FluentLogRecord record)? onRecord,
    bool? console,
    bool? colors,
    bool? showSqlArguments,
    bool? enabled,
    Set<String>? mute,
    bool removeOnRecord = false,
  }) => FluentLog.configure(
    level: level,
    onRecord: onRecord,
    console: console,
    colors: colors,
    showSqlArguments: showSqlArguments,
    enabled: enabled,
    mute: mute,
    removeOnRecord: removeOnRecord,
  );

  /// The global settings in use (`init(config:)`, or the last [configure]).
  static FluentConfig get config => FluentEngine().config;

  /// Replaces the global settings while the app runs, e.g. less maintenance in battery saver:
  /// `FluentDb.configure(const FluentConfig(optimizeInterval: null, trashPurgeInterval: null))`.
  ///
  /// Settings read at `init` (`indexReferences`, `autoRelations`, `fullText`, `readConnections`) take effect on the
  /// next start ([restart]);
  /// the others (mapping, watchdogs, retention, default policy, maintenance intervals) right away.
  ///
  /// An interval that cannot work (zero or negative: `trashPurgeInterval`, `optimizeInterval`, the watchdogs) is
  /// replaced by its default, with a `configFallback` warning.
  static void configure(FluentConfig config) {
    _configEpoch++;
    final FluentConfig safe = _checkedConfig(config);
    _lastFluentConfig = safe;
    FluentEngine().applyConfig(safe);
    _instance._restartTimers(safe);
    // A running init (or restart) ends with the timers of the config it started with: afterwards the timers follow the
    // latest stored config again, so the stored settings and the timers always agree.
    unawaited(_instance._serialized(() async => _instance._restartTimers(_lastFluentConfig), counts: false).catchError((Object _) {}));
  }

  /// [config] with every interval that cannot work replaced by its default (a `configFallback` warning each).
  static FluentConfig _checkedConfig(FluentConfig config) => config.withSafeIntervals(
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

  /// Merges the write-ahead log of [dbKey] (the only open database without it) into the database file and empties
  /// it (`PRAGMA wal_checkpoint(TRUNCATE)` on the main connection). Queued like a write: it runs after every earlier
  /// call and nothing later overtakes it.
  ///
  /// Returns `true` when the whole log was merged, `false` when a reader of another connection held it back (call it
  /// again when the reads are done). A database without a log (not WAL, in memory) returns `true` and changes nothing.
  /// Not allowed inside [transaction] or a running task (a [FluentArgumentException]).
  ///
  /// Needed before you copy the `.db` file yourself: with WAL the newest rows are in the `-wal` file, and a copy of the
  /// `.db` file alone misses them. [backup] does both steps.
  ///
  /// ```dart
  /// final bool complete = await FluentDb.checkpoint(dbKey: AppDb.main);
  /// ```
  static Future<bool> checkpoint({FluentDbKey? dbKey}) => _FluentDbBackup._checkpoint(dbKey);

  /// Writes a copy of the database of [dbKey] (the only open database without it) to the file [to]: pauses the queue
  /// ([pauseQueue]), checkpoints the log ([checkpoint]), lets SQLite write the copy (`VACUUM INTO`: compact, with every
  /// committed row, and it opens read-only on every platform) and resumes the queue, also when something fails. The
  /// copy is written under another name first, so a failed backup never leaves a half-written [to].
  /// Throws a [FluentArgumentException] for an in-memory database, for [to] equal to the database file and when called
  /// inside [transaction] or a running task, and a [FileSystemException] when the copy cannot be written.
  ///
  /// **Restore:** close the database ([close]), delete it with [deleteDatabases] (this also removes the `-wal` and
  /// `-shm` files; a stale `-wal` next to a restored `.db` file corrupts it), write the backup file to the database
  /// path and [init] again. Never copy a backup over a file that is open.
  ///
  /// **Known limits:** backs up one database file, not all account data; restore is a manual recipe. SQLite before
  /// 3.27 (Android 10 and older) has no `VACUUM INTO`: the file itself is copied there, which assumes no other writer
  /// (another isolate, background worker or process) during the copy, misses the newest rows when the checkpoint was
  /// held back by a reader, and drops SQLite's file locks until the next statement.
  ///
  /// ```dart
  /// await FluentDb.backup(join(backupDir, 'app.db'), dbKey: AppDb.main);
  /// ```
  static Future<void> backup(String to, {FluentDbKey? dbKey}) => _FluentDbBackup._backup(to, dbKey);

  /// Pauses the task queue of [dbKey] (of every database without it): completes when the running tasks have
  /// finished; later calls wait until [resumeQueue]. Use it before copying the database file (backups).
  ///
  /// **Note:** so the app never hangs, the queue resumes by itself (with a warning) after
  /// [FluentConfig.pauseWatchdog]. With WAL (the default) a pause alone is not enough for a file copy: the newest rows
  /// are in the `-wal` file and the copy of the `.db` file is empty or stale. Use [backup], which pauses, checkpoints,
  /// copies and resumes. ([checkpoint] is queued, so it waits while the queue is paused.)
  ///
  /// **Example:**
  /// ```dart
  /// await FluentDb.backup(backupPath, dbKey: myDbKey); // pause, checkpoint, copy, resume
  /// ```
  static Future<void> pauseQueue({FluentDbKey? dbKey}) async => await FluentEngine().pauseQueue(dbName: dbKey?.dbName);

  /// Resumes the task queue paused by [pauseQueue]; the waiting calls run. Call it in a `finally` block.
  ///
  /// **Example:**
  /// ```dart
  /// await FluentDb.pauseQueue();
  /// try {
  ///   await executeCriticalMaintenance();
  /// } finally {
  ///   // Ensure the pipeline is unblocked even if maintenance throws an error
  ///   FluentDb.resumeQueue();
  /// }
  /// ```
  static void resumeQueue({FluentDbKey? dbKey}) => FluentEngine().resumeQueue(dbName: dbKey?.dbName);
}
