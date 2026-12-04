# fluent_sqflite_background

Background sync for [fluent_sqflite](../../README.md): the system wakes the app (Android WorkManager, iOS
BGTaskScheduler, through the [workmanager](https://pub.dev/packages/workmanager) plugin) and `FluentDb.runSync` sends
and fetches what the app left. No native code of its own: the plugin does the platform part.

## One setup for the app and the background

A background task runs in its own isolate without any of the app's objects, so the sync is declared once, by a
**top-level function**, and both sides call it:

```dart
// sync_setup.dart
FluentSyncSetup syncSetup() => FluentSyncSetup(
  groups: [FluentGroup(dbKey: appDb, providerList: [OrderProvider(), TodoProvider()])],
  routes: [
    FluentRoute.state<Todo>(onPush: Api.pushTodos, onPull: Api.pullTodos),
    FluentRoute.event<Order>('status',
        when: (old, now) => now != null && old?.status != now.status,
        send: FluentSend.one((e) async => await Api.setStatus(e.model!, key: e.key) ? const FluentSendResult.sent() : const FluentSendResult.retryLater())),
  ],
  reachability: FluentReachability.check(Api.ping),
  ready: () async => await Api.hasToken(), // the token comes from storage: in the background there is no app state
);

// main.dart
@pragma('vm:entry-point')
void callbackDispatcher() => FluentBackgroundSync.handleTasks(
  syncSetup,
  budget: const FluentBackgroundBudget(ios: Duration(seconds: 25), android: Duration(minutes: 9)),
);

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await FluentBackgroundSync.initialize(callbackDispatcher);
  await FluentBackgroundSync.schedule(every: const Duration(hours: 1)); // Android: at least 15 min
  final FluentAutoSync sync = await FluentDb.autoSync(syncSetup);     // the foreground sync
  runApp(MyApp(sync: sync));
}
```

> **Important — callbacks run without the app.** The background task runs `syncSetup()` in its own isolate: none of
> the app's objects exist there (providers, blocs, GetIt, the signed-in user in memory, `BuildContext`). Create the
> HTTP client and read the token from storage **inside the callbacks**; take URLs from constants. A callback that
> reads app state works in the app and fails in the background (reported as a `syncFailed` warning with this hint,
> and to `onError`; nothing is lost). See "Background workers" in the library's `doc/sync.md` for an `Api` example.

## In the app at once, in the background every 30 minutes

Give the routes `window: FluentWindow.immediate` (every change is sent while the app runs) and
`FluentBackgroundSync.schedule(every: const Duration(minutes: 30))`. While the app runs it holds the claim and the
background task does nothing; after the app is gone (its claim runs out after 5 min) the task syncs. Android runs
it at the earliest every 15 min; iOS decides when.

## Errors and notifications

`onError: (e) => FirebaseCrashlytics.instance.recordError(e.error, e.stackTrace)` in the setup gets every failed
call with the original error, in the app and in the background. `onSyncStarted` / `onSyncFinished` (report: sent,
failed, dead, pulled, duration, runner) can show a silent notification from the background task.

## What a background run does

Only the sync: it opens the databases **without** schema sync or migrations (a file the app has not migrated yet is
skipped, `skipped: schemaOutdated`), without telemetry, hints, tuner, read pool, clean-up or purges; syncs every route
within the budget; closes. While the app syncs in the foreground it holds a claim, and a background run does nothing
(`skipped: appActive`); the app coming back asks a running task to hand over. Deletions the server sends are applied
by the app. The app reads what the background did: `sync.backgroundRuns()` (once per report).

A run the system stops anyway (out of time, app killed) loses nothing: the app or the next run sends what is left, with
the same idempotency keys (delivery is at least once: let the server drop repeats by `entry.key`).

## Budget

`FluentBackgroundBudget(ios:, android:, other:)`: the time one run may sync per platform; it stops starting calls when
it ends, so it finishes before the system's own limit (iOS gives an app refresh task about 30 s, WorkManager about
10 min). Defaults: 25 s, 9 min, 1 min.

## API

* `FluentBackgroundSync.initialize(callbackDispatcher)` — in `main`.
* `FluentBackgroundSync.schedule(every:, requiresNetwork:, unmeteredOnly:, requiresBatteryNotLow:)` — the periodic task
  (calling it again updates it); `unmeteredOnly: true` waits for Wi-Fi / an unmetered network (Android; iOS cannot tell).
* `FluentBackgroundSync.syncWhenOnline(delay:, unmeteredOnly:)` — one run as soon as there is a network.
* `FluentBackgroundSync.cancel()` — stops both.
* `FluentBackgroundSync.handleTasks(setup, budget:, otherTasks:)` — the body of the callback dispatcher; your own
  background tasks go to `otherTasks`.
* `FluentBackgroundSync.runTask(...)` — one task (tests). Returns `false` only for errors a later try may fix (Android
  then retries); a skipped run is a success.

## Platform setup

Follow the [workmanager quickstart](https://docs.page/fluttercommunity/flutter_workmanager/quickstart) for Android and
iOS (iOS: background modes, the permitted BGTaskScheduler identifiers in `Info.plist`, the registration in
`AppDelegate`). The task name this package schedules is `fluent_sqflite.sync` (`FluentBackgroundSync.taskName`); the
unique names are `fluent_sqflite.sync.periodic` and `fluent_sqflite.sync.once`. iOS decides when a background task
runs (not at a fixed period); test it on a device.
