// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

// ignore_for_file: public_member_api_docs (internal: not exported)

import 'dart:async';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:ui' show CallbackHandle, IsolateNameServer, PluginUtilities;

// ignore: implementation_imports (one library in two packages)
import 'package:fluent_sqflite/src/internal.dart';
import 'package:flutter/foundation.dart';

import '../fluent_background_sync.dart' show FluentBackgroundBudget;
import 'fluent_background_list.dart';
import 'fluent_background_reports.dart';
import 'fluent_background_waker.dart';

/// Why the system (or the app) started a run.
enum BackgroundCause {
  /// The shared task: what is due, and what waits to be sent.
  due,

  /// Something else ran (a task of the app, `flush`): only what waits to be sent.
  unsent,

  /// `syncWhenOnline`: the app's sync, due or not, and everything else that is due.
  app,

  /// `runNow`: everything.
  all,
}

/// The times a run works with; tests make them short.
@immutable
class BackgroundTimes {
  const BackgroundTimes({
    this.usual = const Duration(minutes: 1),
    this.stall = const Duration(seconds: 15),
    this.probe = const Duration(seconds: 5),
    this.pauses = const [Duration(seconds: 1), Duration(seconds: 2), Duration(seconds: 4), Duration(seconds: 8)],
    this.grace = const Duration(seconds: 3),
    this.silence = const Duration(seconds: 5),
  });

  /// A run gets longer than this only while something is sent or received.
  final Duration usual;

  /// A sync without an answer for this long gives its place to the next one (its call goes on).
  final Duration stall;

  /// [stall] for a sync that did not work the last time.
  final Duration probe;

  /// Between the tries of one sync in a run; the last one repeats while there is progress.
  final List<Duration> pauses;

  /// How long an ended run waits for what still runs.
  final Duration grace;

  /// A run that does not answer for this long was killed; a shorter silence is an isolate that computes.
  final Duration silence;

  @visibleForTesting
  static BackgroundTimes current = const BackgroundTimes();
}

/// What one run did.
class BackgroundResult {
  /// The last report of the app's own sync; `null` when it did not run.
  FluentSyncRunReport? app;

  /// The app's sync was ended before it was done.
  bool appCut = false;

  /// A sync of a package asks for another try soon.
  bool retry = false;

  /// Something still waits to be sent, and the shared task is the one that waits for it.
  bool pendingLeft = false;

  /// Only changes that wait for an unmetered network are left (`sendUnmeteredOnly`).
  bool unmeteredLeft = false;

  /// What ran.
  final List<FluentWakeUpItem> items = [];
}

/// What a space has to do in this run.
class _Job {
  _Job(this.space, this.rank);

  final String space;
  final int rank;
  FluentSyncSetup Function()? setup;
  List<FluentGroup>? groups;
  BackgroundEntry? sync;
  bool syncNow = false;
  bool started = false;
  final List<(BackgroundEntry, FluentBackgroundFunction)> functions = [];
  FluentSyncRunReport? report;

  /// Its last sync was ended in the middle (no answer, no time).
  bool cut = false;

  Iterable<BackgroundEntry> get entries => [?(syncNow ? sync : null), for (final (BackgroundEntry, FluentBackgroundFunction) f in functions) f.$1];

  /// One of its entries took the process down the last time.
  bool get broke => entries.any((e) => e.died);

  FluentSpace get db => FluentDbInternals.spaceForTask(space);
}

/// The places for syncs that run at the same time: the lowest rank waiting gets the next free one.
class _Places {
  _Places(this._free);

  int _free;
  final List<(int, Completer<void>)> _waiting = [];

  int get waiting => _waiting.length;

  Future<void> take(int rank) {
    if (_free > 0) {
      _free--;
      return Future<void>.value();
    }
    final Completer<void> c = Completer<void>();
    final int at = _waiting.indexWhere((w) => w.$1 > rank);
    _waiting.insert(at < 0 ? _waiting.length : at, (rank, c));
    return c.future;
  }

