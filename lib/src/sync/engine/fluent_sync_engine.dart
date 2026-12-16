// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

// The sync engine: one executor per isolate for every route (state and event), its claim to sync (shared by the app
// and background workers through the database), triggers, reports and retention.

import 'dart:async';
import 'dart:convert';
import 'dart:io' show HandshakeException, HttpException, SocketException, TlsException;
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show internal, visibleForTesting;
import 'package:flutter/widgets.dart' show AppLifecycleState, WidgetsBinding, WidgetsBindingObserver;
import 'package:sqflite/sqflite.dart';

import '../../internal.dart';

const String _ownerTable = '__fluent_sync_owner';
const String _runsTable = '__fluent_sync_runs';
const String _deferredTable = '__fluent_deferred_deletes';
const String _outbox = '__fluent_outbox';
const String _attemptsTable = '__fluent_outbox_attempts';
const int _maxRuns = 100;
const Duration _maxOfflineWait = Duration(minutes: 5);

/// The handle of a running auto sync ([FluentDb.autoSync]).
class FluentAutoSync {
  FluentAutoSync._(this._engine);

  final FluentSyncEngine _engine;

  /// Sends and fetches everything now, without waiting for windows or backoff (a pull-to-refresh, a "sync" button);
  /// routes paused by the server (401 / 403) are tried again. [routes] limits the run to these route names.
  Future<FluentSyncRunReport> syncNow({List<String>? routes}) => _engine.run(force: true, only: routes?.toSet(), pull: true);

  /// The state of auto sync now, and again whenever it changes.
  Stream<FluentAutoSyncStatus> get status => _engine.statusStream;

  /// The latest state.
  FluentAutoSyncStatus get current => _engine.current;

  /// What the running sync does, after every call: changes waiting at the start, sent, failed, refused, calls in
  /// flight, the route working now. Made only while someone listens (nothing is kept or computed otherwise).
  ///
  /// ```dart
  /// sync.progress.listen((p) => setState(() => _bar = p.total == 0 ? null : p.sent / p.total));
  /// ```
  Stream<FluentSyncProgress> get progress => _engine.progressStream;

  /// Entries of the routes (newest first): rows, deletions and events, sent or waiting, with attempts and errors.
  Future<List<FluentOutboxEntry<Object?>>> entries({String? route, FluentOutboxStatus? status, int limit = 200}) => _engine.entries(route: route, status: status, limit: limit);

  /// [entries] now, and again after every run and every change of the routes' tables.
  Stream<List<FluentOutboxEntry<Object?>>> watchEntries({String? route, FluentOutboxStatus? status, int limit = 200}) => _engine.watchEntries(route: route, status: status, limit: limit);

  /// Counts and times of every route.
  Future<FluentSyncStats> stats() => _engine.stats();

  /// Sends a failed or refused event entry again (a new count of attempts).
  Future<bool> retry(FluentOutboxEntry<Object?> entry) => _engine.retry(entry);

  /// Sends every failed and refused event entry (of [route]) again; returns how many.
  Future<int> retryFailed({String? route}) => _engine.retryAll(route);

  /// Drops a waiting, failed or refused event entry: it is never sent (kept as `discarded` until `keepDead`).
  Future<bool> discard(FluentOutboxEntry<Object?> entry) => _engine.discard(entry);

  /// The kept tries of [entry], newest first (with `FluentSyncSetup.keepAttempts`; empty without).
  Future<List<FluentSyncAttempt>> attempts(FluentOutboxEntry<Object?> entry) => _engine.attempts(entry);

  /// Forgets everything of the sync, e.g. at sign-out (the next user must not send the last one's changes): waiting,
  /// failed and refused entries, the changes of mirrored tables not sent yet (their rows stay, counted as synced; a
  /// `unsentChangesDiscarded` warning says how many), the pull state (the next pull asks for everything), deletions a
  /// worker kept, run reports, paused routes. A running call ends first. With [keepPending] the waiting changes stay
  /// (they go with the next sync). The rows themselves stay: `clearTable()` / `FluentDb.clear()` remove them.
  Future<void> reset({bool keepPending = false}) => _engine.reset(keepPending: keepPending);

  /// Reports of background worker runs that did something (see `FluentSyncSetup.keepRuns`).
  Future<List<FluentSyncRunReport>> backgroundRuns() => _engine.backgroundRuns();

  /// Stops auto sync (a started call is awaited; its claim is released). `FluentDb.close` stops it too.
  Future<void> stop() => _engine.stop();

  /// Forwards an app lifecycle change (tests; the app's own changes arrive by themselves).
  @visibleForTesting
  Future<void> handleLifecycle(AppLifecycleState state) => _engine._lifecycle(state);
}

/// Why a call failed: no answer ([network]), an answer that may be another one later ([server]: 408, 429, 5xx), an
/// answer that stays ([auth], [client]), or an error of the callback ([other]).
enum _Failure { network, server, auth, client, other }

/// Failures in a row after which a route stops for the run and backs off (one failed call is about its entry only).
const int _failuresInARow = 3;

/// The connection during a run: calls without an answer in a row, over all routes.
class _Connection {
  int _lost = 0;
  final Set<_Route> _by = {};

  /// Whether the server answered in this run (an error status is an answer).
  bool answered = false;

  void answer() {
    _lost = 0;
    _by.clear();
    answered = true;
  }

  void lost(_Route r) {
    _lost++;
    _by.add(r);
  }

  /// Several routes lost their connection one after the other: the rest would fail the same way. One route alone stops
  /// by itself (its server may be down while the others answer).
  bool get down => _lost >= _failuresInARow && _by.length > 1;

  /// Whether the run says the device is offline.
  bool get offline => down || (_lost > 0 && !answered);
}

/// One answered call of an event route, not stored yet.
class _Answer {
  _Answer(this.r, this.route, this.taken, this.results, this.error, this.stack, this.failure, this.text, this.at);

  final _Route r;
  final FluentEventRoute<FluentStorable> route;
  final List<Map<String, Object?>> taken;
  final List<FluentSendResult>? results;
  final Object? error;
  final StackTrace? stack;
  final _Failure? failure;
  final String? text;
  final int at;

  /// The wait the server's rate limit asked for (`Retry-After`), if any.
  Duration? get throttled {
    final FluentSendResult? r = results?.firstOrNull;
    return r is FluentThrottledResult ? r.after : null;
  }
}

/// A route of the setup with its provider and run state.
class _Route {
  _Route(this.route, this.provider, {this.account});

  final FluentRoute route;
  final FluentProvider<FluentStorable> provider;

  /// The account of an account route ([FluentSyncSetup.accountRoutes]); `null` for a shared route.
  final String? account;

  /// Its database is closing or closed: no run takes it any more (a run that started before skips it).
  bool gone = false;
  bool needsAttention = false;
  int failures = 0;
  int retryAt = 0; // epoch ms: a route that failed as a whole backs off in memory (entries keep their own in the table)
  bool lostConnection = false; // the backoff is about the network: back online ends it
  int throttledUntil = 0; // epoch ms: the server's Retry-After
  bool pullWanted = true;
  int lastPull = 0;

  /// The waiting changes the last look at the window found (-1: not looked yet) and the rows changed since: while a
  /// wake-up is armed, only reaching `maxItems` can make the route due sooner (a new change moves `quiet` later).
  int seen = -1;
  int changedSince = 0;

  String get db => provider.dbName;
}

/// The engine of one auto sync or worker run (internal).
@internal
class FluentSyncEngine with WidgetsBindingObserver {
  FluentSyncEngine._(this.setup, this.runner) : owner = '${runner.name}-${DateTime.now().microsecondsSinceEpoch}-${math.Random().nextInt(1 << 30)}';

  /// The engine of the running auto sync of this isolate, if any.
  static FluentSyncEngine? _app;

  /// The last pull of any route of [accountId] in this isolate's auto sync; `null` before the first or without one.
  @internal
  static DateTime? lastPullOf(String accountId) {
    int last = 0;
    for (final _Route r in _app?._routes ?? const <_Route>[]) {
      if (r.account == accountId && !r.gone && r.lastPull > last) last = r.lastPull;
    }
    return last == 0 ? null : DateTime.fromMillisecondsSinceEpoch(last);
  }

  /// The setup.
  final FluentSyncSetup setup;

  /// App or worker.
  final FluentSyncRunner runner;

  /// This engine's claim id.
  final String owner;

  // Databases join and leave at run time (accounts): [_routes], [_books] and [_tables] are replaced, never changed in
  // place, so a loop that awaits inside keeps iterating the version it started with.
  List<_Route> _routes = const [];
  Map<String, FluentProvider<FluentStorable>> _books = const {}; // a provider per database, for bookkeeping SQL
  Set<String> _tables = const {}; // '<db>/<table>' of every route: the change trigger listens to these

  /// Joins and leaves of databases, one at a time in call order ([_joinDb], [_leaveDb]).
  Future<void> _membership = Future<void>.value();


  /// A [_checkDrains] runs now.
  bool _checkingDrains = false;

  /// Zone key marking the code of a run (also the route callbacks it calls): a database closed from there does not wait
  /// for the run, which waits for that callback.
  static final Object _runZoneKey = Object();

  /// Whether the caller runs inside a sync run of an engine (its route callbacks included).
  static bool get insideRun => Zone.current[_runZoneKey] != null;
  Future<FluentSyncRunReport>? _running;
  bool _again = false;
  bool _againForce = false;
  Set<String>? _againOnly;
  Duration? _againBudget;

  /// An answer of the running run failed in a way a later try may fix (see [FluentSyncRunReport.retryLater]).
  bool _retryLater = false;
  bool _stopped = false;
  bool _resetting = false;

  /// The id of the running run: an entry tried in this run is not taken again in it (a retryLater without a wait is
  /// not a loop). Random start: runs of other executors never share it.
  int _runId = math.Random().nextInt(1 << 30) * 1024;
  bool _foreground = true;

  /// Runs in a row that moved nothing (entries held by a refused one, not ready, the file taken, rows the server
  /// refuses): what is "due" then cannot go now, so the next run by itself waits longer each time.
  int _idleRuns = 0;
  bool? _online;
  int _offlineTries = 0;
  int _wakeAt = 0;
  FluentClockTimer? _wake;
  FluentClockTimer? _lease;
  FluentClockTimer? _pullTimer;
  Timer? _debounce;
  StreamSubscription<FluentChangeEvent<dynamic>>? _changes;
  StreamSubscription<bool>? _reach;
  bool _observing = false;
  int _lastPurge = 0;
  final Map<String, int> _dataVersions = {};
  final StreamController<FluentAutoSyncStatus> _status = StreamController<FluentAutoSyncStatus>.broadcast();
  final StreamController<void> _changed = StreamController<void>.broadcast();
  FluentAutoSyncStatus _current = const FluentAutoSyncStatus();
  FluentSyncRunReport? _lastRun;
  String? _lastError;
  List<FluentSyncRunReport> _unseen = const [];

  /// The status stream (current value first).
  ///
  /// A controller, not `async*`: the changes are listened to before the first value goes out (none is lost between the
  /// two), and a cancel ends at once.
  Stream<FluentAutoSyncStatus> get statusStream {
    StreamSubscription<FluentAutoSyncStatus>? changes;
    late final StreamController<FluentAutoSyncStatus> c;
    c = StreamController<FluentAutoSyncStatus>(
      onListen: () {
        c.add(_current);
        changes = _status.stream.listen(c.add, onDone: c.close);
      },
      onCancel: () => changes?.cancel(),
    );
    return c.stream;
  }

  /// The latest status.
  FluentAutoSyncStatus get current => _current;

  // Progress of the running run: plain counters; events are made only while [progressStream] has a listener.
  StreamController<FluentSyncProgress>? _progress;
  bool _pRunning = false;
  String? _pRoute;
  int _pInFlight = 0, _pTotal = 0, _pSent = 0, _pFailed = 0, _pDead = 0;

  FluentSyncProgress get _progressNow => FluentSyncProgress(running: _pRunning, route: _pRoute, inFlight: _pInFlight, total: _pTotal, sent: _pSent, failed: _pFailed, dead: _pDead);

