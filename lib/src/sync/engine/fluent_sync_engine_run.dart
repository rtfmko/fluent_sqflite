// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of 'fluent_sync_engine.dart';

// Owns the claim to sync (one executor per database file) and one run, with the state routes.

extension _FluentSyncEngineRun on FluentSyncEngine {
  // ---------------------------------------------------------------------------------------------------------------
  // The claim to sync (one executor per database file: the app or a worker)
  // ---------------------------------------------------------------------------------------------------------------

  /// Takes or renews the claim on every database; `false` when another executor holds a live one (then the app asks
  /// it to hand over). A worker leaves out the databases the app took for itself ([_handedOver]) and goes on with the
  /// others: `false` only when none is left, or when the app's auto sync runs (it syncs all of them).
  Future<bool> _claim() async {
    final int now = FluentClock.millis;
    final int until = now + _leaseFor.inMilliseconds;
    final bool app = runner == FluentSyncRunner.app;
    bool all = true, any = false, autoSync = false;
    for (final MapEntry<String, FluentProvider<FluentStorable>> e in _books.entries) {
      if (_handedOver.contains(e.key)) continue;
      final String? holder = await e.value.bookkeeping((ex) async {
        await ex.rawInsert("INSERT OR IGNORE INTO $_ownerTable (id, owner, kind, alive_until, wanted) VALUES (1, '', '', 0, 0)");
        // Free, ours, run out, or set far ahead by a clock that went back: one statement, so two executors never both win.
        // The app also takes a claim of an earlier app run at once: there is one app, so that run was killed (a restart
        // must not wait for its claim to run out); a worker's claim is respected (it is asked to hand over).
        // A database a worker held already is only renewed: when the app took it and gave it back meanwhile, a call of the
        // worker still in flight has an old answer, and taking it again would let that answer in.
        Future<int> set(String where, List<Object?> args) => ex.rawUpdate(
          'UPDATE $_ownerTable SET wanted = CASE WHEN owner = ? THEN wanted ELSE 0 END, owner = ?, kind = ?, alive_until = ? WHERE id = 1 AND ($where)',
          [owner, owner, runner.name, until, ...args],
        );
        final int far = now + math.max(setup.leaseFor.inMilliseconds * 2, FluentManualClaim.clockWrongAfter.inMilliseconds);
        int n = app || _lookedAt.containsKey(e.key) ? await set('owner = ?', [owner]) : await set('owner = ? OR alive_until <= ? OR alive_until > ?', [owner, now, far]);
        String holder = owner;
        if (n == 0) {
          final Map<String, Object?> row = (await ex.rawQuery('SELECT owner, kind FROM $_ownerTable WHERE id = 1')).first;
          holder = row['owner']! as String;
          if (app) n = await set("alive_until <= ? OR alive_until > ? OR kind = 'app'", [now, far]);
          // Its process is gone: nobody sends under this claim any more, no need to wait for its end.
          if (n == 0 && !_lookedAt.containsKey(e.key) && FluentSyncProcess.isGone(holder, e.value.db.path)) n = await set('owner = ?', [holder]);
          if (n > 0 && app && row['kind'] == FluentSyncRunner.worker.name) FluentSyncEngine._tookBack(e.key);
        }
        if (n > 0) {
          if (!_lookedAt.containsKey(e.key)) await _freeLeases(ex, e.value.db.path, now);
          return null;
        }
        if (app) await ex.rawUpdate('UPDATE $_ownerTable SET wanted = 1 WHERE id = 1 AND owner <> ?', [owner]);
        return holder;
      }, write: true);
      if (holder == null) {
        any = _held = true;
        _lookedAt.putIfAbsent(e.key, () => _uptime.elapsed); // just written: nobody can have asked for it yet
        continue;
      }
      all = false;
      if (app) continue;
      _handedOver.add(e.key);
      if (!holder.startsWith(_manualOwner)) autoSync = true;
    }
    _claimLost = !all;
    _onlyManual = !app && !any && !autoSync;
    if (all || (any && !app)) _claimedAt = now;
    return app ? all : any && !autoSync;
  }

