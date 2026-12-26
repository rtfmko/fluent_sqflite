// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:ui' show CallbackHandle, PluginUtilities;

import 'package:fluent_sqflite/fluent_sqflite.dart';
// ignore: implementation_imports (one library in two packages)
import 'package:fluent_sqflite/src/internal.dart' show FluentBackgroundLink, FluentDbInternals, FluentIssueKind, FluentLifecycleHooks, FluentLog;
import 'package:fluent_sqflite/sync.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:workmanager/workmanager.dart';

import 'background/fluent_background_list.dart';
import 'background/fluent_background_reports.dart';
import 'background/fluent_background_run.dart';
import 'background/fluent_background_waker.dart';
import 'secrets/fluent_key_provider.dart';
import 'secrets/fluent_secrets.dart';

/// How long one background run may take, per platform. The system stops a background task when its own limit is
/// reached (iOS gives an app refresh task about 30 s, Android WorkManager about 10 min); a run ends before that. The last
/// fifth of the time (at most 30 s) starts no new call.
///
/// On Android a run usually ends after a minute: it goes on up to its budget only while something is sent or received. A
/// run stopped by the system anyway loses nothing (the app, or the next run, sends what is left, with the same
/// idempotency keys).
@immutable
class FluentBackgroundBudget {
  /// A budget; the defaults stay below the limits of each system.
  const FluentBackgroundBudget({this.ios = const Duration(seconds: 25), this.android = const Duration(minutes: 5), this.other = const Duration(minutes: 1)});

  /// iOS (BGTaskScheduler app refresh: about 30 s).
  final Duration ios;

  /// Android (WorkManager: about 10 min).
  final Duration android;

  /// Any other platform.
  final Duration other;

  /// The budget for [platform].
  Duration of(TargetPlatform platform) => switch (platform) {
    TargetPlatform.iOS => ios,
    TargetPlatform.android => android,
    _ => other,
  };
}

/// The background entry point of an app that passes none to [FluentBackgroundSync.initialize]: runs every registered sync
/// and function.
@pragma('vm:entry-point')
void fluentBackgroundDispatcher() => FluentBackgroundSync.handleTasks(null);

/// Background sync and background functions of the app and of its packages, in one system task.
///
/// The system starts one task ([waker], by default through the `workmanager` plugin). Inside it runs everything that is
/// due: the app's sync, the syncs of packages with a `FluentSpace` of their own, and plain functions ([addFunction]). They
/// run together in one background isolate, each on its own: an error, a hanging call or a slow server of one takes
/// nothing from the others. A run opens the databases without schema changes, telemetry or clean-up, and only those with
/// something to do; it does nothing for a space the app is syncing right now.
///
/// * The app: [initialize], [schedule], and [handleTasks] in its dispatcher (or [register] and no dispatcher at all).
/// * A package: [register] with its space, nothing else. It never calls `initialize` of `workmanager`: the plugin keeps
///   one dispatcher per app, so the last call would win.
// ignore: avoid_classes_with_only_static_members (a namespace, like FluentDb)
abstract final class FluentBackgroundSync {
  /// The task name every scheduled run uses.
  static const String taskName = 'fluent_sqflite.sync';

  /// The unique name of the shared task by the clock. On iOS it is also the BGTaskScheduler identifier (list it in
  /// `BGTaskSchedulerPermittedIdentifiers` and register it in `AppDelegate`), and a periodic run reaches the dispatcher
  /// under this name, not [taskName].
  static const String periodicName = 'fluent_sqflite.sync.periodic';

  /// The unique name of the shared task while it only waits for unsent changes ([FluentWake.whenPending]; Android).
  static const String pendingName = 'fluent_sqflite.sync.pending';

  /// The unique name of the task that waits for an unmetered network, when nothing else is left to send (Android).
  static const String unmeteredName = 'fluent_sqflite.sync.unmetered';

  /// The unique name of the one-off task ([syncWhenOnline]).
  static const String onceName = 'fluent_sqflite.sync.once';

  /// The unique name of the task of [runNow].
  static const String nowName = 'fluent_sqflite.sync.now';

