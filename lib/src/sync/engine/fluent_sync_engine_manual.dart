// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of 'fluent_sync_engine.dart';

// Owns the claim the app takes outside auto sync: for one `syncWithServer` call, and at a sign-out.

/// The claim to sync one database for a `syncWithServer` call of the app: a background worker that syncs it gives way
/// (it ends the call it started, stores the answer and goes on with its other databases), and none starts on it until
/// the call is over. Calls on several tables of one database share it.
@internal
class FluentManualClaim {
  FluentManualClaim._(this._book) : _owner = FluentSyncProcess.sign('$_manualOwner${DateTime.now().microsecondsSinceEpoch}-${math.Random().nextInt(1 << 30)}');

  /// How long a call waits for the worker to hand over. A worker that hangs in a call does not hold the app up longer:
  /// the app sends itself, with the same idempotency keys.
  static const Duration maxWait = Duration(seconds: 3);

  static const Duration _holdFor = Duration(minutes: 5);

  /// How long a sign-out keeps workers off a database: longer than a background run may last (10 minutes on Android).
  static const Duration _signedOutFor = Duration(minutes: 10);

  /// A claim that ends later than this was written by a clock that went back since: it counts as free. Twice the longest
  /// claim of the library, however short `FluentSyncSetup.leaseFor` is.
  static const Duration clockWrongAfter = Duration(minutes: 20);

  /// Whether a claim that ends at [until] holds at [now]: not over, and not so far ahead that a clock that went back since
  /// wrote it ([clockWrongAfter]).
  static bool isLive(int until, int now) => until > now && until <= now + clockWrongAfter.inMilliseconds;

  /// [isLive] for the claim [row] of the database behind [ex], and its process is not surely gone.
  static bool _holds(DatabaseExecutor ex, Map<String, Object?> row, int now) =>
      isLive((row['alive_until'] as int?) ?? 0, now) && !FluentSyncProcess.isGone(row['owner'] as String?, ex.database.path);

  /// Whether a background worker holds a live claim to sync the database behind [ex].
  static Future<bool> workerHolds(DatabaseExecutor ex) async {
    if ((await ex.rawQuery("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = '$_ownerTable'")).isEmpty) return false;
    final Map<String, Object?>? r = (await ex.rawQuery('SELECT owner, kind, alive_until FROM $_ownerTable WHERE id = 1')).firstOrNull;
    return r != null && r['kind'] == FluentSyncRunner.worker.name && _holds(ex, r, FluentClock.millis);
  }

  /// The claims held (or being taken) now, by database name.
  static final Map<String, FluentManualClaim> _live = {};

  /// Connections whose file has the claim table (made by the app's auto sync; without it no worker syncs the file).
  static final Expando<bool> _known = Expando<bool>('syncOwnerTable');

  final FluentProvider<FluentStorable> _book;
  final String _owner;
  late final Future<void> _taken;

  /// The calls using this claim now; the last one gives it back ([release]).
  int _users = 0;

  /// The claim row was written with [_owner] (taken here, or passed on by auto sync: [_inherit]).
  bool _held = false;

  /// The app held the database already when the first call came (its auto sync, a sign-out): that claim covers the calls,
  /// and auto sync passes its own on to this one when it gives it back first.
  bool _borrowed = false;

  /// [FluentSyncEngine._takenBack] of the database when the claim began.
  int _began = 0;

  /// An answer came after a worker had taken the database over ([stillHeld]).
  bool _lost = false;
  bool get isLost => _lost;
  FluentClockTimer? _renew;

  /// Completes when the last call left: the wait for a worker ends.
  final Completer<void> _over = Completer<void>();

  /// Takes the claim on the database of [provider], or `null` when there is nothing to take: the caller is a worker or
  /// runs in a transaction. While this isolate's auto sync holds the database, the call only counts as a user of it. Never
  /// fails: a claim that cannot be taken is logged and the sync goes on without it. [cancel] ends the wait of this call;
  /// other calls on the database wait on.
  static Future<FluentManualClaim?> take(FluentProvider<FluentStorable> provider, {FluentCancelToken? cancel}) async {
    final String db = provider.dbName;
    if (FluentLifecycleHooks.workerMode || FluentSyncEngine.insideRun || FluentTransactionScope.of(db) != null) return null;
    if (_live[db]?._lost ?? false) _live.remove(db);
    final FluentManualClaim claim = _live[db] ??= FluentManualClaim._(provider).._start();
    claim._users++;
    await (cancel == null ? claim._taken : Future.any([claim._taken, cancel.whenCancelled]));
    return claim;
  }

  void _start() {
    _began = FluentSyncEngine._takenBack[_book.dbName] ?? 0;
    _borrowed = FluentSyncEngine._appOf(FluentDbInternals.spaceOfDb(_book.dbName))?._holds(_book.dbName) ?? false;
    _taken = _borrowed
        ? Future<void>.value()
        : _take().catchError((Object e, StackTrace st) {
            FluentLog.debug('The claim to sync "${_book.dbName}" could not be taken; the sync goes on without it: ${FluentLog.redactError(e)}', tag: 'sync:claim');
          });
  }

  /// Whether the database is still the app's, asked in the transaction that stores an answer: a worker that took it over
  /// meanwhile (the app was frozen past its claim) may have stored newer rows. `true` for a claim that was never taken.
  Future<bool> stillHeld(DatabaseExecutor ex) async {
    if (!_held && !_borrowed) return true;
    if (await FluentSyncEngine._appHolds(ex, _book.dbName, _began)) return true;
    _lost = true;
    return false;
  }

