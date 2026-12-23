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
  /// it to hand over).
  Future<bool> _claim() async {
    final int now = FluentClock.millis;
    final int until = now + setup.leaseFor.inMilliseconds;
    bool all = true;
    for (final FluentProvider<FluentStorable> p in _books.values) {
      final bool got = await p.bookkeeping((ex) async {
        await ex.rawInsert("INSERT OR IGNORE INTO $_ownerTable (id, owner, kind, alive_until, wanted) VALUES (1, '', '', 0, 0)");
        // Free, ours, run out, or set far ahead by a clock that went back: one statement, so two executors never both win.
        // The app also takes a claim of an earlier app run at once: there is one app, so that run was killed (a restart
        // must not wait for its claim to run out); a worker's claim is respected (it is asked to hand over).
        final int n = await ex.rawUpdate(
          'UPDATE $_ownerTable SET wanted = CASE WHEN owner = ? THEN wanted ELSE 0 END, owner = ?, kind = ?, alive_until = ? '
          "WHERE id = 1 AND (owner = ? OR alive_until <= ? OR alive_until > ?${runner == FluentSyncRunner.app ? " OR kind = 'app'" : ''})",
          [owner, owner, runner.name, until, owner, now, until + setup.leaseFor.inMilliseconds],
        );
        if (n == 0 && runner == FluentSyncRunner.app) await ex.rawUpdate('UPDATE $_ownerTable SET wanted = 1 WHERE id = 1 AND owner <> ?', [owner]);
        return n > 0;
      }, write: true);
      all = all && got;
    }
    _claimLost = !all;
    if (all) _claimedAt = now;
    return all;
  }

  /// Whether the app asked this worker to hand over.
  Future<bool> _handoverWanted() async {
    for (final FluentProvider<FluentStorable> p in _books.values) {
      final List<Map<String, Object?>> r = await p.bookkeeping((ex) => ex.rawQuery('SELECT owner, wanted FROM $_ownerTable WHERE id = 1'), write: false);
      if (r.isNotEmpty && (r.first['wanted'] == 1 || r.first['owner'] != owner)) return true;
    }
    return false;
  }

  /// A worker between two calls: stops when the app asked for the claim, else renews it (a run longer than `leaseFor`
  /// must not let its claim run out while it still sends: the app would take it and both would send).
  /// The app between two calls: when its claim may have run out (it renews every `leaseRenewEvery`; a frozen app or a
  /// clock jump lets more time pass), it takes the claim again and stops when a worker holds it: the worker took a claim
  /// that ran out and sends now (it is asked to hand over).
  Future<bool> _mustYield() async {
    if (runner == FluentSyncRunner.worker) return _appWaits() || await _handoverWanted() || !await _claim();
    if (!_claimLost && FluentClock.millis - _claimedAt < setup.leaseRenewEvery.inMilliseconds) return false;
    if (await _claim()) return false;
    _wakeIn(const Duration(seconds: 5)); // a worker hands over between calls
    return true;
  }

  /// Whether the app waits for the write lock of a database of this run (a signal next to the file): a worker gives
  /// way before its next call, so the app's writes come first.
  bool _appWaits() => _books.values.any((p) => fluentAppIsWaiting(p.db.path));

  /// Gives the claim back (the app takes it at once).
  Future<void> _release() async {
    for (final FluentProvider<FluentStorable> p in _books.values) {
      try {
        await p.bookkeeping((ex) => ex.rawUpdate('UPDATE $_ownerTable SET alive_until = 0, wanted = 0 WHERE id = 1 AND owner = ?', [owner]), write: true);
      } catch (e, st) {
        FluentLog.report(e, stackTrace: st, tag: 'sync:claim');
      }
    }
  }

  // ---------------------------------------------------------------------------------------------------------------
  // State routes: syncWithServer on the engine's triggers
  // ---------------------------------------------------------------------------------------------------------------

  Future<({int sent, int failed, int dead, int pulled, _Failure? failure, String? error})> _runState(_Route r, FluentStateRoute<FluentStorable> route, _Connection net, {required bool force}) async {
    final ({int count, int oldest, int newest}) w = await r.provider.pendingWindow();
    final int now = FluentClock.millis;
    final bool push = route.pushes && w.count > 0 && (force || FluentSyncEngine._due(route.window, w.count, w.oldest, w.newest, now));
    final Duration? every = setup.pullEvery;
    final bool pullDue = r.pullWanted && (force || r.lastPull == 0 || now - r.lastPull >= setup.pullMinInterval.inMilliseconds);
    // A retired account (signed out, draining) only sends: nothing of the server is stored for a user who left.
    final bool pull = route.pulls && !FluentSyncEngine._retired(r) && (pullDue || (every != null && now - r.lastPull >= every.inMilliseconds));
    if (!push && !pull) return (sent: 0, failed: 0, dead: 0, pulled: 0, failure: null, error: null);
    final FluentSyncStrategy strategy = push && pull ? FluentSyncStrategy.full : (push ? FluentSyncStrategy.push : FluentSyncStrategy.pull);
    final bool worker = runner == FluentSyncRunner.worker;
    final FluentSyncResult<Object?> result = await route.run(strategy, deferDeletes: worker ? (keys) => _deferDeletes(r, keys) : null);
    if (result.isSuccess && pull) {
      r.pullWanted = false;
      r.lastPull = FluentClock.millis;
    }
    if (worker && fluentIsBusy(result.error)) {
      // The app holds the file past the worker's wait (its budget, `busyTimeout`): not a failure of the route, the app
      // comes first. What is not stored yet goes with the app or the next run.
      _gaveWay = true;
      return (sent: result.pushed, failed: 0, dead: 0, pulled: result.pulled, failure: null, error: null);
    }
    final _Failure? failure = result.isSuccess ? null : _FluentSyncEngineEvents._classify(result.error);
    if (failure == _Failure.network) {
      net.lost(r);
    } else if (failure != _Failure.other) {
      net.answer();
    }
    if (!result.isSuccess && !result.isCancelled) _reportError(r, result.error ?? FluentSyncException(result.errorMessage ?? 'sync failed', hint: 'Nothing local was lost; the remaining changes are sent with the next sync.'), null, const []);
    return (sent: result.pushed, failed: result.isSuccess ? 0 : 1, dead: 0, pulled: result.pulled, failure: failure, error: result.isSuccess ? null : result.errorMessage);
  }

  /// A worker's pull: deletions the server sent are kept for the app (a worker never deletes).
  Future<void> _deferDeletes(_Route r, List<Object> keys) => r.provider.bookkeeping((ex) async {
    final Batch b = ex.batch();
    for (final Object key in keys) {
      b.rawInsert('INSERT OR IGNORE INTO $_deferredTable (tbl, key) VALUES (?, ?)', [r.provider.tableName, r.provider.rowKeyText(key)]);
    }
    await b.commit(noResult: true);
  }, write: true);

  /// The app applies the deletions a worker received (as the route's `remoteDeletes` says). Only the keys read here
  /// are taken off the list afterwards: one a worker keeps meanwhile (it still syncs another database, or its claim ran
  /// out) waits for the next run instead of being dropped unapplied.
  Future<void> _applyDeferredDeletes() async {
    for (final _Route r in _routes) {
      final FluentRoute route = r.route;
      if (route is! FluentStateRoute) continue;
      try {
        final List<Map<String, Object?>> rows = await r.provider.bookkeeping((ex) => ex.rawQuery('SELECT key FROM $_deferredTable WHERE tbl = ?', [r.provider.tableName]), write: false);
        if (rows.isEmpty) continue;
        final List<String> texts = [for (final Map<String, Object?> row in rows) row['key']! as String];
        final List<Object> keys = [for (final String text in texts) r.provider.rowKeyOf(text)];
        await route.applyDeletes(keys);
        await r.provider.bookkeeping((ex) async {
          // In chunks: old Android SQLite allows 999 bound values per statement (one more for the table).
          for (int i = 0; i < texts.length; i += _deferredPerChunk) {
            final List<String> chunk = texts.sublist(i, math.min(i + _deferredPerChunk, texts.length));
            await ex.rawDelete('DELETE FROM $_deferredTable WHERE tbl = ? AND key IN (${List.filled(chunk.length, '?').join(', ')})', [r.provider.tableName, ...chunk]);
          }
        }, write: true);
      } catch (e, st) {
        FluentLog.report(e, stackTrace: st, tag: 'sync:${route.name}');
      }
    }
  }
}
