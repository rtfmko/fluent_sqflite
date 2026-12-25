// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../fluent_db.dart';

/// Which account databases stay open and what each holds: the open limit, the idle close, read pools and page cache by
/// account and app state.
///
/// Responsibilities:
/// * the settings ([_configurePool]): `maxOpen` and `closeIdleAfter`, clamped with a `configFallback` warning;
/// * the idle close ([_scheduleIdleCheck], [_closeIdle]): an open account that is not active is closed when it was idle
///   for `closeIdleAfter`, or at once when more accounts are open than `maxOpen` (or than the connection budget allows);
///   a busy account (calls, unsent changes, watches) is never closed;
/// * read pools ([_applyReaders]): only the active account's databases and the shared databases have one, and only
///   while the app is in the foreground; after a resume or a switch they open in the background (reads run on the main
///   connection meanwhile);
/// * the page cache ([_applyCacheSizes]): inactive accounts run with a small one;
/// * the app's lifecycle and memory warnings ([_FluentDbAppObserver]).
extension _FluentDbAccountPool on FluentSpace {
  static const String _tag = 'FluentAccounts:pool';

  /// The most connections the library keeps open at once, its reserve (the account registry) included, with the usual
  /// `maxOpen`. A `maxOpen` above [FluentAccountsConfig.maxOpenLimit] raises it by as much ([_connectionLimit]), so the
  /// asked accounts can really stay open.
  static const int connectionBudget = 32;

  /// The page cache of an inactive account's database (KiB).
  static const int smallCacheKib = 256;

  /// How long an account with unsent changes stays open before it is looked at again.
  static const Duration unsentRecheck = Duration(minutes: 1);

  /// Takes the pool settings of `init` and starts following the app's lifecycle. Large values are used as given, with a
  /// `costlySetting` warning; only values that cannot work (`maxOpen` below 1) are replaced.
  void _configurePool(FluentAccountsConfig config) {
    _maxOpen = math.max(1, config.maxOpen);
    if (_maxOpen != config.maxOpen) {
      FluentLog.issue(
        FluentIssueKind.configFallback,
        'FluentAccountsConfig(maxOpen: ${config.maxOpen}) is out of range; $_maxOpen is used.',
        tag: _tag,
        hint: 'Use 1 or more: the active account is always open.',
      );
    }
    if (_maxOpen > FluentAccountsConfig.maxOpenLimit) {
      FluentLog.issue(
        FluentIssueKind.costlySetting,
        'FluentAccountsConfig(maxOpen: $_maxOpen) keeps more than ${FluentAccountsConfig.maxOpenLimit} accounts open.',
        subject: 'maxOpen',
        tag: _tag,
        hint: 'Every open account costs a connection, its page cache and file handles. A closed one opens again fast on its next call.',
      );
    }
    final Duration? idle = config.closeIdleAfter;
    _closeIdleAfter = idle == null || idle <= Duration.zero ? Duration.zero : idle;
    if (_closeIdleAfter > FluentAccountsConfig.closeIdleLimit) {
      FluentLog.issue(
        FluentIssueKind.costlySetting,
        'FluentAccountsConfig(closeIdleAfter: $idle) is longer than ${FluentAccountsConfig.closeIdleLimit.inMinutes} min.',
        subject: 'closeIdleAfter',
        tag: _tag,
        hint: 'An idle account opens again fast on its next call; keeping it open longer only holds memory.',
      );
    }
    if (!FluentLifecycleHooks.workerMode) FluentEngine().onDatabaseIdle = FluentSpace._databaseIdle;
    _FluentDbAppObserver.start();
  }

  /// The accounts with an open database.
  Set<String> _openAccounts() => {
    for (final String name in _accountDbs)
      if (FluentOutboxCore.accountsByDb[name] case final String id) id,
  };

  /// The connections open now: one main connection and the read pool of every open database of every space, plus the
  /// reserve.
  int _connectionCount() {
    int n = 1;
    for (final FluentSpace space in FluentSpace._all) {
      for (final String name in space._groupedRegistry.keys) {
        n += 1 + FluentEngine().readConnectionCount(name);
      }
    }
    return n;
  }

  /// [connectionBudget], raised for a `maxOpen` above the usual range.
  int get _connectionLimit => connectionBudget + math.max(0, _maxOpen - FluentAccountsConfig.maxOpenLimit);

  /// Whether more accounts are open than [FluentSpace._maxOpen], or more connections than [_connectionLimit].
  bool _overLimit() => _openAccounts().length > _maxOpen || _connectionCount() > _connectionLimit;