  void give() {
    if (_waiting.isEmpty) {
      _free++;
    } else {
      _waiting.removeAt(0).$2.complete();
    }
  }
}

/// The turn of a run: one at a time in the process. The system may start several tasks at once (the shared one, a one-off
/// one, one tried again), each in an isolate of its own; they would do the same work twice. The next one waits, then
/// finds what is still to do.
class _Turn {
  _Turn._(this._port);

  /// Under this name the running one has its port.
  static const String _name = 'fluent_sqflite.run';

  /// Set in the zone of a run: a background function that calls `flush` must not wait for its own run.
  static const Object inside = #fluentBackgroundRun;

  static const Duration _askEvery = Duration(seconds: 1);

  final RawReceivePort _port;
  final Set<SendPort> _waiting = {};

  /// The turn, once no other run has it; `null` when that took until [mayWait] said no or [cancel] came.
  static Future<_Turn?> take(bool Function() mayWait, FluentCancelToken cancel) async {
    while (true) {
      final RawReceivePort port = RawReceivePort();
      final _Turn turn = _Turn._(port);
      port.handler = (Object? m) {
        if (m is! SendPort) return;
        turn._waiting.add(m);
        m.send(true);
      };
      if (IsolateNameServer.registerPortWithName(port.sendPort, _name)) return turn;
      port.close();
      final SendPort? other = IsolateNameServer.lookupPortByName(_name);
      if (other == null) continue; // it just ended
      final Completer<void> ended = Completer<void>();
      Completer<void> answered = Completer<void>();
      final RawReceivePort mine = RawReceivePort((Object? alive) {
        if (!answered.isCompleted) answered.complete();
        if (alive == false && !ended.isCompleted) ended.complete();
      });
      try {
        // Asked again and again: a run killed meanwhile leaves its name behind and never says that it ended.
        final Stopwatch silent = Stopwatch()..start();
        while (!ended.isCompleted) {
          if (!mayWait() || cancel.isCancelled) return null;
          answered = Completer<void>();
          other.send(mine.sendPort);
          final Duration wait = BackgroundTimes.current.silence < _askEvery ? BackgroundTimes.current.silence : _askEvery;
          await Future.any([ended.future, cancel.whenCancelled, Future<void>.delayed(wait)]);
          if (answered.isCompleted) {
            silent.reset();
          } else if (silent.elapsed >= BackgroundTimes.current.silence) {
            _forget(other);
            break;
          }
        }
      } finally {
        mine.close();
      }
    }
  }

  /// Takes the name away from [port] only: another run may have it by now.
  static void _forget(SendPort port) {
    if (IsolateNameServer.lookupPortByName(_name) == port) IsolateNameServer.removePortNameMapping(_name);
  }

  void end() {
    _forget(_port.sendPort);
    _port.close();
    for (final SendPort p in _waiting) {
      p.send(false);
    }
  }
}

/// One background run: every sync and function that is due, together in this isolate, each on its own (an error, a
/// server that does not answer or a slow one takes nothing from the others), within the time the system gives.
///
/// Per space: its sync first, then its functions one after another with its databases open, then once more its sync when
/// a function left something to send. Spaces run next to each other: at most [atOnce] syncs at a time; functions take no
/// place.
class BackgroundRun {
  BackgroundRun({required this.cause, required this.setup, required this.budget, required this.platform, required this.spent, this.cancel, this.order = const [], this.atOnce = 4});

  final BackgroundCause cause;

  /// The app's own setup, when its dispatcher passes one.
  final FluentSyncSetup Function()? setup;
  final FluentBackgroundBudget budget;
  final TargetPlatform platform;

  /// Runs since the system started the task.
  final Stopwatch spent;
  final FluentCancelToken? cancel;
  final List<String> order;
  final int atOnce;

