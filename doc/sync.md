# Sync

Imports: `package:fluent_sqflite/fluent_sqflite.dart` and `package:fluent_sqflite/sync.dart`.

Two tools: `watchRemote` for "show the cache, refresh it from the server" screens, and `FluentSyncable` for full
two-way sync of local changes.

What your server has to do for sync: [Server contract](server_contract.md).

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
again after every change, keeping the last phase; a local change made while `fetch` runs shows at once too.

* `store`: `merge` (default: save the fetched rows), `mirror` (also delete cached rows of `where` the answer does not
  contain), `replace` (swap the cached rows of `where` for the answer), `none` (do not store; `fresh` carries the
  answer). `mirror` and `replace` need the full set: with `limit` they work as `merge`. Rows with local changes not sent
  yet keep them (the fetched version is skipped, like in a pull); rows are matched by the server key.
* `source`: `cacheThenRemote` (default), `remoteOnly` (no `cached` event), `cacheOnly` (no fetch).
* `retries` / `retryDelay`: exponential backoff with jitter; HTTP 4xx other than 408 / 429 are not retried.
* `clearCacheOn: {401}`: those statuses also remove the cached rows of `where`; the next `syncWithServer` pulls everything again.
* `includeExpired` (default `true`): expired rows are shown until the fetch replaces them.
* Rows are matched by `serverKey` (below). Local changes not sent yet (`FluentSyncable`) are never overwritten or
  deleted, and the `since` of `syncWithServer` is not touched (except by `clearCacheOn`).
* Give `fetch` a timeout: without one, a server that never answers leaves the stream in `fetching`.
* Make the stream once, in the `State`, not in `build`: every new stream asks the server again.

**Changes while the server is asked.** The answer is about the time of the request, so it never undoes what happened since.
Rows edited, deleted, created, pulled or pushed meanwhile (raw SQL too) stay as they are; the other rows of the answer are
stored, in one request. Of two requests of the same query the later one wins, whichever answers first. Sometimes the
library cannot tell what changed: another isolate wrote to the file, or a table changed whose related models the answer
carries. Then it drops the answer and calls `fetch` again, at most twice; the cached rows stay on screen (`fetching`). When
that call fails, or the tables change during every call, the event is `failed`, the cache stays and does not count as fresh.
A row that `INSERT OR REPLACE` in your own SQL removes through a `UNIQUE` column (not the key) is not noticed.

`maxAge` skips the fetch while the cache is fresh: when the same query (`where`, `limit`, with a limit also `orderBy`)
stored an answer less than `maxAge` ago, with or without `maxAge`, the stream goes straight to `fresh` with the cached rows. Call again without `maxAge` for pull-to-refresh.

```dart
posts.watchRemote(fetch: api.posts, maxAge: const Duration(minutes: 5));
```

No store mode brings back a row deleted on the device whose deletion was not pushed yet. `cancel()` of the
subscription returns at once; an answer that arrives later is ignored.

