// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

/// Background sync for fluent_sqflite: `FluentDb.runSync` in WorkManager (Android) and BGTaskScheduler (iOS) tasks,
/// through the `workmanager` plugin. The app and the background task share one top-level `FluentSyncSetup` function.
///
/// ```dart
/// FluentSyncSetup syncSetup() => FluentSyncSetup(groups: [...], routes: [...]);
///
/// @pragma('vm:entry-point')
/// void callbackDispatcher() => FluentBackgroundSync.handleTasks(syncSetup);
///
/// Future<void> main() async {
///   WidgetsFlutterBinding.ensureInitialized();
///   await FluentBackgroundSync.initialize(callbackDispatcher);
///   await FluentBackgroundSync.schedule(every: const Duration(hours: 1));
///   final FluentAutoSync sync = await FluentDb.autoSync(syncSetup);
///   runApp(MyApp(sync: sync));
/// }
/// ```
library;

export 'src/background/fluent_background_reports.dart';
export 'src/background/fluent_background_waker.dart';
export 'src/fluent_background_sync.dart' hide FluentTaskStops;
export 'src/secrets/fluent_key_provider.dart';
export 'src/secrets/fluent_secrets.dart' hide secretsInBackground, secretsLifecycleChanged, secretsResetForTests, secretsWatchTimerRuns;
export 'src/secrets/fluent_secrets_state.dart';