  /// The input data that marks a one-off run ([syncWhenOnline]) for [runTask]: it has the task name of the periodic one,
  /// but nothing starts it again after a skipped run. Tasks scheduled by an older version have no mark.
  @visibleForTesting
  static const String onceMark = 'fluent_sqflite.once';

  /// The input data that says why a task was started: `pending` ([pendingName]), `unmetered` ([unmeteredName]) or `now`
  /// ([nowName]).
  @internal
  static const String kindMark = 'fluent_sqflite.kind';

  /// What wakes the app. Set another one in `main`, before [initialize] and the first [register].
  static FluentBackgroundWaker waker = const FluentWorkmanagerWaker();

  static const BackgroundList _list = BackgroundList();
  static final _AppSide _app = _AppSide();

  /// Prepares the shared task (in `main`, before scheduling). [callbackDispatcher] is a top-level function annotated
  /// `@pragma('vm:entry-point')` that calls [handleTasks]; without one the package's own runs everything registered.
  static Future<void> initialize([void Function() callbackDispatcher = fluentBackgroundDispatcher]) async {
    await waker.initialize(callbackDispatcher);
    await _app.start();
  }

  /// The app's part of the schedule: its own sync about every [every] (Android: at least 15 min; iOS: when the system
  /// decides), and the conditions of the shared task, also for the packages: only with a network ([requiresNetwork]), with
  /// [unmeteredOnly] only on Wi-Fi / an unmetered network (Android; iOS cannot tell and runs on any network), and with
  /// [requiresBatteryNotLow] not on a low battery. Calling it again updates the schedule.
  ///
  /// The task runs as often as the most frequent sync or function asks; each runs when its own time has come. The app's
  /// setup is the one of [handleTasks], or of [register].
  static Future<void> schedule({Duration every = const Duration(minutes: 15), bool requiresNetwork = true, bool unmeteredOnly = false, bool requiresBatteryNotLow = false}) async {
    final FluentWakeRules rules = FluentWakeRules(requiresNetwork: requiresNetwork, unmeteredOnly: unmeteredOnly, requiresBatteryNotLow: requiresBatteryNotLow);
    final bool stored = await _stored(() => _list.setRules(rules)) && await _stored(() => _list.put(space: '', every: every));
    await _app.start(force: true, stored: stored, unread: () => waker.repeat(every, rules));
  }

  /// Adds the sync of [space] to the shared task (at every start of the app: it updates the entry). [setup] is the
  /// top-level function the space gives `autoSync`, annotated `@pragma('vm:entry-point')`: the background isolate calls it
  /// by its name.
  ///
  /// [every]: how often it wants to run. [wake]: whether it wakes the app by the clock or only while it has unsent
  /// changes ([FluentWake.whenPending]: the system knows of them before the first one is committed, so the app may be
  /// closed right after). [untilDone]: while it has something to send and there is time, it keeps its place among the syncs
  /// that run at the same time; the others are not held up.
  ///
  /// Nothing wakes the app before the app called [initialize].
  ///
  /// ```dart
  /// // In a package, next to its space:
  /// await FluentBackgroundSync.register(analyticsSetup, space: db, wake: FluentWake.whenPending);
  /// ```
  static Future<void> register(
    FluentSyncSetup Function() setup, {
    required FluentSpace space,
    Duration every = const Duration(minutes: 15),
    FluentWake wake = FluentWake.always,
    bool untilDone = false,
  }) async {
    final int handle = _handleOf(setup, 'The sync setup');
    _app.setups[space.name] = setup;
    if (await _stored(() => _list.put(space: space.name, handle: handle, every: every, wake: wake, untilDone: untilDone))) await _app.changed();
  }

