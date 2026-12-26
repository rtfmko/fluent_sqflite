// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of 'fluent_sync_engine.dart';

// Owns reachability, the triggers of the app (timers, lifecycle, changes), stored run reports and retention.

extension _FluentSyncEngineTriggers on FluentSyncEngine {
  // ---------------------------------------------------------------------------------------------------------------
  // Reachability
  // ---------------------------------------------------------------------------------------------------------------

  Future<bool> _reachable({required bool force}) async {
    final FluentReachability? r = setup.reachability;
    if (r == null) return true;
    bool ok = await _safe(() => FluentNetworkGate.reachable(r.probe), false);
    // Back from offline: online must hold for stableFor (flapping networks). Library time (a test moves the clock),
    // and stop() ends the wait at once (it waits for this run).
    if (ok && _online == false && !force && setup.stableFor > Duration.zero) {
      final Completer<void> held = Completer<void>();
      _stableWait?.cancel();
      _stableWait = FluentClockAlarm(FluentClock.millis + setup.stableFor.inMilliseconds, held.complete, tag: 'sync:stableFor');
      _stableDone = held;
      await held.future;
      _stableWait = null;
      _stableDone = null;
      if (_stopped) return false;
      ok = await _safe(() => FluentNetworkGate.reachable(r.probe), false);
    }
    if (_stopped) return false;
    _setOnline(ok);
    return ok;
  }

  /// Ends a running stableFor wait of [_reachable] now (stop).
  void _endStableWait() {
    _stableWait?.cancel();
    _stableWait = null;
    final Completer<void>? done = _stableDone;
    _stableDone = null;
    if (done != null && !done.isCompleted) done.complete();
  }

  void _setOnline(bool online) {
    if (online) {
      _offlineTries = 0;
    } else if (_online != false || _offlineTries == 0) {
      _offlineTries = 1;
    } else {
      _offlineTries++;
    }
    final bool changed = _online != online;
    _online = online;
    if (changed && runner == FluentSyncRunner.app) FluentSyncEngine._connections.add(null);
  }

  static Future<T> _safe<T>(FutureOr<T> Function() f, T fallback) async {
    try {
      return await f();
    } catch (e, st) {
      FluentLog.report(e, stackTrace: st, tag: 'sync:callback');
      return fallback;
    }
  }

  // ---------------------------------------------------------------------------------------------------------------
  // Triggers (app)
  // ---------------------------------------------------------------------------------------------------------------

  void _startTriggers() {
    _changes = FluentEngine().changeStream.where((e) => _tables.contains('${e.dbName}/${e.table}')).listen((FluentChangeEvent<dynamic> e) {
      if (!_changed.isClosed) _changed.add(null);
      if (!_lookAgain(e)) return;
      // A pause that later changes do not move: writes in a row never put the look off for good.
      if (_debounce?.isActive ?? false) return;
      _debounce = Timer(const Duration(milliseconds: 50), _schedule);
    });
    final Stream<bool>? reach = fluentReachabilityChanges(setup.reachability);
    if (reach != null) {
      _reach = reach.listen((bool online) {
        if (online && _online == false) {
          unawaited(run(pull: true));
        } else if (online && _routes.any((r) => r.held > 0)) {
          unawaited(run()); // a change of network may have made it free
        }
        if (!online) _setOnline(false);
      });
    }
    try {
      WidgetsBinding.instance.addObserver(this);
      _observing = true;
    } catch (_) {
      FluentLog.debug('No Flutter binding: auto sync does not follow the app lifecycle', tag: 'sync:auto');
    }
    _startForegroundTimers();
  }

  void _startForegroundTimers() {
    _lease?.cancel();
    _lease = FluentClockTimer(setup.leaseRenewEvery, () async {
      if (_foreground && !_stopped) await _claim();
    }, tag: 'sync:lease');
    _pullTimer?.cancel();
    final Duration? every = setup.pullEvery;
    _pullTimer = every == null ? null : FluentClockTimer(every, () => run(pull: true).then((_) {}), tag: 'sync:pull');
  }

