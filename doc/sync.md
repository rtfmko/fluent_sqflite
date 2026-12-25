# Sync

Imports: `package:fluent_sqflite/fluent_sqflite.dart` and `package:fluent_sqflite/sync.dart`.

Two tools: `watchRemote` for "show the cache, refresh it from the server" screens, and `FluentSyncable` for full
two-way sync of local changes.

## watchRemote: cache → server → cache

```dart
final Stream<FluentRemoteEvent<Article>> events = articles.watchRemote(
  fetch: () async {
    final Response r = await http.get(uri);
    if (r.statusCode != 200) return FluentRemoteResponse.failed(r.statusCode, r.body);
    return FluentRemoteResponse(parse(r.body));
  },
  where: FluentFilter.eq('category', 'news'),
  orderBy: 'published_at DESC',
  limit: 50,
);
```

Each `FluentRemoteEvent` has `items` (the rows to show) and a `phase`: `cached` (the cache, before the fetch),
`fetching` (the cache while `fetch` runs), `fresh` (the stored answer), `failed` (the cache, with `error`: a `FluentSyncException`; the error `fetch` threw, e.g. a `TimeoutException`, is its `cause`). Helpers:
`isFetching`, `isFresh`, `hasError`, `isEmpty`. While `keepWatching` (default) the stream stays open and emits the rows
again after every change, keeping the last phase.

* `store`: `merge` (default: save the fetched rows), `mirror` (also delete cached rows of `where` the answer does not
  contain), `replace` (swap the cached rows of `where` for the answer), `none` (do not store; `fresh` carries the
  answer). `mirror` and `replace` need the full set: with `limit` they work as `merge`. Rows with local changes not sent
  yet keep them (the fetched version is skipped, like in a pull); rows are matched by the server key.
* `source`: `cacheThenRemote` (default), `remoteOnly` (no `cached` event), `cacheOnly` (no fetch).
* `retries` / `retryDelay`: exponential backoff with jitter; HTTP 4xx other than 408 / 429 are not retried.
* `clearCacheOn: {401}`: those statuses also remove the cached rows of `where`.
* `includeExpired` (default `true`): expired rows are shown until the fetch replaces them.
* Rows are matched by `serverKey` (below). Local changes not sent yet (`FluentSyncable`) are never overwritten or
  deleted, and the `since` of `syncWithServer` is not touched.

`maxAge` skips the fetch while the cache is fresh: when the same query (`where`, `limit`) stored an answer less than
`maxAge` ago, the stream goes straight to `fresh` with the cached rows. Call again without `maxAge` for pull-to-refresh.

```dart
posts.watchRemote(fetch: api.posts, maxAge: const Duration(minutes: 5));
```

No store mode brings back a row deleted on the device whose deletion was not pushed yet. `cancel()` of the
subscription returns at once; an answer that arrives later is ignored.

A big answer can come in pages: pass `fetchPage` instead of `fetch`. It receives a `FluentRemoteRequest` (`page`,
`cursor`) and returns a `FluentRemoteResponse` with `hasMore` and `cursor` while more pages follow. Each page is
retried on its own and stored when it arrives; a `fetching` event with the rows read so far follows each page.
`mirror` and `replace` delete the cached rows the server lacks only after the last page; a failing page, a cancel or
a store error in between keeps the pages stored so far and deletes nothing. `store: none` collects all pages. A server
that never says `hasMore: false` fails the fetch after 10000 pages. `store: mirror` compares the local keys in pages
of 500, and over 5000 keys of the answer wait in a temporary table for the last page, so memory stays small for big tables.

```dart
posts.watchRemote(
  fetchPage: (request) async {
    final page = await api.posts(after: request.cursor as String?);
    return FluentRemoteResponse(page.items, hasMore: page.next != null, cursor: page.next);
  },
  store: FluentRemoteStore.mirror, // deletes only after the last page
);
```

## FluentSyncable: push and pull