  /// Adds a background function called [name] (at every start of the app): [function] runs about every [every], also while
  /// the app is open. The databases of [space] are open in it when the space registered a sync ([register]; for the app
  /// also the setup of [handleTasks]): `FluentDb.save` works, and what it leaves to send is sent in the same wake-up.
  ///
  /// It has no time limit of its own; when the system ends the run its token is cancelled, and it has about 3 seconds. One
  /// that had to be stopped goes last the next time; from the second time in a row it rests for 30 minutes, doubling.
  /// Like the setup it is a top-level function annotated `@pragma('vm:entry-point')`.
  static Future<void> addFunction(String name, FluentBackgroundFunction function, {required FluentSpace space, required Duration every}) async {
    if (name.isEmpty) throw FluentArgumentException('name', 'it is empty', hint: "Name the function, e.g. 'refresh_prices'.");
    final int handle = _handleOf(function, 'The background function "$name"');
    if (await _stored(() => _list.put(space: space.name, function: name, handle: handle, every: every))) await _app.changed();
  }

  /// Whether the change [f] of the list was written. When not (a full disk), what the system has stays as it is.
  static Future<bool> _stored(Future<void> Function() f) => BackgroundList.or(false, () async {
    await f();
    return true;
  });

  /// Takes the sync of [space] off the shared task, or its function [function].
  static Future<void> remove({required FluentSpace space, String? function}) async {
    if (function == null) _app.setups.remove(space.name);
    await BackgroundList.or(null, () => _list.remove(space.name, function: function ?? ''));
    await _app.changed();
  }

  static int _handleOf(Function f, String what) {
    final CallbackHandle? handle = PluginUtilities.getCallbackHandle(f);
    if (handle != null) return handle.toRawHandle();
    throw FluentLog.raise(
      FluentConfigException(
        '$what cannot be started in the background: it is a closure or an instance method.',
        hint: "Pass a top-level function annotated @pragma('vm:entry-point').",
      ),
      tag: 'background:register',
    );
  }

  /// One background sync of the app as soon as the device has a network (with [unmeteredOnly]: Wi-Fi / unmetered,
  /// Android), after [delay]. A second call before it ran replaces it.
  ///
  /// Android tries a run again (after 30 s, then doubling) when it failed or could not sync: the app was syncing, the
  /// server could not be reached. iOS has no such retry: there the app's auto sync and the periodic task ([schedule])
  /// send what is left.
  static Future<void> syncWhenOnline({Duration delay = Duration.zero, bool unmeteredOnly = false}) => Workmanager().registerOneOffTask(
    onceName,
    taskName,
    inputData: const {onceMark: true},
    initialDelay: delay,
    constraints: Constraints(networkType: networkType(requiresNetwork: true, unmeteredOnly: unmeteredOnly)),
    existingWorkPolicy: ExistingWorkPolicy.replace,
  );

  static const MethodChannel _network = MethodChannel('fluent_sqflite_background/network');

  /// Whether the network costs nothing now, for `FluentSyncSetup(unmetered:)`: on Android a network the system does not
  /// call metered (`ACCESS_NETWORK_STATE`, granted by itself), on iOS one that is not expensive (cellular, a personal
  /// hotspot) and not in Low Data Mode. Without a network `false`. `true` on the desktop and the web, where it is not
  /// asked. `false` when the system cannot be asked (a warning in the log).
  ///
  /// ```dart
  /// FluentSyncSetup syncSetup() => FluentSyncSetup(..., unmetered: FluentBackgroundSync.isUnmetered);
  /// ```
  static Future<bool> isUnmetered() async {
    if (defaultTargetPlatform != TargetPlatform.android && defaultTargetPlatform != TargetPlatform.iOS) return true;
    try {
      return await _network.invokeMethod<bool>('unmetered') ?? false;
    } catch (e, st) {
      FluentLog.report(e, stackTrace: st, tag: 'background:network');
      return false;
    }
  }

  /// The network the tasks wait for (also for tests).
  static NetworkType networkType({required bool requiresNetwork, required bool unmeteredOnly}) =>
      !requiresNetwork ? NetworkType.notRequired : (unmeteredOnly ? NetworkType.unmetered : NetworkType.connected);