  /// Auto sync gives the claim of [owner] back while calls still use it: it goes on as this one. Returns whether it did
  /// (`false`: no call is left). Runs in the transaction that would free the claim.
  Future<bool> _inherit(DatabaseExecutor ex, String owner) async {
    if (_users == 0) return false;
    _hold(); // before the write: a call that ends now gives it back after this transaction
    await ex.rawUpdate("UPDATE $_ownerTable SET owner = ?, kind = 'app', alive_until = ?, wanted = 0 WHERE id = 1 AND owner = ?", [_owner, FluentClock.millis + _holdFor.inMilliseconds, owner]);
    return true;
  }

  void _hold() {
    _held = true;
    _renew ??= FluentClockTimer(_holdFor ~/ 2, () => _update(_holdFor), tag: 'sync:manual');
  }

  static Future<bool> _hasTable(DatabaseExecutor ex) async {
    if (_known[ex.database] ?? false) return true;
    if ((await ex.rawQuery("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = '$_ownerTable'")).isEmpty) return false;
    return _known[ex.database] = true;
  }

  Future<void> _take() async {
    if (!await _book.bookkeeping(_hasTable, write: false)) return;
    Duration waited = Duration.zero;
    for (Duration pause = const Duration(milliseconds: 25);; pause *= 2) {
      final bool force = waited >= maxWait;
      final bool worker = await _book.bookkeeping((ex) => _ask(ex, force: force), write: true);
      if (!worker) return;
      if (waited == Duration.zero) FluentLog.debug('A background worker syncs "${_book.dbName}"; it is asked to give way', tag: 'sync:claim');
      if (pause > const Duration(milliseconds: 200)) pause = const Duration(milliseconds: 200);
      await Future.any([Future<void>.delayed(pause), _over.future]);
      waited += pause;
    }
  }

  /// Takes a claim that is free, ran out, is of a process that is gone, or (with [force]) is a worker's; else asks the worker to hand over. Returns
  /// whether a worker still holds it. A claim of the app itself (auto sync in another state) stays as it is.
  Future<bool> _ask(DatabaseExecutor ex, {required bool force}) async {
    if (_over.isCompleted) return false; // every call was cancelled meanwhile
    final int now = FluentClock.millis;
    await ex.rawInsert("INSERT OR IGNORE INTO $_ownerTable (id, owner, kind, alive_until, wanted) VALUES (1, '', '', 0, 0)");
    final Map<String, Object?> row = (await ex.rawQuery('SELECT owner, kind, alive_until FROM $_ownerTable WHERE id = 1')).first;
    final bool live = _holds(ex, row, now);
    if (live && row['kind'] != FluentSyncRunner.worker.name) {
      _borrowed = true;
      _began = FluentSyncEngine._takenBack[_book.dbName] ?? 0;
      return false;
    }
    if (live && !force) {
      await ex.rawUpdate('UPDATE $_ownerTable SET wanted = 1 WHERE id = 1');
      return true;
    }
    await ex.rawUpdate("UPDATE $_ownerTable SET owner = ?, kind = 'app', alive_until = ?, wanted = 0 WHERE id = 1", [_owner, now + _holdFor.inMilliseconds]);
    if (row['kind'] == FluentSyncRunner.worker.name) _began = FluentSyncEngine._tookBack(_book.dbName);
    _hold();
    return false;
  }

  /// Ends one use of the claim; the last one gives it back. The next claim of the database cannot meet this one half
  /// given back: its first read is queued behind the write of [_ask], so it asks after the write here.
  Future<void> release() async {
    if (--_users > 0) return;
    if (identical(_live[_book.dbName], this)) _live.remove(_book.dbName);
    _over.complete();
    await _taken;
    _renew?.cancel();
    if (_held) await _update(Duration.zero);
  }

  Future<void> _update(Duration holdFor) async {
    try {
      final int until = holdFor == Duration.zero ? 0 : FluentClock.millis + holdFor.inMilliseconds;
      await _book.bookkeeping((ex) => ex.rawUpdate('UPDATE $_ownerTable SET alive_until = ? WHERE id = 1 AND owner = ?', [until, _owner]), write: true);
    } catch (e) {
      FluentLog.debug('The claim to sync "${_book.dbName}" was not updated (it runs out by itself): ${FluentLog.redactError(e)}', tag: 'sync:claim');
    }
  }

  /// A sign-out that closes or deletes the database behind [ex]: a worker that syncs it now is asked to stop (it ends
  /// the call it started and sends nothing more), a run that has not come to it yet finds it taken. Returns whether a
  /// worker holds it now.
  static Future<bool> keepWorkersOff(DatabaseExecutor ex) async {
    if ((await ex.rawQuery("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = '$_ownerTable'")).isEmpty) return false;
    final int now = FluentClock.millis;
    if (await workerHolds(ex)) {
      await ex.rawUpdate('UPDATE $_ownerTable SET wanted = 1 WHERE id = 1');
      return true;
    }
    await ex.rawInsert("INSERT OR REPLACE INTO $_ownerTable (id, owner, kind, alive_until, wanted) VALUES (1, '${_manualOwner}sign-out', 'app', ?, 0)", [now + _signedOutFor.inMilliseconds]);
    return false;
  }
}