  /// The progress stream: created on the first listener, dropped with the last one (the app only).
  Stream<FluentSyncProgress> get progressStream {
    final StreamController<FluentSyncProgress> c = _progress ??= StreamController<FluentSyncProgress>.broadcast(
      onCancel: () {
        final StreamController<FluentSyncProgress>? old = _progress;
        _progress = null;
        unawaited(old?.close());
      },
    );
    return Stream<FluentSyncProgress>.multi((m) {
      m.add(_progressNow);
      final StreamSubscription<FluentSyncProgress> sub = c.stream.listen(m.add, onDone: m.close);
      m.onCancel = sub.cancel;
    });
  }

  void _emitProgress() {
    final StreamController<FluentSyncProgress>? c = _progress;
    if (c != null && c.hasListener && !c.isClosed) c.add(_progressNow);
  }

  void _progressStart(int total) {
    if (runner != FluentSyncRunner.app) return;
    _pRunning = true;
    _pRoute = null;
    _pTotal = total;
    _pInFlight = _pSent = _pFailed = _pDead = 0;
    _emitProgress();
  }

  void _progressRoute(String name) {
    if (runner != FluentSyncRunner.app) return;
    _pRoute = name;
    _emitProgress();
  }

  void _progressCall(String name, int calls) {
    if (runner != FluentSyncRunner.app) return;
    _pRoute = name;
    _pInFlight += calls;
    _emitProgress();
  }

  /// A call was answered: it is no longer in flight, though its outcome is stored with the next round (counted then).
  void _progressAnswered() {
    if (runner != FluentSyncRunner.app) return;
    if (_pInFlight > 0) _pInFlight--;
    _emitProgress();
  }

  void _progressDone(int sent, int failed, int dead) {
    if (runner != FluentSyncRunner.app) return;
    _pSent += sent;
    _pFailed += failed;
    _pDead += dead;
    _emitProgress();
  }

  void _progressEnd() {
    if (runner != FluentSyncRunner.app || !_pRunning) return;
    _pRunning = false;
    _pRoute = null;
    _pInFlight = 0;
    _emitProgress();
  }

  // ---------------------------------------------------------------------------------------------------------------
  // Start
  // ---------------------------------------------------------------------------------------------------------------

  /// Starts auto sync in the app (`FluentDb.autoSync`).
  static Future<FluentAutoSync> startApp(FluentSyncSetup Function() build) async {
    final FluentSyncSetup setup = build();
    await _app?.stop();
    final FluentSyncEngine e = FluentSyncEngine._(setup, FluentSyncRunner.app);
    await e._open();
    _app = e;
    FluentLifecycleHooks.beforeClose.add(e._onClose);
    FluentLifecycleHooks.afterOpenDatabase.add(e._onDbOpened);
    FluentLifecycleHooks.beforeCloseDatabase.add(e._onDbClosing);
    FluentLifecycleHooks.beforeRetire.add(e._onRetire);
    FluentLifecycleHooks.afterRetire.add(e._onRetired);
    await e._joinOpenAccounts();
    await e._purge(force: true);
    e._unseen = [...e._unseen, ...await e._takeUnseenRuns()]; // accounts that joined above took theirs already
    await e._claim(); // the claim tells workers the app syncs
    e._startTriggers();
    await e._publish();
    unawaited(e.run(pull: true));
    return FluentAutoSync._(e);
  }

  /// One worker run (`FluentDb.runSync`): opens the databases without anything that deletes, syncs within [budget]
  /// unless the app holds the claim, closes. Never throws: failures are in the report.
  static Future<FluentSyncRunReport> runWorker(FluentSyncSetup Function() build, {Duration? budget}) async {
    final DateTime started = FluentClock.now();
    // Called in the app's own isolate (its databases are open): they stay open and the app stays the app. With auto
    // sync running there is nothing left for a worker to do.
    final bool own = !FluentDb.isOpen();
    if (!own && _app != null && !_app!._stopped) {
      return FluentSyncRunReport(runner: FluentSyncRunner.worker, startedAt: started, endedAt: FluentClock.now(), skipped: FluentSyncSkip.appActive);
    }
    if (own) FluentLifecycleHooks.workerMode = true;
    FluentSyncEngine? e;
    try {
      final FluentSyncSetup setup = build();
      e = FluentSyncEngine._(setup, FluentSyncRunner.worker);
      await e._open();
      await e._joinOpenAccounts();
      if (setup.accountRoutes == null || !FluentDbInternals.hasAccountGroups) return await e.run(force: true, pull: true, budget: budget);
      return await e._runAccounts(budget);
    } catch (err, st) {
      if (err is FluentException && err.code == FluentErrorCode.migrationRefused) {
        FluentLog.debug('Background sync skipped: ${err.message}', tag: 'sync:worker');
        return FluentSyncRunReport(runner: FluentSyncRunner.worker, startedAt: started, endedAt: FluentClock.now(), skipped: FluentSyncSkip.schemaOutdated);
      }
      FluentLog.report(err, stackTrace: st, tag: 'sync:worker');
      return FluentSyncRunReport(runner: FluentSyncRunner.worker, startedAt: started, endedAt: FluentClock.now(), errors: [FluentLog.redactError(err)], retryLater: true);
    } finally {
      try {
        if (e != null) await e._release();
        if (own) await FluentDb.close();
      } catch (err, st) {
        FluentLog.report(err, stackTrace: st, tag: 'sync:worker');
      }
      if (own) FluentLifecycleHooks.workerMode = false;
    }
  }

  /// The databases a worker run takes routes of ([_runAccounts]); `null`: every joined one.
  Set<String>? _runDbs;

  /// A worker run with account groups: the shared routes first, then every known account the registry lists, one after
  /// another within [budget] (the last active one, then the signed-out ones still sending, then the others, most
  /// recently used first). Each account's files are opened (never created: an account group without a file is left
  /// out), its routes join, one run syncs them, and the account closes again before the next one. A retired account only
  /// sends (its drain ends in the app, which deletes it and calls `onDrained`; one whose drain ran out is left for the
  /// app to delete). An account whose file the app has not migrated yet is skipped; a run the app holds the claim for,
  /// or one without a network, ends the whole worker run. The reports are added up.
  Future<FluentSyncRunReport> _runAccounts(Duration? budget) async {
    final int? end = budget == null ? null : FluentClock.millis + budget.inMilliseconds;
    Duration? left() => end == null ? null : Duration(milliseconds: math.max(0, end - FluentClock.millis));
    final List<FluentAccount> accounts = await FluentDbInternals.workerAccounts();
    final List<FluentSyncRunReport> reports = [];
    _runDbs = {for (final _Route r in _routes) r.db};
    try {
      // The shared routes (none: no run, so an empty run never hides why the account runs did nothing).
      if (_routes.isNotEmpty || accounts.isEmpty) reports.add(await run(force: true, pull: true, budget: left()));
      for (final FluentAccount a in accounts) {
        final FluentSyncSkip? last = reports.lastOrNull?.skipped;
        if (last == FluentSyncSkip.appActive || last == FluentSyncSkip.offline || last == FluentSyncSkip.notReady) break;
        if (end != null && FluentClock.millis >= end) break;
        if (_stopped) break;
        if (FluentDbInternals.isRetired(a.id) && FluentDbInternals.drainExpired(a.id)) continue; // the app deletes it
        List<String> dbs = const [];
        final bool wasOpen = FluentDbInternals.openAccounts.contains(a.id); // the app's own: it stays open
        try {
          dbs = await FluentDbInternals.openAccountFiles(a.id);
          for (final String db in dbs) {
            await _joinDb(db);
          }
          final Set<String> joined = {for (final String db in dbs) if (_books.containsKey(db)) db};
          if (joined.isEmpty) continue;
          _runDbs = joined;
          reports.add(await run(force: true, pull: true, budget: left()));
        } on FluentException catch (err) {
          if (err.code != FluentErrorCode.migrationRefused) rethrow;
          FluentLog.debug('Background sync skipped an account: ${err.message}', tag: 'sync:worker', context: {'account': FluentAccountIds.label(a.id)});
        } finally {
          for (final String db in dbs) {
            await _leaveDb(db);
          }
          if (dbs.isNotEmpty && !wasOpen) await FluentDbInternals.closeAccount(a.id);
        }
      }
    } finally {
      _runDbs = null;
    }
    return _addUp(reports);
  }

  /// One report of the runs of a worker over its accounts: counts and errors added; skipped (why the last skipped run
  /// was) only when no run did anything.
  FluentSyncRunReport _addUp(List<FluentSyncRunReport> reports) {
    if (reports.isEmpty) return FluentSyncRunReport(runner: runner, startedAt: FluentClock.now(), endedAt: FluentClock.now());
    if (reports.length == 1) return reports.single;
    final Map<String, int> routes = {};
    for (final FluentSyncRunReport r in reports) {
      r.routes.forEach((name, n) => routes[name] = (routes[name] ?? 0) + n);
    }
    final bool nothing = reports.every((r) => r.isEmpty);
    final FluentSyncSkip? why = reports.lastWhere((r) => r.skipped != null, orElse: () => reports.last).skipped;
    return FluentSyncRunReport(
      runner: reports.first.runner,
      startedAt: reports.first.startedAt,
      endedAt: reports.last.endedAt,
      sent: reports.fold(0, (s, r) => s + r.sent),
      failed: reports.fold(0, (s, r) => s + r.failed),
      dead: reports.fold(0, (s, r) => s + r.dead),
      pulled: reports.fold(0, (s, r) => s + r.pulled),
      skipped: nothing ? why : null,
      errors: [for (final FluentSyncRunReport r in reports) ...r.errors],
      routes: routes,
      waiting: reports.last.waiting,
      retryLater: reports.any((r) => r.retryLater),
    );
  }

  Future<void> _open() async {
    if (setup.leaseFor < setup.leaseRenewEvery * 2) {
      FluentLog.issue(
        FluentIssueKind.configFallback,
        'FluentSyncSetup.leaseFor (${setup.leaseFor}) is shorter than twice leaseRenewEvery (${setup.leaseRenewEvery}); the claim could run out between renewals.',
        subject: 'leaseFor',
        tag: 'sync:setup',
        hint: 'Use leaseFor >= 2 x leaseRenewEvery (defaults: renew every 2 min, hold 5 min).',
      );
    }
    final Set<String> names = {};
    for (final FluentRoute r in setup.routes) {
      if (!names.add(r.name)) {
        throw FluentConfigException('Two routes of the sync setup are called "${r.name}".', hint: 'Give every route its own name (FluentRoute.state(name: ...), the first argument of FluentRoute.event).');
      }
    }
    if (!FluentDb.isOpen()) await FluentDb.init(setup.groups, config: setup.config);
    for (final FluentRoute r in setup.routes) {
      if (r.dbKey == null && FluentDbInternals.accountGroupOf(modelType: r.modelType) != null) {
        throw FluentConfigException(
          'The route "${r.name}" sends ${r.modelType}, a model of the account group "${FluentDbInternals.accountGroupOf(modelType: r.modelType)!.name}", but it is listed in FluentSyncSetup.routes.',
          hint: 'Move it to FluentSyncSetup.accountRoutes: (account) => [...]; each account then syncs its own database.',
        );
      }
    }
    final List<_Route> shared = [for (final FluentRoute r in setup.routes) _Route(r, r.resolveProvider())];
    _checkAfter(shared);
    _checkSyncable(shared);
    _routes = shared;
    final Map<String, FluentProvider<FluentStorable>> books = {};
    for (final _Route r in shared) {
      books.putIfAbsent(r.db, () => r.provider);
    }
    _books = books;
    _tables = {for (final _Route r in shared) '${r.db}/${r.provider.tableName}'};
    _setCaptures(shared);
    for (final FluentProvider<FluentStorable> p in _books.values) {
      await _prepareDb(p);
    }
  }

  /// A state route needs a [FluentSyncable] provider.
  static void _checkSyncable(List<_Route> routes) {
    for (final _Route r in routes) {
      final FluentRoute route = r.route;
      if (route is FluentStateRoute && route.syncable == null) {
        throw FluentConfigException('The route "${route.name}" mirrors "${r.provider.tableName}", whose provider is not FluentSyncable.', hint: 'Add `with FluentSyncable<Model>` to the provider of "${r.provider.tableName}".');
      }
    }
  }