```dart
class NoteProvider extends FluentProvider<Note> with FluentSyncable<Note> { ... }

final FluentSyncResult<Note> result = await notes.syncWithServer(
  onPush: (FluentSyncBatch<Note> batch) async {
    // batch.changed: new / edited rows, batch.deleted: rows in the trash, batch.deletedKeys: permanent deletes
    final PushAnswer a = await api.push(batch);
    return a.ok ? FluentPushResult.accepted(updated: a.saved, rejected: a.refusedIds) : FluentPushResult.failed(a.error);
  },
  onPull: (FluentPullRequest request) async {  // request.since: serverTime of the previous pull (null the first time)
    final ServerDelta d = await api.changesSince(request.since, cursor: request.cursor);
    return FluentPullResult(items: d.items, deletedKeys: d.deletedIds, serverTime: d.time, hasMore: d.hasMore, cursor: d.next);
  },
);
print('${result.pushed} sent, ${result.pulled} received, ${result.conflicts} conflicts');
```

* **Change tracking is automatic.** Every local write raises the row's `sync_version`; a push marks only the version
  it sent, so edits made meanwhile go with the next push. Rows received from the server are not sent back.
  `sync_changed_at` keeps since when the oldest unsent change waits (set in the same statement, 0 for rows changed
  before the column existed). `sync_mark` is a random number each local change of a row sets anew, in the same statement:
  it is part of the idempotency key (below). A partial index of the waiting rows (`idx_<table>_unsynced`) lets a sync find them
  without reading the synced ones: its cost follows what waits, not the size of the table.
* **Push records:** every row and deletion a push sends or tries to send has a record in `__fluent_outbox`
  (attempts, status, last error, when it was sent, how long it waited). Only syncs write them, never a local write;
  `clearTable` / `FluentDb.clear` drop them with the table's data.
* **Push:** batches of `batchSize` (default 500, `null`: all at once), in key order. `FluentPushResult.accepted` may
  return the server's version of the rows (`updated`: its ids, times; stored as synced) and the keys it refused
  (`rejected`: they stay waiting, counted in `result.rejected`). `FluentPushResult.failed` or an exception keeps
  everything pending.  A push commits a "sent" marker (`synced_version` -1) before `onPush`: a change whose answer is lost (cancel, failure
  after the server stored it) stays pending and is deleted / sent again by the next push, never forgotten.