  /// The first claim of a database: entries that executors of ended processes were sending go again now (with the same
  /// keys), not when their leases run out.
  Future<void> _freeLeases(DatabaseExecutor ex, String path, int now) async {
    // The states as the index `__fluent_outbox_retry` names them: only waiting retries and entries in flight are read.
    final List<Map<String, Object?>> leases = await ex.rawQuery("SELECT DISTINCT lease_owner FROM $_outbox WHERE kind = 'event' AND status IN ('failed', 'sending') AND lease_until >= ?", [now]);
    for (final Map<String, Object?> r in leases) {
      final String? holder = r['lease_owner'] as String?;
      if (holder == owner || !FluentSyncProcess.isGone(holder, path)) continue;
      await ex.rawUpdate("UPDATE $_outbox SET lease_until = 0 WHERE kind = 'event' AND status = 'sending' AND lease_owner = ?", [holder]);
    }
  }

  /// A worker: notes the databases the app wants back (its request in the claim row, another owner in it, or the app
  /// waiting for the write lock) and gives their claims back; the one of [busy], which has calls in flight, once they
  /// ended ([_releaseHandedOver]).
  ///
  /// The request is read before every call for [busy] only; for the other databases every [FluentSyncEngine._lookOthersEvery], and not
  /// at all right after the claim was taken. The lock signal costs no SQL and is checked for all of them.
  Future<void> _lookForHandover(String busy) async {
    for (final MapEntry<String, FluentProvider<FluentStorable>> e in _books.entries) {
      if (_handedOver.contains(e.key)) continue;
      if (!fluentAppIsWaiting(e.value.db.path)) {
        final Duration now = _uptime.elapsed;
        final Duration? looked = _lookedAt[e.key];
        final bool first = e.key == busy && _busySeen.add(busy);
        if (looked != null && now - looked < FluentSyncEngine._lookOthersEvery && (e.key != busy || first)) continue;
        _lookedAt[e.key] = now;
        final List<Map<String, Object?>> r = await e.value.bookkeeping((ex) => ex.rawQuery('SELECT owner, wanted FROM $_ownerTable WHERE id = 1'), write: false);
        if (r.isEmpty || (r.first['wanted'] != 1 && r.first['owner'] == owner)) continue;
      }
      _handedOver.add(e.key);
      _toRelease.add(e.key);
    }
    await _releaseHandedOver(except: busy);
  }

  /// Gives back the claims of [_toRelease]: called when no call of theirs is in flight (but of [except]).
  Future<void> _releaseHandedOver({String? except}) async {
    for (final String db in _toRelease.toList()) {
      if (db == except) continue;
      _toRelease.remove(db);
      final FluentProvider<FluentStorable>? book = _books[db];
      if (book != null) await FluentBusyWait.storing(() => _releaseOne(book));
    }
  }

  /// The one stop rule of a run, asked before every call that follows another one (an event entry, a push batch, a page
  /// of a pull): the run was stopped, its budget is over, or the database [db] must be handed over. A call that started
  /// always ends; its answer is stored unless another executor took the database meanwhile.
  Future<bool> _mustStop(String db, int? deadline) async => _stopped || (deadline != null && FluentClock.millis >= deadline) || await _mustYield(db);

  /// A worker between two calls: whether the app took [db] back; else it renews a claim that is no longer fresh (a run
  /// longer than its claim must not let it run out while it still sends: the app would take it and both would send).
  /// The app between two calls: when its claim may have run out (it renews every `leaseRenewEvery`; a frozen app or a
  /// clock jump lets more time pass), it takes the claim again and stops when a worker holds it: the worker took a claim
  /// that ran out and sends now (it is asked to hand over).
  Future<bool> _mustYield(String db) async {
    if (runner == FluentSyncRunner.worker) {
      await _lookForHandover(db);
      if (!_handedOver.contains(db) && FluentClock.millis - _claimedAt >= _renewEvery.inMilliseconds) await _claim();
      if (!_handedOver.contains(db)) return false;
      _retryLater = true; // what is left of it is not sent by this run
      _watch?.gaveWay = true;
      return true;
    }
    if (!_claimLost && FluentClock.millis - _claimedAt < setup.leaseRenewEvery.inMilliseconds) return false;
    if (await _claim()) return false;
    _wakeIn(const Duration(seconds: 5)); // a worker hands over between calls
    return true;
  }