  /// Stops the app's own background sync and functions, and a waiting [syncWhenOnline]. The shared task goes on for the
  /// packages that registered, and ends when nobody needs it. [all] stops those too, until they register again.
  static Future<void> cancel({bool all = false}) async {
    if (all) {
      _app.setups.clear();
    } else {
      _app.setups.remove('');
    }
    await BackgroundList.or(null, () => _list.remove(all ? null : ''));
    await BackgroundList.or(null, () => _list.set(BackgroundList.heldKey, '0')); // its task goes too
    await Workmanager().cancelByUniqueName(onceName);
    await _app.start(force: true, unread: waker.cancel);
  }

  /// In the callback dispatcher: runs the shared task. [setup] is the app's own sync (the same top-level function it gives
  /// `FluentDb.autoSync`); `null` when the app registered it ([register]) or has none. Tasks of other names go to
  /// [otherTasks] (your own background work); without it they succeed doing nothing. What such a task left to send goes out
  /// right after it.
  ///
  /// Only the app decides these: [budget], the time of a run; [order], names of spaces that go before the others (the app is
  /// always first, the rest in the order they waited); [atOnce], how many syncs run at the same time.
  ///
  /// `FluentSecrets` in the task use [keyProvider] (the same one the app passes to `FluentSecrets.open`; default the
  /// platform's) and [secretsDirectory] (desktop only): the store is opened when the first secret is read, never makes
  /// a key, and is closed when the run ends.
  ///
  /// ```dart
  /// @pragma('vm:entry-point')
  /// void callbackDispatcher() => FluentBackgroundSync.handleTasks(syncSetup);
  /// ```
  ///
  /// When Android stops the task (its constraints no longer hold, its time is over), the run ends within about
  /// 3 seconds: no new call starts, unanswered entries go back to the queue and the databases are closed before the
  /// task answers. [otherTasks] are not told.
  static void handleTasks(
    FluentSyncSetup Function()? setup, {
    FluentBackgroundBudget budget = const FluentBackgroundBudget(),
    List<String> order = const [],
    int atOnce = 4,
    Future<bool> Function(String task, Map<String, dynamic>? inputData)? otherTasks,
    FluentKeyProvider? keyProvider,
    String? secretsDirectory,
  }) {
    final FluentTaskStops stops = FluentTaskStops();
    Workmanager().executeTask(
      (String task, Map<String, dynamic>? inputData) => stops.run(
        (cancel) => runTask(
          task,
          inputData,
          setup,
          budget: budget,
          order: order,
          atOnce: atOnce,
          otherTasks: otherTasks,
          keyProvider: keyProvider,
          secretsDirectory: secretsDirectory,
          cancel: cancel,
        ),
      ),
      onTaskStopped: (String task, StopReason reason) => stops.stop(),
    );
  }