  static const BackgroundList _list = BackgroundList();
  final BackgroundTimes _times = BackgroundTimes.current;
  final BackgroundResult _result = BackgroundResult();
  late final _Places _places = _Places(math.max(1, atOnce));

  late final Duration _hard = budget.of(platform);

  /// The last fifth of the time (at most 30 s) is for the calls already made.
  late final Duration _lastCall = _hard - _min(_hard ~/ 5, const Duration(seconds: 30));

  /// iOS gives about 30 s in all: no shorter usual time there.
  late final Duration _soft = platform == TargetPlatform.iOS ? _hard : _min(_from + _times.usual, _hard);

  /// When this run got its turn ([_Turn]).
  Duration _from = Duration.zero;

  static Duration _min(Duration a, Duration b) => a < b ? a : b;

  /// Ends every sync ([_endSyncs]).
  FluentCancelToken _syncsEnd = FluentCancelToken();

  /// Ends everything ([_endAll]).
  final FluentCancelToken _end = FluentCancelToken();

  Duration? _lastProgress;
  int _syncs = 0, _stalledProbes = 0, _functions = 0, _pausing = 0;

  bool get _progressing => _lastProgress != null && spent.elapsed - _lastProgress! < _times.stall;

  /// Whether a call may start now.
  bool get _mayStart => !_syncsEnd.isCancelled && spent.elapsed < _lastCall && (spent.elapsed < _soft || _progressing);

  void _endSyncs() => _syncsEnd.cancel();

  void _endAll() {
    _endSyncs();
    _end.cancel();
  }

  Future<BackgroundResult> run() async {
    if (Zone.current[_Turn.inside] == true) return _result; // called by a function of the running one, which sends what it leaves
    final _Turn? turn = await _Turn.take(() => spent.elapsed < _lastCall, cancel ?? FluentCancelToken());
    if (turn == null) return _result..pendingLeft = true;
    _from = spent.elapsed;
    try {
      return await runZoned(_run, zoneValues: {_Turn.inside: true});
    } finally {
      turn.end();
    }
  }

  Future<BackgroundResult> _run() async {
    final DateTime startedAt = FluentClock.now();
    final List<BackgroundEntry> entries = await BackgroundList.or(const [], _list.entries);
    final List<_Job> jobs = await _jobs(entries);
    if (jobs.any((j) => j.syncNow || j.functions.isNotEmpty)) {
      unawaited(cancel?.whenCancelled.then((_) => _endAll()));
      if (cancel?.isCancelled ?? false) _endAll();
      final Timer watch = Timer.periodic(_min(const Duration(milliseconds: 500), _times.probe ~/ 4), (_) => _look());
      final Future<void> Function({bool runEnds}) stopSignal = FluentBackgroundLink.forward();
      try {
        await Future.wait([for (final _Job j in jobs) if (!j.broke) _job(j)]);
        // What took the process down the last time goes last and alone: this time it takes nobody with it.
        for (final _Job j in jobs) {
          if (j.broke) await _job(j);
        }
      } finally {
        watch.cancel();
        await stopSignal(runEnds: true);
      }
      await BackgroundList.or(null, () => _list.addWakeUp(FluentWakeUp(startedAt: startedAt, endedAt: FluentClock.now(), items: _result.items)));
    } else {
      await FluentBackgroundLink.forward()(runEnds: true); // the task is used up all the same: the app sets the next one
    }
    await _lookForPending(jobs, entries);
    return _result;
  }

  /// Asked twice a second: is there a reason to go on?
  void _look() {
    if (spent.elapsed >= _hard) return _endAll();
    if (_syncsEnd.isCancelled) return;
    if (spent.elapsed >= _soft && !_progressing) return _endSyncs();
    // Only syncs that did not work the last time are left, and none of them gets an answer: this time is no better.
    if (_syncs > 0 && _syncs == _stalledProbes && _places.waiting == 0 && _pausing == 0 && _functions == 0) _endSyncs();
  }

