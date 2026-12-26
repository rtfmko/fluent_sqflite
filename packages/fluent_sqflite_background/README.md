# fluent_sqflite_background

Background sync for [fluent_sqflite](../../README.md): the system wakes the app (Android WorkManager, iOS
BGTaskScheduler, through the [workmanager](https://pub.dev/packages/workmanager) plugin) and `FluentDb.runSync` sends
and fetches what the app left. It also keeps the app's tokens encrypted for those tasks ([FluentSecrets](#secrets-tokens-for-the-app-and-the-task)):
its only native code is the key store of the secrets.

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
  budget: const FluentBackgroundBudget(ios: Duration(seconds: 25), android: Duration(minutes: 5)),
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

Heavy data only on Wi-Fi: give the route `sendUnmeteredOnly: true` and the setup
`unmetered: FluentBackgroundSync.isUnmetered`; the app and the background run keep to it. With
`wake: FluentWake.whenPending` Android gets a task that waits for an unmetered network once nothing else is left to send
(`fluent_sqflite.sync.unmetered`); iOS looks at the network after each wake-up.

## Packages: one task for all

The system starts **one** task per app. Packages with a `FluentSpace` of their own add their sync to it:

```dart
// In the package, next to its space, at every start:
@pragma('vm:entry-point')
FluentSyncSetup analyticsSetup() => FluentSyncSetup(groups: [...], routes: [...]);

await FluentBackgroundSync.register(analyticsSetup, space: db, wake: FluentWake.whenPending);
```

* `every` (default 15 min): how often the sync wants to run. The task runs as often as the most frequent one asks.
* `wake: FluentWake.always` (default) wakes the app by the clock, `FluentWake.whenPending` only while the space has unsent
  changes. The task is set just before the first unsent change is committed, so the app may be closed right after it. What
  such a sync fetches comes along when the app is woken anyway. It keeps a task of its own next to the one by the clock, so a
  rare sync of somebody else does not delay it.
* `untilDone: true`: while it has something to send and there is time, the sync keeps its place among those that run at
  the same time. The others are not held up.
* `remove(space: db)` takes it off the task.

The app decides the rest, in `initialize`, `schedule` (conditions such as Wi-Fi hold for the whole task) and `handleTasks`:
`order: ['shop', 'chat']` (spaces that go before the others; the app is always first, the rest in the order they waited),
`atOnce: 4` (how many syncs run together) and `budget`. Nothing wakes the app before the app calls `initialize`.

An app without a dispatcher of its own needs none: `FluentBackgroundSync.initialize()` uses the package's, and the app
registers its own sync like a package, with `space: FluentSpace.app`.

> A package must never call `initialize` of `workmanager`: the plugin keeps one dispatcher per app, the last call wins, and
> every other task of the app would go to the wrong one. If a plugin you use does that, call `initialize` of this package after it.

`setup` and the functions below must be **top-level functions annotated `@pragma('vm:entry-point')`**. The background isolate
finds them by a number that Flutter gives them in each build. After an app update the old number may be gone: that sync is
left out until the app starts once and registers it again; the others run. A closure is refused at once. A function without
the annotation cannot be recognised at registration: it ends the background isolate. After three such runs it is left out
(`status(...).broken`) until it is registered anew, so one process the system killed at that moment switches nothing off.

## Background functions

```dart
@pragma('vm:entry-point')
Future<void> refreshPrices(FluentCancelToken cancel) async => FluentDb.saveAll(await Api.prices());

await FluentBackgroundSync.addFunction('refresh_prices', refreshPrices, space: FluentSpace.app, every: const Duration(hours: 1));
```

It runs about every `every`, also while the app is open. The databases of the space are open in it when the space has a sync
setup. Changes it leaves are sent in the same wake-up, and the open app refreshes the screens of the tables it changed. Functions of one
space run one after another, those of different spaces next to each other. There is no time limit per function; when the system ends the
run, `cancel` is cancelled and it has about 3 seconds; then the run ends without it, also when it hangs in a transaction. A
function that had to be stopped goes last in the next run, and from the second time in a row it rests for 30 min or longer.

## Your own background tasks and wake-ups

* Tasks of other names go to `handleTasks(otherTasks:)`. What they left to send goes out right after them.
* An app with its own dispatcher, or woken by a push message, calls `FluentBackgroundSync.flush(setup: syncSetup)` there: it
  runs what is due.
* Another mechanism than workmanager: implement `FluentBackgroundWaker` and set `FluentBackgroundSync.waker` before
  `initialize`.

## What happened in the background

* `await FluentBackgroundSync.status(space: db)` (or with `function:`): last start, end and success, sent, received, why it
  was skipped.
* `await FluentBackgroundSync.wakeUps()`: the last 20 wake-ups of the app, who ran, how long and how it ended. No data, no
  addresses, no error texts, so any package may read it.
* `await FluentBackgroundSync.runNow()` in debug and profile builds: one run of everything now. On iOS it runs while the app is
  open, so a running auto sync keeps its databases to itself; functions run.

## Errors and notifications

`onError: (e) => FirebaseCrashlytics.instance.recordError(e.error, e.stackTrace)` in the setup gets every failed
call with the original error, in the app and in the background. `onSyncStarted` / `onSyncFinished` (report: sent,
failed, dead, pulled, duration, runner) can show a silent notification from the background task.

## What a background run does

First it looks who has something to do: a sync whose `every` passed, whose last run failed, or whose file holds unsent
changes (the file is read without opening the database). With nothing to do it leaves at once.

The system may start several tasks at once; their runs take turns, and the next one does only what is still to do.
All syncs run together in one isolate, each on its own. One that fails, throws or gets no answer takes nothing from the others: after
15 s without an answer it gives its place to the next one while its call goes on. A sync that did not work the last time gets
5 s first. Between the tries of one run it waits 1, 2, 4 and 8 s, or what the server asked for (`Retry-After`). A sync that took the process
down runs alone at the end of the next run; if it happens again it rests for 30 min, then longer, up to a day. The databases and
accounts of one sync are synced one after another, in order.

Only the sync: it opens the databases **without** schema sync or migrations (a file the app has not migrated yet is
skipped, `skipped: schemaOutdated`), without telemetry, hints, tuner, read pool, clean-up or purges; syncs every route
within the budget; closes. While the app syncs in the foreground it holds a claim, and a background run does nothing
(`skipped: appActive`); the app coming back asks a running task to hand over. An open app (every Flutter engine in which it called `FluentDb.init`) is told which tables a background run changed: the watches of
those tables read again, and unsent changes go out. Deletions the server sends are applied
by the app. The app reads what the background did: `sync.backgroundRuns()` (once per report).

With fluent_sqflite accounts (`accountRoutes`) a run syncs the shared routes, then every known account one after
another within the budget: the last active one, then signed-out ones still sending, then the others.

When Android stops the task (a lost connection, `cancel()`, its time is up), the sync ends at once: no new call, 2 s for the
running ones, and the databases are given back before the system ends the worker.

A run the system stops anyway (out of time, app killed) loses nothing: the app or the next run sends what is left, with
the same idempotency keys (delivery is at least once: let the server drop repeats by `entry.key`). Tried with a sync that
never ends by itself: Android 8 stops it after 10 min, Android 16 after 30 min when nothing else waits; the next run sends the rest.

## Budget

`FluentBackgroundBudget(ios:, android:, other:)`: the time one run may take, below the system's own limit (iOS gives an app
refresh task about 30 s, WorkManager about 10 min). Defaults: 25 s, 5 min, 1 min. On Android a run ends after a minute, and
goes on up to the budget only while something is sent or received. The last fifth of the time (at most 30 s) starts no new call.

## Secrets: tokens for the app and the task

`FluentSecrets` keeps tokens and keys encrypted in `fluent_secrets.db`, outside backups, readable by the app and its
background tasks with the same key (Android Keystore, iOS Keychain). Full guide: [doc/secrets.md](doc/secrets.md).

```dart
await FluentSecrets.open();                                        // in main: the first start makes the key
await FluentSecrets.account(user.id).writeAll({'token': access, 'refresh': refresh});

// In a send callback (app or background): read once, refresh once over all isolates.
final FluentSecretSession s = await FluentSecrets.account(user.id).session();
if (unauthorized) await s.refresh('token', fetch: (_) => auth.refresh(s['refresh']!));
return FluentSendResult.fromStatus(response.statusCode);

await FluentSecrets.account(user.id).signOut();                    // a running refresh never writes back
```

With fluent_sqflite accounts, deleting an account's data also removes its secrets (same id).

A package with a `FluentSpace` passes it: `FluentSecrets.account(user.id, space: db)`, and `account('main', space: db)` for values
of no account. `reset(space: db)` and `deleteStore(space: db)` clear its own secrets; without `space` those of the app.
`deleteWholeStore()` clears everything and is for the app only.

A task opens the store when it first reads a secret (one key-store call per run) and never makes a key. Sign-out,
lost keys (a reinstall), a locked phone, damaged files: see the guide.

## API


* `FluentBackgroundSync.initialize([callbackDispatcher])` — in `main`; without an argument the package's own dispatcher.
* `FluentBackgroundSync.register(setup, space:, every:, wake:, untilDone:)`, `addFunction(name, function, space:, every:)`,
  `remove(space:, function:)` — the syncs and functions of the shared task.
* `FluentBackgroundSync.status(space:, function:)`, `wakeUps()`, `runNow()`, `flush(...)`, `waker`.
* `FluentBackgroundSync.schedule(every:, requiresNetwork:, unmeteredOnly:, requiresBatteryNotLow:)` — the periodic task
  (calling it again updates it); `unmeteredOnly: true` waits for Wi-Fi / an unmetered network (Android; iOS cannot tell).
* `FluentBackgroundSync.isUnmetered()` — whether the network costs nothing, for `FluentSyncSetup(unmetered:)`. The
  plugin adds `ACCESS_NETWORK_STATE` on Android. `true` on the desktop.
* `FluentBackgroundSync.syncWhenOnline(delay:, unmeteredOnly:)` — one run as soon as there is a network. Android tries it
  again (30 s, doubling) when it failed or was skipped because the app was syncing or the server could not be reached.
* `FluentBackgroundSync.cancel()` — stops the app's own sync, functions and one-off run; packages go on. `cancel(all: true)` stops
  everything.
* `FluentBackgroundSync.handleTasks(setup, budget:, order:, atOnce:, otherTasks:, keyProvider:, secretsDirectory:)` — the body of the
  callback dispatcher (`null` as setup: only what is registered); your own background tasks go to `otherTasks`; `keyProvider` only when the app passes its own to
  `FluentSecrets.open`.
* `FluentSecrets` (`open`, `account`, `main`, `accounts`, `state`, `states`, `rotateKey`, `reset`, `deleteStore`, `deleteWholeStore`,
  `close`), `FluentSecretStore` (read / write / update / watch / refresh / session / importOnce / signOut / remove),
  `FluentSecretSession`, `FluentSecretsConfig`, `FluentKeyProvider` (`platform()`, `fromKey()`, `memory()`) — see
  [doc/secrets.md](doc/secrets.md).
* `FluentBackgroundSync.runTask(...)` — one task (tests). Returns `false` only for errors a later try may fix
  (`FluentSyncRunReport.retryLater`: no answer, 5xx / 408 / 429, a thrown callback; Android then retries); 401 / 403
  and refused data are a success (a retry would fail the same way; the app shows them), as is a skipped periodic run
  (the next one syncs). A one-off run skipped because the app was syncing, the server could not be reached or no time was
  left returns `false`, and so does a run that only unsent changes started while some of them still wait.

## Platform setup

Follow the [workmanager quickstart](https://docs.page/fluttercommunity/flutter_workmanager/quickstart) for Android and
iOS (iOS: background modes, the permitted BGTaskScheduler identifiers in `Info.plist`, the registration in
`AppDelegate`). The task name this package schedules is `fluent_sqflite.sync` (`FluentBackgroundSync.taskName`); the
unique names are `fluent_sqflite.sync.periodic`, `.pending`, `.unmetered`, `.once` and `.now`. iOS decides when a background task
runs (not at a fixed period); test it on a device.

iOS with workmanager 0.10 (workmanager_apple 0.9), steps that are easy to miss (the example app has all of them):
- The BGTask identifier is the **unique name** of the periodic task: list `fluent_sqflite.sync.periodic` in
  `BGTaskSchedulerPermittedIdentifiers`, add `fetch` and `processing` to `UIBackgroundModes`, and in
  `AppDelegate.didFinishLaunching` call `WorkmanagerPlugin.setPluginRegistrantCallback` (register the generated
  plugins) and `WorkmanagerPlugin.registerPeriodicTask(withIdentifier: "fluent_sqflite.sync.periodic", ...)`.
- `syncWhenOnline` is not a BGTask on iOS: workmanager runs a one-off task in the running app after the delay (no
  network constraint), so it does not run once the app is suspended, and it is not tried again. It uses the
  `FluentSecrets` the app has open and leaves them open. Use `schedule` for runs the system starts.
- The iOS Simulator refuses BGTask requests ("BGTaskScheduler is not available on this platform"), so
  `_simulateLaunchForTaskWithIdentifier` finds nothing to launch there. On a simulator, start a background fetch
  instead (same headless engine, task `iOSPerformFetch`, synced by `handleTasks`); see `example/lib/main.dart`.

The secrets store needs no setup: Android minSdk 24, iOS 15 (the plugin registers itself). On iOS the plugin is a Swift
Package only (no podspec): keep Swift Package Manager on (`flutter config --enable-swift-package-manager`, the default in
current Flutter); its dependencies (sqflite_darwin, workmanager_apple) are Swift Packages too, so the app needs no
CocoaPods. On desktop pass
`FluentSecrets.open(keyProvider: FluentKeyProvider.fromKey(...), directory: ...)`. `example/` has an app and an
integration test to run on a device (`cd example && flutter test integration_test -d <device>`).