  /// One task: the work of [handleTasks], for a dispatcher of your own (also for tests). Returns whether it succeeded:
  /// `false` only for errors a later try may fix (Android then retries with its backoff), while something still waits to be
  /// sent and only that woke the app ([FluentWake.whenPending]), and for a one-off run ([syncWhenOnline]) skipped because
  /// the app was syncing, the server could not be reached or the time was over, or ended early because the app took a
  /// database back. A skipped periodic run is a success (the next one syncs), as is any run only the app can help (a
  /// schema it has not migrated yet, `ready` says no). [cancel] stops the run (see `FluentDb.runSync`).
  ///
  /// A store the app opened in this isolate (iOS runs one-off tasks there) is used as it is and stays open;
  /// [keyProvider] and [secretsDirectory] are for a task in an isolate of its own.
  static Future<bool> runTask(
    String task,
    Map<String, dynamic>? inputData,
    FluentSyncSetup Function()? setup, {
    FluentBackgroundBudget budget = const FluentBackgroundBudget(),
    List<String> order = const [],
    int atOnce = 4,
    Future<bool> Function(String task, Map<String, dynamic>? inputData)? otherTasks,
    TargetPlatform? platform,
    FluentKeyProvider? keyProvider,
    String? secretsDirectory,
    FluentCancelToken? cancel,
  }) {
    final Stopwatch spent = Stopwatch()..start(); // the system counts the time before the sync too
    Future<BackgroundResult> run(BackgroundCause cause) =>
        BackgroundRun(cause: cause, setup: setup, budget: budget, platform: platform ?? defaultTargetPlatform, spent: spent, cancel: cancel, order: order, atOnce: atOnce).run();
    return _asTask(keyProvider: keyProvider, secretsDirectory: secretsDirectory, () async {
      // iOS: a periodic run arrives under its BGTask identifier (the unique name), a background fetch as iOSPerformFetch.
      if (task != taskName && task != periodicName && task != Workmanager.iOSBackgroundTask) {
        if (otherTasks == null) return true;
        try {
          return await otherTasks(task, inputData);
        } finally {
          await run(BackgroundCause.unsent);
        }
      }
      final bool once = inputData?[onceMark] == true;
      final Object? kind = inputData?[kindMark];
      final BackgroundResult result = await run(once ? BackgroundCause.app : (kind == 'now' ? BackgroundCause.all : BackgroundCause.due));
      if (kind == 'now') return true;
      await _pendingDone(result);
      final FluentSyncRunReport? app = result.app;
      if (once && (app == null || result.appCut || app.retryLater || const {FluentSyncSkip.offline, FluentSyncSkip.appActive, FluentSyncSkip.budget}.contains(app.skipped))) return false;
      // A task the system stopped is started again by it, whatever it answers.
      final bool stopped = cancel?.isCancelled ?? false;
      if (!stopped && (result.retry || result.appCut || (kind == 'pending' && result.pendingLeft) || (kind == 'unmetered' && (result.pendingLeft || result.unmeteredLeft)))) return false;
      // A permanent error (sign-in needed, entries refused) fails the same way on every retry: the task succeeds, the
      // app shows it (FluentAutoSync.status), and the next periodic run or the app tries again.
      return app == null || app.errors.isEmpty || !app.retryLater;
    });
  }

  /// Runs what is due now, for an app woken by something else than [waker] (a push message, a task of another plugin):
  /// call it in that background isolate, with the arguments of [handleTasks]. Returns `false` when something is left that
  /// another wake-up soon could send.
  static Future<bool> flush({
    FluentSyncSetup Function()? setup,
    FluentBackgroundBudget budget = const FluentBackgroundBudget(),
    List<String> order = const [],
    int atOnce = 4,
    FluentKeyProvider? keyProvider,
    String? secretsDirectory,
    FluentCancelToken? cancel,
  }) {
    final Stopwatch spent = Stopwatch()..start();
    return _asTask(keyProvider: keyProvider, secretsDirectory: secretsDirectory, () async {
      final BackgroundResult result = await BackgroundRun(
        cause: BackgroundCause.due,
        setup: setup,
        budget: budget,
        platform: defaultTargetPlatform,
        spent: spent,
        cancel: cancel,
        order: order,
        atOnce: atOnce,
      ).run();
      await _pendingDone(result);
      return !result.retry && !result.appCut && !result.pendingLeft && !(result.app?.retryLater ?? false);
    });
  }

  /// The last action of a run: where the system keeps one task for everything (iOS), it stops waiting for unsent changes
  /// once there are none. The app sets it again with its next unsent change; when it is open it was told that the run ends.
  ///
  /// Only changes for an unmetered network left: Android gets a task that waits for one; a system with one task (iOS)
  /// keeps it, and each run looks at the network itself.
  static Future<void> _pendingDone(BackgroundResult result) async {
    // For the app, which looks at the queues after a run: what only waits for an unmetered network needs no new task.
    await BackgroundList.or(null, () => _list.set(BackgroundList.heldKey, !result.pendingLeft && result.unmeteredLeft ? '1' : '0'));
    if (result.pendingLeft || (waker.pendingEndsItself && !result.unmeteredLeft)) return;
    final BackgroundPlan plan = BackgroundPlan(await BackgroundList.or(const [], _list.entries));
    final Duration? pending = plan.pending;
    if (pending == null) return;
    try {
      if (result.unmeteredLeft) {
        if (waker.pendingEndsItself) {
          final FluentWakeRules rules = await BackgroundList.or(const FluentWakeRules(), _list.rules);
          await waker.waitForPending(pending, FluentWakeRules(unmeteredOnly: true, requiresBatteryNotLow: rules.requiresBatteryNotLow));
        }
        return;
      }
      final Duration? clock = plan.clock;
      await (clock == null ? waker.cancel() : waker.repeat(clock, await BackgroundList.or(const FluentWakeRules(), _list.rules)));
    } catch (e, st) {
      FluentLog.report(e, stackTrace: st, tag: 'background:waker');
    }
  }