A big answer can come in pages: pass `fetchPage` instead of `fetch`. It receives a `FluentRemoteRequest` (`page`,
`cursor`) and returns a `FluentRemoteResponse` with `hasMore` and `cursor` while more pages follow. Each page is
retried on its own and stored when it arrives. The first page shows at once (`fetching`), the others together at the end.
`mirror` and `replace` delete the cached rows the server lacks only after the last page; a failing page, a cancel or
a store error in between keeps the pages stored so far and deletes nothing (the last page and the deletions are one
transaction). `replace` deletes permanently, `mirror` softly when the model has soft delete. `store: none` collects all pages. A server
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
  (`rejected`, with `reasons`: they stay on the device and are not sent again until they change, see [Offline](#offline-what-is-queued-sent-and-held-back); counted in `result.rejected`). `FluentPushResult.failed` or an exception keeps
  everything pending.  A push commits a "sent" marker (`synced_version` below 0) before `onPush`: a change whose answer is lost (cancel, failure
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
  runs wins and stays pending), or `.mergeFields()` (both sides keep what they changed, see below).
* **During a push:** a row edited meanwhile gets only the server key from the answer and stays pending; a row deleted
  meanwhile leaves a tombstone (so the server learns about it). Calls of `syncWithServer` on one provider run one
  after the other; one with the same strategy and `where` shares the running result.
* **A push the server finds too large** (HTTP 413, returned as `FluentPushResult.failed(FluentSyncException(..., statusCode: 413))` or thrown): the batch
  goes again in halves, with the same keys and in the same order, and the next batches of the sync start with the size that fitted. A single row that is still too
  large is refused like any other (`rejectedChanges`), the rest goes on. A write of an online-only table is one call and just fails.
* **Conflicts found by the server** (optional): see [Row versions](#row-versions-serverversion).
* **A server that forgot its deletions** (optional) answers a pull with `FluentPullResult.startOver()`, see below.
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

### Merging field by field: `mergeFields`

```dart
FluentRoute.state<Job>(onPush: pushJobs, onPull: pullJobs, conflicts: const FluentConflictPolicy.mergeFields());
```

You change the title offline, a colleague changes the note: after the next sync the row has both changes. Without this option the
row of the device stays whole and is sent as it is, so the note of the colleague is lost.

* A field both sides changed keeps the local value; with `mergeFields(serverWins: true)` the server's.
* When the merge leaves nothing to send, the row counts as sent.
* A field is a column. A map or list stored as JSON in one column is one field, a reference (`one`, `oneOf`) too. Lists of related rows
  inside the model are not merged; give their table a route of its own.
* To compare, the library keeps the last server version of a row while it has an unsent change, and of no other row. That is one more
  write when a row is changed first. A row that was changed before the option was used is kept whole.
* The table remembers the option, so changes made after a restart, before the sync starts, are merged too. Auto sync with another policy
  for the table turns it off.
* `onPush` still gets whole rows. Deletions follow `keepLocal`.

### Row versions: `serverVersion`

Optional, for a server that can tell which version of a row a change was made from. Without it, or with a server that does not look
at versions, everything works as above, and of two devices that change one row between two pulls the last push wins.

```dart
class Job extends FluentStorable {
  // ... int? rev: a nullable field only the server sets
  @override
  FluentTableConfig get tableConfig => const FluentTableConfig(serverVersion: 'rev');
}

onPush: (batch) async {
  final PushAnswer a = await api.push([
    for (final Job j in batch.changed) {...j.toApi(), 'key': batch.idempotencyKey(j), 'earlier': batch.earlierKeys(j)}, // j.rev goes along
  ]);
  return FluentPushResult.accepted(updated: a.saved, conflicts: a.newerRows, deletedConflicts: a.deletedIds);
},
```

* The server answers a change made from an old version with its current row in `conflicts` (or the key in `deletedConflicts`) and does
  not apply it. `conflicts:` of the route or call decides, as for a pull, and what is left of the change is sent again in
  the same sync, based on the new version. `FluentSyncResult.conflicts` counts them.
* A change that meets a new conflict three more times waits for the next sync, and this one fails (`isSuccess: false`); the
  rest was sent and pulled.
* Saving a model never writes the column. A row that is new on the device, or that the server deleted, has no version.
* A push whose answer was lost is no conflict with yourself: send `earlierKeys` along (`deletedEarlierKeys` for deletions,
  next to `deletedVersions`).
* The column is a nullable text or number. Any other is ignored with a `serverVersionIgnored` warning.
* In an online-only table a conflict refuses the write: nothing is saved, and the rows are loaded again.

What the server does: [Server contract](server_contract.md#row-versions-optional).

### The server starts over: `startOver`

```dart
onPull: (request) async {
  final res = await api.changes(since: request.since, cursor: request.cursor);
  if (res.statusCode == 410) return const FluentPullResult.startOver(); // it no longer knows what changed since then
  ...
},
```

Optional. The table is loaded from the start in the same sync. The old rows stay visible, and only with the last page the rows
the server did not send go, as `remoteDeletes` says. Changes not sent yet, refused rows, their files, and rows changed while it loads
stay. A load that breaks off goes on with the next sync. `onPull` has to give every row the device may keep, and a server that says
"start over" to a request without `since` and `cursor` makes the sync fail instead of running forever.

### Live data from the server: `applyLive`

Your app owns the websocket or the push notification; the library stores what came and the open screens show it:

```dart
socket.stream.listen((text) {
  final Map<String, dynamic> m = jsonDecode(text as String) as Map<String, dynamic>;
  FluentDb.applyLive<Job>(
    items: [for (final Object? j in m['changed'] as List) Job.fromJson(j! as Map<String, dynamic>)],
    deletedKeys: (m['deleted'] as List).cast<Object>(),
    serverTime: DateTime.parse(m['at'] as String),
    account: userId, // the user this connection was opened for
  );
});
```

* The rules are those of a pull: a row with an unsent local change is handled as `conflicts` says, a deletion as `remoteDeletes` says.
  Without these arguments the table's route in auto sync decides. Nothing is sent back to the server.
* Pass `serverTime`, the time of the change on the server. Data older than the last complete pull, or than live data of the same row, is
  dropped, also after a restart. Repeated data changes nothing. Without the time the last call counts. Only a pull that returns
  `FluentPullResult.serverTime` can be compared.
* A push has no server time: a message sent before your own push and arriving after it may show the old value until the next pull.
* A call waits for a running sync of the table, and calls are stored in their order. Inside a transaction or a sync callback of the table it
  fails instead of waiting for itself.
* The next pull asks for the same changes as without live data, so a lost message is no lost change. After a reconnect call
  `FluentDb.refresh<Job>()`.
* Data for a user who signed out or was removed is not stored.
* It never throws: look at `isSuccess`.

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

`FluentSyncStatus`: `state` (`idle`, `syncing`, `failed`), `pending`, `rejected` (refused by the server), `lastSyncedAt`, `lastError`,
`refreshing` (rows are being loaded now), `refreshedAt` (when they were last loaded completely, kept over restarts) and `offline`
(the server cannot be reached). It updates when a sync starts or ends, when the connection changes and after every local write.

The statics `FluentDb.syncWithServer<Note>(...)`, `FluentDb.watchRemote<Note>(...)`, `FluentDb.pendingChanges<Note>()`,
`FluentDb.watchSyncStatus<Note>()`, `FluentDb.rejectedChanges<Note>()`, `retryRejected` and `dropRejected` do the same.

Both directions work in portions: `onPull` pages through `hasMore` / `cursor` (`since` moves only after the last
page), `onPush` gets `batchSize` changes (default 500) per call in key order. Refused rows stay on the device and wait for the app, and a failed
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

### Fresh rows on a screen: `refreshAfter` and `refresh`

Say once, on the route, how to load a table and how old its rows may get. Screens use a plain `watch`.

```dart
FluentRoute.state<Todo>(onPush: pushTodos, onPull: pullTodos, refreshAfter: const Duration(minutes: 5));

FluentDb.watch<Todo>(orderBy: 'id');                                               // shows the rows on the device, loads old ones behind them
FluentDb.watch<Todo>(orderBy: 'id', refreshAfter: const Duration(seconds: 30));    // this screen wants them fresher
await FluentDb.refresh<Todo>();                                                    // now, however young (pull-to-refresh)
sync.setRefreshAfter<Todo>(const Duration(hours: 1));                              // at run time, e.g. to save data
```

* Rows older than `refreshAfter` are loaded when a screen opens, while it stays open, when the app comes back to the foreground and
  when the network does. Younger rows are not asked for, also not after a restart. A table nobody watches is loaded by the
  triggers only (start, resume, back online), and only when it is old.
* The shortest time of the route and the open watches counts. All screens share one request; `refresh`, `syncNow` and a
  running load too. The tables of loaded relations are kept fresh by the times of their own routes.
* `Duration.zero`: every screen loads when it opens, but an open one does not load by itself. An open screen never loads more than
  once a second.
* `refreshAfter` takes the place of `pullEvery` and `pullMinInterval` for its table; without it (`null`) they work as before.
* `refresh` never throws: look at `isSuccess`. It sends nothing; `sync.syncNow()` sends and loads.
* `setRefreshAfter` holds for every account until auto sync stops; it is not stored.
* Use `watchRemote` for a query of its own (a search, one page), a route for a table.

### Offline first or online only: `FluentTableMode`

`offlineFirst` (default): reads show the device's rows, writes are saved at once and sent later. `onlineOnly`, for data that must not
be old or saved without the server (stock, payments):

```dart
FluentRoute.state<Payment>(onPush: pushPayments, onPull: pullPayments, mode: FluentTableMode.onlineOnly);

try {
  await FluentDb.save(payment);
} on FluentException catch (e) {
  showError(e.code == FluentErrorCode.offline ? 'No connection. Nothing was saved.' : e.message);
}
sync.setMode<Payment>(FluentTableMode.offlineFirst); // at run time; changes that wait stay in the queue
```

* A read waits for the server (rows younger than `refreshAfter` are fresh enough) and fails without it. A `watch` reports the error and
  shows its rows after the first load that works.
* A write is tried on the device and taken back, sent with `onPush` in one call, and saved for good only when the server took all of
  it. No answer: `FluentErrorCode.offline`; a refusal: `syncFailed` with its reason; nothing is saved. When the server took a part, or
  the answer was lost, the next load shows what it has. Changes that waited from before go first.
* A write inside `FluentDb.transaction` is refused: the transaction would hold the database until the server answers. A read inside one
  shows the device's rows.
* A generated key is the one the device gives; let the server take it, or use UUIDs.
* Rows saved through the model of another table (relations), `attach` / `detach`, raw SQL that writes and what a sync callback writes
  go through the queue as usual.
* The mode needs a running auto sync: before it starts and after `stop()` the table is a plain one.

### Offline: what is queued, sent and held back

* **From the first write on.** Once an auto sync had an event route for a table, its changes are recorded from
  `FluentDb.init` on, also before `FluentDb.autoSync` runs and after its `stop()`: the next auto sync (or a worker) asks each
  `when` about them, in their order and with their time. Before the very first auto sync on a device the library does not
  know the routes: set `FluentTableConfig(queueBeforeSync: true)` on the model when the user can work before it (e.g. before
  signing in). The changes stay in the file until an auto sync starts; `false` never records.
* **Created and deleted offline: nothing is sent.** When a row is deleted for good before the server heard of it, its
  waiting entries go away with the deletion, over all event routes joined by `after`. An entry that was tried and got no clear
  answer counts as known to the server: the deletion is sent then. When no route wants the deletion (`when` is false), nothing
  is dropped. `collapse: false` on a route keeps every step (a journal, analytics). State routes and `syncWithServer` do the
  same; a new row in the trash is not sent either, until it is restored.
* **Refused by the server: kept, marked, not sent again.** Nothing is rolled back. The row keeps its local values, the reason
  is stored, and the app decides:

  ```dart
  for (final FluentRejectedChange<Note> r in await notes.rejectedChanges()) {
    print('${r.model.id}: ${r.reason}'); // r.rejectedAt, r.isNew
  }
  await notes.save(edited);                       // a correction is sent by itself
  await notes.retryRejected(keys: [7]);           // sends it as it is (all without keys:)
  await notes.dropRejected(7, server: serverRow); // gives the change up; a row the server never had is deleted
  ```

  `onPush` names them in `FluentPushResult.accepted(rejected: [7], reasons: {8: 'title is empty'})`.
  `watchSyncStatus()` counts them in `rejected`, auto sync in `dead`. Refused entries of event routes are listed by
  `sync.entries()` (`retry`, `discard`).
* **Children wait for their parent.** A row whose parent row (a relation) is new and not on the server yet, or was refused,
  waits; every other row goes on. It goes as soon as the server has the parent, or the parent is deleted or dropped. `waitForParents: false`
  on a route turns that off for its rows. `waitingForParent` in `sync.status` and `sync.stats()` counts them.
  A mirrored child (state route) does not wait for a parent sent by an event route.
* **Tests.** `db.network.offline()`, `.serverDown()` and `.loseAnswers()` of `fluent_sqflite_test`: see [Testing](testing.md#network).

### Urgent routes and Wi-Fi only

```dart
FluentSyncSetup syncSetup() => FluentSyncSetup(
  groups: [...],
  routes: [
    FluentRoute.state<Photo>(onPush: Api.pushPhotos, sendUnmeteredOnly: true), // heavy: waits for Wi-Fi
    FluentRoute.event<Order>('status', when: ..., send: ..., priority: 10),    // urgent: leaves first
    FluentRoute.event<Click>('analytics', when: ..., send: ..., priority: -10), // after everything else
  ],
  unmetered: FluentBackgroundSync.isUnmetered, // or ask your own connectivity plugin
);
```

**`priority`** (default 0) is the order inside a run: a higher number sends first, equal ones in the setup order, also
across accounts. What the order protects stays: a parent table goes before its child, a route named in `after` before the
one that waits for it (such a route is pulled ahead with the urgent one), and the changes of one row go as they were
made. It does not change *when* a route sends; for that use `window` (`FluentWindow.immediate`). A change made while a
run is going on goes with the next run.

**`sendUnmeteredOnly`** holds the changes of a route while the network costs money. They stay in the queue, survive a
restart and are counted in `waitingForUnmetered` of `sync.status`, `sync.stats()` and the run report; the other routes go
on. `syncNow()` does not push them over mobile data.

* **Who knows the network.** Dart cannot tell without native code, so the setup asks `unmetered`, in the app and in a
  background worker alike. `fluent_sqflite_background` has `FluentBackgroundSync.isUnmetered` (Android: a network the
  system does not call metered; iOS: not cellular, not a hotspot, not in Low Data Mode). A route with the rule and no
  `unmetered` fails `autoSync` with a `FluentConfigException`. A check that throws counts as metered.
* **It is about the queue.** Loads (`onPull`, `refresh`), the server-first writes of `FluentTableMode.onlineOnly`, your
  own `syncWithServer` calls and `watchRemote` use any network. An account that signed out sends its last changes on any
  network too: its data is deleted afterwards.
* **When they go.** At the next run on an unmetered network: after a change, on resume, on `syncNow()`, when a
  `FluentReachability.stream` says online, and else the app asks again every minute while it is open.
* **In the background.** The same rule. With `fluent_sqflite_background` and `wake: FluentWake.whenPending`, Android
  gets a task that waits for an unmetered network once nothing else is left to send; iOS has no such condition, each run
  looks at the network after the wake-up.
* **Tests.** `db.network.mobileData()` and `db.network.wifi()`.

### Photos and other files

A file waits for the network together with its row, and goes to the server before it:

```dart
// The user picked a photo, with or without a network:
final String photo = await notes.keepFile(picked.path); // a copy next to the database
await notes.save(Note(title: 'Receipt', photo: photo)); // an ordinary text field

// On a screen: the local copy while it is there, else the server's.
final File? local = await notes.fileOf(note.photo);

// The upload is your own call. What it returns takes the place of the file in the row.
FluentRoute.state<Note>(
  onPush: Api.pushNotes,
  onUpload: (FluentUpload f) async => (await Api.upload(f.file, key: f.key)).url,
);
```

`keepFile` gives a text such as `fluent-file:<uuid>.jpg` for a text field, or for a list or map stored as JSON. `onUpload` is
also on `FluentRoute.event` and `syncWithServer`. `FluentUpload` has `file`, `length`, `key`, `table`, `rowKey` and `account`.

* **Order.** Rows without files go first, then each row right after its own files. `onPush` and `send` never see the
  name of a local file, only what `onUpload` returned; the row in the database holds that name from then on.
* **Once.** `key` is the same for every try of one file: a server that stores it with its answer keeps the file once, also
  when the answer was lost ([server contract](server_contract.md#files)). A file the server has is not sent again, also
  when the call for the row failed after it or two routes send the row.
* **A file that cannot go.** A copy that is missing or cut (`fileMissing`), or a 4xx (413: too big), refuses the **row**: it stays
  with its reason (`rejectedChanges()`, or `dead` for an event entry) until you put another file, or `null`, into the field.
  No network, 401, 403, 408 and 429 end the sync, and everything waits. Another error (5xx) skips that row until the next sync; three in
  a row end it.
* **Edits meanwhile.** A row deleted or given another photo before the file left does not send the old one. A row in the
  trash is sent without uploading its files. An event route sends every entry with the file it was made with.
* **Clean-up.** Your original is never changed or deleted. The copy goes a day after it was sent, and one that no row and no
  waiting entry names after a day or two, but never in the run of the app that kept it. So save a draft that has
  to survive a restart in a table. `clear`, `deleteDatabases` and the removal of an account delete the files too.
* **Wi-Fi and priority** are rules of the route: `sendUnmeteredOnly` and `priority` hold for the row with its files. To send the
  text at once and the photos over Wi-Fi, give the photos a table of their own. A run that ends early (the system, the budget,
  Wi-Fi lost) stops between two files; an upload that was cut starts again from its beginning.
* **Without `onUpload`** the rows of a state route wait and the sync reports why; an event route sends the entry as it is and warns.
* **Limits.** Only the row's own fields count, not those of nested models. A name is good only in the database (the account)
  that keeps the file. `FluentDb.backup` copies the database, not the files.
* `files` in `FluentSyncResult`, `sync.stats()` and its routes counts the files sent.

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
  worker that finds a live claim does nothing (`skipped: appActive`); so does one that finds the database file locked when it opens it (the app or another connection holds it; debug log only, no retry inside the run: the next try is the worker's next period, and a lock held by something other than the app skips every run until released). A killed app or worker holds nobody up: on
  Android and iOS the claim names its process, and when that process is surely gone the next sync takes over at once (on other
  platforms, or in doubt, it waits until the claim runs out). An app that starts while a worker runs asks it to hand over: the worker finishes its call and stops.
  `syncWithServer` called by the app does the same for its database: the worker ends the call it is in, stores the answer
  and goes on with its other databases (when it is sending from another one, it notices within half a second). The app waits for it at most 3 s, then sends itself with the same idempotency
  keys, so a worker that hangs holds nobody up. A worker's own claim lasts 1 min, renewed every 20 s.
  Such a call keeps the database until it ends, also when auto sync stops or the app goes to the background meanwhile;
  calls at the same time share the claim, and cancelling one does not end the wait of the others.
* **A late answer is dropped.** An executor that lost the database while a call ran (a frozen app, a hanging worker) does
  not store the page it gets, nor the rows of `updated`: the other one may have stored newer ones. Only the server keys of
  pushed rows are kept. Auto sync and workers ask again in the next run; `syncWithServer` fails with that reason (`retries` tries again).
* **Entries in flight.** What a sync is sending is leased too: a worker killed during a call leaves its entry, sent again (same key)
  at once when its process is surely gone, else after the lease runs out.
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
* **Status counts:** `sync.status` carries `pending` (`waiting` for a first / next try + `failed`; `waitingForParent` of them wait for their parent row) and `dead` (refused,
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
// for heavy routes only on Wi-Fi: FluentRoute(sendUnmeteredOnly: true), see "Urgent routes and Wi-Fi only"
// the whole task only on Wi-Fi (Android): schedule(every: ..., unmeteredOnly: true)
```

While the app runs it holds the claim, so the background task does nothing then; once the app is gone (its claim runs
out after `leaseFor`, 5 min) the task syncs. Android runs it at the earliest after 15 min; iOS decides when (often
less often), so test it on a device.