  /// A worker's entries in flight stay its own while their call runs (their lease is as short as its claim).
  Future<void> _renewLeases() async {
    final FluentProvider<FluentStorable>? book = _sending;
    if (book == null) return;
    await book.bookkeeping(
      (ex) => ex.rawUpdate("UPDATE $_outbox SET lease_until = ? WHERE kind = 'event' AND status = 'sending' AND lease_owner = ?", [FluentClock.millis + _leaseFor.inMilliseconds, owner]),
      write: true,
    );
  }

  /// Gives the claim back (the other executor takes it at once).
  Future<void> _release() async {
    for (final FluentProvider<FluentStorable> p in _books.values) {
      await _releaseOne(p);
    }
    _held = false;
    _claimedAt = 0;
  }

  /// The app's `syncWithServer` calls still running on it keep it: the claim becomes theirs.
  Future<void> _releaseOne(FluentProvider<FluentStorable> p) async {
    try {
      final FluentManualClaim? calls = runner == FluentSyncRunner.app ? FluentManualClaim._live[p.dbName] : null;
      await p.bookkeeping((ex) async {
        if (calls != null && await calls._inherit(ex, owner)) return;
        await ex.rawUpdate('UPDATE $_ownerTable SET alive_until = 0, wanted = 0 WHERE id = 1 AND owner = ?', [owner]);
      }, write: true);
    } catch (e, st) {
      FluentLog.report(e, stackTrace: st, tag: 'sync:claim');
    }
  }

  /// The app in the background has nothing more to send: a worker may start at once instead of waiting for the claim to
  /// run out. Back in front meanwhile: the claim is taken again.
  Future<void> _releaseInBackground() async {
    if (_foreground || !_held) return;
    await _release();
    if (_foreground && !_stopped) await _claim();
  }

  // ---------------------------------------------------------------------------------------------------------------
  // State routes: syncWithServer on the engine's triggers
  // ---------------------------------------------------------------------------------------------------------------

  Future<({int sent, int failed, int dead, int pulled, _Failure? failure, String? error})> _runState(_Route r, FluentStateRoute<FluentStorable> route, _Connection net, {required bool force, int? deadline}) async {
    final FluentPendingWindow w = await r.provider.pendingWindow();
    final Future<Object?>? loading = r.loading;
    if (loading != null) await loading; // a load of a screen: its rows are this run's too
    final int now = FluentClock.millis;
    bool push = route.pushes && w.count > 0 && (force || FluentSyncEngine._due(route.window, w.count, w.oldest, w.newest, now));
    if (route.pushes && w.count > 0 && _FluentSyncEngineAccounts._ruled(r) && !await _askUnmetered()) {
      push = false;
      r.held = w.count;
    } else {
      r.held = -1;
    }
    // A retired account (signed out, draining) only sends: nothing of the server is stored for a user who left.
    final bool pull = await _loadDue(r, force: force);
    if (!push && !pull) return (sent: 0, failed: 0, dead: 0, pulled: 0, failure: null, error: null);
    final FluentSyncStrategy strategy = push && pull ? FluentSyncStrategy.full : (push ? FluentSyncStrategy.push : FluentSyncStrategy.pull);
    final bool worker = runner == FluentSyncRunner.worker;
    bool halted = false;
    final int since = FluentSyncEngine._takenBack[r.db] ?? 0;
    // Asked in the transaction that stores an answer: another executor that took the database while the call ran may have
    // stored newer rows. A page is dropped then; the next run asks again.
    Future<bool> stillHeld(DatabaseExecutor ex) async {
      final bool held = worker
          ? (await ex.rawQuery('SELECT 1 FROM $_ownerTable WHERE id = 1 AND owner = ?', [owner])).isNotEmpty
          : await FluentSyncEngine._appHolds(ex, r.db, since);
      if (held) return true;
      halted = true;
      if (worker) {
        _handedOver.add(r.db);
        _retryLater = true;
      } else {
        _wakeIn(const Duration(seconds: 5));
      }
      return false;
    }

    final FluentSyncResult<Object?> result = await route.run(
      strategy,
      deferDeletes: worker,
      cancel: worker ? _abandon : null,
      stillHeld: stillHeld,
      stop: () async {
        _watch?.moved(progress: true); // asked after a call was answered
        // gone: its database is closing. A push held to an unmetered network ends when the network changes.
        return halted = r.gone || await _mustStop(r.db, deadline) || (push && _FluentSyncEngineAccounts._ruled(r) && !await _askUnmetered());
      },
    );
    r.files += result.files;
    if (result.rejected > 0) await _reportRefusedRows(r, now);
    // Stopped between two calls (or dropped with the worker): what was done counts, the rest goes with the next run.
    if (halted || (result.isCancelled && _abandon.isCancelled)) return (sent: result.pushed, failed: 0, dead: result.rejected, pulled: result.pulled, failure: null, error: null);
    r.conflicts += result.conflicts;
    if (result.isSuccess && pull) _loadDone(r);
    if (worker && fluentIsBusy(result.error)) {
      // The app holds the file past the worker's wait (its budget, `busyTimeout`): not a failure of the route, the app
      // comes first. What is not stored yet goes with the app or the next run.
      _gaveWay = true;
      return (sent: result.pushed, failed: 0, dead: result.rejected, pulled: result.pulled, failure: null, error: null);
    }
    final _Failure? failure = result.isSuccess ? null : _FluentSyncEngineEvents._classify(result.error);
    if (failure == _Failure.network) {
      net.lost(r);
    } else if (failure != _Failure.other) {
      net.answer();
    }
    if (!result.isSuccess && !result.isCancelled) _reportError(r, result.error ?? FluentSyncException(result.errorMessage ?? 'sync failed', hint: 'Nothing local was lost; the remaining changes are sent with the next sync.'), null, const []);
    return (sent: result.pushed, failed: result.isSuccess ? 0 : 1, dead: result.rejected, pulled: result.pulled, failure: failure, error: result.isSuccess ? null : result.errorMessage);
  }

