// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of 'fluent_sync_engine.dart';

// Owns the loads of state routes outside a run: how old the rows may get (`refreshAfter`), `refresh`, and the
// server-first reads and writes of online-only tables.

/// A watched table is never loaded again sooner than this after its last load, whatever `refreshAfter` says.
const Duration _minRefresh = Duration(seconds: 1);

extension _FluentSyncEngineLoads on FluentSyncEngine {
  /// The state route that loads the table of [provider], if any.
  _Route? _loaderOf(FluentProvider provider) {
    for (final _Route r in _routes) {
      if (identical(r.provider, provider) && !r.gone && r.route is FluentStateRoute && (r.route as FluentStateRoute).pulls) return r;
    }
    return null;
  }

  /// How old the rows of [r] may get: the shortest time of its route and its open watches; `null` without one.
  Duration? _afterOf(_Route r) {
    final Type model = r.route.modelType;
    final FluentRoute route = r.route;
    final Duration? own = _refreshAfter.containsKey(model) ? _refreshAfter[model] : (route is FluentStateRoute ? route.refreshAfter : null);
    final Duration? watched = runner == FluentSyncRunner.app ? FluentLoadWatch.shortest(r.provider) : null;
    return own == null || (watched != null && watched < own) ? watched : own;
  }

  FluentTableMode _modeOf(_Route r) => _modes[r.route.modelType] ?? (r.route as FluentStateRoute).mode;

  /// Whether nothing is loaded for [r]: its account signed out, or its database closes.
  static bool _closed(_Route r) => r.gone || FluentSyncEngine._retired(r) || FluentSyncEngine._silent(r);

  /// When the rows of [r] get older than [after] (epoch ms); 0 when they are now: never loaded, too old, or loaded "later
  /// than now" (the clock went back since).
  static Future<int> _staleAt(_Route r, Duration after) async {
    final int? loaded = (await r.provider.pullState()).loadedAt?.millisecondsSinceEpoch;
    final int now = FluentClock.millis;
    if (loaded == null || loaded > now) return 0;
    final int at = loaded + after.inMilliseconds;
    return at <= now ? 0 : at;
  }

  /// Whether a run loads [r] now. With `refreshAfter`: when the app asked for it, or the rows are too old and a trigger or
  /// a watch wants them. Without: by `pullMinInterval` and `pullEvery`.
  Future<bool> _loadDue(_Route r, {required bool force}) async {
    final FluentRoute route = r.route;
    if (route is! FluentStateRoute || !route.pulls || _closed(r)) return false;
    final Duration? after = _afterOf(r);
    if (after == null) {
      final int now = FluentClock.millis;
      final Duration? every = setup.pullEvery;
      return (r.pullWanted && (force || r.lastPull == 0 || now - r.lastPull >= setup.pullMinInterval.inMilliseconds)) || (every != null && now - r.lastPull >= every.inMilliseconds);
    }
    if (r.loadNow) return true;
    if (await _staleAt(r, after) == 0) return r.pullWanted || (after > Duration.zero && FluentLoadWatch.any(r.provider));
    r.pullWanted = false; // fresh: the wish of the trigger is answered
    return false;
  }

  /// [r] was loaded completely.
  void _loadDone(_Route r) {
    r
      ..pullWanted = false
      ..loadNow = false
      ..lastPull = FluentClock.millis
      ..loads += 1;
    if (runner == FluentSyncRunner.app) FluentLoadWatch.loaded(r.provider);
  }

  /// When a watched table has to be loaded again, or `null`.
  Future<int?> _nextLoad(_Route r) async {
    final FluentRoute route = r.route;
    if (route is! FluentStateRoute || !route.pulls || _closed(r) || !FluentLoadWatch.any(r.provider)) return null;
    final Duration? after = _afterOf(r);
    if (after == null || after <= Duration.zero) return null;
    return math.max(await _staleAt(r, after < _minRefresh ? _minRefresh : after), r.retryAt);
  }

  /// One load of [r] now, shared by everybody who asks while it runs. Never throws.
  Future<FluentSyncResult<Object?>> _load(_Route r) {
    final FluentStateRoute<FluentStorable> route = r.route as FluentStateRoute<FluentStorable>;
    if (route.syncable!.insideCallback) return route.load(); // refused there: waiting for itself would never end
    final Future<FluentSyncResult<Object?>>? running = r.loading;
    if (running != null) return running;
    final FluentCancelToken cancel = r.loadCancel = FluentCancelToken();
    late final Future<FluentSyncResult<Object?>> load;
    return r.loading = load = _loadOnce(r, route, cancel).whenComplete(() {
      if (identical(r.loading, load)) r.loading = null;
    });
  }