  /// Runs [f] as a background task: with the secrets of a task, and never taking the app's place for signals.
  static Future<R> _asTask<R>(Future<R> Function() f, {FluentKeyProvider? keyProvider, String? secretsDirectory}) async {
    final bool before = FluentBackgroundLink.inTask;
    FluentBackgroundLink.inTask = true;
    try {
      return await secretsForTask(keyProvider: keyProvider, directory: secretsDirectory, f);
    } finally {
      FluentBackgroundLink.inTask = before;
      if (!before && FluentDb.isOpen()) FluentBackgroundLink.listen(); // iOS: the app opened its databases during the task
    }
  }

  /// The state of the background sync of [space], or of its [function]; `null` when it is not registered. A space sees
  /// itself only; [wakeUps] is the summary for all.
  static Future<FluentBackgroundStatus?> status({required FluentSpace space, String? function}) async =>
      (await _list.entries()).where((e) => e.space == space.name && e.function == (function ?? '')).firstOrNull?.status;

  /// The last wake-ups that did something, newest first (at most 20): who ran, how long, how it ended.
  static Future<List<FluentWakeUp>> wakeUps() => _list.wakeUps();

  /// Starts a background run of everything registered now, due or not: to try it while developing, without waiting for the
  /// system. Android runs it like any other task, in an isolate of its own. On iOS it runs while the app is open, so an
  /// auto sync that is running keeps its databases to itself; functions run. See the result in [wakeUps]. In a release build
  /// it does nothing (an `ignoredCall` issue).
  static Future<void> runNow() async {
    if (kReleaseMode) {
      FluentLog.issue(
        FluentIssueKind.ignoredCall,
        'FluentBackgroundSync.runNow() does nothing in a release build.',
        subject: 'runNow',
        tag: 'background',
        hint: 'It is for trying background work while developing. In the app use FluentAutoSync.syncNow().',
      );
      return;
    }
    await waker.now();
  }

  /// Forgets the app's part of this isolate (tests).
  @visibleForTesting
  static void resetForTests() {
    _app.reset();
    waker = const FluentWorkmanagerWaker();
  }
}

/// The app's part: keeps the system's task in step with the list, and sets the one that waits for unsent changes before
/// the first of them is committed.
class _AppSide {
  /// The setups registered in this run, by space.
  final Map<String, FluentSyncSetup Function()> setups = {};

  bool _ready = false;

  /// The system has the task that waits for unsent changes, as far as this run knows.
  bool _armed = false;
  Future<void> _tail = Future<void>.value();
  Timer? _again;

  /// A run says that it ends, then looks at the queues a last time and answers the system. After this long it did.
  static const Duration _runIsOver = Duration(seconds: 3);

  void reset() {
    _again?.cancel();
    _ready = _armed = false;
    setups.clear();
    FluentLifecycleHooks.beforeUnsent = null;
    FluentBackgroundLink.onRunEnds = null;
  }

  /// The mechanism is ready: from now on [changed] tells it.
  ///
  /// [unread] runs instead when the list cannot be read, or was not [stored]: an unreadable list is not an empty one, so
  /// without it the system's task stays as it is.
  Future<void> start({bool force = false, bool stored = true, Future<void> Function()? unread}) {
    _ready = true;
    FluentBackgroundLink.onRunEnds = _runEnds;
    return _apply(force: force, stored: stored, unread: unread);
  }

  /// The list changed.
  Future<void> changed() => _ready ? _apply() : Future<void>.value();