  void _stopForegroundTimers() {
    _lease?.cancel();
    _pullTimer?.cancel();
    _wake?.cancel();
    _lease = _pullTimer = _wake = null;
    _wakeAt = 0;
  }

  Future<void> _lifecycle(AppLifecycleState state) async {
    if (_stopped) return;
    if (state == AppLifecycleState.resumed) {
      if (_foreground) return;
      _foreground = true;
      await _claim();
      await _refreshFromOtherIsolates();
      if (!_foreground || _stopped) return; // paused again meanwhile: the pause stopped the timers, they stay off
      for (final _Route r in _routes) {
        r.retryAt = r.throttledUntil; // the user is back: a failed route does not wait out its pause (a server's own wait it does)
      }
      _startForegroundTimers();
      unawaited(run(pull: true));
    } else if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden || state == AppLifecycleState.detached) {
      if (!_foreground) return;
      _foreground = false;
      // Going away: what waits goes now; then nothing runs until the app comes back, and the claim is given back (a
      // background worker may start at once).
      await run(force: true);
      if (_foreground) return; // back meanwhile: the resume started the timers, they stay on
      _stopForegroundTimers();
      await _releaseInBackground();
      await _rememberDataVersions();
    }
  }

  /// After a worker ran: screens of the routes' tables read again (change events do not cross isolates).
  Future<void> _refreshFromOtherIsolates() async {
    for (final MapEntry<String, FluentProvider<FluentStorable>> e in _books.entries) {
      final int? before = _dataVersions[e.key];
      final int now = await _dataVersion(e.value);
      if (before == null || before == now) continue;
      for (final _Route r in _routes) {
        if (r.db == e.key) FluentEngine().broadcastSystemAction(FluentDbAction.save, r.provider);
      }
    }
  }

  Future<void> _rememberDataVersions() async {
    for (final MapEntry<String, FluentProvider<FluentStorable>> e in _books.entries) {
      _dataVersions[e.key] = await _dataVersion(e.value);
    }
  }

  static Future<int> _dataVersion(FluentProvider<FluentStorable> p) async {
    try {
      final List<Map<String, Object?>> r = await p.bookkeeping((ex) => ex.rawQuery('PRAGMA data_version'), write: true);
      final int version = r.first.values.first as int? ?? 0;
      FluentEngine().noteDataVersion(p.dbName, version); // a worker's commits: the tables check trash / expiry again
      return version;
    } catch (_) {
      return 0;
    }
  }

  /// Whether a change must look at the windows again. While a wake-up is armed, a change to a route that already waits
  /// can make it due sooner only by reaching its `maxItems` (a new change moves `quiet` later, `maxWait` counts from the
  /// oldest): the look counts the whole queue, so doing it after every write made writing O(queue) per call (stress
  /// x1000: a COUNT over 1.5M entries after each batch, 15x slower writes).
  bool _lookAgain(FluentChangeEvent<dynamic> e) {
    final int rows = e.items.isEmpty ? 1 << 30 : e.items.length; // no items (updateWhere, deleteWhere): unknown
    for (final _Route r in _routes) {
      if (r.db == e.dbName && r.provider.tableName == e.table) r.changedSince = math.min(r.changedSince + rows, 1 << 30);
    }
    // A running sync looks again when it ends; offline, the armed probe is the next step whatever waits.
    if (_running != null) return false;
    if (_wake == null) return true;
    if (_online == false) return false;
    final int now = FluentClock.millis;
    for (final _Route r in _routes) {
      if (r.db != e.dbName || r.provider.tableName != e.table) continue;
      final FluentRoute route = r.route;
      if (r.needsAttention || (route is FluentStateRoute && !route.pushes)) continue;
      final FluentWindow w = route.window;
      // Held for an unmetered network: the wake-up is the slow recheck, the new change is counted when its window ends.
      if (r.held >= 0 && _wakeAt > now + math.min(w.quiet.inMilliseconds, w.maxWait.inMilliseconds)) return true;
      if (r.seen < 0 || r.seen + r.changedSince >= w.maxItems) return true;
      // Nothing waited: this change may start the route's window, which may end before the wake-up.
      if (r.seen == 0 && now + math.min(w.quiet.inMilliseconds, w.maxWait.inMilliseconds) < _wakeAt) return true;
    }
    return false;
  }

  void _wakeIn(Duration d) {
    final int at = FluentClock.millis + d.inMilliseconds;
    if (_wake != null && _wakeAt != 0 && _wakeAt <= at) return;
    _wake?.cancel();
    _wakeAt = at;
    late final FluentClockTimer t;
    t = FluentClockTimer(d < const Duration(milliseconds: 1) ? const Duration(milliseconds: 1) : d, () async {
      t.cancel();
      if (identical(_wake, t)) {
        _wake = null;
        _wakeAt = 0;
      }
      if (!_stopped && _foreground) await run();
    }, tag: 'sync:wake');
    _wake = t;
  }

  /// The earliest time something should run, or `null` when nothing waits.
  ///
  /// [planned] receives the moment the look was made: a time that passes between the look and the use of its answer must
  /// not turn "due later" into "due already".
  Future<int?> _nextDue({void Function(int planned)? planned}) async {
    final int now = FluentClock.millis;
    planned?.call(now);
    int? best;
    void take(int at) => best = best == null ? at : math.min(best!, at);
    if (_online == false) {
      bool wanted = await _pendingTotal() > 0;
      for (final _Route r in _routes) {
        if (wanted) break;
        wanted = !r.needsAttention && await _nextLoad(r) != null; // an open screen waits for fresh rows
      }
      if (!wanted) return null;
      final int wait = math.min(setup.offlineRetry.inMilliseconds * (1 << math.min(_offlineTries, 10)), _maxPause.inMilliseconds);
      return now + wait;
    }
    for (final String db in _books.keys.toList()) {
      await _releaseChildEntries(db);
    }
    for (final _Route r in _routes) {
      if (r.needsAttention || r.gone || FluentSyncEngine._silent(r)) continue;
      final FluentRoute route = r.route;
      final int? load = await _nextLoad(r);
      if (load != null) take(math.max(load, now));
      final ({int count, int oldest, int newest}) w;
      r.changedSince = 0; // before the look: a change it may miss is counted again
      if (route is FluentStateRoute) {
        if (!route.pushes) continue;
        final FluentPendingWindow all = await r.provider.pendingWindow();
        w = (count: all.count, oldest: all.oldest, newest: all.newest);
      } else {
        w = await _eventWindow(r, route as FluentEventRoute, now);
        // What is not due yet: the next retry, or the end of the lease of a killed sync.
        final List<Map<String, Object?>> next = await r.provider.bookkeeping(
          (ex) => ex.rawQuery(
            "SELECT MIN(CASE WHEN status = 'failed' THEN next_attempt_at ELSE lease_until + 1 END) AS t FROM $_outbox "
            "WHERE tbl = ? AND kind = 'event' AND route = ? AND status IN ('failed', 'sending') "
            "AND CASE WHEN status = 'failed' THEN next_attempt_at ELSE lease_until + 1 END > ?",
            [r.provider.tableName, route.name, now],
          ),
          write: false,
        );
        final int? t = next.first['t'] as int?;
        if (t != null) take(math.max(t, r.retryAt));
      }
      r.seen = w.count;
      if (w.count == 0) continue;
      // Nothing new since the route was held back by a metered network: only ask again later.
      if (r.held == w.count && _FluentSyncEngineAccounts._ruled(r)) {
        take(now + _meterRecheck.inMilliseconds);
        continue;
      }
      int at = math.min(w.newest + route.window.quiet.inMilliseconds, w.oldest + route.window.maxWait.inMilliseconds);
      if (w.count >= route.window.maxItems || w.oldest == 0) at = now;
      take(math.max(at, r.retryAt));
    }
    return best;
  }

  Future<int> _pendingTotal() async => (await _quickCounts()).pending;

  // ---------------------------------------------------------------------------------------------------------------
  // Reports, retention, observability
  // ---------------------------------------------------------------------------------------------------------------

  /// The database that keeps the run reports: the first one of the setup (a shared one when there is any). `null` while
  /// no database syncs (only account routes, nobody signed in): reports are then not kept.
  FluentProvider<FluentStorable>? get _book => _books.values.firstOrNull;

  Future<void> _storeRun(FluentSyncRunReport r) async {
    try {
      await _book?.bookkeeping((ex) async {
        await ex.insert(_runsTable, {
          'kind': r.runner.name,
          'started_at': r.startedAt.millisecondsSinceEpoch,
          'ended_at': r.endedAt.millisecondsSinceEpoch,
          'sent': r.sent,
          'failed': r.failed,
          'dead': r.dead,
          'pulled': r.pulled,
          'skipped': r.skipped?.name,
          'errors': r.errors.isEmpty ? null : jsonEncode(r.errors),
          'routes': r.routes.isEmpty ? null : jsonEncode(r.routes),
          'seen': r.runner == FluentSyncRunner.app ? 1 : 0,
        });
        await ex.rawDelete('DELETE FROM $_runsTable WHERE id NOT IN (SELECT id FROM $_runsTable ORDER BY id DESC LIMIT $_maxRuns)');
      }, write: true);
    } catch (e, st) {
      FluentLog.report(e, stackTrace: st, tag: 'sync:runs');
    }
  }

  /// At app start: drops the reports seen at the last start ([FluentRunRetention.untilSeen]), returns the unseen
  /// worker reports and marks them seen.
  Future<List<FluentSyncRunReport>> _takeUnseenRuns() async => [
    for (final FluentProvider<FluentStorable> book in _books.values) ...await _takeUnseenRunsOf(book),
  ];

  /// The worker runs stored in the database of [book] the app has not seen yet (marked seen now). A worker stores each
  /// run in the first database it synced, so every database is read (an account's when it joins).
  Future<List<FluentSyncRunReport>> _takeUnseenRunsOf(FluentProvider<FluentStorable> book) async {
    final List<FluentSyncRunReport> out = [];
    try {
      await book.bookkeeping((ex) async {
        if (setup.keepRuns.duration == null) await ex.rawDelete('DELETE FROM $_runsTable WHERE seen = 1');
        for (final Map<String, Object?> row in await ex.rawQuery("SELECT * FROM $_runsTable WHERE kind = 'worker' AND seen = 0 ORDER BY id")) {
          out.add(_reportOf(row));
        }
        await ex.rawUpdate('UPDATE $_runsTable SET seen = 1 WHERE seen = 0');
      }, write: true);
    } catch (e, st) {
      FluentLog.report(e, stackTrace: st, tag: 'sync:runs');
    }
    return out;
  }

  static FluentSyncRunReport _reportOf(Map<String, Object?> row) => FluentSyncRunReport(
    runner: FluentSyncRunner.values.byName(row['kind']! as String),
    startedAt: DateTime.fromMillisecondsSinceEpoch(row['started_at']! as int),
    endedAt: DateTime.fromMillisecondsSinceEpoch(row['ended_at']! as int),
    sent: row['sent']! as int,
    failed: row['failed']! as int,
    dead: row['dead']! as int,
    pulled: row['pulled']! as int,
    skipped: row['skipped'] == null ? null : FluentSyncSkip.values.byName(row['skipped']! as String),
    errors: row['errors'] == null ? const [] : [for (final Object? e in jsonDecode(row['errors']! as String) as List<Object?>) '$e'],
    routes: row['routes'] == null ? const {} : {for (final MapEntry<String, Object?> e in (jsonDecode(row['routes']! as String) as Map<String, Object?>).entries) e.key: e.value! as int},
  );

  /// Drops sent entries past `keepSent`, dead / discarded ones past `keepDead`, reports past their retention (at most
  /// once an hour; the app only).
  Future<void> _purge({bool force = false}) async {
    final int now = FluentClock.millis;
    if (!force && now - _lastPurge < const Duration(hours: 1).inMilliseconds) return;
    _lastPurge = now;
    for (final FluentProvider<FluentStorable> p in _books.values) {
      try {
        await p.bookkeeping((ex) async {
          await ex.rawDelete("DELETE FROM $_outbox WHERE status = 'sent' AND sent_at < ?", [now - setup.keepSent.inMilliseconds]);
          await ex.rawDelete("DELETE FROM $_outbox WHERE status IN ('dead', 'discarded') AND kind <> 'row' AND COALESCE(last_attempt_at, created_at) < ?", [now - setup.keepDead.inMilliseconds]);
          final Duration? keep = setup.keepRuns.duration;
          if (keep != null) await ex.rawDelete('DELETE FROM $_runsTable WHERE ended_at < ?', [now - keep.inMilliseconds]);
          await ex.rawDelete('DELETE FROM $_attemptsTable WHERE entry_id NOT IN (SELECT id FROM $_outbox)');
          await ex.rawDelete("DELETE FROM $_waits WHERE entry_id NOT IN (SELECT id FROM $_outbox WHERE kind = 'event' AND status IN ('pending', 'sending', 'failed', 'dead'))");
        }, write: true);
        for (final _Route r in _routes) {
          // The reason of a refused row stays as long as the row is refused.
          if (r.db == p.dbName && r.route is FluentStateRoute) await r.provider.purgeRefusedRecords(now - setup.keepDead.inMilliseconds);
        }
      } catch (e, st) {
        FluentLog.report(e, stackTrace: st, tag: 'sync:purge');
      }
    }
  }

  /// The database that holds [entry]: the one of its route (name, table and account); ids are per database.
  FluentProvider<FluentStorable>? _bookOf(FluentOutboxEntry<Object?> entry) {
    // An entry read from an outbox knows its database; one the app made itself goes to its user's current database.
    final String? db = fluentOutboxEntryDb[entry];
    for (final _Route r in _routes) {
      if (r.route.name == entry.route && r.provider.tableName == entry.table && (db != null ? r.db == db : FluentOutboxCore.accountsByDb[r.db] == entry.account)) return r.provider;
    }
    return entry.account == null ? _book : null; // a route no longer in the setup: the first database, as before
  }

  static Future<int> _rowsIn(DatabaseExecutor ex, String sql, List<Object?> args) => ex.rawUpdate(sql, args);

  Future<void> _publish({bool? running}) async {
    int pending = _current.pending, failed = _current.failed, dead = _current.dead, blocked = _current.waitingForParent, unmetered = _current.waitingForUnmetered;
    try {
      if (!_stopped) {
        final ({int pending, int failed, int dead, int blocked, int unmetered}) q = await _quickCounts();
        unmetered = q.unmetered;
        pending = q.pending;
        failed = q.failed;
        dead = q.dead;
        blocked = q.blocked;
      }
    } catch (_) {
      // a closing database: the last counts stay
    }
    _current = FluentAutoSyncStatus(
      online: _online,
      running: running ?? _running != null,
      pending: pending,
      needsAttention: {for (final _Route r in _routes) if (r.needsAttention) r.route.name},
      lastError: _lastError,
      lastRun: _lastRun,
      nextRunAt: _wakeAt == 0 ? null : DateTime.fromMillisecondsSinceEpoch(_wakeAt),
      backgroundRuns: _unseen,
      waiting: pending - failed,
      failed: failed,
      dead: dead,
      waitingForParent: blocked,
      waitingForUnmetered: unmetered,
    );
    if (!_status.isClosed) _status.add(_current);
  }
}