  Future<FluentSyncResult<Object?>> _loadOnce(_Route r, FluentStateRoute<FluentStorable> route, FluentCancelToken cancel) async {
    final FluentException? closed = await _whyNoCall(r);
    if (closed != null) return route.notLoaded(closed);
    final FluentSyncResult<Object?> result = await route.load(cancel: cancel);
    if (result.isCancelled || _stopped) return result;
    r.conflicts += result.conflicts;
    if (result.isSuccess) {
      _loadDone(r);
    } else {
      _reportError(r, result.error!, null, const []);
    }
    _settle(r, result.isSuccess ? null : result.error);
    return result;
  }

  /// Why the server cannot be asked for the table of [r] now, or `null`.
  Future<FluentException?> _whyNoCall(_Route r) async {
    final String table = r.provider.tableName;
    if (FluentEngine().isInsideTask) {
      return FluentSyncException('"$table" was asked to load inside a transaction', hint: 'A transaction holds the database, so the answer could not be stored for the others. Call it before or after FluentDb.transaction.');
    }
    if (_stopped || _resetting || _closed(r)) {
      return FluentSyncException('The sync of "$table" is not active (stopped, or its account signed out)', hint: 'Start FluentDb.autoSync, or sign the account in, and call again.');
    }
    final FutureOr<bool> Function()? ready = setup.ready;
    if (ready != null && !await _FluentSyncEngineTriggers._safe(ready, false)) {
      return FluentSyncException('The app is not ready to sync "$table" (FluentSyncSetup.ready said no)', hint: 'Call again once ready answers true, e.g. after the sign-in.');
    }
    // Known to be offline: ask the probe before a call that would only time out.
    if (_online == false && setup.reachability != null && !await _reachable(force: true)) return _offline(table);
    return null;
  }

  static FluentSyncException _offline(String table, [Object? cause]) => FluentSyncException(
    'The server cannot be reached for "$table"',
    code: FluentErrorCode.offline,
    hint: 'Try again when the device is online; watchSyncStatus tells (offline). Nothing local was lost.',
    cause: cause,
  );

  /// What a call to the server outside a run says about the connection and the route: it worked ([error] `null`) or not.
  void _settle(_Route r, Object? error) {
    if (_stopped) return;
    final _Failure? failure = error == null ? null : _FluentSyncEngineEvents._classify(error);
    if (failure == null) {
      final bool back = _online == false;
      r
        ..failures = 0
        ..retryAt = 0
        ..lostConnection = false
        ..needsAttention = false;
      if (_online != true) _setOnline(true);
      if (back) unawaited(run(pull: true)); // the network is back: what waits goes
      _armRefresh(r);
      return;
    }
    _paused(r, failure);
    if (failure == _Failure.network) {
      _setOnline(false);
    } else if (failure != _Failure.other) {
      _setOnline(true); // an error status is an answer
    }
    if (_running == null) _schedule(); // a run looks for the next time when it ends
    unawaited(_publish());
  }

  /// Wakes the engine when the rows of [r], loaded now, get too old for an open watch.
  void _armRefresh(_Route r) {
    final Duration? after = _afterOf(r);
    if (_stopped || !_foreground || runner != FluentSyncRunner.app || after == null || after <= Duration.zero || !FluentLoadWatch.any(r.provider)) return;
    _wakeIn(after < _minRefresh ? _minRefresh : after);
  }

  /// A failed sync of [r]: it waits for the app (401 / 403), or for a while that gets longer each time.
  void _paused(_Route r, _Failure failure) {
    if (failure == _Failure.auth) {
      r.needsAttention = true;
      FluentLog.issue(
        FluentIssueKind.syncFailed,
        'The server refused access to route "${r.route.name}" (401 / 403); it waits for syncNow().',
        subject: r.route.name,
        tag: 'sync:${r.route.name}',
        hint: 'Sign in again (or refresh the token), then call syncNow(); local changes are kept.',
      );
      return;
    }
    r.failures++;
    r.retryAt = math.max(r.throttledUntil, FluentClock.millis + math.min(fluentRetryDelay(const Duration(seconds: 5), r.failures - 1).inMilliseconds, _maxPause.inMilliseconds));
    r.lostConnection = failure == _Failure.network;
  }