  /// Whether the pool manages accounts in this run (account groups, not a background worker, initialized).
  bool get _poolActive => _accountGroups.isNotEmpty && !FluentLifecycleHooks.workerMode && _isInitialized;

  /// The engine reports [dbName] idle: its account may close later, counted from now when the app [used] it (the
  /// library's own calls, e.g. auto sync renewing its claim, are no use). After a write its status changed.
  void _onDatabaseIdle(String dbName, bool wrote, bool used) {
    final String? owner = FluentOutboxCore.accountsByDb[dbName];
    if (owner == null || !_accountDbs.contains(dbName)) return;
    if (wrote) _statusChanged(FluentAccountIds.publicId(owner)); // reads (the status counts too) change no count
    if (used) _lastUsed[owner] = FluentClock.millis;
    if (owner != _activeAccount) _scheduleIdleCheck();
  }

  /// A watch started ([delta] 1) or stopped (-1) reading [dbName]; the last one to stop lets its account close later.
  void _countWatch(String dbName, int delta) {
    final int n = (_watchedDbs[dbName] ?? 0) + delta;
    if (n > 0) {
      _watchedDbs[dbName] = n;
      return;
    }
    _watchedDbs.remove(dbName);
    final String? owner = FluentOutboxCore.accountsByDb[dbName];
    if (owner == null) return;
    _lastUsed[owner] = FluentClock.millis;
    if (owner != _activeAccount) _scheduleIdleCheck();
  }

  /// Whether every open database of [accountId] has nothing queued or running and no watch on it. A database being
  /// opened or closed is not idle: the engine does not take its calls yet (or any more), so its unsent count would
  /// fail; the end of the open arms the next check ([_FluentDbAccounts._onDatabaseOpened]).
  bool _accountIdle(String accountId) {
    for (final FluentAccountGroup g in _accountGroups.values) {
      final String name = g.dbNameOf(accountId);
      if (_openingDbs.contains(name) || _closingDbs.contains(name)) return false;
      if (!_groupedRegistry.containsKey(name)) continue;
      if (!FluentEngine().isDatabaseIdle(name) || (_watchedDbs[name] ?? 0) > 0) return false;
    }
    return true;
  }

  /// Whether [accountId] may be closed by the pool at all: open, not active, not draining or moving.
  bool _closable(String accountId) => accountId != _activeAccount && !_retiredAccounts.containsKey(accountId) && !_movingAccounts.contains(accountId);

  /// Arms the alarm of the next idle check: the earliest time an idle account may close (now when over the limit).
  /// Busy accounts are left out: they arm it again when they become idle.
  void _scheduleIdleCheck() {
    if (!_poolActive) return;
    final int now = FluentClock.millis;
    final bool over = _overLimit();
    int? due;
    for (final String id in _openAccounts()) {
      if (!_closable(id) || !_accountIdle(id)) continue;
      int at = over ? now : (_lastUsed[id] ?? now) + _closeIdleAfter.inMilliseconds;
      final int? recheck = _recheckAt[id];
      if (recheck != null && recheck > at) at = recheck;
      if (due == null || at < due) due = at;
    }
    if (over && due == null) _reportOverLimit();
    final FluentClockAlarm? armed = _idleAlarm;
    if (due == null) {
      armed?.cancel();
      _idleAlarm = null;
      return;
    }
    if (armed != null && !armed.isDone && armed.due <= due) return;
    armed?.cancel();
    _idleAlarm = FluentClockAlarm(due, () {
      _idleAlarm = null;
      _accountOp(_closeIdle).catchError((Object e, StackTrace st) => FluentLog.report(e, stackTrace: st, tag: _tag));
    }, tag: _tag);
  }

