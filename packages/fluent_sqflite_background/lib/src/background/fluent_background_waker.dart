// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:workmanager/workmanager.dart';

import '../fluent_background_sync.dart' show FluentBackgroundSync;

/// When the system may start the shared background task: one set of conditions for the whole app, chosen by the app
/// (`FluentBackgroundSync.schedule`).
@immutable
class FluentWakeRules {
  /// Conditions; the default is any network.
  const FluentWakeRules({this.requiresNetwork = true, this.unmeteredOnly = false, this.requiresBatteryNotLow = false});

  /// Only with a network.
  final bool requiresNetwork;

  /// Only on Wi-Fi / an unmetered network (Android; iOS cannot tell).
  final bool unmeteredOnly;

  /// Not on a low battery.
  final bool requiresBatteryNotLow;

  @override
  bool operator ==(Object other) =>
      other is FluentWakeRules && other.requiresNetwork == requiresNetwork && other.unmeteredOnly == unmeteredOnly && other.requiresBatteryNotLow == requiresBatteryNotLow;

  @override
  int get hashCode => Object.hash(requiresNetwork, unmeteredOnly, requiresBatteryNotLow);

  @override
  String toString() => 'network: $requiresNetwork, unmetered: $unmeteredOnly, battery: $requiresBatteryNotLow';
}

/// What starts the app's one background task. The default uses the `workmanager` plugin; an app with a mechanism of its
/// own sets `FluentBackgroundSync.waker` before `initialize`, and calls `FluentBackgroundSync.flush` when it is woken.
///
/// [repeat] and [waitForPending] may both be set: the first by the clock, the second for changes that cannot wait for it. A
/// system that keeps only one task says so with [pendingEndsItself] `false`; it is asked for one of them at a time.
abstract interface class FluentBackgroundWaker {
  /// Prepares the mechanism; [dispatcher] is the top-level function the system starts in a background isolate.
  Future<void> initialize(void Function() dispatcher);

  /// Wakes the app about every [every] until [cancel].
  Future<void> repeat(Duration every, FluentWakeRules rules);

  /// Wakes the app once, [after] from now at the earliest, and again later while a run says it did not send
  /// everything. One that waits already stays as it is. Completes once the system has it: the first unsent change is
  /// committed after that.
  ///
  /// With [FluentWakeRules.unmeteredOnly] it may be a second task next to the first: a run asks for it when only changes
  /// of routes with `sendUnmeteredOnly` are left.
  Future<void> waitForPending(Duration after, FluentWakeRules rules);

  /// Whether the task of [waitForPending] is one of its own that ends with a successful run. When not, a run that leaves
  /// nothing unsent calls [cancel] as its last action, or [repeat] when others go by the clock; a [repeat] with a shorter
  /// period then stands for [waitForPending].
  bool get pendingEndsItself;

  /// Wakes the app as soon as possible, once (`FluentBackgroundSync.runNow`).
  Future<void> now();

  /// Whether the task of [repeat] is set in the system.
  Future<bool> isSet();

  /// Removes every task. On Android that stops a run in progress.
  Future<void> cancel();
}

/// [FluentBackgroundWaker] through `workmanager`: WorkManager on Android, BGTaskScheduler (app refresh) on iOS.
class FluentWorkmanagerWaker implements FluentBackgroundWaker {
  /// The default waker.
  const FluentWorkmanagerWaker();

  static bool get _ios => defaultTargetPlatform == TargetPlatform.iOS;

  /// Android has a one-off task that waits for a network and is tried again; iOS has only the refresh task.
  @override
  bool get pendingEndsItself => !_ios;

  @override
  Future<void> initialize(void Function() dispatcher) => Workmanager().initialize(dispatcher);

  static Constraints _constraints(FluentWakeRules r) => Constraints(
    networkType: FluentBackgroundSync.networkType(requiresNetwork: r.requiresNetwork, unmeteredOnly: r.unmeteredOnly),
    requiresBatteryNotLow: r.requiresBatteryNotLow,
  );

  @override
  Future<void> repeat(Duration every, FluentWakeRules rules) => Workmanager().registerPeriodicTask(
    FluentBackgroundSync.periodicName,
    FluentBackgroundSync.taskName,
    frequency: every,
    constraints: _constraints(rules),
    existingWorkPolicy: ExistingPeriodicWorkPolicy.update,
  );

  @override
  Future<void> waitForPending(Duration after, FluentWakeRules rules) async {
    if (_ios) {
      if (!await Workmanager().isScheduledByUniqueName(FluentBackgroundSync.periodicName)) await repeat(after, rules);
      return;
    }
    // A name of its own: the task for changes that may use any network must not wait for Wi-Fi with this one.
    await Workmanager().registerOneOffTask(
      rules.unmeteredOnly ? FluentBackgroundSync.unmeteredName : FluentBackgroundSync.pendingName,
      FluentBackgroundSync.taskName,
      inputData: {FluentBackgroundSync.kindMark: rules.unmeteredOnly ? 'unmetered' : 'pending'},
      initialDelay: after,
      constraints: _constraints(rules),
      existingWorkPolicy: ExistingWorkPolicy.keep,
    );
  }

  @override
  Future<void> now() => Workmanager().registerOneOffTask(
    FluentBackgroundSync.nowName,
    FluentBackgroundSync.taskName,
    inputData: const {FluentBackgroundSync.kindMark: 'now'},
    existingWorkPolicy: ExistingWorkPolicy.replace,
  );

  @override
  Future<bool> isSet() => Workmanager().isScheduledByUniqueName(FluentBackgroundSync.periodicName);

  @override
  Future<void> cancel() async {
    await Workmanager().cancelByUniqueName(FluentBackgroundSync.periodicName);
    if (_ios) return;
    await Workmanager().cancelByUniqueName(FluentBackgroundSync.pendingName);
    await Workmanager().cancelByUniqueName(FluentBackgroundSync.unmeteredName);
  }
}