* **Pull:** `hasMore` + `cursor` page through big answers; each page is stored when it arrives, and the `since` of the
  next pull moves only after the last page (the `serverTime` of the first page, else the device time when the pull
  started — a device clock ahead of the server skips changes, so return `serverTime`; the `pullClock` hint says so).
  A pull that stopped between pages (cancel, error, the end of a worker's budget, a killed app) goes on after its last
  stored page: the next pull gets the same `since`, the kept `cursor` and the next `page`. When the server refuses the
  kept cursor (any other 4xx, or an error without a status) the pull starts again from the first page in the same call. No answer, 401, 403, 408, 429
  and 5xx say nothing about the cursor: it is kept, 5xx for a day after the pull's first page (then the pull starts over). Kept
  are cursors JSON can hold (text, numbers, `bool`, lists, maps); any other starts over next time. Use a cursor that
  stays right while rows change (the last key or change number, not an offset).
  An emptied table (`clearTable`, `FluentDb.clear`) is pulled in full again, and its pending deletions (tombstones) are
  dropped (counted in `unsentChangesDiscarded`).
* **Push:** rows edited again while they are being sent go with the next sync (one sync never loops on them).
* **Deletes:** soft deletes are pushed as `deleted`; permanent deletes (also of owned children removed by the cascade)
  leave tombstones, pushed as `deletedKeys` (server keys). A local save of a key with a pending tombstone cancels the
  deletion: the push sends only the upsert.
* **Refreshing the cache:** `replaceLocally` / `clearLocally` (also used by `watchRemote`) keep parent rows that still have
  unsynced descendants (foreign-key cascade and `oneOf`), so a refresh may leave a few old parents.
* **Conflicts** (a server row whose local row has a change not sent yet): `conflicts:` `FluentConflictPolicy.keepLocal()`
  (default; the change is sent with the next push), `.keepServer()` (the change is dropped), or
  `.merge((local, remote) async => merged)` (the merged model is saved and sent; a local edit made while the callback
  runs wins and stays pending).
* **During a push:** a row edited meanwhile gets only the server key from the answer and stays pending; a row deleted
  meanwhile leaves a tombstone (so the server learns about it). Calls of `syncWithServer` on one provider run one
  after the other; one with the same strategy and `where` shares the running result.
* **Remote deletes:** `remoteDeletes` = `auto` (soft delete when possible, default), `soft`, `hard`, `keep`.
* `strategy`: `full` (push, then pull — default), `push`, `pull`; concurrent calls share one run. `pendingChanges()`
  counts what waits to be sent.
* `retries` / `retryDelay`: a failed sync is tried again after `retryDelay`, doubled each time, with ±50 % random
  jitter; HTTP 4xx errors (`FluentSyncException.statusCode`) other than 408 / 429 are not retried. A failed sync is
  logged once. To sync when the device is back online, call `syncWithServer` from your connectivity listener (e.g.
  connectivity_plus).

A row deleted on the device whose deletion was not pushed yet is never brought back by a pull: it counts as a
conflict. `keepLocal` and `merge` skip the server row (the merge callback is not called for it), `keepServer` stores
it and drops the pending deletion. Rows received from the server keep the `createdAt` / `updatedAt` their model
carries. Calling `syncWithServer` of the same provider from its own `onPush` / `onPull` / merge callback returns a
failed result (`FluentSyncException`) at once instead of waiting for itself: start the next sync after it returned.

A sync never reads uncommitted data: while a `FluentDb.transaction` runs on the same database, its reads (what to push,
the local rows a merge combines, the time of the last pull) wait for the commit, also past `transactionWatchdog`, so a
change that is rolled back is never sent or merged. A sync that waited longer than `FluentConfig.committedReadTimeout`
(30 s) fails with `FluentErrorCode.databaseBusy` (nothing is lost; it is transient, so `retries` run it again later):
otherwise a transaction that awaits a sync started outside it would never end. Call the sync inside the transaction
(it then sees its changes) or after it.

### Server keys

Synced rows need a key both sides agree on. Either the key is made on the device (a text / UUID primary key), or the
server has its own id and the model says so:

```dart
@override
FluentTableConfig get tableConfig => const FluentTableConfig(serverKey: ['server_id']);
```

Pulled rows, `deletedKeys` (both ways) and `watchRemote` then match rows by `server_id`; the local `id` stays local.
New local rows get their `server_id` from the push answer: `FluentPushResult.accepted(updated: [...])` with the same
local `id`. Auto-increment ids without a `serverKey` collide between devices (the library prints a `syncKey` hint).

### Sync status

```dart
StreamBuilder<FluentSyncStatus>(
  stream: notes.watchSyncStatus(),
  builder: (context, s) {
    final FluentSyncStatus? st = s.data;
    if (st == null || st.isSyncing) return const Text('Syncing…');
    if (st.state == FluentSyncState.failed) return Text('Not synced: ${st.pending} changes waiting');
    return Text(st.hasPending ? '${st.pending} changes not sent' : 'Synced');
  },
);
```

`FluentSyncStatus`: `state` (`idle`, `syncing`, `failed`), `pending`, `lastSyncedAt`, `lastError`. It updates when a
sync starts or ends and after every local write.

The statics `FluentDb.syncWithServer<Note>(...)`, `FluentDb.watchRemote<Note>(...)`, `FluentDb.pendingChanges<Note>()`
and `FluentDb.watchSyncStatus<Note>()` do the same.

Both directions work in portions: `onPull` pages through `hasMore` / `cursor` (`since` moves only after the last
page), `onPush` gets `batchSize` changes (default 500) per call in key order. Rejected rows stay pending, and a failed
batch keeps the earlier batches synced; the next sync sends only the rest.

A running sync can be stopped (a screen that closes, a sign-out): pass a `FluentCancelToken` and cancel it. The sync
returns at once; an answer of `onPush` / `onPull` still on its way is ignored when it arrives (a pushed batch stays
pending and is sent again, so the server should accept a repeated batch). Batches and pages stored before stay; a
pull that did not reach its last page keeps its `since` and its cursor, so the next sync goes on with the next page.

```dart
final FluentCancelToken token = FluentCancelToken();
final Future<FluentSyncResult<Todo>> sync = todos.syncWithServer(onPush: push, onPull: pull, cancel: token);
// in dispose():
token.cancel();
if ((await sync).isCancelled) return; // not an error
```

## Automatic sync and background workers

Declare once what to sync and how to reach the server, in a **top-level function**: the app and a background worker
call the same function (a worker isolate has none of the app's objects).

```dart
FluentSyncSetup syncSetup() => FluentSyncSetup(
  groups: [FluentGroup(dbKey: appDb, providerList: [ProjectProvider(), OrderProvider()])],
  routes: [
    // A mirrored table: the latest state of changed rows is pushed, the server's changes are pulled.
    FluentRoute.state<Project>(onPush: api.pushProjects, onPull: api.pullProjects),
    // Events: every committed change the test accepts becomes an entry, sent one by one.
    FluentRoute.event<Order>('status',
        when: (old, now) => now != null && old?.status != now.status,
        send: FluentSend.one((e) async => await api.setStatus(e.model!, key: e.key) ? const FluentSendResult.sent() : const FluentSendResult.retryLater())),
    // Another API for the same table, in batches, after the status changes of the same order.
    FluentRoute.event<Order>('complete',
        when: (old, now) => now?.status == 'done' && old?.status != 'done',
        send: FluentSend.batch((b) async => [for (final ok in await api.complete(b)) ok ? const FluentSendResult.sent() : const FluentSendResult.retryLater()], max: 10),
        after: ['status']),
  ],
  reachability: FluentReachability.check(api.ping), // or .host('api.example.com'), or .stream(yourConnectivity)
  ready: () => auth.isSignedIn,
);

final FluentAutoSync sync = await FluentDb.autoSync(syncSetup); // instead of FluentDb.init
await sync.syncNow();                                            // a "sync" button, pull-to-refresh
sync.status.listen((s) => ...);                                 // online, running, pending, needsAttention, lastError
final FluentSyncStats stats = await sync.stats();                // per route: pending, sent, failed, dead, attempts, waits
final List<FluentOutboxEntry<Object?>> queue = await sync.entries(); // every entry: status, attempts, error, wait
```

* **Two kinds of route.** `FluentRoute.state` mirrors a `FluentSyncable` table (`syncWithServer` on the triggers).
  `FluentRoute.event` sends changes as events: an entry is written **in the same transaction** as the change (a
  rolled-back change leaves none), with the row as it was then (`entry.model`; for a deletion the row before it). One
  table may have several event routes (other APIs); `coalesce: true` keeps only the latest waiting entry of a row.
* **When it sends.** After a local write, by the route's `FluentWindow`: at `maxItems` waiting, after `quiet` without a
  new change, or when the oldest waited `maxWait`; also when the server can be reached again, when the app comes back
  to the foreground, every `pullEvery` (pull; default only on the triggers), on `syncNow()`, and at once when the app
  goes to the background. A run that could move nothing (`ready` says no, a worker holds the file, the server refuses
  the rows) is tried again by itself after 5 s, then less often, up to 5 min; after sign-in call `syncNow()`.
* **Order and errors.** Entries of one row go in order; a failed one holds only its own row. `after:` holds a route
  until the named ones have nothing earlier for the same row. `FluentSendResult.sent` / `retryLater(after:)` /
  `rejected(reason)` per entry. A thrown error: no answer (network, timeout), 5xx, 408, 429 → the entry is tried again
  later (backoff with jitter) and the rest of the queue goes on; three such failures in a row stop their route (it backs
  off, or waits as long as `Retry-After` says) while the other routes go on; when no route gets an answer the run ends
  and the status says offline. 401 / 403 → the route pauses (`needsAttention`) until `syncNow()`; other 4xx → `dead`.
  After `maxAttempts` (10) an entry is `dead` (calls without an answer and 401 / 403 do not count, so a phone without
  a connection never makes entries dead): `retry(entry)`, `retryFailed()` or `discard(entry)`.
* **Delivery is at least once.** Every entry has an idempotency key (`entry.key`; `FluentSyncBatch.idempotencyKey(model)`
  and `deletedIdempotencyKeys` for state routes): the same for every try, in every isolate. Send it; the server drops
  repeats by it. No other change has the same key, also after an older copy of the database file was put back
  (`FluentDb.backup`): the row's versions count again from there, its random mark does not repeat. A change that waited
  in the copy keeps its key, so a server that already has it drops it.
* **Reachability without plugins.** Dart cannot hear the system's network changes without a plugin, so the engine
  asks only when something waits and only in the foreground: `host` opens a TCP connection (nothing is sent), `check`
  is your own call, `stream` takes your plugin's values. `FluentReachability.stream` is listened to while auto sync runs (and for a worker run); a restart listens again, so pass a broadcast stream (`stream.asBroadcastStream()`) or create the stream in the `autoSync` builder. Offline waits grow from `offlineRetry` (5 s) to 5 min;
  `stableFor` (2 s) guards against flapping networks. Without `reachability`, a run whose calls get no answer marks it
  offline.
* **Retention.** Sent entries stay listed `keepSent` (7 days), dead / discarded ones `keepDead` (30 days); purged by the
  app (never by a worker).

### Background workers

> **Important — callbacks run without the app.** A background worker runs `syncSetup()` in its own isolate: none
> of the app's objects exist there (no providers / blocs / GetIt registrations, no signed-in user in memory, no
> `BuildContext`). Everything the callbacks use must be made **inside the callback or the setup function**: create
> the HTTP client there, read the token from storage (`flutter_secure_storage`, `shared_preferences`), take the base
> URL from a constant. A callback that reads app state works in the app and fails in the background (the run reports
> a `syncFailed` warning with this hint; nothing is lost, it is sent again).
>
> ```dart
> class Api {
>   static Future<http.Client> _client() async => http.Client();             // made per call: works in any isolate
>   static Future<String?> _token() => const FlutterSecureStorage().read(key: 'token');
>
>   static Future<void> setStatus(FluentOutboxEntry<Order> e) async {
>     final http.Response r = await (await _client()).post(Uri.parse('$baseUrl/orders/${e.model!.id}/status'),
>         headers: {'Authorization': 'Bearer ${await _token()}', 'Idempotency-Key': e.key}, body: jsonEncode({'status': e.model!.status}));
>     if (r.statusCode >= 300) throw FluentSyncException('HTTP ${r.statusCode}', statusCode: r.statusCode); // the error class
>   }
> }
> ```


`FluentDb.runSync(syncSetup, budget: ...)` runs one sync in any isolate (a `workmanager` task, a background fetch) and
closes the databases. The package `fluent_sqflite_background` registers it with WorkManager / BGTaskScheduler.
The budget holds between any two calls to the server: event entries, push batches and pages of a pull. `cancel:` (a
`FluentCancelToken`) is for a system that stops the task: no new call starts, running ones get 2 s, what has no answer by
then goes back to the queue without counting as a try, and the databases are closed when the call returns.
A worker opens its own connections; its close never touches the app's. A file the platform does not open (iOS before the
first unlock) ends the run with `retryLater: true`.

