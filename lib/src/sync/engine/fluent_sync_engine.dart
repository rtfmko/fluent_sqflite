// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

// The sync engine: one executor per isolate for every route (state and event), its claim to sync (shared by the app
// and background workers through the database), triggers, reports and retention.

import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show DynamicLibrary, DynamicLibraryExtension, Int32, Int32Pointer, Int64, Int64Pointer, Pointer, Size, Uint32, Uint64, Uint64Pointer, Void, nullptr;
import 'dart:io' show File, FileSystemException, Platform, pid;
import 'dart:isolate' show RawReceivePort, SendPort;
import 'dart:math' as math;
import 'dart:ui' show IsolateNameServer, RootIsolateToken;

import 'package:flutter/foundation.dart' show internal, visibleForTesting;
import 'package:flutter/widgets.dart' show AppLifecycleState, WidgetsBinding, WidgetsBindingObserver;
import 'package:sqflite/sqflite.dart';

import '../../internal.dart';

part 'fluent_background_link.dart';
part 'fluent_sync_engine_accounts.dart';
part 'fluent_sync_engine_loads.dart';
part 'fluent_sync_engine_manual.dart';
part 'fluent_sync_process.dart';
part 'fluent_sync_engine_run.dart';
part 'fluent_sync_engine_events.dart';
part 'fluent_sync_engine_triggers.dart';

const String _ownerTable = '__fluent_sync_owner';
const String _runsTable = '__fluent_sync_runs';
const String _deferredTable = '__fluent_deferred_deletes';
const String _liveTable = '__fluent_live';
const String _outbox = '__fluent_outbox';
const String _attemptsTable = '__fluent_outbox_attempts';
const String _waits = '__fluent_outbox_waits';
const int _maxRuns = 100;

const Duration _maxPause = Duration(minutes: 2);

/// How often the app asks again whether the network costs nothing while changes wait for it (the system tells pure
/// Dart nothing about a change of network).
const Duration _meterRecheck = Duration(minutes: 1);

/// The longest claim (and entry lease) of a background worker, and how often it renews them: a killed worker blocks
/// the app only this long, and only where its process cannot be told to be gone ([FluentSyncProcess]; the app itself
/// holds [FluentSyncSetup.leaseFor]).
const Duration _workerLeaseFor = Duration(minutes: 1);
const Duration _workerRenewEvery = Duration(seconds: 20);

/// How long a stopped worker ([FluentDb.runSync] with `cancel`) waits for its calls in flight before it drops them.
const Duration _stopGrace = Duration(seconds: 2);

/// The owner of a claim taken for one `syncWithServer` call of the app ([FluentManualClaim]), not by auto sync.
const String _manualOwner = 'manual-';

/// A call of a worker dropped because the system stops it ([FluentSyncEngine.halt]).
class _Abandoned implements Exception {
  const _Abandoned();
}

/// The handle of a running auto sync ([FluentDb.autoSync]).
class FluentAutoSync {
  FluentAutoSync._(this._engine);

  final FluentSyncEngine _engine;

  /// Sends and fetches everything now, without waiting for windows or backoff (a pull-to-refresh, a "sync" button);
  /// routes paused by the server (401 / 403) are tried again. [routes] limits the run to these route names.
  Future<FluentSyncRunReport> syncNow({List<String>? routes}) => _engine.run(force: true, only: routes?.toSet(), pull: true);

  /// Changes how old the rows of [T] may get (`refreshAfter` of its `FluentRoute.state`) while auto sync runs, for every
  /// account; `null`: the table follows `pullEvery` / `pullMinInterval`. Open watches look at the new time at once. Not
  /// kept: the next start uses the route again.
  void setRefreshAfter<T extends FluentStorable>(Duration? after) => _engine.setRefreshAfter(T, after);

  /// Changes how the table of [T] works with the server (`mode` of its `FluentRoute.state`) while auto sync runs, for every
  /// account. Changes that wait to be sent stay in the queue either way. Not kept: the next start uses the route again.
  ///
  /// ```dart
  /// sync.setMode<Order>(isCashDesk ? FluentTableMode.onlineOnly : FluentTableMode.offlineFirst);
  /// ```
  void setMode<T extends FluentStorable>(FluentTableMode mode) => _engine.setMode(T, mode);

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

  /// The worker was stopped before the answer came: the entries go back to the queue.
  bool get abandoned => error is _Abandoned;

  /// The wait the server's rate limit asked for (`Retry-After`), if any.
  Duration? get throttled {
    final FluentSendResult? r = results?.firstOrNull;
    final Duration? after = r is FluentThrottledResult ? r.after : null;
    return after == null ? null : _serverWait(after);
  }
}

/// A wait a server or a send callback asked for (`Retry-After`, `FluentSendResult.retryLater(after:)`), kept within
/// zero and [fluentMaxRetryDelay]: a negative one is no wait, a huge one (a wrong header, a date years ahead) never
/// parks an entry or a route for longer than any backoff would (nor overflows the epoch milliseconds it is added to).
Duration _serverWait(Duration d) => d.isNegative ? Duration.zero : (d > fluentMaxRetryDelay ? fluentMaxRetryDelay : d);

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

  /// The app asked for the rows however young they are (`syncNow`, a worker).
  bool loadNow = false;

  /// The load outside a run that runs now, and what ends it.
  Future<FluentSyncResult<Object?>>? loading;
  FluentCancelToken? loadCancel;

  /// Complete loads of this session.
  int loads = 0;

  /// Server rows and deletions that met a local change not sent yet, and live rows and deletions stored, in this session.
  int conflicts = 0;
  int live = 0;

  /// Files of rows sent in this session.
  int files = 0;

  /// The changes that waited when the route was last held back by a metered network; -1: not held.
  int held = -1;

  /// The waiting changes the last look at the window found (-1: not looked yet) and the rows changed since: while a
  /// wake-up is armed, only reaching `maxItems` can make the route due sooner (a new change moves `quiet` later).
  int seen = -1;
  int changedSince = 0;

  String get db => provider.dbName;
}

/// The engine of one auto sync or worker run (internal).
@internal
class FluentSyncEngine with WidgetsBindingObserver {
  FluentSyncEngine._(this.setup, this.runner, this.space) : owner = FluentSyncProcess.sign('${runner.name}-${DateTime.now().microsecondsSinceEpoch}-${math.Random().nextInt(1 << 30)}');

  /// The space whose databases and accounts it syncs ([FluentSpace.app] for `FluentDb.autoSync`).
  final FluentSpace space;

  /// The engine of the running auto sync of [space] in this isolate, if any.
  static FluentSyncEngine? _appOf(FluentSpace space) => FluentDbInternals.syncOf(space);