  // ---------------------------------------------------------------------------------------------------------------
  // What to do
  // ---------------------------------------------------------------------------------------------------------------

  /// The spaces of the list in their order: the app, the ones the app named, then who waited longest.
  Future<List<_Job>> _jobs(List<BackgroundEntry> entries) async {
    final int now = FluentClock.millis;
    int waited(String space) => entries.where((e) => e.space == space).fold(1 << 62, (t, e) => math.min(t, e.lastEnd ?? 0));
    final List<String> spaces = {if (setup != null) '', for (final BackgroundEntry e in entries) e.space}.toList();
    int rank(String s) => s.isEmpty ? -1 : (order.contains(s) ? order.indexOf(s) : order.length);
    spaces.sort((a, b) {
      final int r = rank(a).compareTo(rank(b));
      return r != 0 ? r : waited(a).compareTo(waited(b));
    });
    final List<_Job> jobs = [];
    for (int i = 0; i < spaces.length; i++) {
      final _Job j = _Job(spaces[i], i);
      jobs.add(j);
      try {
        await _fill(j, [for (final BackgroundEntry e in entries) if (e.space == j.space) e], now);
      } catch (e, st) {
        FluentLog.report(e, stackTrace: st, tag: 'background:${j.space}'); // this space is left out, the others run
      }
    }
    return jobs;
  }

  /// Finds what is due in the space of [j].
  Future<void> _fill(_Job j, List<BackgroundEntry> entries, int now) async {
    bool rests(BackgroundEntry e) => cause != BackgroundCause.all && (e.pausedUntil ?? 0) > now;
    j.sync = entries.where((e) => e.isSync).firstOrNull;
    final BackgroundEntry? sync = j.sync;
    if (j.space.isEmpty && setup != null) {
      j.setup = setup;
    } else if (sync != null && sync.handle != null) {
      final Function? f = await _functionOf(sync);
      if (f is FluentSyncSetup Function()) j.setup = f;
    }
    if (cause != BackgroundCause.unsent) {
      for (final BackgroundEntry e in entries) {
        if (e.isSync || rests(e) || !(cause == BackgroundCause.all || e.isDue(now))) continue;
        final Function? f = await _functionOf(e);
        if (f is FluentBackgroundFunction) j.functions.add((e, f));
      }
    }
    // One that had to be stopped the last time goes last: it may take the rest of the run again.
    int late((BackgroundEntry, FluentBackgroundFunction) f) => f.$1.outcome == FluentBackgroundOutcome.stopped ? 1 : 0;
    j.functions.sort((a, b) => late(a) != late(b) ? late(a) - late(b) : a.$1.function.compareTo(b.$1.function));
    if (j.setup == null || (sync != null && rests(sync))) return;
    final bool app = j.space.isEmpty;
    j.syncNow = switch (cause) {
      BackgroundCause.all => true,
      BackgroundCause.app when app => true,
      BackgroundCause.unsent => await _unsent(j),
      // An app that never named a period is synced whenever it is woken.
      _ => (sync == null ? app : sync.isDue(now)) || await _unsent(j),
    };
  }

  /// The function [e] was registered with, or `null` when it cannot be started: the entry is left out, the others work.
  Future<Function?> _functionOf(BackgroundEntry e) async {
    if (e.broken) {
      FluentLog.issue(
        FluentIssueKind.configFallback,
        'The background ${e.isSync ? 'sync' : 'function "${e.function}"'} of ${e.space.isEmpty ? 'the app' : 'space "${e.space}"'} cannot be started: the isolate ended each time its function was looked up.',
        subject: 'background',
        tag: 'background:list',
        hint: "Pass a top-level function annotated @pragma('vm:entry-point').",
      );
      return null;
    }
    if (!e.found) await BackgroundList.or(null, () => _list.lookingUp(e));
    final Function? f = PluginUtilities.getCallbackFromHandle(CallbackHandle.fromRawHandle(e.handle!));
    if (f == null) {
      FluentLog.debug('A background function is gone (the app was updated and has not started since); left out', tag: 'background:list', context: {'space': e.space, 'function': e.function});
    }
    if (!e.found) await BackgroundList.or(null, () => _list.lookedUp(e, found: f != null));
    return f;
  }