  /// Event routes capture the changes of their tables from now on (before any write of a run). A provider gets the
  /// captures of all its event routes at once.
  static void _setCaptures(List<_Route> routes) {
    final Map<FluentProvider<FluentStorable>, List<FluentEventCapture>> captures = {};
    for (final _Route r in routes) {
      final FluentRoute route = r.route;
      if (route is FluentEventRoute) (captures[r.provider] ??= []).add(FluentEventCapture(route.name, route.test, coalesce: route.coalesce));
    }
    for (final MapEntry<FluentProvider<FluentStorable>, List<FluentEventCapture>> e in captures.entries) {
      e.key.setEventCaptures(e.value);
    }
  }

  /// The sync tables of the database of [p]: made by the app, only checked by a worker (which creates nothing).
  Future<void> _prepareDb(FluentProvider<FluentStorable> p) async {
    if (runner == FluentSyncRunner.worker) {
      // A worker creates nothing: the tables come from the app's auto sync.
      final List<Map<String, Object?>> found = await p.bookkeeping(
        (ex) => ex.rawQuery(
          "SELECT COUNT(*) AS n FROM sqlite_master WHERE type = 'table' AND name IN ('$_ownerTable', '$_runsTable', '$_deferredTable', '$_outbox'${setup.keepAttempts > 0 ? ", '$_attemptsTable'" : ''})",
        ),
        write: false,
      );
      if (found.first['n'] != (setup.keepAttempts > 0 ? 5 : 4)) {
        throw FluentSchemaException('The sync tables of "${p.dbName}" do not exist yet; a background worker never creates them.', code: FluentErrorCode.migrationRefused, hint: 'Start FluentDb.autoSync in the app once.');
      }
      return;
    }
    await p.bookkeeping((ex) => _ensureTables(ex), write: true);
  }

  // ---------------------------------------------------------------------------------------------------------------
  // Accounts: databases join and leave at run time
  // ---------------------------------------------------------------------------------------------------------------

  /// Joins every account database open now (at start).
  Future<void> _joinOpenAccounts() async {
    for (final String db in List.of(FluentOutboxCore.accountsByDb.keys)) {
      await _joinDb(db);
    }
  }

  /// The hook of a database opened at run time: an account database joins.
  Future<void> _onDbOpened(String dbName) => _joinDb(dbName);

  /// The hook of a database about to close: its routes leave (a running run ends first).
  Future<void> _onDbClosing(String dbName) => _leaveDb(dbName);