  /// The last pull of any route of [accountId] in this isolate's auto sync; `null` before the first or without one.
  @internal
  static DateTime? lastPullOf(String accountId, {FluentSpace? space}) {
    int last = 0;
    for (final _Route r in _appOf(space ?? FluentSpace.app)?._routes ?? const <_Route>[]) {
      if (r.account == accountId && !r.gone && r.lastPull > last) last = r.lastPull;
    }
    return last == 0 ? null : DateTime.fromMillisecondsSinceEpoch(last);
  }

  /// The setup.
  final FluentSyncSetup setup;

  /// App or worker.
  final FluentSyncRunner runner;

  /// This engine's claim id, with the mark of its process ([FluentSyncProcess]).
  final String owner;

  // Databases join and leave at run time (accounts): [_routes], [_books] and [_tables] are replaced, never changed in
  // place, so a loop that awaits inside keeps iterating the version it started with.
  List<_Route> _routes = const [];
  Map<String, FluentProvider<FluentStorable>> _books = const {}; // a provider per database, for bookkeeping SQL
  Set<String> _tables = const {}; // '<db>/<table>' of every route: the change trigger listens to these

  /// What the app changed while the sync runs, by model ([FluentAutoSync.setRefreshAfter], [FluentAutoSync.setMode]).
  final Map<Type, Duration?> _refreshAfter = {};
  final Map<Type, FluentTableMode> _modes = {};

  static final StreamController<void> _connections = StreamController<void>.broadcast(sync: true);

  /// An auto sync found out that the server can (not) be reached, or stopped.
  static Stream<void> get connectionChanges => _connections.stream;

  /// Whether the auto sync that syncs [provider] knows the server cannot be reached; `null` when none syncs it, or it does
  /// not know yet.
  static bool? offlineFor(FluentProvider provider) {
    final FluentSyncEngine? e = _appOf(FluentDbInternals.spaceOfDb(provider.dbName));
    final bool? online = e == null || !e._routes.any((r) => identical(r.provider, provider)) ? null : e._online;
    return online == null ? null : !online;
  }

  static _Route? _stateRouteOf(FluentProvider provider) {
    final FluentSyncEngine? e = _appOf(FluentDbInternals.spaceOfDb(provider.dbName));
    return e?._routes.where((r) => identical(r.provider, provider) && !r.gone && r.route is FluentStateRoute).firstOrNull;
  }

  /// The state route whose rules live data of [provider] follows, `null` without one. Throws when its account signed out:
  /// nothing of the server is stored for a user who left.
  static FluentRoute? liveRouteOf(FluentProvider<FluentStorable> provider) {
    final String? account = provider.account;
    final _Route? r = _stateRouteOf(provider);
    if ((account != null && FluentDbInternals.isRetired(account, space: FluentDbInternals.spaceOfDb(provider.dbName))) || (r != null && _silent(r))) {
      throw FluentSyncException('Live data of "${provider.tableName}" was not stored: its account signed out', hint: 'Close the connection of an account when it signs out.');
    }
    return r?.route;
  }

  /// Counts live data that was stored ([FluentRouteStats]).
  static void countLive(FluentProvider provider, FluentPullStats stats) {
    final _Route? r = _stateRouteOf(provider);
    r?.live += stats.pulled + stats.remoteDeleted;
    r?.conflicts += stats.conflicts;
  }

  /// Loads the table of [provider] now, or shares the load that runs; `null` without a route that pulls it.
  Future<FluentSyncResult<Object?>>? refresh(FluentProvider provider) {
    final _Route? r = _stopped ? null : _loaderOf(provider);
    return r == null ? null : _load(r);
  }

  /// A watch of [provider] opened, or its `refreshAfter` changed: loads the rows when they are too old, else wakes up when
  /// they will be.
  void watched(FluentProvider provider) {
    final _Route? r = _stopped || !_foreground ? null : _loaderOf(provider);
    final Duration? after = r == null ? null : _afterOf(r);
    if (r == null || after == null || _FluentSyncEngineLoads._closed(r)) return;
    unawaited(() async {
      final int at = await _FluentSyncEngineLoads._staleAt(r, after);
      if (_stopped || !_foreground || r.gone) return;
      final int now = FluentClock.millis;
      if (at != 0) {
        _wakeIn(Duration(milliseconds: math.max(at - now, _minRefresh.inMilliseconds)));
      } else if (_online == false || r.needsAttention || r.retryAt > now) {
        if (_running == null) _schedule(); // tried again with the next probe, or when the pause of the route is over
      } else {
        await _load(r);
      }
    }().catchError((Object e, StackTrace st) => FluentLog.report(e, stackTrace: st, tag: 'sync:refresh')));
  }

  /// See [FluentAutoSync.setRefreshAfter].
  void setRefreshAfter(Type model, Duration? after) {
    final Iterable<_Route> routes = _stateRoutesOf(model, 'setRefreshAfter');
    _refreshAfter[model] = after;
    for (final _Route r in routes) {
      if (FluentLoadWatch.any(r.provider)) watched(r.provider);
    }
  }

  /// See [FluentAutoSync.setMode].
  void setMode(Type model, FluentTableMode mode) {
    final Iterable<_Route> routes = _stateRoutesOf(model, 'setMode');
    _modes[model] = mode;
    _setGates(routes);
    if (mode == FluentTableMode.onlineOnly) return;
    for (final _Route r in routes) {
      FluentLoadWatch.loaded(r.provider); // watches that waited for the server show what the device has
    }
  }

  /// Joins and leaves of databases, one at a time in call order ([_joinDb], [_leaveDb]).
  Future<void> _membership = Future<void>.value();

  /// A [_checkDrains] runs now.
  bool _checkingDrains = false;

  /// The databases this engine marked in [FluentOutboxCore.routedDbs] ([_joinDb]): [stop] takes back exactly these,
  /// also those that joined without a route.
  final Set<String> _routedDbs = {};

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

  /// This worker's run met a file the app holds, longer than it may wait: it stops (`skipped: appActive`).
  bool _gaveWay = false;
  bool _stopped = false;
  bool _resetting = false;

  /// The id of the running run: an entry tried in this run is not taken again in it (a retryLater without a wait is
  /// not a loop). Random start: runs of other executors never share it.
  int _runId = math.Random().nextInt(1 << 30) * 1024;
  bool _foreground = true;

  /// Runs in a row that moved nothing (entries held by a refused one, not ready, the file taken, rows the server
  /// refuses): what is "due" then cannot go now, so the next run by itself waits longer each time.
  int _idleRuns = 0;

  /// Test hook: runs between the look for the next due time and the use of its answer (moves the clock there).
  @visibleForTesting
  static void Function()? beforeScheduleUse;
  bool? _online;