  /// Whether the files of [j] hold something to send; when that cannot be told, the sync finds out.
  Future<bool> _unsent(_Job j) async {
    try {
      return await FluentDbInternals.hasUnsentFiles(j.groups ??= j.setup!().groups, space: j.db);
    } catch (e) {
      FluentLog.debug('The queue could not be read before the sync: ${FluentLog.redactError(e)}', tag: 'background:${j.space}');
      return true;
    }
  }

  // ---------------------------------------------------------------------------------------------------------------
  // The work
  // ---------------------------------------------------------------------------------------------------------------

  Future<void> _job(_Job j) async {
    if (j.syncNow) await _sync(j);
    if (j.functions.isEmpty || _end.isCancelled) return;
    _functions++;
    try {
      await _runFunctions(j);
    } finally {
      _functions--;
    }
    if (j.setup == null || _end.isCancelled || spent.elapsed >= _lastCall || !await _unsent(j)) return;
    // A long function outlives the usual time of the syncs: what it left still goes out now.
    if (_syncsEnd.isCancelled) _syncsEnd = FluentCancelToken();
    _lastProgress = spent.elapsed;
    await _sync(j);
  }

  Future<void> _runFunctions(_Job j) async {
    Future<void> Function()? close;
    try {
      if (j.setup != null) close = await FluentBackgroundLink.open(j.setup!, space: j.db);
    } catch (e, st) {
      final bool skipped = e is FluentException && e.code == FluentErrorCode.migrationRefused; // the app migrates first
      if (!skipped) FluentLog.report(e, stackTrace: st, tag: 'background:${j.space}');
      for (final (BackgroundEntry f, _) in j.functions) {
        await _ended(f, skipped ? FluentBackgroundOutcome.skipped : FluentBackgroundOutcome.failed, Duration.zero, skipped: skipped ? FluentSyncSkip.schemaOutdated : null);
      }
      return;
    }
    for (final (BackgroundEntry e, FluentBackgroundFunction f) in j.functions) {
      if (_end.isCancelled) break;
      await BackgroundList.or(null, () => _list.started(e));
      final Stopwatch took = Stopwatch()..start();
      FluentBackgroundOutcome outcome = FluentBackgroundOutcome.done;
      final Future<void> call = Future.sync(() => f(_end)).catchError((Object err, StackTrace st) {
        outcome = FluentBackgroundOutcome.failed;
        FluentLog.report(err, stackTrace: st, tag: 'background:${e.function}');
      });
      bool ended = false;
      await _orEnd(call.whenComplete(() => ended = true));
      await _ended(e, ended ? outcome : FluentBackgroundOutcome.stopped, took.elapsed);
    }
    if (close == null) return;
    // It waits for open transactions: one that hangs must not hold the end of the run.
    await _orEnd(close().catchError((Object e, StackTrace st) => FluentLog.report(e, stackTrace: st, tag: 'background:${j.space}')));
  }

  /// Waits for [work], once the run was ended for [BackgroundTimes.grace] at most.
  Future<void> _orEnd(Future<void> work) => Future.any([work, _end.whenCancelled.then((_) => Future<void>.delayed(_times.grace))]);