  /// Runs [body] after every join / leave asked for before it.
  Future<void> _member(Future<void> Function() body) {
    final Future<void> next = _membership.then((_) => body());
    _membership = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  /// Adds the routes of the account database [dbName] ([FluentSyncSetup.accountRoutes] of its account, bound to its
  /// database). Nothing for a database of no account, without `accountRoutes`, when the app's function returns no route
  /// for it, or when it already syncs. A route of a model that is not in this database's account group is left out
  /// (another account group's database joins on its own). A failing setup is reported; the account then does not sync.
  Future<void> _joinDb(String dbName) => _member(() async {
    final String? accountId = FluentOutboxCore.accountsByDb[dbName];
    final List<FluentRoute>? Function(FluentAccount account)? build = setup.accountRoutes;
    if (_stopped || accountId == null || build == null || _books.containsKey(dbName)) return;
    try {
      final FluentAccount account = _publicAccount(
        await FluentAccountRegistry.instance.get(accountId) ?? FluentAccount(id: accountId, state: FluentAccountState.open, createdAt: FluentClock.now(), lastUsed: FluentClock.now()),
      );
      final List<FluentRoute> all = build(account) ?? const [];
      final Set<String> names = {};
      final List<_Route> routes = [];
      for (final FluentRoute r in all) {
        if (!names.add(r.name)) {
          throw FluentConfigException('Two routes of FluentSyncSetup.accountRoutes are called "${r.name}".', hint: 'Give every route of one account its own name.');
        }
        final FluentAccountGroup? group = FluentDbInternals.accountGroupOf(modelType: r.modelType);
        if (group == null) {
          throw FluentConfigException(
            'The route "${r.name}" of FluentSyncSetup.accountRoutes sends ${r.modelType}, which is not a model of an account group.',
            hint: 'List routes of shared models in FluentSyncSetup.routes, and routes of FluentGroup.account models in accountRoutes.',
          );
        }
        if (group.dbNameOf(accountId) != dbName) continue;
        final FluentRoute bound = r.bindTo(FluentDbKey(dbName));
        routes.add(_Route(bound, bound.resolveProvider(), account: accountId));
      }
      if (routes.isEmpty || _stopped) return;
      _checkAfter(routes);
      _checkSyncable(routes);
      await _prepareDb(routes.first.provider);
      if (_stopped) return;
      _setCaptures(routes);
      _routes = [..._routes, ...routes];
      _books = {..._books, dbName: routes.first.provider};
      _tables = {..._tables, for (final _Route r in routes) '${r.db}/${r.provider.tableName}'};
      if (runner == FluentSyncRunner.app) _unseen = [..._unseen, ...await _takeUnseenRunsOf(routes.first.provider)];
      FluentLog.debug('Account database joined sync', tag: 'sync:accounts', context: {'db': dbName, 'routes': routes.length});
    } on FluentConfigException catch (e) {
      // The app's setup is wrong: a warning with the fix, the account stays without sync, nothing else stops.
      FluentLog.issue(
        FluentIssueKind.configFallback,
        'An account does not sync: ${e.message}',
        database: dbName,
        subject: 'accountRoutes',
        tag: 'sync:accounts',
        hint: e.hint ?? 'Fix FluentSyncSetup.accountRoutes.',
      );
      return;
    } catch (e, st) {
      if (e is FluentSchemaException && e.code == FluentErrorCode.migrationRefused) {
        // A worker found no sync tables in this account's file (the app never synced it): the app makes them.
        FluentLog.debug('Account database not synced in the background: ${e.message}', tag: 'sync:accounts', context: {'db': dbName});
        return;
      }
      FluentLog.report(e, stackTrace: st, tag: 'sync:accounts');
      return;
    }
    if (runner == FluentSyncRunner.app) {
      await _publish();
      unawaited(run(pull: true));
    }
  });

  /// Removes the routes of [dbName] before it closes: no run takes them any more; a running run ends first (unless the
  /// close comes from inside the run, e.g. a sign-out in a route callback, which would wait for itself); their captures
  /// end and the claim on the file is given back.
  Future<void> _leaveDb(String dbName) => _member(() async {
    final List<_Route> leaving = [for (final _Route r in _routes) if (r.db == dbName) r];
    final FluentProvider<FluentStorable>? book = _books[dbName];
    if (leaving.isEmpty && book == null) return;
    for (final _Route r in leaving) {
      r.gone = true;
    }
    _routes = [for (final _Route r in _routes) if (r.db != dbName) r];
    _tables = {for (final _Route r in _routes) '${r.db}/${r.provider.tableName}'};
    _books = {for (final MapEntry<String, FluentProvider<FluentStorable>> e in _books.entries) if (e.key != dbName) e.key: e.value};
    _dataVersions.remove(dbName);
    if (!identical(Zone.current[_runZoneKey], this)) {
      try {
        await _running;
      } catch (_) {
        // reported by the run
      }
    }
    for (final _Route r in leaving) {
      r.provider.setEventCaptures(const []);
    }
    if (book != null) {
      try {
        await book.bookkeeping((ex) => ex.rawUpdate('UPDATE $_ownerTable SET alive_until = 0, wanted = 0 WHERE id = 1 AND owner = ?', [owner]), write: true);
      } catch (e, st) {
        FluentLog.report(e, stackTrace: st, tag: 'sync:claim');
      }
    }
    FluentLog.debug('Database left sync', tag: 'sync:accounts', context: {'db': dbName});
    if (!_stopped) await _publish();
  });

  /// The account [accountId] signs out with `FluentDb.signOut()` (before its unsent changes are counted): the routes
  /// with `afterSignOut: drop` forget theirs (event entries discarded, pending rows of a state route counted as synced);
  /// the others are sent by the next runs, push only ([_checkDrains] ends the drain).
  void _onRetired() => unawaited(run());

  Future<void> _onRetire(String accountId) async {
    int dropped = 0;
    for (final _Route r in _routes) {
      if (r.account != accountId || r.gone || r.route.afterSignOut != FluentAfterSignOut.drop) continue;
      if (r.route is FluentStateRoute) {
        await r.provider.forgetPendingChanges();
        continue;
      }
      dropped += await r.provider.bookkeeping(
        (ex) => _rowsIn(ex, "UPDATE $_outbox SET status = 'discarded', last_attempt_at = ? WHERE tbl = ? AND kind = 'event' AND route = ? AND status IN ('pending', 'failed')", [FluentClock.millis, r.provider.tableName, r.route.name]),
        write: true,
      );
    }
    if (dropped > 0) FluentLog.debug('Signed-out account: $dropped entr${dropped == 1 ? 'y' : 'ies'} of afterSignOut.drop routes discarded', tag: 'sync:accounts');
    _schedule();
  }

  /// [record] as the app sees it: the database of an earlier sign-in that still drains ([FluentAccountIds.drainKey])
  /// is shown with its user's id, retired (the app picks credentials by the id).
  static FluentAccount _publicAccount(FluentAccount record) => !FluentAccountIds.isDrainKey(record.id)
      ? record
      : FluentAccount(
          id: FluentAccountIds.publicId(record.id),
          state: FluentAccountState.retired,
          createdAt: record.createdAt,
          lastUsed: record.lastUsed,
          meta: record.meta,
          retiredAt: record.retiredAt,
        );

  /// Whether [r] belongs to a retired account (signed out, draining: push only).
  static bool _retired(_Route r) => r.account != null && FluentDbInternals.isRetired(r.account!);

  /// Whether [FluentSyncSetup.accountRoutes] returns no route for [accountId]. `false` without `accountRoutes` (the
  /// app may send such accounts itself) and when it throws.
  Future<bool> _hasNoRoutes(String accountId) async {
    final List<FluentRoute>? Function(FluentAccount account)? build = setup.accountRoutes;
    final FluentAccount? record = build == null ? null : await FluentAccountRegistry.instance.get(accountId);
    if (record == null) return false;
    try {
      return build!(_publicAccount(record))?.isEmpty ?? true;
    } catch (e, st) {
      FluentLog.report(e, stackTrace: st, tag: 'sync:accounts');
      return false;
    }
  }

  /// After a run (the app): every retired account whose routes have nothing left to send (refused entries do not
  /// count), or whose drain ran out, gets [FluentSyncSetup.onDrained] and is then deleted
  /// ([FluentDbInternals.drainCheck]). One check at a time; errors are reported.
  Future<void> _checkDrains() async {
    if (_stopped || _checkingDrains || runner != FluentSyncRunner.app) return;
    final Set<String> retired = {for (final _Route r in _routes) if (!r.gone && _retired(r)) r.account!};
    _checkingDrains = true;
    try {
      // A retired account the app gives no route has nothing that could send it: it does not wait for drainFor.
      // Without accountRoutes the app may send it itself, so it waits only while something is still unsent.
      final Set<String> unroutable = {};
      for (final String id in FluentDbInternals.retiredAccountIds) {
        if (retired.contains(id)) continue;
        if (setup.accountRoutes == null ? await FluentDbInternals.hasNothingUnsent(id) : await _hasNoRoutes(id)) unroutable.add(id);
      }
      retired.addAll(unroutable);
      for (final String id in retired) {
        int waiting = 0, dead = 0;
        for (final _Route r in _routes) {
          if (r.account != id || r.gone) continue;
          if (r.route is FluentStateRoute) {
            if (r.route.afterSignOut == FluentAfterSignOut.send) waiting += (await r.provider.pendingWindow()).count;
            continue;
          }
          if (r.route.afterSignOut == FluentAfterSignOut.drop) continue;
          final List<int> n = await r.provider.bookkeeping((ex) async => [
            Sqflite.firstIntValue(await ex.rawQuery("SELECT COUNT(*) FROM $_outbox WHERE tbl = ? AND route = ? AND kind = 'event' AND status IN ('pending', 'failed', 'sending')", [r.provider.tableName, r.route.name])) ?? 0,
            Sqflite.firstIntValue(await ex.rawQuery("SELECT COUNT(*) FROM $_outbox WHERE tbl = ? AND route = ? AND kind = 'event' AND status = 'dead'", [r.provider.tableName, r.route.name])) ?? 0,
          ], write: false);
          waiting += n[0];
          dead += n[1];
        }
        final bool expired = waiting > 0 && FluentDbInternals.drainExpired(id);
        if (waiting > 0 && !expired) continue;
        final int left = unroutable.contains(id) ? await FluentDbInternals.unsentOf(id) : waiting;
        final FutureOr<void> Function(FluentAccount account, FluentDrainReport report)? done = setup.onDrained;
        if (done != null) {
          final FluentAccount account = _publicAccount(
            await FluentAccountRegistry.instance.get(id) ?? FluentAccount(id: id, state: FluentAccountState.retired, createdAt: FluentClock.now(), lastUsed: FluentClock.now()),
          );
          try {
            await done(account, FluentDrainReport(sent: await FluentAccountRegistry.instance.drainSent(id), dead: dead, left: left, expired: expired));
          } catch (e, st) {
            FluentLog.report(e, stackTrace: st, tag: 'sync:accounts');
          }
        }
        await FluentDbInternals.drainCheck(id, drained: waiting == 0);
      }
    } catch (e, st) {
      FluentLog.report(e, stackTrace: st, tag: 'sync:accounts');
    } finally {
      _checkingDrains = false;
    }
  }

  /// The routes of a run: the active account's first, then the shared ones, then other accounts' (each in setup
  /// order), so a budget or a stop cuts the others.
  List<_Route> _ordered() {
    final String? active = FluentDb.account;
    return [
      for (final _Route r in _routes) if (r.account != null && r.account == active) r,
      for (final _Route r in _routes) if (r.account == null) r,
      for (final _Route r in _routes) if (r.account != null && r.account != active) r,
    ];
  }

  /// `after` names an event route of the same table declared earlier: the entries of one write are numbered in the
  /// order of the routes, so a route declared later (or of another table) could never be waited for.
  static void _checkAfter(List<_Route> routes) {
    for (int i = 0; i < routes.length; i++) {
      final FluentRoute route = routes[i].route;
      if (route is! FluentEventRoute) continue;
      for (final String name in route.after) {
        final int j = routes.indexWhere((o) => o.route.name == name);
        final String? why = j < 0
            ? 'no route is called "$name"'
            : j == i
            ? 'a route cannot wait for itself'
            : routes[j].route is! FluentEventRoute
            ? '"$name" is a state route'
            : routes[j].db != routes[i].db || routes[j].provider.tableName != routes[i].provider.tableName
            ? '"$name" sends another table (${routes[j].provider.tableName})'
            : j > i
            ? '"$name" is declared after it'
            : null;
        if (why != null) {
          throw FluentConfigException(
            'The route "${route.name}" waits for "$name" (after), but $why.',
            hint: 'Name in `after` only event routes of the same table that come earlier in FluentSyncSetup.routes.',
          );
        }
      }
    }
  }

  static Future<void> _ensureTables(DatabaseExecutor ex) async {
    await ex.execute('CREATE TABLE IF NOT EXISTS $_ownerTable (id INTEGER PRIMARY KEY CHECK (id = 1), owner TEXT NOT NULL, kind TEXT NOT NULL, alive_until INTEGER NOT NULL, wanted INTEGER NOT NULL DEFAULT 0)');
    await ex.execute(
      'CREATE TABLE IF NOT EXISTS $_runsTable (id INTEGER PRIMARY KEY AUTOINCREMENT, kind TEXT NOT NULL, started_at INTEGER NOT NULL, ended_at INTEGER NOT NULL, '
      'sent INTEGER NOT NULL, failed INTEGER NOT NULL, dead INTEGER NOT NULL, pulled INTEGER NOT NULL, skipped TEXT, errors TEXT, routes TEXT, seen INTEGER NOT NULL DEFAULT 0)',
    );
    await ex.execute('CREATE TABLE IF NOT EXISTS $_deferredTable (tbl TEXT NOT NULL, key TEXT NOT NULL, PRIMARY KEY (tbl, key))');
    await ex.execute('CREATE TABLE IF NOT EXISTS $_attemptsTable (entry_id INTEGER NOT NULL, at INTEGER NOT NULL, outcome TEXT NOT NULL, error TEXT, runner TEXT NOT NULL)');
    await ex.execute('CREATE INDEX IF NOT EXISTS __fluent_outbox_attempts_entry ON $_attemptsTable (entry_id, at)');
  }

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

  /// When this engine last held the claim on every database (its own clock).
  int _claimedAt = 0;

  /// The last claim failed: another executor holds one.
  bool _claimLost = false;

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
  // A run
  // ---------------------------------------------------------------------------------------------------------------

  /// Runs the routes once; a run asked for while one runs follows it (once).
  Future<FluentSyncRunReport> run({bool force = false, Set<String>? only, bool pull = false, Duration? budget}) {
    if (_resetting) return Future<FluentSyncRunReport>.value(FluentSyncRunReport(runner: runner, startedAt: FluentClock.now(), endedAt: FluentClock.now()));
    if (pull) {
      for (final _Route r in _routes) {
        r.pullWanted = true;
        if (r.lostConnection) {
          r.lostConnection = false;
          r.retryAt = 0;
        }
      }
    }
    final Future<FluentSyncRunReport>? running = _running;
    if (running != null) {
      // One run follows for every call made meanwhile: all routes any of them asked for, the longest budget.
      _againOnly = !_again ? only : (_againOnly == null || only == null ? null : {..._againOnly!, ...only});
      _againBudget = !_again ? budget : (_againBudget == null || budget == null ? null : (budget > _againBudget! ? budget : _againBudget));
      _again = true;
      _againForce = _againForce || force;
      return running.then((_) => _running ?? run(force: force, only: only, budget: budget));
    }
    final Future<FluentSyncRunReport> next = runZoned(() => _run(force: force, only: only, budget: budget), zoneValues: {_runZoneKey: this}).whenComplete(() {
      _running = null;
      unawaited(_checkDrains()); // outside the run: deleting a drained account closes its database, which waits for runs
      if (_again && !_stopped) {
        final bool f = _againForce;
        final Set<String>? o = _againOnly;
        final Duration? b = _againBudget;
        _again = _againForce = false;
        _againOnly = null;
        _againBudget = null;
        unawaited(run(force: f, only: o, budget: b));
      } else {
        _schedule(afterRun: true);
      }
    });
    _running = next;
    return next;
  }

  Future<FluentSyncRunReport> _run({required bool force, Set<String>? only, Duration? budget}) async {
    _runId++;
    _retryLater = false;
    final DateTime started = FluentClock.now();
    final int? deadline = budget == null ? null : FluentClock.millis + budget.inMilliseconds;
    int sent = 0, failed = 0, dead = 0, pulled = 0;
    final List<String> errors = [];
    final Map<String, int> perRoute = {};
    FluentSyncSkip? skipped;
    int waiting = 0;
    bool retryLater = false;
    bool announced = false;
    final _Connection net = _Connection();
    FluentSyncRunReport report() => FluentSyncRunReport(
      runner: runner,
      startedAt: started,
      endedAt: FluentClock.now(),
      sent: sent,
      failed: failed,
      dead: dead,
      pulled: pulled,
      skipped: skipped,
      errors: errors,
      routes: perRoute,
      waiting: waiting,
      retryLater: retryLater || _retryLater,
    );
    if (_stopped) return report();
    await _publish(running: true);
    FluentClockTimer? renew;
    try {
      final FutureOr<bool> Function()? ready = setup.ready;
      if (ready != null && !await _safe(ready, false)) {
        skipped = FluentSyncSkip.notReady;
        return report();
      }
      if (!await _reachable(force: force)) {
        skipped = FluentSyncSkip.offline;
        return report();
      }
      if (!await _claim()) {
        skipped = FluentSyncSkip.appActive;
        if (runner == FluentSyncRunner.app) _wakeIn(const Duration(seconds: 5)); // a worker hands over between calls
        return report();
      }
      // Deletions a worker kept for the app, applied only under the claim: no worker writes now, so a page a worker
      // pulled before the server deleted a row can never be stored after the deletion (the row would come back).
      // A worker renews its claim while a call runs too (the app renews with its own timer): one call longer than
      // leaseFor must not let the app take over and send the same entries again.
      if (runner == FluentSyncRunner.worker) {
        renew = FluentClockTimer(setup.leaseRenewEvery, () async {
          try {
            if (!_stopped) await _claim();
          } catch (e, st) {
            FluentLog.report(e, stackTrace: st, tag: 'sync:claim');
          }
        }, tag: 'sync:lease');
      }
      if (runner == FluentSyncRunner.app) await _applyDeferredDeletes();
      // Announced only when there is something to do: changes waiting, or a pull that is due.
      waiting = (await _quickCounts()).pending;
      final List<_Route> routes = _ordered();
      if (waiting > 0 || routes.any((r) => r.route is FluentStateRoute && (r.route as FluentStateRoute).pulls && r.pullWanted)) {
        announced = true;
        _callback('onSyncStarted', () => setup.onSyncStarted?.call(runner, waiting));
        _progressStart(waiting);
      }
      void apply(_Route r, ({int sent, int failed, int dead, int pulled, _Failure? failure, String? error}) done) {
        final FluentRoute route = r.route;
        sent += done.sent;
        failed += done.failed;
        dead += done.dead;
        pulled += done.pulled;
        if (done.sent > 0) perRoute[route.name] = (perRoute[route.name] ?? 0) + done.sent;
        // Counted in the registry, so the app's report includes what a background worker sent (calls run in order).
        if (done.sent > 0 && _retired(r)) {
          unawaited(FluentAccountRegistry.instance.addDrainSent(r.account!, done.sent).catchError((Object e, StackTrace st) => FluentLog.report(e, stackTrace: st, tag: 'sync:accounts')));
        }
        if (done.error != null) {
          errors.add('${route.name}: ${done.error}');
          _lastError = done.error;
        }
        switch (done.failure) {
          case _Failure.auth:
            r.needsAttention = true;
            FluentLog.issue(
              FluentIssueKind.syncFailed,
              'The server refused access to route "${route.name}" (401 / 403); it waits for syncNow().',
              subject: route.name,
              tag: 'sync:${route.name}',
              hint: 'Sign in again (or refresh the token), then call syncNow(); local changes are kept.',
            );
          case _Failure.network || _Failure.server || _Failure.client || _Failure.other:
            if (done.failure != _Failure.client) retryLater = true;
            r.failures++;
            r.retryAt = math.max(r.throttledUntil, FluentClock.millis + fluentRetryDelay(const Duration(seconds: 5), r.failures - 1).inMilliseconds);
            r.lostConnection = done.failure == _Failure.network;
          case null:
            // Single failed entries keep their own backoff in the table: the route itself does not wait.
            r.failures = 0;
            r.retryAt = 0;
            r.lostConnection = false;
            if (force) r.needsAttention = false;
        }
      }

      bool skip(_Route r) => r.gone || (_runDbs != null && !_runDbs!.contains(r.db)) || (r.route.afterSignOut == FluentAfterSignOut.drop && _retired(r)) || (only != null && !only.contains(r.route.name)) || (r.needsAttention && !force) || (!force && r.retryAt > FluentClock.millis);
      for (int i = 0; i < routes.length && !_stopped && !net.down;) {
        if (deadline != null && FluentClock.millis >= deadline) {
          if (sent == 0 && pulled == 0) skipped = FluentSyncSkip.budget;
          break;
        }
        if (await _mustYield()) break;
        final _Route r = routes[i];
        if (r.route is FluentStateRoute) {
          i++;
          if (skip(r)) continue;
          _progressRoute(r.route.name);
          final ({int sent, int failed, int dead, int pulled, _Failure? failure, String? error}) st = await _runState(r, r.route as FluentStateRoute<FluentStorable>, net, force: force);
          _progressDone(st.sent, st.failed, st.dead);
          apply(r, st);
          continue;
        }
        // Event routes next to each other run together (one scheduler, parallel calls with `concurrency`); a group
        // never spans two databases (each account's routes run on their own).
        final List<_Route> group = [];
        final String groupDb = r.db;
        while (i < routes.length && routes[i].route is FluentEventRoute && routes[i].db == groupDb) {
          if (!skip(routes[i])) group.add(routes[i]);
          i++;
        }
        if (group.isEmpty) continue;
        _progressRoute(group.length == 1 ? group.single.route.name : group.map((g) => g.route.name).join(', '));
        final Map<_Route, ({int sent, int failed, int dead, int pulled, _Failure? failure, String? error})> results = await _runEventGroup(group, net, force: force, deadline: deadline);
        for (final _Route g in group) {
          apply(g, results[g]!);
        }
      }
      return report();
    } catch (e, st) {
      if (runner == FluentSyncRunner.worker && fluentIsBusy(e)) {
        // The app holds the file: it comes first, the worker stops (the rest goes with the app or the next run).
        skipped ??= FluentSyncSkip.appActive;
        return report();
      }
      FluentLog.report(e, stackTrace: st, tag: 'sync:run');
      errors.add(FluentLog.redactError(e));
      retryLater = true; // the database or the engine: another run may get through
      return report();
    } finally {
      renew?.cancel();
      if (net.offline) {
        _setOnline(false);
        // The wait for the network (below) decides when to try again, not each route's backoff.
        for (final _Route r in _routes) {
          if (r.lostConnection) r.retryAt = 0;
        }
      } else if (net.answered) {
        _setOnline(true);
      }
      _progressEnd();
      final FluentSyncRunReport done = report();
      if (announced) _callback('onSyncFinished', () => setup.onSyncFinished?.call(done));
      _lastRun = done;
      _idleRuns = done.sent + done.dead + done.pulled > 0 ? 0 : _idleRuns + 1;
      if (!done.isEmpty) await _storeRun(done);
      if (runner == FluentSyncRunner.app) await _purge();
      await _publish(running: false);
      if (!_changed.isClosed) _changed.add(null);
      if (runner == FluentSyncRunner.app) FluentDbInternals.syncRunEnded(); // pulls change no row of the status otherwise
    }
  }

  // ---------------------------------------------------------------------------------------------------------------
  // State routes: syncWithServer on the engine's triggers
  // ---------------------------------------------------------------------------------------------------------------

  Future<({int sent, int failed, int dead, int pulled, _Failure? failure, String? error})> _runState(_Route r, FluentStateRoute<FluentStorable> route, _Connection net, {required bool force}) async {
    final ({int count, int oldest, int newest}) w = await r.provider.pendingWindow();
    final int now = FluentClock.millis;
    final bool push = route.pushes && w.count > 0 && (force || _due(route.window, w.count, w.oldest, w.newest, now));
    final Duration? every = setup.pullEvery;
    final bool pullDue = r.pullWanted && (force || r.lastPull == 0 || now - r.lastPull >= setup.pullMinInterval.inMilliseconds);
    // A retired account (signed out, draining) only sends: nothing of the server is stored for a user who left.
    final bool pull = route.pulls && !_retired(r) && (pullDue || (every != null && now - r.lastPull >= every.inMilliseconds));
    if (!push && !pull) return (sent: 0, failed: 0, dead: 0, pulled: 0, failure: null, error: null);
    final FluentSyncStrategy strategy = push && pull ? FluentSyncStrategy.full : (push ? FluentSyncStrategy.push : FluentSyncStrategy.pull);
    final bool worker = runner == FluentSyncRunner.worker;
    final FluentSyncResult<Object?> result = await route.run(strategy, deferDeletes: worker ? (keys) => _deferDeletes(r, keys) : null);
    if (result.isSuccess && pull) {
      r.pullWanted = false;
      r.lastPull = FluentClock.millis;
    }
    final _Failure? failure = result.isSuccess ? null : _classify(result.error);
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

  /// The app applies the deletions a worker received (as the route's `remoteDeletes` says).
  Future<void> _applyDeferredDeletes() async {
    for (final _Route r in _routes) {
      final FluentRoute route = r.route;
      if (route is! FluentStateRoute) continue;
      try {
        final List<Map<String, Object?>> rows = await r.provider.bookkeeping((ex) => ex.rawQuery('SELECT key FROM $_deferredTable WHERE tbl = ?', [r.provider.tableName]), write: false);
        if (rows.isEmpty) continue;
        final List<Object> keys = [for (final Map<String, Object?> row in rows) r.provider.rowKeyOf(row['key']! as String)];
        await route.applyDeletes(keys);
        await r.provider.bookkeeping((ex) => ex.rawDelete('DELETE FROM $_deferredTable WHERE tbl = ?', [r.provider.tableName]), write: true);
      } catch (e, st) {
        FluentLog.report(e, stackTrace: st, tag: 'sync:${route.name}');
      }
    }
  }

  // ---------------------------------------------------------------------------------------------------------------
  // Event routes: entries of the outbox
  // ---------------------------------------------------------------------------------------------------------------

  /// Event routes that follow each other in the setup, run together by one scheduler: at most `concurrency` calls of a
  /// route and `maxConcurrency` in all are in flight; entries of one row (and the routes named in `after`) still go one
  /// after the other (the query never takes an entry whose row has an earlier one waiting or in flight). Each answer
  /// is stored as it arrives. A failed call (no answer, 5xx, 429) is about its entry; [_failuresInARow] of a route stop
  /// that route, several routes without an answer stop the run. A stopped run, the budget, a stop or a handover start no
  /// new call; calls in flight end first (never abandoned).
  Future<Map<_Route, ({int sent, int failed, int dead, int pulled, _Failure? failure, String? error})>> _runEventGroup(List<_Route> group, _Connection net, {required bool force, int? deadline}) async {
    final Map<_Route, ({int sent, int failed, int dead, int pulled, _Failure? failure, String? error})> out = {
      for (final _Route r in group) r: (sent: 0, failed: 0, dead: 0, pulled: 0, failure: null, error: null),
    };
    // The window decides whether a route sends now; once it does, everything that may go goes in this run.
    final List<_Route> eligible = [];
    for (final _Route r in group) {
      if (force) {
        eligible.add(r);
        continue;
      }
      final int now = FluentClock.millis;
      final ({int count, int oldest, int newest}) w = await _eventWindow(r, r.route as FluentEventRoute<FluentStorable>, now);
      if (w.count > 0 && _due(r.route.window, w.count, w.oldest, w.newest, now)) eligible.add(r);
    }
    if (eligible.isEmpty) return out;
    final Map<_Route, int> inFlight = {for (final _Route r in eligible) r: 0};
    final Set<_Route> done = {}; // routes that stop for this run (a pause, an error of the callback, a failing server)
    final Map<_Route, int> inARow = {};
    // Routes with nothing more to take in this run (a take returned fewer than it asked for). A route whose `after`
    // routes of this group still send waits for them: its entries are held by those routes row by row, and looking
    // them over after every finished call grew with the queue (stress: 3 210 takes of 12 ms for 10 000 held entries).
    // Each row's order is kept either way; the route sends right after the routes it waits for, in the same run.
    final Set<_Route> drained = {};
    bool waitsFor(_Route r) {
      final List<String> after = (r.route as FluentEventRoute<FluentStorable>).after;
      if (after.isEmpty) return false;
      for (final _Route o in eligible) {
        if (after.contains(o.route.name) && (inFlight[o]! > 0 || (!drained.contains(o) && !done.contains(o)))) return true;
      }
      return false;
    }
    final int maxAll = math.max(1, setup.maxConcurrency);
    int total = 0;
    bool halt = false;
    Completer<void> finished = Completer<void>();
    // Answers not stored yet: stored together, one transaction per database (a kill before that leaves the entries
    // leased: they go again with the same keys).
    final List<_Answer> answered = [];
    Future<void> store() async {
      if (answered.isEmpty) return;
      final List<_Answer> now = [...answered];
      answered.clear();
      for (final MapEntry<_Route, ({int sent, int failed, int dead})> c in (await _storeAnswers(now)).entries) {
        final ({int sent, int failed, int dead, int pulled, _Failure? failure, String? error}) o = out[c.key]!;
        out[c.key] = (sent: o.sent + c.value.sent, failed: o.failed + c.value.failed, dead: o.dead + c.value.dead, pulled: 0, failure: o.failure, error: o.error);
      }
    }

    try {
      for (int round = 0; round < 1000000; round++) {
        // The claim first: answers that come in meanwhile are stored before new calls start (progress counts them).
        if (!halt && round > 0 && await _mustYield()) halt = true;
        await store();
        if (!halt && (_stopped || (deadline != null && FluentClock.millis >= deadline))) halt = true;
        bool launched = false;
        if (!halt) {
          for (final _Route r in eligible) {
            if (done.contains(r) || drained.contains(r) || halt || waitsFor(r)) continue;
            final FluentEventRoute<FluentStorable> route = r.route as FluentEventRoute<FluentStorable>;
            final int free = math.min(math.max(1, route.concurrency) - inFlight[r]!, maxAll - total);
            if (free <= 0) continue;
            // The free slots of the route in one query, split into calls of `send.max` entries.
            final List<Map<String, Object?>> leased = await _take(r, route, force: force, limit: free * route.send.max);
            if (leased.length < free * route.send.max) drained.add(r);
            // Calls of `send.max` entries; an entry tried before goes alone: a call that failed as a whole says
            // nothing about which entry broke it, so one bad entry never makes the others of its batch dead.
            final List<List<Map<String, Object?>>> calls = [];
            List<Map<String, Object?>> batch = [];
            for (final Map<String, Object?> t in leased) {
              if ((t['attempts']! as int) > 1 && route.send.max > 1) {
                calls.add([t]);
              } else {
                batch.add(t);
                if (batch.length == route.send.max) {
                  calls.add(batch);
                  batch = [];
                }
              }
            }
            if (batch.isNotEmpty) calls.add(batch);
            int c = 0;
            for (; c < calls.length && c < free && !halt && !done.contains(r); c++) {
              final List<Map<String, Object?>> taken = calls[c];
              inFlight[r] = inFlight[r]! + 1;
              total++;
              launched = true;
              _progressCall(route.name, 1);
              unawaited(_send(r, route, taken).then((_Answer a) {
                answered.add(a);
                _progressAnswered();
                if ((a.failure != null && a.failure != _Failure.auth && a.failure != _Failure.client) || (a.results?.any((x) => x.kind == FluentSendOutcome.retryLater) ?? false)) {
                  _retryLater = true;
                }
                final ({int sent, int failed, int dead, int pulled, _Failure? failure, String? error}) o = out[r]!;
                if (a.failure == _Failure.network) {
                  net.lost(r);
                  if (net.down) halt = true; // every route would fail the same way
                } else if (a.failure != _Failure.other) {
                  net.answer();
                }
                final Duration? wait = a.throttled;
                if (wait != null) r.throttledUntil = math.max(r.throttledUntil, FluentClock.millis + wait.inMilliseconds);
                _Failure? f;
                if (a.failure == _Failure.auth || a.failure == _Failure.other) {
                  f = a.failure;
                } else if (a.failure == _Failure.network || a.failure == _Failure.server || wait != null) {
                  // About this entry, until the route fails several times in a row: then its server is the problem.
                  inARow[r] = (inARow[r] ?? 0) + 1;
                  if (inARow[r]! >= _failuresInARow) f = a.failure ?? _Failure.server;
                } else {
                  inARow[r] = 0;
                }
                if (f != null) done.add(r);
                out[r] = (sent: o.sent, failed: o.failed, dead: o.dead, pulled: 0, failure: o.failure ?? f, error: o.error ?? a.text);
                inFlight[r] = inFlight[r]! - 1;
                total--;
                drained.remove(r); // its next entries of these rows may go now
                if (!finished.isCompleted) finished.complete();
              }));
            }
            // A call that ended while these were leased stopped the run or the route (or more calls than free slots):
            // they go back, untried.
            if (c < calls.length) {
              drained.remove(r);
              await _unlease(r, [for (final List<Map<String, Object?>> rest in calls.sublist(c)) for (final Map<String, Object?> t in rest) t['id']! as int]);
            }
          }
        }
        if (total == 0) {
          if ((!launched || halt) && answered.isEmpty) break;
          continue;
        }
        await finished.future;
        finished = Completer<void>();
      }
    } catch (_) {
      // A failing take / claim / store (a busy file in a worker): the calls in flight still answer and their outcome is
      // stored before the error goes on; otherwise their entries stay leased and are sent again when the lease ends.
      halt = true;
      while (total > 0) {
        await finished.future;
        finished = Completer<void>();
      }
      try {
        await store();
      } catch (e, st) {
        FluentLog.report(e, stackTrace: st, tag: 'sync:store'); // the leases run out: sent again later
      }
      rethrow;
    }
    await store();
    return out;
  }

  /// Leases the next due entries of [route] (at most [limit]): the first entry of each row, only when the routes it
  /// waits for have nothing earlier for that row, not taken by a live lease of another sync.
  Future<List<Map<String, Object?>>> _take(_Route r, FluentEventRoute<FluentStorable> route, {required bool force, required int limit}) {
    final String table = r.provider.tableName;
    final int lease = math.max(setup.leaseFor.inMilliseconds, 60000);
    return r.provider.bookkeeping((ex) async {
      final int now = FluentClock.millis;
      final int dueBy = force ? (1 << 62) : now; // syncNow ignores the backoff of failed entries
      final String waitsFor = route.after.isEmpty
          ? ''
          : " AND NOT EXISTS (SELECT 1 FROM $_outbox a WHERE a.kind = 'event' AND a.row_key = o.row_key AND a.route IN (${List.filled(route.after.length, '?').join(', ')}) "
                "AND a.tbl = ? AND a.id < o.id AND a.status IN ('pending', 'sending', 'failed', 'dead'))";
      // The first entry of a row only (an earlier one waiting, in flight or refused holds it), not tried in this run.
      final String head =
          "NOT EXISTS (SELECT 1 FROM $_outbox p WHERE p.tbl = o.tbl AND p.kind = 'event' AND p.route = o.route AND p.row_key = o.row_key AND p.id < o.id "
          "AND p.status IN ('pending', 'sending', 'failed', 'dead'))$waitsFor AND (o.run_id IS NULL OR o.run_id <> ?)";
      // Retries that are due (and leases of a killed sync that ran out) first, from their own index; then the waiting
      // entries in queue order from theirs: neither query passes sent entries or retries that are not due.
      final List<Map<String, Object?>> due = [
        ...await ex.rawQuery(
        "SELECT id FROM $_outbox o WHERE o.tbl = ? AND o.kind = 'event' AND o.route = ? AND o.status IN ('failed', 'sending') "
        "AND ((o.status = 'failed' AND (o.next_attempt_at IS NULL OR o.next_attempt_at <= ?)) OR (o.status = 'sending' AND o.lease_until < ?)) "
        'AND $head ORDER BY o.id LIMIT $limit',
        [table, route.name, dueBy, now, ...route.after, if (route.after.isNotEmpty) table, _runId],
        ),
      ];
      if (due.length < limit) {
        due.addAll(await ex.rawQuery(
          "SELECT id FROM $_outbox o WHERE o.tbl = ? AND o.kind = 'event' AND o.route = ? AND o.status = 'pending' AND $head ORDER BY o.id LIMIT ${limit - due.length}",
          [table, route.name, ...route.after, if (route.after.isNotEmpty) table, _runId],
        ));
      }
      if (due.isEmpty) return const <Map<String, Object?>>[];
      final List<int> ids = [for (final Map<String, Object?> d in due) d['id']! as int]..sort();
      final String marks = List.filled(ids.length, '?').join(', ');
      await ex.rawUpdate(
        "UPDATE $_outbox SET status = 'sending', lease_owner = ?, lease_until = ?, attempts = attempts + 1, last_attempt_at = ?, run_id = ? "
        "WHERE id IN ($marks) AND (status IN ('pending', 'failed') OR lease_until < ?)",
        [owner, now + lease, now, _runId, ...ids, now],
      );
      return ex.rawQuery("SELECT * FROM $_outbox WHERE id IN ($marks) AND lease_owner = ? AND status = 'sending' ORDER BY id", [...ids, owner]);
    }, write: true);
  }

  /// Gives back leased entries that were not sent: waiting again (their try does not count; they may go later in
  /// this run).
  Future<void> _unlease(_Route r, List<int> ids) async {
    if (ids.isEmpty) return;
    try {
      await r.provider.bookkeeping(
        (ex) => ex.rawUpdate(
          "UPDATE $_outbox SET status = CASE WHEN next_attempt_at IS NULL THEN 'pending' ELSE 'failed' END, attempts = attempts - 1, lease_owner = NULL, lease_until = NULL, run_id = NULL "
          "WHERE id IN (${List.filled(ids.length, '?').join(', ')}) AND lease_owner = ? AND status = 'sending'",
          [...ids, owner],
        ),
        write: true,
      );
    } catch (e, st) {
      FluentLog.report(e, stackTrace: st, tag: 'sync:unlease'); // the leases run out: sent again later
    }
  }

  /// One call of [route] with the leased entries [taken] (the network part; [_storeAnswers] stores it).
  Future<_Answer> _send(_Route r, FluentEventRoute<FluentStorable> route, List<Map<String, Object?>> taken) async {
    List<FluentSendResult>? results;
    Object? error;
    StackTrace? stack;
    try {
      results = await route.sendRecords(taken, r.provider);
      if (results.length != taken.length) {
        error = FluentSyncException('The send callback of route "${route.name}" answered ${results.length} result(s) for ${taken.length} entries.', hint: 'Return one FluentSendResult per entry, in the order given.');
        results = null;
      }
    } catch (e, st) {
      error = e;
      stack = st;
    }
    // Never throws (the app's error may: a `toString` that throws would leave the call in flight forever).
    return _Answer(r, route, taken, results, error, stack, error == null ? null : _classify(error), error == null ? null : FluentLog.redactError(error), FluentClock.millis);
  }

  /// Stores the outcome of every entry of [answers]: one transaction per database. Returns the counts per route.
  Future<Map<_Route, ({int sent, int failed, int dead})>> _storeAnswers(List<_Answer> answers) async {
    final Map<_Route, ({int sent, int failed, int dead})> counts = {};
    final Map<String, List<_Answer>> byDb = {};
    for (final _Answer a in answers) {
      (byDb[a.r.db] ??= []).add(a);
    }
    for (final List<_Answer> group in byDb.values) {
      final Map<_Answer, ({int sent, int failed, int dead})> each = {};
      try {
        await group.first.r.provider.bookkeeping((ex) async {
          final Batch b = ex.batch();
          for (final _Answer a in group) {
            each[a] = _outcomes(b, a);
          }
          await b.commit(noResult: true);
        }, write: true);
      } catch (e, st) {
        // Not stored (a closing database): the leases run out and the entries go again, with the same keys.
        FluentLog.report(e, stackTrace: st, tag: 'sync:store');
        for (final _Answer a in group) {
          counts[a.r] = (sent: counts[a.r]?.sent ?? 0, failed: (counts[a.r]?.failed ?? 0) + a.taken.length, dead: counts[a.r]?.dead ?? 0);
        }
        continue;
      }
      int sent = 0, failed = 0, dead = 0;
      for (final _Answer a in group) {
        final ({int sent, int failed, int dead}) c = each[a]!;
        final ({int sent, int failed, int dead}) o = counts[a.r] ?? (sent: 0, failed: 0, dead: 0);
        counts[a.r] = (sent: o.sent + c.sent, failed: o.failed + c.failed, dead: o.dead + c.dead);
        sent += c.sent;
        failed += c.failed;
        dead += c.dead;
        _afterCall(a.r, a.route, a.taken, a.results, a.error, a.stack);
      }
      _progressDone(sent, failed, dead); // one step per stored batch
    }
    return counts;
  }

  /// The statements that store the outcome of every entry of [a] (into [b]) and their counts.
  ({int sent, int failed, int dead}) _outcomes(Batch b, _Answer a) {
    int sent = 0, failed = 0, dead = 0;
    final int at = a.at;
    final _Failure? failure = a.failure;
    final String? text = a.text;
    final FluentEventRoute<FluentStorable> route = a.route;
    for (int i = 0; i < a.taken.length; i++) {
      final Map<String, Object?> t = a.taken[i];
      final int id = t['id']! as int;
      final FluentSendResult? res = a.results?[i];
      final int attempts = t['attempts']! as int;
      final int created = t['created_at'] as int? ?? 0;
      if (res != null && res.kind == FluentSendOutcome.sent) {
        b.rawUpdate(
          "UPDATE $_outbox SET status = 'sent', sent_at = ?, waited_ms = ?, last_error = NULL, lease_owner = NULL, lease_until = NULL, next_attempt_at = NULL WHERE id = ?",
          [at, created > 0 ? math.max(0, at - created) : null, id],
        );
        sent++;
      } else if ((res != null && res.kind == FluentSendOutcome.rejected) || (failure == _Failure.client && a.taken.length == 1) || (res == null && failure != _Failure.auth && failure != _Failure.network && attempts >= route.maxAttempts && a.taken.length == 1) ||
          (res != null && res.kind == FluentSendOutcome.retryLater && attempts >= route.maxAttempts)) {
        b.rawUpdate("UPDATE $_outbox SET status = 'dead', last_error = ?, lease_owner = NULL, lease_until = NULL WHERE id = ?", [res?.reason ?? text ?? 'out of attempts', id]);
        dead++;
      } else if (failure == _Failure.auth) {
        // Not the entry's fault: it waits for the route to be allowed again, the try does not count.
        b.rawUpdate("UPDATE $_outbox SET status = 'pending', attempts = attempts - 1, last_error = ?, lease_owner = NULL, lease_until = NULL WHERE id = ?", [text, id]);
        failed++;
      } else if (failure == _Failure.network) {
        // No answer: not the entry's fault either (a phone without a connection must never make entries dead), so the
        // try does not count; it waits about 30 s, then the wait for the network decides.
        b.rawUpdate(
          "UPDATE $_outbox SET status = 'failed', attempts = attempts - 1, last_error = ?, next_attempt_at = ?, lease_owner = NULL, lease_until = NULL WHERE id = ?",
          [text, at + fluentRetryDelay(const Duration(seconds: 30), 0).inMilliseconds, id],
        );
        failed++;
      } else {
        final Duration wait = res?.after ?? fluentRetryDelay(const Duration(seconds: 5), attempts - 1);
        b.rawUpdate(
          "UPDATE $_outbox SET status = 'failed', last_error = ?, next_attempt_at = ?, lease_owner = NULL, lease_until = NULL WHERE id = ?",
          [text ?? 'the server asked to try later', at + wait.inMilliseconds, id],
        );
        failed++;
      }
      final int keep = setup.keepAttempts;
      if (keep > 0) {
        final String outcome = res?.kind.name ?? (failure == _Failure.auth ? 'paused' : 'failed');
        final String? why = res?.kind == FluentSendOutcome.rejected ? res?.reason : (res == null ? text : null);
        b.rawInsert('INSERT INTO $_attemptsTable (entry_id, at, outcome, error, runner) VALUES (?, ?, ?, ?, ?)', [id, at, outcome, why, runner.name]);
        b.rawDelete('DELETE FROM $_attemptsTable WHERE entry_id = ? AND rowid NOT IN (SELECT rowid FROM $_attemptsTable WHERE entry_id = ? ORDER BY at DESC, rowid DESC LIMIT $keep)', [id, id]);
      }
    }
    return (sent: sent, failed: failed, dead: dead);
  }

  /// After one call of an event route: the failure goes to `onError` (the original error) and to the log (once per
  /// run and route), refused entries too; with `logEntries` every entry's outcome is logged.
  void _afterCall(_Route r, FluentEventRoute<FluentStorable> route, List<Map<String, Object?>> taken, List<FluentSendResult>? results, Object? error, StackTrace? stack) {
    List<FluentOutboxEntry<Object?>> entriesOf(Iterable<Map<String, Object?>> rows) => [for (final Map<String, Object?> t in rows) FluentOutboxEntry<Object?>.fromRecord(t, r.provider)];
    if (error != null) {
      _reportError(r, error, stack, entriesOf(taken));
    } else if (results != null) {
      final List<Map<String, Object?>> refused = [for (int i = 0; i < taken.length; i++) if (results[i].kind == FluentSendOutcome.rejected) taken[i]];
      if (refused.isNotEmpty) {
        final String reasons = {for (int i = 0; i < taken.length; i++) if (results[i].kind == FluentSendOutcome.rejected) results[i].reason ?? 'refused'}.join('; ');
        _reportError(
          r,
          FluentSyncException(
            'The server refused ${refused.length} entr${refused.length == 1 ? 'y' : 'ies'} of route "${route.name}": $reasons',
            hint: 'They are dead now: fix the data or the server, then FluentAutoSync.retry(entry) / retryFailed(), or discard(entry).',
          ),
          null,
          entriesOf(refused),
        );
      }
    }
    if (setup.logEntries) {
      for (int i = 0; i < taken.length; i++) {
        final String outcome = error != null ? 'error ${FluentLog.redactError(error)}' : (results?[i].kind.name ?? 'no answer');
        FluentLog.debug('Entry #${taken[i]['id']} of route "${route.name}" (${r.provider.tableName}, key ${taken[i]['entry_key']}): $outcome', tag: 'sync:${route.name}');
      }
    }
  }

  /// Hands a failed call to `onError` and logs it (a warning, once per run and route).
  void _reportError(_Route r, Object error, StackTrace? stack, List<FluentOutboxEntry<Object?>> entries) {
    final String route = r.route.name;
    final bool worker = runner == FluentSyncRunner.worker;
    FluentLog.issue(
      FluentIssueKind.syncFailed,
      'Route "$route" failed${worker ? ' in a background worker' : ''}: ${FluentLog.redactError(error)}',
      table: r.provider.tableName,
      subject: route,
      tag: 'sync:$route',
      hint: worker
          ? 'Callbacks of a background worker run in their own isolate, without the app\'s objects: create the HTTP client '
                'and read the token inside the call (from storage), never from app state. Nothing was lost; it is sent again.'
          : 'Nothing was lost: the entries are sent again (see FluentAutoSync.entries for each one\'s error).',
      error: error,
      stackTrace: stack,
    );
    _callback('onError', () => setup.onError?.call(FluentSyncError(route: route, table: r.provider.tableName, runner: runner, error: error, stackTrace: stack, entries: entries, account: r.provider.account)));
  }

  /// Runs an app callback of the setup; what it throws is reported, never stops the sync.
  void _callback(String name, void Function() f) {
    try {
      f();
    } catch (e, st) {
      FluentLog.report(e, stackTrace: st, tag: 'sync:$name');
    }
  }

  /// Waiting entries of an event route that may go now: how many, the oldest and newest change.
  Future<({int count, int oldest, int newest})> _eventWindow(_Route r, FluentEventRoute<FluentStorable> route, int now) async {
    final String t = r.provider.tableName;
    return r.provider.bookkeeping((ex) async {
      // Counts from the partial indexes; the oldest / newest change are the first / last entry in queue order.
      final int pending = Sqflite.firstIntValue(await ex.rawQuery("SELECT COUNT(*) FROM $_outbox WHERE tbl = ? AND route = ? AND kind = 'event' AND status = 'pending'", [t, route.name])) ?? 0;
      final List<Map<String, Object?>> retry = await ex.rawQuery(
        "SELECT COUNT(*) AS n, MIN(created_at) AS o, MAX(created_at) AS m FROM $_outbox WHERE tbl = ? AND route = ? AND kind = 'event' AND status IN ('failed', 'sending') "
        "AND ((status = 'failed' AND (next_attempt_at IS NULL OR next_attempt_at <= ?)) OR (status = 'sending' AND lease_until < ?))",
        [t, route.name, now, now],
      );
      int oldest = retry.first['o'] as int? ?? 0, newest = retry.first['m'] as int? ?? 0;
      if (pending > 0) {
        Future<int> at(String order) async => (await ex.rawQuery(
              "SELECT created_at FROM $_outbox WHERE tbl = ? AND route = ? AND kind = 'event' AND status = 'pending' ORDER BY id $order LIMIT 1",
              [t, route.name],
            )).firstOrNull?['created_at'] as int? ?? 0;
        final int first = await at('ASC'), last = await at('DESC');
        oldest = oldest == 0 ? first : math.min(oldest, first);
        newest = math.max(newest, last);
      }
      return (count: pending + (retry.first['n'] as int? ?? 0), oldest: oldest, newest: newest);
    }, write: false);
  }

  /// What waits, fails and is refused over all routes, from the partial indexes (no scan of the outbox): the start of a
  /// run and the status use it; `stats()` is the full report.
  Future<({int pending, int failed, int dead})> _quickCounts() async {
    int pending = 0, failed = 0, dead = 0;
    for (final _Route r in _routes) {
      if (r.gone) continue;
      final String t = r.provider.tableName;
      if (r.route is FluentStateRoute) {
        pending += (await r.provider.pendingWindow()).count;
        continue;
      }
      final String route = r.route.name;
      final List<int> n = await r.provider.bookkeeping((ex) async => [
        Sqflite.firstIntValue(await ex.rawQuery("SELECT COUNT(*) FROM $_outbox WHERE tbl = ? AND route = ? AND kind = 'event' AND status = 'pending'", [t, route])) ?? 0,
        Sqflite.firstIntValue(await ex.rawQuery("SELECT COUNT(*) FROM $_outbox WHERE tbl = ? AND route = ? AND kind = 'event' AND status IN ('failed', 'sending')", [t, route])) ?? 0,
        Sqflite.firstIntValue(await ex.rawQuery("SELECT COUNT(*) FROM $_outbox WHERE tbl = ? AND route = ? AND kind = 'event' AND status = 'dead'", [t, route])) ?? 0,
      ], write: false);
      pending += n[0] + n[1];
      failed += n[1];
      dead += n[2];
    }
    return (pending: pending, failed: failed, dead: dead);
  }

  static bool _due(FluentWindow w, int count, int oldest, int newest, int now) =>
      count >= w.maxItems || (newest == 0 && oldest == 0) || now - newest >= w.quiet.inMilliseconds || now - oldest >= w.maxWait.inMilliseconds;

  /// The class of a sync error, through its causes.
  static _Failure _classify(Object? error) {
    Object? e = error;
    for (int i = 0; i < 8 && e != null; i++) {
      if (e is FluentSyncException && e.statusCode != null) {
        final int s = e.statusCode!;
        if (s == 401 || s == 403) return _Failure.auth;
        if (s == 408 || s == 429 || s >= 500) return _Failure.server;
        if (s >= 400) return _Failure.client;
      }
      if (e is SocketException || e is TimeoutException || e is HandshakeException || e is TlsException || e is HttpException) return _Failure.network;
      e = e is FluentException ? e.cause : null;
    }
    return _Failure.other;
  }

  // ---------------------------------------------------------------------------------------------------------------
  // Reachability
  // ---------------------------------------------------------------------------------------------------------------

  Future<bool> _reachable({required bool force}) async {
    final FluentReachability? r = setup.reachability;
    if (r == null) return true;
    bool ok = await _safe(r.probe, false);
    // Back from offline: online must hold for stableFor (flapping networks).
    if (ok && _online == false && !force && setup.stableFor > Duration.zero) {
      await Future<void>.delayed(setup.stableFor);
      ok = await _safe(r.probe, false);
    }
    _setOnline(ok);
    return ok;
  }

  void _setOnline(bool online) {
    if (online) {
      _offlineTries = 0;
    } else if (_online != false || _offlineTries == 0) {
      _offlineTries = 1;
    } else {
      _offlineTries++;
    }
    _online = online;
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
        if (online && _online == false) unawaited(run(pull: true));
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

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => unawaited(_lifecycle(state));

  Future<void> _lifecycle(AppLifecycleState state) async {
    if (_stopped) return;
    if (state == AppLifecycleState.resumed) {
      if (_foreground) return;
      _foreground = true;
      await _claim();
      await _refreshFromOtherIsolates();
      if (!_foreground || _stopped) return; // paused again meanwhile: the pause stopped the timers, they stay off
      _startForegroundTimers();
      unawaited(run(pull: true));
    } else if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden || state == AppLifecycleState.detached) {
      if (!_foreground) return;
      _foreground = false;
      // Going away: what waits goes now; then nothing runs (and the claim runs out) until the app comes back.
      await run(force: true);
      if (_foreground) return; // back meanwhile: the resume started the timers, they stay on
      _stopForegroundTimers();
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
      if (r.seen < 0 || r.seen + r.changedSince >= w.maxItems) return true;
      // Nothing waited: this change may start the route's window, which may end before the wake-up.
      if (r.seen == 0 && now + math.min(w.quiet.inMilliseconds, w.maxWait.inMilliseconds) < _wakeAt) return true;
    }
    return false;
  }

  /// Arms the next wake-up: the earliest window, backoff, retry or offline probe that is due.
  void _schedule({bool afterRun = false}) {
    if (_stopped || !_foreground || runner != FluentSyncRunner.app) return;
    unawaited(_nextDue().then((int? at) {
      if (at == null || _stopped || !_foreground) return;
      final int now = FluentClock.millis;
      if (at <= now && afterRun && _idleRuns > 0) {
        final Duration wait = fluentRetryDelay(const Duration(seconds: 5), _idleRuns - 1);
        _wakeIn(wait < _maxOfflineWait ? wait : _maxOfflineWait);
      } else if (at <= now) {
        unawaited(run());
      } else {
        _wakeIn(Duration(milliseconds: at - now));
      }
    }).catchError((Object e, StackTrace st) {
      FluentLog.report(e, stackTrace: st, tag: 'sync:schedule');
    }));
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
  Future<int?> _nextDue() async {
    final int now = FluentClock.millis;
    int? best;
    void take(int at) => best = best == null ? at : math.min(best!, at);
    if (_online == false) {
      final int pending = await _pendingTotal();
      if (pending == 0) return null;
      final int wait = math.min(setup.offlineRetry.inMilliseconds * (1 << math.min(_offlineTries, 10)), _maxOfflineWait.inMilliseconds);
      return now + wait;
    }
    for (final _Route r in _routes) {
      if (r.needsAttention || r.gone) continue;
      final FluentRoute route = r.route;
      final ({int count, int oldest, int newest}) w;
      r.changedSince = 0; // before the look: a change it may miss is counted again
      if (route is FluentStateRoute) {
        if (!route.pushes) continue;
        w = await r.provider.pendingWindow();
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

  /// Reports of worker runs: the ones of this start ([FluentRunRetention.untilSeen]) or all kept.
  Future<List<FluentSyncRunReport>> backgroundRuns() async {
    if (setup.keepRuns.duration == null) return _unseen;
    // Every database: a worker stores each run in the first database it synced (an account's with accounts).
    final List<FluentSyncRunReport> out = [];
    for (final FluentProvider<FluentStorable> book in _books.values) {
      final List<Map<String, Object?>> rows = await book.bookkeeping((ex) => ex.rawQuery("SELECT * FROM $_runsTable WHERE kind = 'worker' ORDER BY id"), write: false);
      out.addAll([for (final Map<String, Object?> r in rows) _reportOf(r)]);
    }
    return out..sort((a, b) => a.startedAt.compareTo(b.startedAt));
  }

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
          await ex.rawDelete("DELETE FROM $_outbox WHERE status IN ('dead', 'discarded') AND COALESCE(last_attempt_at, created_at) < ?", [now - setup.keepDead.inMilliseconds]);
          final Duration? keep = setup.keepRuns.duration;
          if (keep != null) await ex.rawDelete('DELETE FROM $_runsTable WHERE ended_at < ?', [now - keep.inMilliseconds]);
          await ex.rawDelete('DELETE FROM $_attemptsTable WHERE entry_id NOT IN (SELECT id FROM $_outbox)');
        }, write: true);
      } catch (e, st) {
        FluentLog.report(e, stackTrace: st, tag: 'sync:purge');
      }
    }
  }

  /// Entries of the routes, newest first.
  Future<List<FluentOutboxEntry<Object?>>> entries({String? route, FluentOutboxStatus? status, int limit = 200}) async {
    final List<FluentOutboxEntry<Object?>> out = [];
    for (final MapEntry<String, FluentProvider<FluentStorable>> db in _books.entries) {
      final List<_Route> routes = [for (final _Route r in _routes) if (r.db == db.key && (route == null || r.route.name == route)) r];
      if (routes.isEmpty) continue;
      final Set<String> tables = {for (final _Route r in routes) r.provider.tableName};
      final List<Map<String, Object?>> rows = await db.value.bookkeeping(
        (ex) => ex.rawQuery(
          'SELECT * FROM $_outbox WHERE tbl IN (${List.filled(tables.length, '?').join(', ')})${status == null ? '' : ' AND status = ?'} ORDER BY id DESC LIMIT ?',
          [...tables, ?status?.name, limit],
        ),
        write: false,
      );
      for (final Map<String, Object?> row in rows) {
        final bool state = row['kind'] != 'event';
        final _Route? owner = state
            ? routes.where((r) => r.route is FluentStateRoute && r.provider.tableName == row['tbl']).firstOrNull
            : routes.where((r) => r.route.name == row['route'] && r.provider.tableName == row['tbl']).firstOrNull;
        if (owner == null) continue;
        out.add(FluentOutboxEntry<Object?>.fromRecord({...row, 'route': owner.route.name}, owner.provider));
      }
    }
    out.sort((a, b) => (b.createdAt?.millisecondsSinceEpoch ?? 0).compareTo(a.createdAt?.millisecondsSinceEpoch ?? 0));
    return out.take(limit).toList();
  }

  /// [entries] as a stream.
  Stream<List<FluentOutboxEntry<Object?>>> watchEntries({String? route, FluentOutboxStatus? status, int limit = 200}) {
    StreamSubscription<void>? changes;
    late final StreamController<List<FluentOutboxEntry<Object?>>> c;
    bool running = false, dirty = false, cancelled = false;
    Future<void> refresh() async {
      if (running) {
        dirty = true; // a change while the entries are read: read again
        return;
      }
      running = true;
      do {
        dirty = false;
        try {
          final List<FluentOutboxEntry<Object?>> now = await entries(route: route, status: status, limit: limit);
          if (!cancelled && !c.isClosed) c.add(now);
        } catch (e, st) {
          if (!cancelled && !c.isClosed) c.addError(e, st);
        }
      } while (dirty && !cancelled && !c.isClosed);
      running = false;
    }

    c = StreamController<List<FluentOutboxEntry<Object?>>>(
      onListen: () {
        changes = _changed.stream.listen((_) => refresh(), onDone: c.close);
        refresh();
      },
      onCancel: () {
        cancelled = true;
        return changes?.cancel();
      },
    );
    return c.stream;
  }

  /// Counts and times per route.
  Future<FluentSyncStats> stats() async {
    final List<FluentRouteStats> out = [];
    for (final _Route r in _routes) {
      final FluentRoute route = r.route;
      final bool state = route is FluentStateRoute;
      final List<Map<String, Object?>> rows = await r.provider.bookkeeping(
        (ex) => ex.rawQuery(
          'SELECT status, COUNT(*) AS n, SUM(attempts) AS a, MAX(sent_at) AS last, MIN(CASE WHEN status = \'failed\' THEN next_attempt_at END) AS next, '
          'AVG(CASE WHEN status = \'sent\' THEN waited_ms END) AS avg, MAX(CASE WHEN status = \'sent\' THEN waited_ms END) AS max '
          'FROM $_outbox WHERE tbl = ? AND ${state ? "kind <> 'event'" : "kind = 'event' AND route = ?"} GROUP BY status',
          [r.provider.tableName, if (!state) route.name],
        ),
        write: false,
      );
      final Map<String, int> by = {for (final Map<String, Object?> x in rows) x['status']! as String: x['n']! as int};
      int attempts = 0;
      int? last, next;
      double? avg;
      int? max;
      for (final Map<String, Object?> x in rows) {
        attempts += (x['a'] as num?)?.toInt() ?? 0;
        if (x['last'] != null) last = math.max(last ?? 0, x['last']! as int);
        if (x['next'] != null) next = next == null ? x['next']! as int : math.min(next, x['next']! as int);
        if (x['avg'] != null) avg = (x['avg']! as num).toDouble();
        if (x['max'] != null) max = x['max']! as int;
      }
      final int waiting = state ? (await r.provider.pendingWindow()).count : 0;
      out.add(
        FluentRouteStats(
          route: route.name,
          account: r.account == null ? null : FluentAccountIds.publicId(r.account!),
          total: by.values.fold(0, (s, v) => s + v),
          pending: state ? 0 : (by['pending'] ?? 0),
          sending: by['sending'] ?? 0,
          sent: by['sent'] ?? 0,
          failed: state ? 0 : (by['failed'] ?? 0),
          dead: by['dead'] ?? 0,
          attempts: attempts,
          lastSentAt: last == null ? null : DateTime.fromMillisecondsSinceEpoch(last),
          nextAttemptAt: next == null ? (r.retryAt > 0 ? DateTime.fromMillisecondsSinceEpoch(r.retryAt) : null) : DateTime.fromMillisecondsSinceEpoch(next),
          averageWait: avg == null ? null : Duration(milliseconds: avg.round()),
          longestWait: max == null ? null : Duration(milliseconds: max),
          waitingRows: waiting,
          lastPullAt: r.lastPull == 0 ? null : DateTime.fromMillisecondsSinceEpoch(r.lastPull),
          needsAttention: r.needsAttention,
        ),
      );
    }
    return FluentSyncStats(routes: out, lastRunAt: _lastRun?.endedAt, nextRunAt: _wakeAt == 0 ? null : DateTime.fromMillisecondsSinceEpoch(_wakeAt));
  }

  /// The kept tries of entry [id], newest first (`keepAttempts`).
  Future<List<FluentSyncAttempt>> attempts(FluentOutboxEntry<Object?> entry) async {
    final int id = entry.id;
    final FluentProvider<FluentStorable>? book = _bookOf(entry);
    if (book == null) return const [];
    final List<Map<String, Object?>> rows = await book.bookkeeping((ex) async {
      final List<Map<String, Object?>> t = await ex.rawQuery("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = '$_attemptsTable'");
      if (t.isEmpty) return const <Map<String, Object?>>[];
      return ex.rawQuery('SELECT * FROM $_attemptsTable WHERE entry_id = ? ORDER BY at DESC, rowid DESC', [id]);
    }, write: false);
    return [
      for (final Map<String, Object?> r in rows)
        FluentSyncAttempt(at: DateTime.fromMillisecondsSinceEpoch(r['at']! as int), outcome: r['outcome']! as String, error: r['error'] as String?, runner: FluentSyncRunner.values.byName(r['runner']! as String)),
    ];
  }

  /// Forgets the sync state (a sign-out): see [FluentAutoSync.reset].
  Future<void> reset({required bool keepPending}) async {
    _resetting = true;
    try {
      try {
        await _running;
      } catch (_) {
        // reported by the run
      }
      for (final MapEntry<String, FluentProvider<FluentStorable>> db in _books.entries) {
        final List<String> tables = {for (final _Route r in _routes) if (r.db == db.key) r.provider.tableName}.toList();
        final String marks = List.filled(tables.length, '?').join(', ');
        await db.value.bookkeeping((ex) async {
          await ex.rawDelete('DELETE FROM $_outbox WHERE tbl IN ($marks)${keepPending ? " AND status IN ('sent', 'dead', 'discarded')" : ''}', tables);
          await ex.rawDelete('DELETE FROM $_deferredTable WHERE tbl IN ($marks)', tables);
          await ex.rawDelete('DELETE FROM $_runsTable');
          await ex.rawDelete('DELETE FROM $_attemptsTable WHERE entry_id NOT IN (SELECT id FROM $_outbox)');
          await ex.rawUpdate('UPDATE $_ownerTable SET wanted = 0 WHERE id = 1');
        }, write: true);
      }
      for (final _Route r in _routes) {
        if (r.route is FluentStateRoute) await r.provider.forgetPendingChanges(keepPending: keepPending);
        r
          ..needsAttention = false
          ..failures = 0
          ..retryAt = 0
          ..pullWanted = true
          ..lastPull = 0;
      }
      _lastError = null;
      _lastRun = null;
      _unseen = const [];
    } finally {
      _resetting = false;
    }
    await _publish(running: false);
    if (!_changed.isClosed) _changed.add(null);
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

  Future<bool> retry(FluentOutboxEntry<Object?> entry) async {
    final FluentProvider<FluentStorable>? book = _bookOf(entry);
    if (book == null) return false;
    final int n = await book.bookkeeping((ex) => _rowsIn(ex, "UPDATE $_outbox SET status = 'pending', attempts = 0, next_attempt_at = NULL WHERE id = ? AND kind = 'event' AND status IN ('failed', 'dead')", [entry.id]), write: true);
    _schedule();
    return n > 0;
  }

  Future<int> retryAll(String? route) async {
    int n = 0;
    for (final _Route r in _routes) {
      if (r.route is! FluentEventRoute || (route != null && r.route.name != route)) continue;
      n += await r.provider.bookkeeping(
        (ex) => _rowsIn(ex, "UPDATE $_outbox SET status = 'pending', attempts = 0, next_attempt_at = NULL WHERE tbl = ? AND kind = 'event' AND route = ? AND status IN ('failed', 'dead')", [r.provider.tableName, r.route.name]),
        write: true,
      );
    }
    _schedule();
    return n;
  }

  Future<bool> discard(FluentOutboxEntry<Object?> entry) async {
    final FluentProvider<FluentStorable>? book = _bookOf(entry);
    if (book == null) return false;
    final int n = await book.bookkeeping(
      (ex) => _rowsIn(ex, "UPDATE $_outbox SET status = 'discarded', last_attempt_at = ? WHERE id = ? AND kind = 'event' AND status IN ('pending', 'failed', 'dead')", [FluentClock.millis, entry.id]),
      write: true,
    );
    if (!_changed.isClosed) _changed.add(null);
    return n > 0;
  }

  static Future<int> _rowsIn(DatabaseExecutor ex, String sql, List<Object?> args) => ex.rawUpdate(sql, args);

  Future<void> _publish({bool? running}) async {
    int pending = _current.pending, failed = _current.failed, dead = _current.dead;
    try {
      if (!_stopped) {
        final ({int pending, int failed, int dead}) q = await _quickCounts();
        pending = q.pending;
        failed = q.failed;
        dead = q.dead;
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
    );
    if (!_status.isClosed) _status.add(_current);
  }

  // ---------------------------------------------------------------------------------------------------------------
  // Stop
  // ---------------------------------------------------------------------------------------------------------------

  Future<void> _onClose() => stop();

  /// Stops triggers and timers, waits for a running call, gives the claim back.
  Future<void> stop() async {
    if (_stopped) return;
    _stopped = true;
    FluentLifecycleHooks.beforeClose.remove(_onClose);
    FluentLifecycleHooks.afterOpenDatabase.remove(_onDbOpened);
    FluentLifecycleHooks.beforeCloseDatabase.remove(_onDbClosing);
    FluentLifecycleHooks.beforeRetire.remove(_onRetire);
    FluentLifecycleHooks.afterRetire.remove(_onRetired);
    _stopForegroundTimers();
    _debounce?.cancel();
    await _changes?.cancel();
    await _reach?.cancel();
    if (_observing) {
      try {
        WidgetsBinding.instance.removeObserver(this);
      } catch (_) {
        // no binding any more
      }
      _observing = false;
    }
    try {
      await _running;
    } catch (_) {
      // reported by the run
    }
    for (final _Route r in _routes) {
      r.provider.setEventCaptures(const []);
    }
    await _release();
    if (identical(_app, this)) _app = null;
    await _status.close();
    await _changed.close();
    await _progress?.close();
    _progress = null;
  }
}