  /// What `FluentSyncSetup.unmetered` answered last; `null` before the first time it was asked.
  bool? _unmetered;
  int _offlineTries = 0;
  int _wakeAt = 0;
  FluentClockTimer? _wake;
  FluentClockTimer? _lease;
  FluentClockTimer? _pullTimer;

  /// The stableFor wait of a run back from offline ([_reachable]) and what it awaits: stop() ends it.
  FluentClockAlarm? _stableWait;
  Completer<void>? _stableDone;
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
    _watch?.moved();
    if (runner != FluentSyncRunner.app) return;
    if (_pInFlight > 0) _pInFlight--;
    _emitProgress();
  }

  void _progressDone(int sent, int failed, int dead) {
    if (sent > 0) _watch?.moved(progress: true);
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
  static Future<FluentAutoSync> startApp(FluentSyncSetup Function() build, {FluentSpace? space}) async {
    final FluentSpace of = space ?? FluentSpace.app;
    final FluentSpaceHooks hooks = FluentDbInternals.hooksOf(of);
    final FluentSyncSetup setup = build();
    await _appOf(of)?.stop();
    final FluentSyncEngine e = FluentSyncEngine._(setup, FluentSyncRunner.app, of);
    await e._open();
    FluentDbInternals.setSync(of, e);
    hooks.beforeClose.add(e._onClose);
    hooks.afterOpenDatabase.add(e._onDbOpened);
    hooks.beforeCloseDatabase.add(e._onDbClosing);
    hooks.beforeRetire.add(e._onRetire);
    hooks.afterRetire.add(e._onRetired);
    await e._joinOpenAccounts();
    await e._purge(force: true);
    e._unseen = [...e._unseen, ...await e._takeUnseenRuns()]; // accounts that joined above took theirs already
    await e._claim(); // the claim tells workers the app syncs
    e._startTriggers();
    await e._publish();
    unawaited(e.run(pull: true));
    return FluentAutoSync._(e);
  }

  /// The worker runs of this isolate that opened their databases themselves.
  static int _workers = 0;

  /// One worker run (`FluentDb.runSync`): opens the databases without anything that deletes, syncs within [budget]
  /// unless the app holds the claim, closes. Never throws: failures are in the report.
  ///
  /// [cancel] (the system stops the task): no new call starts, the calls in flight get [_stopGrace] to end and are
  /// stored, later ones are dropped (their entries go back to the queue); then the claim is free and the files closed.
  static Future<FluentSyncRunReport> runWorker(FluentSyncSetup Function() build, {Duration? budget, FluentCancelToken? cancel, FluentSpace? space, FluentWorkerWatch? watch}) async {
    final FluentSpace of = space ?? FluentSpace.app;
    final DateTime started = FluentClock.now();
    // What is left of the budget: opening the databases counts too (the system counts it).
    Duration? left() => budget == null ? null : Duration(milliseconds: math.max(0, started.millisecondsSinceEpoch + budget.inMilliseconds - FluentClock.millis));
    // Called in the app's own isolate (its databases are open): they stay open and the app stays the app. With auto
    // sync running there is nothing left for a worker to do.
    final bool own = !of.isOpen();
    if (!own && !(_appOf(of)?._stopped ?? true)) {
      return FluentSyncRunReport(runner: FluentSyncRunner.worker, startedAt: started, endedAt: FluentClock.now(), skipped: FluentSyncSkip.appActive);
    }
    if (cancel?.isCancelled ?? false) return FluentSyncRunReport(runner: FluentSyncRunner.worker, startedAt: started, endedAt: started, skipped: FluentSyncSkip.budget);
    // Worker mode counts for the whole isolate: when another space is open in it as in an app, this run opens its files
    // like the app does. Workers of several spaces next to each other share the mode; the last one ends it.
    final bool worker = own && (_workers > 0 || !FluentDbInternals.othersOpen(of));
    if (worker) {
      _workers++;
      FluentLifecycleHooks.workerMode = true;
    }
    // No wait for a file the app holds goes past the run's budget: the worker gives way (skipped: appActive).
    if (own) FluentBusyWait.workerDeadline = budget == null ? null : started.millisecondsSinceEpoch + budget.inMilliseconds;
    FluentSyncEngine? e;
    try {
      final FluentSyncSetup setup = build();
      final FluentSyncEngine engine = e = FluentSyncEngine._(setup, FluentSyncRunner.worker, of).._watch = watch;
      unawaited(cancel?.whenCancelled.then((_) => engine.halt()));
      // A reachability stream is heard for the length of the run (each probe reads its last value), then let go.
      e._reach = fluentReachabilityChanges(setup.reachability)?.listen((_) {});
      await e._open();
      await e._joinOpenAccounts();
      watch?.moved(); // open: from here on only answers count
      if (setup.accountRoutes == null || !FluentDbInternals.hasAccountGroupsIn(of)) return await e.run(force: true, pull: true, budget: left());
      return await e._runAccounts(left());
    } catch (err, st) {
      if (err is FluentException && err.code == FluentErrorCode.migrationRefused) {
        FluentLog.debug('Background sync skipped: ${err.message}', tag: 'sync:worker');
        return FluentSyncRunReport(runner: FluentSyncRunner.worker, startedAt: started, endedAt: FluentClock.now(), skipped: FluentSyncSkip.schemaOutdated);
      }
      if (isLockedOpen(err) || (err is FluentException && err.code == FluentErrorCode.databaseBusy)) {
        // The app (or another connection) holds the file while the worker opens it: on Android that already fails the open
        // (`database is locked` at `PRAGMA journal_mode`), where the desktop and iOS meet the lock at the first write.
        // Same answer as there: the app is active, nothing is lost, the next run sends.
        FluentLog.debug('Background sync skipped: the database is locked while opening (${err is FluentException ? err.message : err})', tag: 'sync:worker');
        return FluentSyncRunReport(runner: FluentSyncRunner.worker, startedAt: started, endedAt: FluentClock.now(), skipped: FluentSyncSkip.appActive);
      }
      if (isOpenFailed(err)) {
        // The platform refused to open the file at all (sqflite's `open_failed`): on iOS a worker started after a
        // reboot, before the first unlock, finds the protected app files closed. Nothing is wrong with the data; a later
        // run opens it, so the task asks to be tried again instead of logging an error.
        FluentLog.info('Background sync skipped: the database file could not be opened. $openFailedHint', tag: 'sync:worker');
        return FluentSyncRunReport(runner: FluentSyncRunner.worker, startedAt: started, endedAt: FluentClock.now(), errors: ['${FluentLog.redactError(err)} ($openFailedHint)'], retryLater: true);
      }
      FluentLog.report(err, stackTrace: st, tag: 'sync:worker');
      return FluentSyncRunReport(runner: FluentSyncRunner.worker, startedAt: started, endedAt: FluentClock.now(), errors: [FluentLog.redactError(err)], retryLater: true);
    } finally {
      try {
        await e?._reach?.cancel();
        if (e != null) {
          e._done = true;
          e._graceTimer?.cancel();
          FluentOutboxCore.routedDbs.removeAll(e._routedDbs); // a worker in the app's isolate leaves no mark behind
          if (e._held) await FluentBusyWait.storing(e._release); // never on a file it could not use
        }
        if (own) await of.close();
      } catch (err, st) {
        FluentLog.report(err, stackTrace: st, tag: 'sync:worker');
      }
      if (worker && --_workers == 0) FluentLifecycleHooks.workerMode = false;
      if (own && _workers == 0) FluentBusyWait.workerDeadline = null;
    }
  }

  /// Opens the databases of [build] in [space] for app code of a background task (not a sync): like a worker (no schema
  /// change, no clean-up), with the event routes recording, so what the code writes is sent later. Completes with the
  /// call that closes them again (nothing to close when the space was open already). Fails like `FluentDb.init`.
  static Future<Future<void> Function()> openForTask(FluentSyncSetup Function() build, {required FluentSpace space}) async {
    if (space.isOpen()) return () async {};
    final bool worker = _workers > 0 || !FluentDbInternals.othersOpen(space);
    if (worker) {
      _workers++;
      FluentLifecycleHooks.workerMode = true;
    }
    final FluentSpaceHooks hooks = FluentDbInternals.hooksOf(space);
    FluentSyncEngine? e;
    Future<void> close() async {
      final FluentSyncEngine? opened = e;
      if (opened != null) {
        opened._stopped = opened._done = true;
        hooks.afterOpenDatabase.remove(opened._onDbOpened);
        FluentOutboxCore.routedDbs.removeAll(opened._routedDbs);
      }
      try {
        await space.close();
      } finally {
        if (worker && --_workers == 0) FluentLifecycleHooks.workerMode = false;
      }
    }

    try {
      final FluentSyncEngine opened = e = FluentSyncEngine._(build(), FluentSyncRunner.worker, space);
      await opened._open();
      hooks.afterOpenDatabase.add(opened._onDbOpened); // an account the code opens records its events too
      return close;
    } catch (_) {
      await close();
      rethrow;
    }
  }

  /// What the background run that started this worker wants to know, if any.
  FluentWorkerWatch? _watch;

  /// Stops this worker ([runWorker]'s `cancel`): see there.
  void halt() {
    if (_done || _stopped) return;
    _stopped = true;
    _endStableWait();
    _graceTimer = Timer(_stopGrace, _abandon.cancel);
  }

  Timer? _graceTimer;

  /// The worker's run is over: a later [halt] does nothing.
  bool _done = false;

  /// Cancelled when a stopped worker drops the calls still in flight.
  final FluentCancelToken _abandon = FluentCancelToken();

  /// [f], or an [_Abandoned] once this worker drops its calls in flight (the late answer is ignored).
  Future<R> _orAbandoned<R>(Future<R> f) => runner == FluentSyncRunner.app ? f : Future.any([f, _abandon.whenCancelled.then((_) => throw const _Abandoned())]);

  /// What a worker run that could not open a database file ([isOpenFailed]) tells the app, in its report and the log.
  static const String openFailedHint =
      'The platform did not let the file open now (on iOS: the device was not unlocked since it started, so protected app '
      'files stay closed); the run is tried again later. If it repeats while the device is unlocked, check the file path '
      'and its file protection class.';

  /// Whether [err] is sqflite failing to open a database file at all (`open_failed`, [DatabaseException.isOpenFailedError]),
  /// as such or as the cause of the typed error of `FluentDb.init`: not a busy file or a damaged one, which have their
  /// own answers. Also used by `FluentDb.init` (no initFailed warning for it in a worker).
  static bool isOpenFailed(Object err) {
    final Object? e = err is FluentException ? err.cause : err;
    return e is DatabaseException && e.isOpenFailedError() && !TableHelper.isCorrupt(e);
  }

  /// Whether [err] is `FluentDb.init` failing to open a database because a connection holds its lock: the typed open
  /// error ([FluentConfigException], `invalidConfiguration`) whose cause is SQLite's `SQLITE_BUSY` (5, another
  /// connection writes) or `SQLITE_LOCKED` (6, a table lock while the open sets the journal mode). Decided by the cause
  /// (result code first, its text only for SQLite errors without one), never by the wording of the message. Any other
  /// failure of the open is not.
  @visibleForTesting
  static bool isLockedOpen(Object err) =>
      err is FluentConfigException && err.code == FluentErrorCode.invalidConfiguration && (fluentIsBusy(err.cause) || _isTableLocked(err.cause));

  /// Whether [e] (or a cause of a library error) is SQLite's `SQLITE_LOCKED` (6). [fluentIsBusy] leaves it out on
  /// purpose (no other connection to wait for in a transaction); at the open of a worker it means the same as busy.
  static bool _isTableLocked(Object? e) {
    for (int i = 0; i < 8 && e != null; i++) {
      if (e is FluentException) {
        e = e.cause;
        continue;
      }
      if (e is! DatabaseException) return false;
      final int? code = e.getResultCode();
      if (code != null && code != 0) return (code & 0xff) == 6;
      return _lockedText.hasMatch('$e');
    }
    return false;
  }

  static final RegExp _lockedText = RegExp(r'database table is locked|SQLITE_LOCKED|\(code 6\b', caseSensitive: false);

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
    final List<FluentAccount> accounts = await FluentDbInternals.workerAccounts(space: space);
    final List<FluentSyncRunReport> reports = [];
    _runDbs = {for (final _Route r in _routes) r.db};
    try {
      // The shared routes (none: no run, so an empty run never hides why the account runs did nothing).
      if (_routes.isNotEmpty || accounts.isEmpty) reports.add(await run(force: true, pull: true, budget: left()));
      for (final FluentAccount a in accounts) {
        final FluentSyncSkip? last = reports.lastOrNull?.skipped;
        if ((last == FluentSyncSkip.appActive && !_onlyManual) || last == FluentSyncSkip.offline || last == FluentSyncSkip.notReady) break;
        if (end != null && FluentClock.millis >= end) break;
        if (_stopped) break;
        if (FluentDbInternals.isRetired(a.id, space: space) && FluentDbInternals.drainExpired(a.id, space: space)) continue; // the app deletes it
        List<String> dbs = const [];
        final bool wasOpen = FluentDbInternals.openAccountsIn(space).contains(a.id); // the app's own: it stays open
        try {
          dbs = await FluentDbInternals.openAccountFiles(a.id, space: space);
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
          if (dbs.isNotEmpty && !wasOpen) await FluentDbInternals.closeAccount(a.id, space: space);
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
      waitingForUnmetered: reports.fold(0, (s, r) => s + r.waitingForUnmetered),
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
    if (!space.isOpen()) await space.init(setup.groups, config: setup.config);
    for (final FluentRoute r in setup.routes) {
      r.space = space;
      if (r.dbKey == null && FluentDbInternals.accountGroupOf(modelType: r.modelType, space: space) != null) {
        throw FluentConfigException(
          'The route "${r.name}" sends ${r.modelType}, a model of the account group "${FluentDbInternals.accountGroupOf(modelType: r.modelType, space: space)!.name}", but it is listed in FluentSyncSetup.routes.',
          hint: 'Move it to FluentSyncSetup.accountRoutes: (account) => [...]; each account then syncs its own database.',
        );
      }
    }
    final List<_Route> shared = [for (final FluentRoute r in setup.routes) _Route(r, r.resolveProvider())];
    _FluentSyncEngineAccounts._checkAfter(shared);
    _checkSyncable(shared);
    _checkUnmetered(shared);
    _routes = shared;
    final Map<String, FluentProvider<FluentStorable>> books = {};
    for (final _Route r in shared) {
      books.putIfAbsent(r.db, () => r.provider);
    }
    _books = books;
    _tables = {for (final _Route r in shared) '${r.db}/${r.provider.tableName}'};
    for (final FluentProvider<FluentStorable> p in _books.values) {
      await _prepareDb(p, [for (final _Route r in shared) if (r.db == p.dbName) r]);
    }
    _setGates(shared);
  }

  /// The tables of [db] have no routes any more: they capture nothing, or record for the next auto sync.
  static void _forgetRoutes(String db) {
    for (final FluentProvider<FluentStorable> p in FluentDbInternals.providersOf(db)) {
      p
        ..setEventCaptures(const [])
        ..setPushedByRoute(false)
        ..onlineGate = null;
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

  /// The event routes of each provider, as what it captures changes for.
  static Map<FluentProvider<FluentStorable>, List<FluentEventCapture>> _capturesOf(List<_Route> routes) {
    final Map<FluentProvider<FluentStorable>, List<FluentEventCapture>> captures = {};
    for (final _Route r in routes) {
      final FluentRoute route = r.route;
      if (route is FluentEventRoute) {
        (captures[r.provider] ??= []).add(
          FluentEventCapture(route.name, route.test, coalesce: route.coalesce, after: route.after, collapse: route.collapse, waitsForParents: route.waitForParents),
        );
      }
    }
    return captures;
  }

  /// The sync tables of the database of [p]: made by the app, only checked by a worker (which creates nothing). Then its
  /// routes ([routes]) capture the changes of their tables, and the ones made before become their entries, in one
  /// transaction: no change falls between the two.
  Future<void> _prepareDb(FluentProvider<FluentStorable> p, List<_Route> routes) async {
    for (final _Route r in routes) {
      final FluentRoute route = r.route;
      if (route is FluentStateRoute && route.pushes) r.provider.setPushedByRoute(true, waits: route.waitForParents);
      if (route is FluentStateRoute && (route.conflicts.mergesFields || runner == FluentSyncRunner.app)) await r.provider.keepServerRows(on: route.conflicts.mergesFields);
    }
    final Map<FluentProvider<FluentStorable>, List<FluentEventCapture>> captures = _capturesOf(routes);
    final List<FluentProvider<FluentStorable>> tables = FluentDbInternals.providersOf(p.dbName);
    if (runner == FluentSyncRunner.worker) {
      // A worker creates nothing: the tables come from the app's auto sync.
      final List<Map<String, Object?>> found = await p.bookkeeping(
        (ex) => ex.rawQuery(
          "SELECT COUNT(*) AS n FROM sqlite_master WHERE type = 'table' AND name IN ('$_ownerTable', '$_runsTable', '$_deferredTable', '$_liveTable', '$_outbox', '$_waits'${setup.keepAttempts > 0 ? ", '$_attemptsTable'" : ''})",
        ),
        write: false,
      );
      if (found.first['n'] != (setup.keepAttempts > 0 ? 7 : 6)) {
        throw FluentSchemaException('The sync tables of "${p.dbName}" do not exist yet; a background worker never creates them.', code: FluentErrorCode.migrationRefused, hint: 'Start FluentDb.autoSync in the app once.');
      }
      // No write without a need: the app may hold the file, and the run then gives way before it sends.
      if (await p.bookkeeping((ex) => FluentEarlyChanges.any(ex, captures.keys), write: false)) {
        await p.bookkeeping((ex) => FluentEarlyChanges.adopt(ex, captures, tables, remember: false), write: true);
      } else {
        for (final FluentProvider<FluentStorable> t in tables) {
          t.setEventCaptures(captures[t] ?? const []);
        }
      }
      return;
    }
    await p.bookkeeping((ex) async {
      await _FluentSyncEngineAccounts._ensureTables(ex);
      await FluentEarlyChanges.adopt(ex, captures, tables, remember: true);
    }, write: true);
  }

  /// The hook of a database opened at run time: an account database joins.
  Future<void> _onDbOpened(String dbName) => _joinDb(dbName);

  /// The hook of a database about to close: its routes leave (a running run ends first).
  Future<void> _onDbClosing(String dbName) => _leaveDb(dbName);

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
        (ex) => _FluentSyncEngineTriggers._rowsIn(ex, "UPDATE $_outbox SET status = 'discarded', last_attempt_at = ? WHERE tbl = ? AND kind = 'event' AND route = ? AND status IN ('pending', 'failed')", [FluentClock.millis, r.provider.tableName, r.route.name]),
        write: true,
      );
    }
    if (dropped > 0) FluentLog.debug('Signed-out account: $dropped entr${dropped == 1 ? 'y' : 'ies'} of afterSignOut.drop routes discarded', tag: 'sync:accounts');
    _schedule();
  }

  /// Whether [r] belongs to a retired account (signed out, draining: push only).
  static bool _retired(_Route r) => r.account != null && FluentDbInternals.isRetired(r.account!, space: FluentDbInternals.spaceOfDb(r.db));

  /// When this engine last held the claim on every database (its own clock).
  int _claimedAt = 0;

  /// This engine holds a claim on some database.
  bool _held = false;

  /// The databases of this worker the app took back (auto sync, a `syncWithServer` call, a sign-out): the worker sends
  /// nothing more from them; the ones not in this set stay its own. Never emptied: a worker lives for one run.
  final Set<String> _handedOver = {};

  /// A worker: when it last read the claim of each database (on [_uptime], which no clock change moves), and the
  /// databases it has begun to send for ([_lookForHandover]).
  final Map<String, Duration> _lookedAt = {};
  final Set<String> _busySeen = {};
  final Stopwatch _uptime = Stopwatch()..start();

  /// How often a worker reads the claims of the databases it does not send for at the moment: the app that wants one of
  /// them waits this long at most, on top of the call in flight.
  static const Duration _lookOthersEvery = Duration(milliseconds: 500);

  /// The last claim got nothing, only because `syncWithServer` calls or sign-outs of the app hold these databases (auto
  /// sync does not run): a worker goes on with the next account.
  bool _onlyManual = false;

  /// Whether this engine (the app's) holds a live claim on [db].
  bool _holds(String db) => _held && !_claimLost && !_stopped && _books.containsKey(db) && FluentClock.millis - _claimedAt < setup.leaseFor.inMilliseconds;

  /// Handed-over databases whose claim is still to be given back: a call of theirs is in flight.
  final Set<String> _toRelease = {};

  /// The database whose event entries are being sent now ([_renewLeases]).
  FluentProvider<FluentStorable>? _sending;

  /// How long a claim and a lease of this engine hold without a renewal, and how often they are renewed.
  Duration get _leaseFor => runner == FluentSyncRunner.worker && setup.leaseFor > _workerLeaseFor ? _workerLeaseFor : setup.leaseFor;
  Duration get _renewEvery => runner == FluentSyncRunner.worker && setup.leaseRenewEvery > _workerRenewEvery ? _workerRenewEvery : setup.leaseRenewEvery;

  /// How often the app took a database back from a worker, by name (this isolate): an answer the app asked for before that
  /// is older than what the worker may have stored ([_appHolds]).
  static final Map<String, int> _takenBack = {};
  static int _tookBack(String db) => _takenBack[db] = (_takenBack[db] ?? 0) + 1;

  /// Whether [db] stayed the app's (auto sync, a `syncWithServer` call) since [_takenBack] was [since].
  static Future<bool> _appHolds(DatabaseExecutor ex, String db, int since) async =>
      (_takenBack[db] ?? 0) == since && (await ex.rawQuery("SELECT 1 FROM $_ownerTable WHERE id = 1 AND kind = 'app'")).isNotEmpty;

  /// The last claim failed: another executor holds one.
  bool _claimLost = false;

  /// Whether [r] belongs to an account signed out with its data kept: opened with `account:` it joins (its changes are
  /// recorded), but nothing is sent or pulled until it is active again.
  static bool _silent(_Route r) => r.account != null && FluentDbInternals.isSignedOutKept(r.account!, space: FluentDbInternals.spaceOfDb(r.db));

  // ---------------------------------------------------------------------------------------------------------------
  // A run
  // ---------------------------------------------------------------------------------------------------------------

  /// Runs the routes once; a run asked for while one runs follows it (once).
  Future<FluentSyncRunReport> run({bool force = false, Set<String>? only, bool pull = false, Duration? budget}) {
    if (_resetting) return Future<FluentSyncRunReport>.value(FluentSyncRunReport(runner: runner, startedAt: FluentClock.now(), endedAt: FluentClock.now()));
    if (pull) {
      for (final _Route r in _routes) {
        r.pullWanted = true;
        if (force && (only == null || only.contains(r.route.name))) r.loadNow = true;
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
    final Future<FluentSyncRunReport> next = runZoned(() => _run(force: force, only: only, budget: budget), zoneValues: {_runZoneKey: this, FluentEngine.libraryCall: true}).whenComplete(() {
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
    _gaveWay = false;
    final DateTime started = FluentClock.now();
    final int? deadline = budget == null ? null : FluentClock.millis + budget.inMilliseconds;
    int sent = 0, failed = 0, dead = 0, pulled = 0;
    final List<String> errors = [];
    final Map<String, int> perRoute = {};
    FluentSyncSkip? skipped;
    int waiting = 0;
    bool retryLater = false;
    bool announced = false;
    int held = 0;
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
      waitingForUnmetered: held,
    );
    if (_stopped) {
      if (runner == FluentSyncRunner.worker) skipped = FluentSyncSkip.budget;
      return report();
    }
    await _publish(running: true);
    FluentClockTimer? renew;
    try {
      final FutureOr<bool> Function()? ready = setup.ready;
      if (ready != null && !await _orAbandoned(_FluentSyncEngineTriggers._safe(ready, false))) {
        skipped = FluentSyncSkip.notReady;
        return report();
      }
      if (!await _orAbandoned(_reachable(force: force))) {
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
        renew = FluentClockTimer(_renewEvery, () async {
          try {
            if (_done) return;
            await _claim();
            await _renewLeases();
          } catch (e, st) {
            FluentLog.report(e, stackTrace: st, tag: 'sync:claim');
          }
        }, tag: 'sync:lease');
      }
      if (runner == FluentSyncRunner.app) await _applyDeferredDeletes();
      // Announced only when there is something to do: changes waiting, or a pull that is due.
      final bool ruled = _routes.any(_FluentSyncEngineAccounts._ruled);
      if (ruled) await _askUnmetered();
      final ({int pending, int failed, int dead, int blocked, int unmetered}) before = await _quickCounts();
      waiting = before.pending;
      final int sendable = before.pending - before.unmetered;
      final List<_Route> routes = _ordered();
      bool loads = false;
      for (final _Route r in routes) {
        if (sendable > 0 || loads) break;
        loads = _afterOf(r) == null ? r.route is FluentStateRoute && (r.route as FluentStateRoute).pulls && r.pullWanted : await _loadDue(r, force: force);
      }
      if (sendable > 0 || loads) {
        announced = true;
        _callback('onSyncStarted', () => setup.onSyncStarted?.call(runner, sendable));
        _progressStart(sendable);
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
          unawaited(FluentDbInternals.registryOf(space).addDrainSent(r.account!, done.sent).catchError((Object e, StackTrace st) => FluentLog.report(e, stackTrace: st, tag: 'sync:accounts')));
        }
        if (done.error != null) {
          errors.add('${route.name}: ${done.error}');
          _lastError = done.error;
        }
        switch (done.failure) {
          case final _Failure failure:
            if (failure != _Failure.client && failure != _Failure.auth) retryLater = true;
            _paused(r, failure);
          case null:
            // Single failed entries keep their own backoff in the table: the route itself does not wait.
            r.failures = 0;
            r.retryAt = 0;
            r.lostConnection = false;
            if (force) r.needsAttention = false;
        }
      }

      bool skip(_Route r) => r.gone || _silent(r) || (_runDbs != null && !_runDbs!.contains(r.db)) || (r.route.afterSignOut == FluentAfterSignOut.drop && _retired(r)) || (only != null && !only.contains(r.route.name)) || (r.needsAttention && !force) || (!force && r.retryAt > FluentClock.millis);
      for (int i = 0; i < routes.length && !_stopped && !net.down;) {
        if (deadline != null && FluentClock.millis >= deadline) {
          if (sent == 0 && pulled == 0) skipped = FluentSyncSkip.budget;
          break;
        }
        final _Route r = routes[i];
        if (await _mustYield(r.db)) {
          if (runner == FluentSyncRunner.app) break; // a worker holds the claim now
          i++; // the app took this database back: the worker goes on with the others
          continue;
        }
        if (r.route is FluentStateRoute) {
          i++;
          if (skip(r)) continue;
          _progressRoute(r.route.name);
          final ({int sent, int failed, int dead, int pulled, _Failure? failure, String? error}) st = await _runState(r, r.route as FluentStateRoute<FluentStorable>, net, force: force, deadline: deadline);
          _progressDone(st.sent, st.failed, st.dead);
          apply(r, st);
          await _releaseHandedOver();
          if (_gaveWay) {
            skipped = FluentSyncSkip.appActive;
            break;
          }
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
        await _releaseHandedOver();
      }
      if (ruled) held = (await _quickCounts()).unmetered;
      return report();
    } on _Abandoned {
      return report(); // the system stopped the worker while it asked `ready` or the server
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
      if (!done.isEmpty) await FluentBusyWait.storing(() => _storeRun(done));
      if (runner == FluentSyncRunner.app) await _purge();
      await _publish(running: false);
      if (!_changed.isClosed) _changed.add(null);
      if (runner == FluentSyncRunner.app) FluentDbInternals.syncRunEnded(space: space); // pulls change no row of the status otherwise
      await _releaseInBackground();
    }
  }

  static bool _due(FluentWindow w, int count, int oldest, int newest, int now) =>
      count >= w.maxItems || (newest == 0 && oldest == 0) || now - newest >= w.quiet.inMilliseconds || now - oldest >= w.maxWait.inMilliseconds;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => unawaited(_lifecycle(state));

  /// Arms the next wake-up: the earliest window, backoff, retry or offline probe that is due.
  void _schedule({bool afterRun = false}) {
    if (_stopped || !_foreground || runner != FluentSyncRunner.app) return;
    int plannedAt = 0;
    unawaited(_nextDue(planned: (int p) => plannedAt = p).then((int? at) {
      FluentSyncEngine.beforeScheduleUse?.call();
      if (at == null || _stopped || !_foreground) return;
      final int now = FluentClock.millis;
      // Idle back-off only for what was due when it was looked at: an entry that became due while the look ran (the
      // clock moved on) never had its run, so it runs now instead of waiting out a pause nobody moves a test clock past.
      if (at <= plannedAt && afterRun && _idleRuns > 0) {
        final Duration wait = fluentRetryDelay(const Duration(seconds: 5), _idleRuns - 1);
        _wakeIn(wait < _maxPause ? wait : _maxPause);
      } else if (at <= now) {
        unawaited(run());
      } else {
        _wakeIn(Duration(milliseconds: at - now));
      }
    }).catchError((Object e, StackTrace st) {
      FluentLog.report(e, stackTrace: st, tag: 'sync:schedule');
    }));
  }

  /// Reports of worker runs: the ones of this start ([FluentRunRetention.untilSeen]) or all kept.
  Future<List<FluentSyncRunReport>> backgroundRuns() async {
    if (setup.keepRuns.duration == null) return _unseen;
    // Every database: a worker stores each run in the first database it synced (an account's with accounts).
    final List<FluentSyncRunReport> out = [];
    for (final FluentProvider<FluentStorable> book in _books.values) {
      final List<Map<String, Object?>> rows = await book.bookkeeping((ex) => ex.rawQuery("SELECT * FROM $_runsTable WHERE kind = 'worker' ORDER BY id"), write: false);
      out.addAll([for (final Map<String, Object?> r in rows) _FluentSyncEngineTriggers._reportOf(r)]);
    }
    return out..sort((a, b) => a.startedAt.compareTo(b.startedAt));
  }

  /// Entries of the routes, newest first.
  Future<List<FluentOutboxEntry<Object?>>> entries({String? route, FluentOutboxStatus? status, int limit = 200}) async {
    final List<FluentOutboxEntry<Object?>> out = [];
    for (final MapEntry<String, FluentProvider<FluentStorable>> db in _books.entries) {
      final List<_Route> routes = [for (final _Route r in _routes) if (r.db == db.key && (route == null || r.route.name == route)) r];
      if (routes.isEmpty) continue;
      final Set<String> tables = {for (final _Route r in routes) r.provider.tableName};
      final List<Map<String, Object?>> rows = await db.value.bookkeeping(
        (ex) => FluentOutboxCore.outboxRows(
          ex,
          "WHERE tbl IN (${List.filled(tables.length, '?').join(', ')}) AND status <> 'early'${status == null ? '' : ' AND status = ?'} ORDER BY id DESC LIMIT ?",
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

  /// Test seam: awaited inside every refresh of [watchEntries] right after the entries are read and before they are
  /// emitted (a test holds it and changes the outbox meanwhile, which must cause one more read); `null` in production.
  @visibleForTesting
  static Future<void> Function()? afterWatchRead;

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
          await afterWatchRead?.call();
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
    if (_routes.any(_FluentSyncEngineAccounts._ruled)) await _askUnmetered();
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
      final DateTime? loaded = route is FluentStateRoute && route.pulls ? (await r.provider.pullState()).loadedAt : null;
      for (final Map<String, Object?> x in rows) {
        attempts += (x['a'] as num?)?.toInt() ?? 0;
        if (x['last'] != null) last = math.max(last ?? 0, x['last']! as int);
        if (x['next'] != null) next = next == null ? x['next']! as int : math.min(next, x['next']! as int);
        if (x['avg'] != null) avg = (x['avg']! as num).toDouble();
        if (x['max'] != null) max = x['max']! as int;
      }
      final FluentPendingWindow? w = state ? await r.provider.pendingWindow() : null;
      final int waiting = w == null ? 0 : w.count + w.blocked;
      final int blocked = w?.blocked ?? await r.provider.bookkeeping((ex) => _FluentSyncEngineEvents._waitingForParent(ex, r.provider.tableName, route.name), write: false);
      out.add(
        FluentRouteStats(
          route: route.name,
          account: r.account == null ? null : FluentAccountIds.publicId(r.account!),
          total: by.values.fold(0, (s, v) => s + v),
          pending: state ? 0 : (by['pending'] ?? 0),
          sending: by['sending'] ?? 0,
          sent: by['sent'] ?? 0,
          failed: state ? 0 : (by['failed'] ?? 0),
          dead: w?.rejected ?? by['dead'] ?? 0,
          attempts: attempts,
          lastSentAt: last == null ? null : DateTime.fromMillisecondsSinceEpoch(last),
          nextAttemptAt: next == null ? (r.retryAt > 0 ? DateTime.fromMillisecondsSinceEpoch(r.retryAt) : null) : DateTime.fromMillisecondsSinceEpoch(next),
          averageWait: avg == null ? null : Duration(milliseconds: avg.round()),
          longestWait: max == null ? null : Duration(milliseconds: max),
          waitingRows: waiting,
          waitingForParent: blocked,
          lastPullAt: loaded ?? (r.lastPull == 0 ? null : DateTime.fromMillisecondsSinceEpoch(r.lastPull)),
          loads: r.loads,
          conflicts: r.conflicts,
          live: r.live,
          files: r.files,
          needsAttention: r.needsAttention,
          waitingForUnmetered: _unmetered == false && _FluentSyncEngineAccounts._ruled(r) ? (state ? waiting : (by['pending'] ?? 0) + (by['failed'] ?? 0)) : 0,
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
      await _FluentSyncEngineLoads._endLoads(_routes);
      for (final MapEntry<String, FluentProvider<FluentStorable>> db in _books.entries) {
        final List<String> tables = {for (final _Route r in _routes) if (r.db == db.key) r.provider.tableName}.toList();
        final String marks = List.filled(tables.length, '?').join(', ');
        await db.value.bookkeeping((ex) async {
          await ex.rawDelete('DELETE FROM $_outbox WHERE tbl IN ($marks)${keepPending ? " AND status IN ('sent', 'dead', 'discarded')" : ''}', tables);
          await ex.rawDelete('DELETE FROM $_deferredTable WHERE tbl IN ($marks)', tables);
          await ex.rawDelete('DELETE FROM $_liveTable WHERE tbl IN ($marks)', tables);
          await ex.rawDelete('DELETE FROM $_runsTable');
          await ex.rawDelete('DELETE FROM $_attemptsTable WHERE entry_id NOT IN (SELECT id FROM $_outbox)');
          await ex.rawDelete('DELETE FROM $_waits WHERE entry_id NOT IN (SELECT id FROM $_outbox)');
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
          ..lastPull = 0
          ..held = -1;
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

  Future<bool> retry(FluentOutboxEntry<Object?> entry) async {
    final FluentProvider<FluentStorable>? book = _bookOf(entry);
    if (book == null) return false;
    if (entry.kind == FluentOutboxKind.row) {
      final int rows = await _stateOf(entry)?.retryRejected(keys: [entry.rowKey]) ?? 0;
      _schedule();
      return rows > 0;
    }
    final int n = await book.bookkeeping((ex) => _FluentSyncEngineTriggers._rowsIn(ex, "UPDATE $_outbox SET status = 'pending', attempts = 0, next_attempt_at = NULL WHERE id = ? AND kind = 'event' AND status IN ('failed', 'dead')", [entry.id]), write: true);
    _schedule();
    return n > 0;
  }

  /// The syncable provider of a state [entry]: the one in its database.
  FluentSyncable<FluentStorable>? _stateOf(FluentOutboxEntry<Object?> entry) {
    final String? db = _bookOf(entry)?.dbName;
    for (final _Route r in _routes) {
      if (r.db == db && r.provider.tableName == entry.table) {
        if (r.provider case final FluentSyncable<FluentStorable> p) return p;
      }
    }
    return null;
  }

  Future<int> retryAll(String? route) async {
    int n = 0;
    for (final _Route r in _routes) {
      if (route != null && r.route.name != route) continue;
      if (r.route is! FluentEventRoute) {
        if (r.provider case final FluentSyncable<FluentStorable> p) n += await p.retryRejected();
        continue;
      }
      n += await r.provider.bookkeeping(
        (ex) => _FluentSyncEngineTriggers._rowsIn(ex, "UPDATE $_outbox SET status = 'pending', attempts = 0, next_attempt_at = NULL WHERE tbl = ? AND kind = 'event' AND route = ? AND status IN ('failed', 'dead')", [r.provider.tableName, r.route.name]),
        write: true,
      );
    }
    _schedule();
    return n;
  }

  Future<bool> discard(FluentOutboxEntry<Object?> entry) async {
    final FluentProvider<FluentStorable>? book = _bookOf(entry);
    if (book == null) return false;
    if (entry.kind == FluentOutboxKind.row) {
      final bool dropped = await _stateOf(entry)?.dropRejected(entry.rowKey) ?? false;
      if (!_changed.isClosed) _changed.add(null);
      return dropped;
    }
    final int n = await book.bookkeeping(
      (ex) => _FluentSyncEngineTriggers._rowsIn(ex, "UPDATE $_outbox SET status = 'discarded', last_attempt_at = ? WHERE id = ? AND kind = 'event' AND status IN ('pending', 'failed', 'dead')", [FluentClock.millis, entry.id]),
      write: true,
    );
    if (!_changed.isClosed) _changed.add(null);
    return n > 0;
  }

  // ---------------------------------------------------------------------------------------------------------------
  // Stop
  // ---------------------------------------------------------------------------------------------------------------

  Future<void> _onClose() => stop();

  /// Stops triggers and timers, waits for a running call, gives the claim back.
  Future<void> stop() async {
    if (_stopped) return;
    _stopped = true;
    final FluentSpaceHooks hooks = FluentDbInternals.hooksOf(space);
    hooks.beforeClose.remove(_onClose);
    hooks.afterOpenDatabase.remove(_onDbOpened);
    hooks.beforeCloseDatabase.remove(_onDbClosing);
    hooks.beforeRetire.remove(_onRetire);
    hooks.afterRetire.remove(_onRetired);
    _stopForegroundTimers();
    _endStableWait();
    _debounce?.cancel();
    await _changes?.cancel();
    await _reach?.cancel();
    _reach = null;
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
    await _FluentSyncEngineLoads._endLoads(_routes);
    _books.keys.forEach(_forgetRoutes);
    FluentOutboxCore.routedDbs.removeAll(_routedDbs);
    _routedDbs.clear();
    await _release();
    if (identical(_appOf(space), this)) FluentDbInternals.setSync(space, null);
    _connections.add(null);
    await _status.close();
    await _changed.close();
    await _progress?.close();
    _progress = null;
  }
}