  /// Hands the rows of [r] the server refused since [since] to `onError` and the log, with their reasons.
  Future<void> _reportRefusedRows(_Route r, int since) async {
    final List<Map<String, Object?>> rows = await r.provider.bookkeeping(
      (ex) => FluentOutboxCore.outboxRows(ex, "WHERE tbl = ? AND kind = 'row' AND status = 'dead' AND last_attempt_at >= ? ORDER BY id LIMIT 200", [r.provider.tableName, since]),
      write: false,
    );
    if (rows.isEmpty) return;
    final String reasons = {for (final Map<String, Object?> row in rows) row['last_error'] as String? ?? 'refused'}.join('; ');
    _reportError(
      r,
      FluentSyncException(
        'The server refused ${rows.length} row(s) of "${r.provider.tableName}": $reasons',
        hint: 'They stay as they are and are not sent again until they change: list them with rejectedChanges(), then edit them, retryRejected() or dropRejected().',
      ),
      null,
      [for (final Map<String, Object?> row in rows) FluentOutboxEntry<Object?>.fromRecord({...row, 'route': r.route.name}, r.provider)],
    );
  }

  /// The app applies the deletions a worker received (as the route's `remoteDeletes` says). Only the keys read here
  /// are taken off the list, in the transaction that applies them: one a worker keeps meanwhile (it still syncs another
  /// database, or its claim ran out) waits for the next run instead of being dropped unapplied.
  Future<void> _applyDeferredDeletes() async {
    for (final _Route r in _routes) {
      final FluentRoute route = r.route;
      if (route is! FluentStateRoute) continue;
      try {
        final List<Map<String, Object?>> rows = await r.provider.bookkeeping((ex) => ex.rawQuery('SELECT key FROM $_deferredTable WHERE tbl = ?', [r.provider.tableName]), write: false);
        if (rows.isEmpty) continue;
        await route.applyDeletes([for (final Map<String, Object?> row in rows) r.provider.rowKeyOf(row['key']! as String)]);
      } catch (e, st) {
        FluentLog.report(e, stackTrace: st, tag: 'sync:${route.name}');
      }
    }
  }
}