  /// The sync of [j], tried again after a pause while that may help and there is time.
  Future<void> _sync(_Job j) async {
    final Stopwatch took = Stopwatch()..start();
    final BackgroundEntry? entry = j.sync;
    final bool untilDone = entry?.untilDone ?? false;
    final Duration patience = entry?.failedLast ?? false ? _times.probe : _times.stall;
    int sent = 0, received = 0, tries = 0;
    FluentSyncRunReport? last;
    bool gaveWay = false;
    bool held = false;
    void giveUp() {
      if (held) _places.give();
      held = false;
    }

    while (true) {
      if (!held) {
        bool waits = true;
        await Future.any([_places.take(j.rank).then((_) => waits ? held = true : _places.give()), _syncsEnd.whenCancelled]);
        waits = false; // a place it gets after the end goes to the next one
        if (!held) break;
      }
      if (!_mayStart && _hard > Duration.zero) break;
      if (!j.started) {
        j.started = true;
        if (entry != null) await BackgroundList.or(null, () => _list.started(entry));
      }
      final FluentCancelToken stop = FluentCancelToken();
      unawaited(_syncsEnd.whenCancelled.then((_) => stop.cancel()));
      Timer? stall;
      bool stalled = false;
      void arm() {
        stall?.cancel();
        if (stalled) {
          stalled = false; // it answers after all: it goes on without a place, the others keep theirs
          if (patience == _times.probe) _stalledProbes--;
        }
        stall = Timer(patience, () {
          stalled = true;
          if (patience == _times.probe) _stalledProbes++;
          if (!untilDone) giveUp();
          if (j.functions.isNotEmpty) stop.cancel(); // the functions of the space wait for its databases
        });
      }

      final FluentWorkerWatch watch = FluentWorkerWatch(
        again: tries > 0,
        onMoved: (bool progress) {
          if (progress) _lastProgress = spent.elapsed;
          arm();
        },
      );
      _syncs++;
      arm();
      final Duration left = _lastCall - spent.elapsed;
      try {
        last = await FluentBackgroundLink.sync(j.setup!, budget: left.isNegative ? Duration.zero : left, cancel: stop, space: j.db, watch: watch);
      } finally {
        stall?.cancel();
        if (stalled && patience == _times.probe) _stalledProbes--;
        _syncs--;
      }
      j.cut = stop.isCancelled;
      gaveWay = watch.gaveWay;
      sent += last.sent;
      received += last.pulled;
      final bool moved = last.sent + last.pulled > 0;
      tries = moved ? 1 : tries + 1;
      if (!last.retryLater || last.skipped != null || watch.gaveWay || stop.isCancelled || (tries > _times.pauses.length && !untilDone)) break;
      final Duration pause = _times.pauses[math.min(tries, _times.pauses.length) - 1] * (0.75 + math.Random().nextDouble() / 2);
      final Duration asked = watch.retryAfter ?? Duration.zero;
      final Duration wait = asked > pause ? asked : pause;
      if (spent.elapsed + wait >= (_progressing || untilDone ? _lastCall : _min(_soft, _lastCall))) break;
      if (!untilDone) giveUp();
      _pausing++;
      final Completer<void> paused = Completer<void>();
      final Timer t = Timer(wait, paused.complete);
      await Future.any([paused.future, _syncsEnd.whenCancelled]);
      t.cancel();
      _pausing--;
      if (_syncsEnd.isCancelled) break;
    }
    giveUp();
    j.report = last ?? j.report;
    if (j.space.isEmpty) {
      _result.app = last ?? _result.app;
      _result.appCut = j.cut;
    } else if (last != null && (last.retryLater || j.cut)) {
      _result.retry = true;
    }
    if (last == null) return; // never got a place: it waited longest now, so it goes first the next time
    final FluentBackgroundOutcome outcome = last.skipped == FluentSyncSkip.budget || j.cut || (gaveWay && last.errors.isEmpty)
        ? FluentBackgroundOutcome.stopped
        : last.skipped != null
        ? FluentBackgroundOutcome.skipped
        : last.errors.isEmpty && !last.retryLater
        ? FluentBackgroundOutcome.done
        : FluentBackgroundOutcome.failed;
    await _ended(entry, outcome, took.elapsed, space: j.space, sent: sent, received: received, skipped: last.skipped);
  }