  Future<void> _apply({bool force = false, bool stored = true, Future<void> Function()? unread}) {
    final Future<void> next = _tail.then((_) async {
      final List<BackgroundEntry>? entries = stored ? await BackgroundList.or(null, const BackgroundList().entries) : null;
      if (entries == null) return unread?.call();
      if (await applyPlan(FluentBackgroundSync.waker, entries, force: force)) _armed = false;
      await _watch(entries);
    });
    _tail = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  /// When unsent changes wake the app: sets the task now if some wait already, else with the first one.
  Future<void> _watch(List<BackgroundEntry> entries) async {
    final BackgroundPlan plan = BackgroundPlan(entries);
    final Duration? pending = plan.pending;
    if (pending == null) {
      _armed = false;
      FluentLifecycleHooks.beforeUnsent = null;
      return;
    }
    if (_armed) return;
    final Set<String> spaces = {for (final BackgroundEntry e in entries) if (e.isSync && e.wake == FluentWake.whenPending) e.space};
    final bool clockToo = plan.clock != null;
    FluentLifecycleHooks.beforeUnsent = (String dbName) async {
      if (spaces.contains(FluentDbInternals.spaceOfDb(dbName).name)) await _arm(pending, clockToo: clockToo);
    };
    // The last run left only changes for an unmetered network, and their task is set: looking at the files would set the
    // usual task for them, run after run. A new write still sets it (the hook above).
    if (FluentBackgroundSync.waker.pendingEndsItself && await BackgroundList.or(null, () => const BackgroundList().setting(BackgroundList.heldKey)) == '1') return;
    for (final String space in spaces) {
      final FluentSyncSetup Function()? setup = setups[space];
      if (setup == null) continue;
      try {
        if (await FluentDbInternals.hasUnsentFiles(setup().groups, space: FluentDbInternals.spaceForTask(space))) return await _arm(pending, clockToo: clockToo);
      } catch (e, st) {
        FluentLog.report(e, stackTrace: st, tag: 'background:$space');
      }
    }
  }

  /// Sets the task. Called inside a write's transaction: it never fails it, and holds it 2 s at most.
  /// With [clockToo] there is a rarer task by the clock: where the system keeps only one task (iOS), that one is set sooner.
  Future<void> _arm(Duration after, {required bool clockToo}) async {
    if (_armed) return;
    _armed = true;
    FluentLifecycleHooks.beforeUnsent = null;
    try {
      final FluentBackgroundWaker waker = FluentBackgroundSync.waker;
      await Future.sync(() async {
        final FluentWakeRules rules = await BackgroundList.or(const FluentWakeRules(), const BackgroundList().rules);
        await (clockToo && !waker.pendingEndsItself ? waker.repeat(after, rules) : waker.waitForPending(after, rules));
      }).timeout(const Duration(seconds: 2));
    } catch (e, st) {
      FluentLog.report(e, stackTrace: st, tag: 'background:waker');
      _armed = false;
      _later(); // the next look sets it
    }
  }

  void _runEnds() {
    _armed = false;
    _later();
  }

  void _later() {
    _again?.cancel();
    _again = Timer(_runIsOver, () => unawaited(_apply().catchError((Object e, StackTrace st) => FluentLog.report(e, stackTrace: st, tag: 'background:waker'))));
  }
}

/// The task running now and how the system stops it: the plugin destroys the engine once the stop handler answers, so
/// the handler waits until the task has ended.
@visibleForTesting
class FluentTaskStops {
  FluentCancelToken? _cancel;
  Future<void>? _running;

  /// Runs [task] with the token [stop] cancels.
  Future<bool> run(Future<bool> Function(FluentCancelToken cancel) task) {
    final FluentCancelToken cancel = _cancel = FluentCancelToken();
    final Future<bool> running = task(cancel);
    _running = running.then<void>((_) {}, onError: (Object _) {}); // the task reports its own errors
    return running;
  }

  /// Stops the running task and completes once it has ended (at once without one).
  Future<void> stop() async {
    _cancel?.cancel();
    await _running;
  }
}
