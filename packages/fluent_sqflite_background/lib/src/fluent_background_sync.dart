// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

import 'dart:async';

import 'package:fluent_sqflite/fluent_sqflite.dart';
import 'package:fluent_sqflite/sync.dart';
import 'package:flutter/foundation.dart';
import 'package:workmanager/workmanager.dart';

import 'secrets/fluent_key_provider.dart';
import 'secrets/fluent_secrets.dart';

/// How long one background run may sync, per platform. The system stops a background task when its own limit is
/// reached (iOS gives an app refresh task about 30 s, Android WorkManager about 10 min); a run stops starting new
/// calls when its budget ends, so it finishes before that. A run stopped by the system anyway loses nothing (the app,
/// or the next run, sends what is left, with the same idempotency keys).
@immutable
class FluentBackgroundBudget {
  /// A budget; the defaults stay below the limits of each system.
  const FluentBackgroundBudget({this.ios = const Duration(seconds: 25), this.android = const Duration(minutes: 9), this.other = const Duration(minutes: 1)});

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

/// Background sync through the `workmanager` plugin: schedules the task, and runs `FluentDb.runSync` when the system
/// starts it. The task does only that: opens the databases without schema changes, telemetry or clean-up, syncs within
/// its budget (nothing when the app is in the foreground and syncing), closes them.
// ignore: avoid_classes_with_only_static_members (a namespace, like FluentDb)
abstract final class FluentBackgroundSync {
  /// The task name every scheduled run uses.
  static const String taskName = 'fluent_sqflite.sync';

  /// The unique name of the periodic task ([schedule]). On iOS it is also the BGTaskScheduler identifier (list it in
  /// `BGTaskSchedulerPermittedIdentifiers` and register it in `AppDelegate`), and a periodic run reaches the dispatcher
  /// under this name, not [taskName].
  static const String periodicName = 'fluent_sqflite.sync.periodic';

  /// The unique name of the one-off task ([syncWhenOnline]).
  static const String onceName = 'fluent_sqflite.sync.once';

  /// Prepares the plugin (in `main`, before scheduling); [callbackDispatcher] is a top-level function annotated
  /// `@pragma('vm:entry-point')` that calls [handleTasks].
  static Future<void> initialize(void Function() callbackDispatcher) => Workmanager().initialize(callbackDispatcher);

  /// Syncs in the background about every [every] (Android: at least 15 min; iOS: when the system decides), only with a
  /// network ([requiresNetwork]), with [unmeteredOnly] only on Wi-Fi / an unmetered network (Android; iOS cannot
  /// tell and runs on any network), and with [requiresBatteryNotLow] not on a low battery. Calling it again updates
  /// the schedule.
  static Future<void> schedule({Duration every = const Duration(minutes: 15), bool requiresNetwork = true, bool unmeteredOnly = false, bool requiresBatteryNotLow = false}) =>
      Workmanager().registerPeriodicTask(
        periodicName,
        taskName,
        frequency: every,
        constraints: Constraints(networkType: networkType(requiresNetwork: requiresNetwork, unmeteredOnly: unmeteredOnly), requiresBatteryNotLow: requiresBatteryNotLow),
        existingWorkPolicy: ExistingPeriodicWorkPolicy.update,
      );

  /// One background sync as soon as the device has a network (with [unmeteredOnly]: Wi-Fi / unmetered, Android), after
  /// [delay]. A second call before it ran replaces it.
  static Future<void> syncWhenOnline({Duration delay = Duration.zero, bool unmeteredOnly = false}) => Workmanager().registerOneOffTask(
    onceName,
    taskName,
    initialDelay: delay,
    constraints: Constraints(networkType: networkType(requiresNetwork: true, unmeteredOnly: unmeteredOnly)),
    existingWorkPolicy: ExistingWorkPolicy.replace,
  );

  /// The network the tasks wait for (also for tests).
  static NetworkType networkType({required bool requiresNetwork, required bool unmeteredOnly}) =>
      !requiresNetwork ? NetworkType.notRequired : (unmeteredOnly ? NetworkType.unmetered : NetworkType.connected);

  /// Stops the background syncs this package scheduled.
  static Future<void> cancel() async {
    await Workmanager().cancelByUniqueName(periodicName);
    await Workmanager().cancelByUniqueName(onceName);
  }

  /// In the callback dispatcher: runs the sync tasks of this package with [setup] (the same top-level function the app
  /// gives `FluentDb.autoSync`), within [budget]. Tasks of other names go to [otherTasks] (your own background work);
  /// without it they succeed doing nothing.
  ///
  /// `FluentSecrets` in the task use [keyProvider] (the same one the app passes to `FluentSecrets.open`; default the
  /// platform's) and [secretsDirectory] (desktop only): the store is opened when the first secret is read, never makes
  /// a key, and is closed when the run ends.
  ///
  /// ```dart
  /// @pragma('vm:entry-point')
  /// void callbackDispatcher() => FluentBackgroundSync.handleTasks(syncSetup);
  /// ```
  static void handleTasks(
    FluentSyncSetup Function() setup, {
    FluentBackgroundBudget budget = const FluentBackgroundBudget(),
    Future<bool> Function(String task, Map<String, dynamic>? inputData)? otherTasks,
    FluentKeyProvider? keyProvider,
    String? secretsDirectory,
  }) => Workmanager().executeTask(
    (String task, Map<String, dynamic>? inputData) =>
        runTask(task, inputData, setup, budget: budget, otherTasks: otherTasks, keyProvider: keyProvider, secretsDirectory: secretsDirectory),
  );

  /// One task: the work of [handleTasks] (also for tests). Returns whether it succeeded: `false` only for errors a
  /// later try may fix (Android then retries with its backoff); a skipped run (the app is syncing, no network, a
  /// schema the app has not migrated yet) is a success — the app or the next run syncs.
  static Future<bool> runTask(
    String task,
    Map<String, dynamic>? inputData,
    FluentSyncSetup Function() setup, {
    FluentBackgroundBudget budget = const FluentBackgroundBudget(),
    Future<bool> Function(String task, Map<String, dynamic>? inputData)? otherTasks,
    TargetPlatform? platform,
    FluentKeyProvider? keyProvider,
    String? secretsDirectory,
  }) async {
    await FluentSecrets.close(); // a run in the app isolate: the app's store is not the task's
    final void Function() restore = secretsInBackground(keyProvider: keyProvider, directory: secretsDirectory);
    try {
      // iOS: a periodic run arrives under its BGTask identifier (the unique name), a background fetch as iOSPerformFetch.
      if (task != taskName && task != periodicName && task != Workmanager.iOSBackgroundTask) return otherTasks == null ? true : await otherTasks(task, inputData);
      final FluentSyncRunReport report = await FluentDb.runSync(setup, budget: budget.of(platform ?? defaultTargetPlatform));
      // A permanent error (sign-in needed, entries refused) fails the same way on every retry: the task succeeds, the
      // app shows it (FluentAutoSync.status), and the next periodic run or the app tries again.
      return report.errors.isEmpty || !report.retryLater;
    } finally {
      await FluentSecrets.close();
      restore();
    }
  }
}