  /// Closes the accounts whose time is up, the one used longest ago first: idle for `closeIdleAfter`, or any idle one
  /// while over the limit, or every idle one under [memoryPressure]. Runs inside an account operation.
  Future<void> _closeIdle({bool memoryPressure = false}) async {
    if (!_poolActive) return;
    final List<String> candidates = [for (final String id in _openAccounts()) if (_closable(id)) id]
      ..sort((a, b) => (_lastUsed[a] ?? 0).compareTo(_lastUsed[b] ?? 0));
    for (final String id in candidates) {
      final int now = FluentClock.millis;
      final bool over = _overLimit();
      final bool due = memoryPressure || over || now >= (_lastUsed[id] ?? now) + _closeIdleAfter.inMilliseconds;
      if (!due || (!memoryPressure && (_recheckAt[id] ?? 0) > now) || !_accountIdle(id) || !_closable(id)) continue;
      try {
        // Unsent changes keep it open: the sync engine sends them from the open database (not those of an account signed
        // out with its data kept).
        if (!_signedOutKept.contains(id) && await _unsentOf(id) > 0) {
          _recheckAt[id] = FluentClock.millis + unsentRecheck.inMilliseconds;
          continue;
        }
      } catch (e, st) {
        FluentLog.report(e, stackTrace: st, tag: _tag);
        _recheckAt[id] = FluentClock.millis + unsentRecheck.inMilliseconds; // not again at once
        continue;
      }
      if (!_accountIdle(id) || !_closable(id)) continue; // a call or a switch came meanwhile
      await FluentDbInternals.closeAccount(space: this, id);
      _lastUsed.remove(id);
      _recheckAt.remove(id);
      FluentLog.debug(
        '${FluentAccountIds.label(id)} closed (${memoryPressure ? 'memory warning' : over ? 'over the open limit' : 'idle'}).',
        tag: _tag,
        context: {'open': _openAccounts().length, 'connections': _connectionCount()},
      );
    }
    if (_overLimit()) _reportOverLimit(); // the others are busy (calls, unsent changes, watches)
    _scheduleIdleCheck();
  }

  /// The `accountsOverLimit` warning (once per run).
  void _reportOverLimit() => FluentLog.issue(
    FluentIssueKind.accountsOverLimit,
    '${_openAccounts().length} accounts are open (maxOpen: $_maxOpen, ${_connectionCount()} of $_connectionLimit connections) and none of the others can close now.',
    tag: _tag,
    hint: 'Each closes when it becomes idle (no calls, unsent changes or watches). Cancel watches of accounts no longer shown, or raise FluentAccountsConfig(maxOpen: ...).',
  );

  /// Whether [name] should have a read pool now: the app is in the foreground, and it is a shared database or one of
  /// the active account.
  bool _wantsReaders(String name) {
    if (_appInBackground || FluentLifecycleHooks.workerMode) return false;
    final String? owner = FluentOutboxCore.accountsByDb[name];
    return owner == null || owner == _activeAccount;
  }

  /// Closes the read pools no database should have now and opens the missing ones in the background.
  void _applyReaders() {
    if (!_isInitialized) return;
    List.of(_groupedRegistry.keys).forEach(_applyReadersOf);
  }

  /// [_applyReaders] for one database. A change already running for it is let finish; it looks again afterwards.
  void _applyReadersOf(String name) {
    if (!_groupedRegistry.containsKey(name) || _closingDbs.contains(name)) return;
    final bool want = _wantsReaders(name);
    if (!want) _readerGeneration[name] = (_readerGeneration[name] ?? 0) + 1; // a warm-up in flight closes what it opened
    if (_readerJobs.containsKey(name)) return;
    final int have = FluentEngine().readConnectionCount(name);
    if (!want && have > 0) {
      _readerJob(name, () => FluentEngine().detachReaders(name));
    } else if (want && have == 0 && !_noReaders.contains(name)) {
      _readerJob(name, () => _warmReaders(name));
    }
  }

  /// Runs [job] (a read pool change of [name]) in the background; [_stopWarmUps] waits for it. Afterwards the pool is
  /// checked again (the account or the app state may have changed while it ran).
  void _readerJob(String name, Future<void> Function() job) {
    late final Future<void> running;
    running = Future<void>(job).catchError((Object e, StackTrace st) => FluentLog.report(e, stackTrace: st, tag: _tag)).whenComplete(() {
      if (!identical(_readerJobs[name], running)) return;
      _readerJobs.remove(name);
      _applyReadersOf(name);
    });
    _readerJobs[name] = running;
  }