  Future<void> _ended(BackgroundEntry? e, FluentBackgroundOutcome outcome, Duration took, {String? space, int sent = 0, int received = 0, FluentSyncSkip? skipped}) async {
    _result.items.add(FluentWakeUpItem(space: space ?? e!.space, function: e == null || e.isSync ? null : e.function, took: took, outcome: outcome));
    if (e != null) await BackgroundList.or(null, () => _list.ended(e, outcome, sent: sent, received: received, skipped: skipped));
  }

  /// The last look at the queues, after the app was told that the run ends: whatever the app commits from now on makes
  /// it look itself. Only for the syncs that want to be woken for them, when the clock does not wake the app soon enough.
  Future<void> _lookForPending(List<_Job> jobs, List<BackgroundEntry> entries) async {
    if (BackgroundPlan(entries).pending == null) return;
    for (final _Job j in jobs) {
      if (j.sync?.wake != FluentWake.whenPending || j.setup == null) continue;
      // Ran without a wish to be tried again: what is left cannot be sent now (refused, no route for it).
      final FluentSyncRunReport? r = j.report;
      if (r != null && r.skipped == null && !r.retryLater && !j.cut) {
        if (r.waitingForUnmetered > 0) _result.unmeteredLeft = true;
        continue;
      }
      if (await _unsent(j)) {
        _result.pendingLeft = true;
        return;
      }
    }
  }
}

/// When [entries] want the app to be woken.
class BackgroundPlan {
  factory BackgroundPlan(List<BackgroundEntry> entries) {
    Duration? shortest(Iterable<BackgroundEntry> all) => all.isEmpty ? null : all.map((e) => e.every).reduce((a, b) => a < b ? a : b);
    bool waits(BackgroundEntry e) => e.isSync && e.wake == FluentWake.whenPending;
    final Duration? clock = shortest(entries.where((e) => !waits(e)));
    final Duration? pending = shortest(entries.where(waits));
    return BackgroundPlan._(clock, pending != null && clock != null && clock <= pending ? null : pending);
  }

  const BackgroundPlan._(this.clock, this.pending);

  /// The shortest period of those that go by the clock.
  final Duration? clock;

  /// How soon unsent changes of the [FluentWake.whenPending] syncs have to go; `null` when there are none, and when
  /// [clock] wakes the app often enough (each run sends what waits).
  final Duration? pending;
}

/// Sets the shared task for [entries]: by the clock with the shortest period, or none when nobody goes by the clock (the
/// task for unsent changes is set with the first one: [FluentBackgroundWaker.waitForPending]). The task of the same plan
/// is left alone while the system has it ([force]: set again). Returns whether every task was removed.
Future<bool> applyPlan(FluentBackgroundWaker waker, List<BackgroundEntry> entries, {bool force = false}) async {
  const BackgroundList list = BackgroundList();
  final FluentWakeRules rules = await BackgroundList.or(const FluentWakeRules(), list.rules);
  final BackgroundPlan p = BackgroundPlan(entries);
  final Duration? every = p.clock;
  final String plan = every != null ? 'repeat ${every.inMilliseconds} $rules' : (p.pending != null ? 'pending' : 'none');
  final String? before = await BackgroundList.or(null, () => list.setting('plan'));
  // Never planned here before: a task set by an older version stays until the app calls `schedule` or `cancel`.
  if (before == null && !force && every == null) {
    if (p.pending != null) await BackgroundList.or(null, () => list.set('plan', plan));
    return false;
  }
  final bool same = plan == before;
  bool removed = false;
  if (every != null) {
    if (force || !same || !await waker.isSet()) await waker.repeat(every, rules);
  } else if (!same || (force && p.pending == null)) {
    await waker.cancel(); // a task by the clock of an earlier plan
    removed = true;
  }
  if (!same) await BackgroundList.or(null, () => list.set('plan', plan));
  return removed;
}