* **One executor at a time.** While `autoSync` runs in the foreground the app holds a claim to sync, renewed every
  `leaseRenewEvery` (2 min) for `leaseFor` (5 min) with one single-row statement, and only while auto sync runs. A
  worker that finds a live claim does nothing (`skipped: appActive`); so does one that finds the database file locked when it opens it (the app or another connection holds it; debug log only, no retry inside the run: the next try is the worker's next period, and a lock held by something other than the app skips every run until released). A killed app never has to clear it: the claim
  runs out. An app that starts while a worker runs asks it to hand over: the worker finishes its call and stops.
  `syncWithServer` called by the app does the same for its database: the worker ends the call it is in, stores the answer
  and goes on with its other databases (when it is sending from another one, it notices within half a second). The app waits for it at most 3 s, then sends itself with the same idempotency
  keys, so a worker that hangs holds nobody up. A worker's own claim lasts 1 min, renewed every 20 s.
  Such a call keeps the database until it ends, also when auto sync stops or the app goes to the background meanwhile;
  calls at the same time share the claim, and cancelling one does not end the wait of the others.
* **A late answer is dropped.** An executor that lost the database while a call ran (a frozen app, a hanging worker) does
  not store the page it gets, nor the rows of `updated`: the other one may have stored newer ones. Only the server keys of
  pushed rows are kept. Auto sync and workers ask again in the next run; `syncWithServer` fails with that reason (`retries` tries again).
* **Entries in flight.** What a sync is sending is leased too: a worker killed during a call leaves its entry, sent again (same key)
  after the lease runs out.
* **Both may write at once.** WAL lets reads and writes go on together; a write waits for the other's transaction
  instead of failing (`FluentDbConfig.busyTimeout`: by default as long as it takes, with a `databaseLocked` warning
  after 5 s; with a limit it fails with the transient `databaseBusy` after that time). SQLite itself waits only 100 ms
  at a time; the rest of the wait runs in Dart, so a worker isolate in the same process can commit meanwhile. While
  the app waits, a signal next to the file makes the worker yield before its next call: the app's writes come first.
  A worker never waits past its run budget, and without a `busyTimeout` at most 3 s: it gives way (`skipped: appActive`). Two isolates starting at once on a
  new schema migrate it once.
* **A worker only syncs.** It changes no schema (a file the app has not migrated yet is skipped: `schemaOutdated`),
  starts no telemetry, hints, tuner or read pool, and deletes nothing (no start-up clean-up, trash or archive purge,
  no timers); deletions the server sends are kept, in the transaction that stores their page, and applied by the app on its next start
  (a row the server sent again, or accepted from this device, after its deletion stays). An app started again
  after being killed takes its old run's claim at once.
* **Accounts.** With `accountRoutes` a worker syncs the shared routes, then every known account one after another
  within the budget (the last active one, then signed-out ones still sending, then the others; not those signed out with
  `FluentAccountData.keep`), opening and closing
  each; it deletes none of them (the app does, after the drain). See [Accounts](accounts.md#background-worker).
* **`fluent_sqflite_background`** (a separate package) schedules it with `workmanager`: its `handleTasks(syncSetup,
  budget: ...)` runs in the callback dispatcher, with a budget per platform. Syncs of packages (`register`) and background
  functions (`addFunction`) share the same task (see its README).
* **Reports.** Every run that did something is stored (`FluentSyncRunReport`: sent, failed, dead, pulled, errors);
  empty runs write nothing. `retryLater` of the report a run returns says whether a later try may fix its errors (no
  answer, 5xx / 408 / 429, a callback or the database that threw), or, without an error, that the app took a database back
  before all of it was synced; not for 401 / 403 or refused data. The app reads the worker runs once (`sync.backgroundRuns()`, also on `status`);
  `keepRuns: FluentRunRetention.untilSeen` (default) deletes them at the next start, at most 100 are kept.
* Change events do not cross isolates. A run of `fluent_sqflite_background` tells the open app which tables it changed:
  their watches read again and unsent changes go out. Every Flutter engine of the process that called `FluentDb.init` hears
  it, also a second one (a push handler). When the app comes back to the foreground it also checks
  `PRAGMA data_version` and tells the screens of synced tables to read again.
* **Pauses of the open app.** After a failure auto sync waits about 5 s, doubling up to 2 min; the network or the user coming
  back ends the pause of a route. A single event entry keeps its own wait (up to 1 h), so an outage does not use up its
  `maxAttempts`, and a `Retry-After` of the server always holds.

### Server answers, errors and run callbacks

* **A server that answers "200" (or the object back).** `FluentSend.ok((e) => api.post(...))`: the entry is sent when
  the future completes; `FluentSend.okBatch(..., max:)` for one call per batch. Throw `FluentSyncException(statusCode:)`
  for HTTP errors so the error class applies (5xx / 408 / 429 back off, 401 / 403 pause, other 4xx refuse). A state
  route's `onPush` returns `FluentPushResult.accepted()` for a plain "200", or `accepted(updated: objects)` when the
  server sends the rows back (stored as synced, nothing is pushed again).
* **`onError: (FluentSyncError e) => ...`** — every failed call with the **original** error and stack (not redacted:
  for Crashlytics / Sentry), the route, the runner (app / worker) and the entries of the call; refusals too. Each
  entry also keeps its last error (`sync.entries()`), and the log gets one `syncFailed` warning per run and route.
* **`account`** — `FluentOutboxEntry`, `FluentSyncBatch`, `FluentPullRequest` and `FluentSyncError` say which account's
  database they come from, so a callback uses the right token: `onPush: (batch) => api.push(batch.changed,
  token: tokenOf(batch.account))`, `onPull: (request) => api.pull(request.since, token: tokenOf(request.account))`,
  `entry.account` in a `FluentSend`. It is `null` for a database that is not an account database. Keep it out of logs.
* **`onSyncStarted: (runner, waiting) => ...`, `onSyncFinished: (report) => ...`** — a run with work starts / ends
  (runs with nothing to do are not announced), in the app and in a worker: `report.waiting`, `sent`, `failed`,
  `dead`, `pulled`, `duration`, `runner`. In a worker this is where a silent notification can be shown.
* **`logEntries: true`** — every entry's outcome at debug level (route, table, key).
* **`FluentSend.http`** for HTTP APIs: return `FluentHttpResponse(statusCode, headers:)` of your client; the codes in
  `success:` (default 200, 201, 202, 204) send the entry, `Retry-After` on 429 / 503 sets the next try, any other code is
  an error of its class. In a state route: `response.ensureSuccess({200, 201})` throws with the status. With your own
  client in `FluentSend.one` / `batch`: `return FluentSendResult.fromStatus(r.statusCode, retryAfter: ...)` decides
  the same way (2xx sent; 408 / 429 / 5xx tried again; 401 / 403 throw, so the route pauses; other 4xx rejected). Tokens
  for the app and its background tasks: `FluentSecrets` in fluent_sqflite_background (encrypted, refreshed once over
  all isolates, dropped after a sign-out).
* **`keepAttempts: n`** keeps the last `n` tries of each event entry (`sync.attempts(entry)`: time, outcome, error,
  app / worker); off by default (each entry still has its last error and the count).
* **Status counts:** `sync.status` carries `pending` (`waiting` for a first / next try + `failed`) and `dead` (refused,
  waiting for `retry` / `discard`) — a badge "3 not sent, 1 error" without `stats()`.

### Parallel sending and live progress

* **`concurrency: n`** on an event route (default 1) keeps up to `n` calls of it in flight; `maxConcurrency` (default 4)
  caps all event routes next to each other in `routes`, which run together (12 waiting entries of two tables with
  `concurrency: 6` each and `maxConcurrency: 12` go at once). The guarantees stay: one row never has two calls in
  flight (its changes arrive in order), `after` holds, each answer is stored as it arrives, a network error, the budget
  or a handover start no new call while the ones in flight end; a crash during parallel calls leaves leased entries
  that go again with the same keys. State routes still run one after the other.
* **`sync.progress`** — what the running sync does, after every call (`FluentSyncProgress`: `running`, `route`,
  `inFlight`, `total` waiting at the start, `sent`, `failed`, `dead`, `remaining`): a progress bar "37 of 120 sent".
  It is made only while someone listens (nothing is kept otherwise), and only in the app.

### Sign-out: `reset`

With account groups ([Accounts](accounts.md)) a sign-out is `FluentDb.signOut()`: each user's sync state lives in their
own files, and unsent changes are sent before the files go (`FluentAccountData` says what happens to both). `reset` is for an app with one shared database.

`await sync.reset()` forgets everything of the sync, so the next user never sends the last one's changes: waiting,
failed and refused entries, the changes of mirrored tables not sent yet (their rows stay and count as synced; an
`unsentChangesDiscarded` warning says how many), the pull state (the next pull asks for everything), deletions a
worker kept, run reports, paused routes. A running call ends first. `reset(keepPending: true)` keeps what waits. The
rows themselves stay: remove them with `clearTable()` / `FluentDb.clear()`. Send first with `syncNow()` when the
changes should reach the server.

### In the app at once, in the background every 30 minutes

```dart
FluentSyncSetup syncSetup() => FluentSyncSetup(
  groups: [...],
  routes: [
    FluentRoute.state<Todo>(onPush: Api.pushTodos, onPull: Api.pullTodos, window: FluentWindow.immediate), // every write
    FluentRoute.event<Order>('status', when: ..., send: FluentSend.ok(Api.setStatus), window: FluentWindow.immediate),
  ],
);

await FluentDb.autoSync(syncSetup);                                         // app: each change is sent at once
await FluentBackgroundSync.schedule(every: const Duration(minutes: 30));    // closed app: about every 30 min
// or only on Wi-Fi / an unmetered network (Android): schedule(every: ..., unmeteredOnly: true)
```

While the app runs it holds the claim, so the background task does nothing then; once the app is gone (its claim runs
out after `leaseFor`, 5 min) the task syncs. Android runs it at the earliest after 15 min; iOS decides when (often
less often), so test it on a device.