  /// Opens the read pool of [name] in the background (reads use the main connection meanwhile); one that is no longer
  /// wanted when it is ready (a switch, the app went to the background, closed) is closed again.
  Future<void> _warmReaders(String name) async {
    final int generation = _readerGeneration[name] = (_readerGeneration[name] ?? 0) + 1;
    try {
      final FluentGroup? group = _lastConfig?.where((g) => g.dbKey.dbName == name).firstOrNull;
      final Database? main = _groupedRegistry[name]?.all.map((p) => p.dbOrNull).whereType<Database>().firstOrNull;
      if (group == null || main == null || !main.isOpen || _closingDbs.contains(name)) return;
      final List<Database> readers = await _openReadConnections(group, _lastFluentConfig);
      if (readers.isEmpty) {
        _noReaders.add(name); // none configured, in memory, no WAL or failed (reported once): not tried again
        return;
      }
      final bool stale = generation != _readerGeneration[name] || !_groupedRegistry.containsKey(name) || !_wantsReaders(name) || FluentEngine().readConnectionCount(name) > 0;
      if (stale) {
        for (final Database r in readers) {
          await r.close();
        }
        return;
      }
      FluentEngine().attachReaders(name, readers);
    } on FluentCancelledException {
      // closing: nothing to keep, nothing to remember
    } catch (e, st) {
      FluentLog.report(e, stackTrace: st, tag: _tag);
    }
  }

  /// Stops the read pool warm-ups of [only] (all when `null`) and waits for them: a close must not leave a connection
  /// opening on a file it is about to release (Windows cannot delete an open file).
  Future<void> _stopWarmUps({String? only}) async {
    final List<String> names = only != null ? [only] : List.of(_readerJobs.keys);
    for (final String name in names) {
      _readerGeneration[name] = (_readerGeneration[name] ?? 0) + 1;
    }
    await Future.wait([for (final String name in names) if (_readerJobs[name] case final Future<void> f) f]);
  }

  /// Gives inactive accounts' databases a small page cache and the active account's its configured one.
  void _applyCacheSizes() {
    if (FluentLifecycleHooks.workerMode) return;
    for (final String name in List.of(_accountDbs)) {
      final bool small = FluentOutboxCore.accountsByDb[name] != _activeAccount;
      if (small == _smallCache.contains(name)) continue;
      final Database? main = _groupedRegistry[name]?.all.map((p) => p.dbOrNull).whereType<Database>().firstOrNull;
      if (main == null || !main.isOpen) continue;
      if (small) {
        _smallCache.add(name);
      } else {
        _smallCache.remove(name);
      }
      final int size = small ? -smallCacheKib : (FluentEngine().dbConfig(name)?.cacheSize ?? FluentCacheSize.defaultSize).rawValue;
      main.rawQuery('PRAGMA cache_size = $size').then<void>(
        (_) {},
        onError: (Object e) => FluentLog.debug('The page cache of "$name" was not changed: $e', tag: _tag),
      );
    }
  }

  /// Takes the app's state as it is now: an app started in the background reports no change, and it gets no read pools
  /// until it comes to the foreground.
  void _readAppState() {
    try {
      final AppLifecycleState? state = WidgetsBinding.instance.lifecycleState;
      if (state != null) _appInBackground = _isBackground(state);
    } catch (_) {
      // no Flutter binding
    }
  }

  static bool _isBackground(AppLifecycleState state) => state == AppLifecycleState.paused || state == AppLifecycleState.hidden || state == AppLifecycleState.detached;

  /// The app went to the background (no read pools) or came back (they open again in the background).
  void _onAppLifecycle(AppLifecycleState state) {
    final bool background = _isBackground(state);
    if (background == _appInBackground) return;
    _appInBackground = background;
    _applyReaders();
  }

  /// The system is short of memory: every idle account that is not active closes now.
  Future<void> _onMemoryPressure() async {
    if (!_poolActive) return;
    await _accountOp(() => _closeIdle(memoryPressure: true));
  }

  /// Forgets the pool state of a run (`close`).
  void _forgetPool() {
    _idleAlarm?.cancel();
    _idleAlarm = null;
    _lastUsed.clear();
    _recheckAt.clear();
    _smallCache.clear();
    _noReaders.clear();
  }
}

/// Forwards the app's lifecycle and memory warnings to every space (one observer for the process).
class _FluentDbAppObserver with WidgetsBindingObserver {
  static _FluentDbAppObserver? _instance;

  /// Registers the observer once; without a Flutter binding nothing is observed.
  static void start() {
    if (_instance != null) return;
    try {
      final _FluentDbAppObserver observer = _FluentDbAppObserver();
      WidgetsBinding.instance.addObserver(observer);
      _instance = observer;
    } catch (_) {
      FluentLog.debug('No Flutter binding: read pools do not follow the app lifecycle', tag: 'FluentAccounts:pool');
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => FluentDbInternals.appLifecycle(state);

  @override
  void didHaveMemoryPressure() => unawaited(FluentDbInternals.memoryPressure().catchError((Object e, StackTrace st) => FluentLog.report(e, stackTrace: st, tag: 'FluentAccounts:pool')));
}