  /// Ends the loads of [routes] (their databases close, or the sync stops): the call in flight is dropped, what was
  /// answered is stored first.
  static Future<void> _endLoads(Iterable<_Route> routes) async {
    for (final _Route r in routes) {
      final Future<Object?>? running = r.loading;
      r.loadCancel?.cancel();
      if (running != null && !(r.route as FluentStateRoute<FluentStorable>).syncable!.insideCallback) await running;
    }
  }

  /// Gives the online-only tables of [routes] their gate and takes it from the others.
  void _setGates(Iterable<_Route> routes) {
    if (runner != FluentSyncRunner.app) return;
    for (final _Route r in routes) {
      if (r.route is FluentStateRoute) r.provider.onlineGate = _modeOf(r) == FluentTableMode.onlineOnly ? _OnlineTable(this, r) : null;
    }
  }

  Iterable<_Route> _stateRoutesOf(Type model, String call) {
    final List<_Route> found = [for (final _Route r in _routes) if (r.route is FluentStateRoute && r.route.modelType == model) r];
    final bool declared = found.isNotEmpty || setup.accountRoutes != null;
    if (declared) return found;
    throw FluentLog.raise(
      FluentArgumentException('T', '$call<$model>: no FluentRoute.state of the sync setup mirrors $model', hint: 'Name a model with a state route: $call<Todo>(...).'),
      tag: 'sync:$call',
    );
  }
}

/// The gate of one online-only table ([FluentTableMode.onlineOnly]).
class _OnlineTable implements FluentOnlineGate {
  _OnlineTable(this._engine, this._r);

  final FluentSyncEngine _engine;
  final _Route _r;

  String get _table => _r.provider.tableName;

  @override
  Future<void> read() async {
    if (!(_r.route as FluentStateRoute).pulls) return;
    final Duration? after = _engine._afterOf(_r);
    if (after != null && await _FluentSyncEngineLoads._staleAt(_r, after) != 0) return;
    final FluentSyncResult<Object?> result = await _engine._load(_r);
    if (!result.isSuccess) throw _typed(result.error!);
  }

  @override
  Future<R> write<R>(Future<R> Function() body) async {
    final FluentStateRoute<FluentStorable> route = _r.route as FluentStateRoute<FluentStorable>;
    if (FluentEngine().isInsideTask) {
      throw FluentSyncException(
        '"$_table" is online only: it cannot be written inside a transaction',
        hint: 'A transaction would hold the database until the server answers. Write the row before or after FluentDb.transaction, or use FluentTableMode.offlineFirst.',
      );
    }
    if (!route.pushes) {
      throw FluentSyncException('"$_table" is online only, but its route has no onPush: a write has no way to the server', hint: 'Give FluentRoute.state an onPush, or use FluentTableMode.offlineFirst.');
    }
    final FluentException? closed = await _engine._whyNoCall(_r);
    if (closed != null) throw closed;
    try {
      final R result = await route.writeOnline(body);
      _engine._settle(_r, null);
      return result;
    } catch (e) {
      // An error of the write itself (a constraint, a wrong argument) says nothing about the server.
      final bool sync = e is! FluentException || e is FluentSyncException;
      if (sync) {
        // A refusal is about this write, not about the route.
        if (const {_Failure.network, _Failure.server, _Failure.auth}.contains(_FluentSyncEngineEvents._classify(e))) _engine._settle(_r, e);
        // The server may have taken all or some of it: show what it has.
        if (route.pulls && !fluentIsNoAnswer(e)) unawaited(_engine._load(_r));
        throw _typed(e);
      }
      rethrow;
    }
  }

  /// [error] as the app sees it: `offline` when no answer came.
  FluentException _typed(Object error) {
    if (error is FluentException && error.code == FluentErrorCode.offline) return error;
    if (fluentGotNoAnswer(error)) return _FluentSyncEngineLoads._offline(_table, error);
    if (error is FluentException) return error;
    return FluentSyncException('The write of the online-only table "$_table" failed: ${FluentLog.redact('$error')}', hint: 'Nothing was saved on the device. The cause is the error of onPush.', cause: error);
  }
}
