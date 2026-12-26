---
name: fluent-sqflite-sync
description: >-
  Use when the user is syncing fluent_sqflite data with a server or API: watchRemote (cache → server → cache streams,
  FluentRemoteResponse, FluentRemoteEvent phases, store modes, maxAge), FluentSyncable push / pull with
  syncWithServer, FluentSyncBatch, FluentPushResult, FluentPullRequest / FluentPullResult pages, conflict policies,
  server keys (FluentTableConfig.serverKey), remote deletes, tombstones, pendingChanges, retries and watchSyncStatus.
license: Apache-2.0
metadata:
  package: fluent_sqflite
  version: "2.0.0"
---

# fluent_sqflite: sync

Imports: `package:fluent_sqflite/fluent_sqflite.dart` and `package:fluent_sqflite/sync.dart`.

## Rules

- For a screen that shows cached data and refreshes it from a server, use `watchRemote`. For two-way sync of local
  edits, add `with FluentSyncable<T>` to the provider and call `syncWithServer`.
- Never add `is_synced` flags or "dirty" columns: change tracking is automatic (`sync_version`).
- `onPush` returns `FluentPushResult.accepted()` only when the server stored the batch; `FluentPushResult.failed()`
  or an exception keeps everything pending. Return the server's version of new rows in `accepted(updated: [...])`
  (same local key) so they get the server's id; refused rows go in `rejected` (or `reasons: {key: 'why'}`): they stay on
  the device, are not sent again until they change, and nothing is rolled back.
- Show refused rows to the user: `rejectedChanges()` (`FluentRejectedChange`: model, reason, rejectedAt, isNew), then an edit
  (sent by itself), `retryRejected(keys:)` or `dropRejected(key, server:)`.
- `onPull(request)` must return only changes after `request.since` and should set `serverTime` from the server clock;
  for big answers return `hasMore: true` and a `cursor` (passed back in `request.cursor`). Without `serverTime` the
  device clock is used (the `pullClock` hint). `clearTable` / `FluentDb.clear` reset `since` (the next pull is full) and drop pending tombstones (`unsentChangesDiscarded`).
  A local save of a key with a pending tombstone cancels the deletion. `replaceLocally` / `clearLocally` / `watchRemote` keep
  parents that have unsynced descendants.
- Send `batch.deleted` (soft-deleted rows) and `batch.deletedKeys` (permanent deletes, server keys) to the server,
  not only `batch.changed`.
- When the server has its own id next to a local auto-increment id, set `FluentTableConfig(serverKey: ['server_id'])`
  on the model; never match server rows by the local id.
- Local changes not pushed yet win over pulled rows by default; `conflicts: FluentConflictPolicy.merge(...)` merges,
  `.mergeFields()` keeps the fields each side changed (same field: local, or `serverWins: true`), `.keepServer()` drops them. `watchRemote(store: replace)` keeps them too.
- Optional, only when the server has them: `FluentTableConfig(serverVersion: 'rev')` (a nullable column only the server sets) + send
  the version, `batch.idempotencyKey(m)` and `batch.earlierKeys(m)` (deletions: `deletedVersions`, `deletedEarlierKeys`); return
  `FluentPushResult.accepted(updated:, conflicts: [server rows], deletedConflicts: [keys])`: the `conflicts` policy decides, the rest is
  sent again. `return const FluentPullResult.startOver()` when the server forgot its deletions: everything is loaded again, rows it did
  not send go with the last page, unsent ones stay. Never `startOver` for a request without `since` and `cursor`. A server without any of it works as is.
- Pass on HTTP 413 (`FluentPushResult.failed(FluentSyncException('too large', statusCode: 413))` or throw it): the library sends the batch in smaller parts
  and refuses a single row that is still too large. Never split batches inside `onPush`.
- `syncWithServer` calls on one provider never overlap; edits and deletes made during a push are kept and sent next time.
- Report the server's deletions in `FluentPullResult.deletedKeys`; choose what happens locally with `remoteDeletes`.

- A local deletion not pushed yet is a conflict for pulls: `keepLocal` / `merge` skip the server row, `keepServer`
  restores it. Server `createdAt` / `updatedAt` are kept. Never call `syncWithServer` of the same provider from its
  own callbacks (it returns a failed result).

- Paged answers: `watchRemote(fetchPage: (FluentRemoteRequest r) async => FluentRemoteResponse(items, hasMore: ...,
  cursor: ...))`; `mirror` / `replace` delete only after the last page. `syncWithServer` pages pulls (`hasMore` /
  `cursor`) and pushes `batchSize` (500) per call. An interrupted pull goes on after its last stored page with the kept
  cursor (JSON values only; answer an unknown one with a 4xx such as 410, it starts over; 5xx keeps it): use a cursor that stays right while rows change, not an offset.
- Stop a running sync with `syncWithServer(cancel: token)` + `token.cancel()` (`FluentCancelToken`); the result has
  `isCancelled: true` and is not an error. A push answer that arrives after the cancel is ignored: the batch is sent
  again next time.

## watchRemote

```dart
StreamSubscription<FluentRemoteEvent<Article>> sub = articles.watchRemote(
  fetch: () async {
    final http.Response r = await http.get(Uri.parse('$api/articles'));
    if (r.statusCode != 200) return FluentRemoteResponse.failed(r.statusCode, r.body);
    return FluentRemoteResponse([for (final Object? e in jsonDecode(r.body) as List) Article.fromApi(e! as Map<String, dynamic>)]);
  },
  where: FluentFilter.eq('category', 'news'),
  orderBy: 'published_at DESC',
  limit: 50,
).listen((FluentRemoteEvent<Article> e) {
  if (e.hasError) showError(e.error);
  setState(() => _articles = e.items); // e.isFetching: show a refresh indicator
});
```

Phases: `cached` → `fetching` → `fresh` or `failed` (`event.error` is a `FluentSyncException`; the error `fetch` threw is its `cause`); with `keepWatching` (default) later changes re-emit the rows.
`store`: `merge` (default), `mirror` (also delete cached rows of `where` missing from the answer, in one transaction; not with `limit`),
`replace` (swap the rows of `where`; not with `limit`), `none` (do not store). `source`: `cacheThenRemote` (default),
`remoteOnly`, `cacheOnly`. Errors: `retries`, `retryDelay` (no retry on 4xx except 408 / 429), `clearCacheOn: {401}`.
`maxAge: Duration(minutes: 5)` skips the fetch while the stored answer of the same query is younger.
Rows changed while `fetch` runs stay, the rest of the answer is stored. When the library cannot tell what changed (another isolate
wrote, a related table the answer carries changed), it calls `fetch` again, at most twice, then `failed`: `fetch` must be safe to repeat.
Give `fetch` a timeout. Create the stream once in the `State`, never in `build`. With `account:` send that account's token in `fetch`;
a provider's stream without it stops (`failed`, `syncCancelled`) when another account becomes active.

## Push and pull

```dart
class NoteProvider extends FluentProvider<Note> with FluentSyncable<Note> {
  // tableName, modelSample, fromJson ...
}

final FluentSyncResult<Note> result = await notes.syncWithServer(
  onPush: (FluentSyncBatch<Note> batch) async {
    final http.Response r = await http.post(Uri.parse('$api/notes/sync'), body: jsonEncode({
      'changed': [for (final Note n in batch.changed) n.toApi()],
      'deleted': [for (final Note n in batch.deleted) n.id],
      'deletedKeys': batch.deletedKeys,
    }));
    return r.statusCode == 200 ? const FluentPushResult.accepted() : FluentPushResult.failed(r.body);
  },
  onPull: (FluentPullRequest request) async {
    final Uri uri = Uri.parse('$api/notes?since=${request.since?.toIso8601String() ?? ''}&cursor=${request.cursor ?? ''}');
    final Map<String, dynamic> d = jsonDecode((await http.get(uri)).body) as Map<String, dynamic>;
    return FluentPullResult<Note>(
      items: [for (final Object? e in d['items'] as List) Note.fromApi(e! as Map<String, dynamic>)],
      deletedKeys: (d['deleted'] as List).cast<Object>(),
      serverTime: DateTime.parse(d['time'] as String),
      hasMore: d['next'] != null,
      cursor: d['next'],
    );
  },
  conflicts: FluentConflictPolicy.merge((Note local, Note remote) async => local.updatedAt!.isAfter(remote.updatedAt!) ? local : remote),
);
if (!result.isSuccess) debugPrint('sync failed: ${result.errorMessage}');
final int waiting = await notes.pendingChanges();
```

Options: `strategy` (`full` default = push then pull, `push`, `pull`), `where`, `batchSize` (default 500, key order),
`conflicts` (`keepLocal` default, `keepServer`, `merge`, `mergeFields`), `remoteDeletes` (`auto`, `soft`, `hard`, `keep`),
`relationSync`. A call while a sync of the same strategy and `where` runs gets that run's result; other calls wait
for it, then run. Rows edited again while they are pushed go with the next sync. Owned children deleted by a cascade
are reported in `deletedKeys` of their table.

`remoteDeletes` (`FluentRemoteDeleteBehavior`): `auto` (default: trash for `FluentSoftDeletable` models, else delete),
`soft` (trash; models without a trash keep the rows, with a warning), `hard`, `keep` (ignore the server's deletions). The bookkeeping columns are `sync_version` / `synced_version` / `sync_changed_at` / `sync_mark`
(`syncVersionColumn` / `syncedVersionColumn` / `syncChangedAtColumn` / `syncMarkColumn` on the provider rename them). `retries: 3, retryDelay: Duration(seconds: 1)` retries a failed sync with exponential backoff and jitter
(not on 4xx except 408 / 429); sync again from the app's connectivity listener when the device is back online.
A sync never reads uncommitted data: during a `FluentDb.transaction` on the same database it waits for the commit, at most
`FluentConfig.committedReadTimeout` (30 s), then fails with the transient `FluentErrorCode.databaseBusy` (retried by `retries`).

```dart
notes.watchSyncStatus().listen((FluentSyncStatus s) => setState(() => _status = s)); // state (FluentSyncState idle / syncing / failed), pending, rejected, refreshing, refreshedAt, offline, lastSyncedAt, lastError

// The server has its own id: match by it (pull, deletedKeys, watchRemote)
@override
FluentTableConfig get tableConfig => const FluentTableConfig(serverKey: ['server_id']);
```

Synced tables need keys made on the device (text / UUID) or a `serverKey`: auto-increment ids collide between devices
(the library prints a `syncKey` hint).

## Auto sync and background workers

Declare a **top-level** `FluentSyncSetup syncSetup()` (groups, routes, reachability, ready); the app calls
`FluentDb.autoSync(syncSetup)` (instead of `init`), a worker `FluentDb.runSync(syncSetup, budget: ..., cancel: token)`
(`cancel`: the system stops the task; `handleTasks` does it itself).

```dart
FluentRoute.state<Project>(onPush: pushProjects, onPull: pullProjects);                  // mirror (syncWithServer)
FluentRoute.event<Order>('status', when: (old, now) => now != null && old?.status != now.status,
    send: FluentSend.one((e) async => ok(await api.setStatus(e.model!, key: e.key))));   // one entry per change
FluentRoute.event<Order>('complete', when: (o, n) => n?.status == 'done' && o?.status != 'done',
    send: FluentSend.batch(sendAll, max: 10), after: ['status'], window: const FluentWindow(quiet: Duration(seconds: 30)));
```

Event entries are written in the change's transaction (`entry.model`: the row then; `entry.key`: idempotency key, the
same for every try — delivery is at least once). Per row in order; `FluentSendResult.sent / retryLater / rejected`;
network / 5xx / 408 / 429 back off (the entry; three in a row: the route; no answer at all: offline, not counted for
`maxAttempts`), 401 / 403 pause the route (`needsAttention`, `syncNow()` resumes), other 4xx →
`dead` (`retry` / `discard`). Windows: `maxItems`, `quiet`, `maxWait`. `sync.syncNow()`, `sync.status`,
`sync.stats()`, `sync.entries()`, `sync.backgroundRuns()`. The app holds a claim (renewed every 2 min for 5 min, only
while auto sync runs in the foreground): a worker then does nothing; the app's own `syncWithServer` and a sign-out make a
running worker give that database up (3 s wait at most); a worker never deletes (the app applies server
deletions). Reachability: `FluentReachability.host / check / stream` (no plugin in the core; `stream` is listened to again after a restart and for each worker run: pass a broadcast stream). A worker that finds the file locked at open ends the run with `skipped: appActive` (no retry inside the run).
`fluent_sqflite_background`: one system task for the app and its packages. App: `initialize()`, `schedule(every:)`,
`handleTasks(syncSetup, order:, atOnce: 4)`. Package: `FluentBackgroundSync.register(setup, space: db, wake: FluentWake.whenPending)`
at every start, never `Workmanager().initialize`. Own work: `addFunction('name', fn, space:, every:)`, `fn(FluentCancelToken)`,
databases open, its changes are sent in the same run. `setup` / `fn`: top-level, `@pragma('vm:entry-point')`. Look: `status(space:)`,
`wakeUps()`, `runNow()` (debug / profile). Own dispatcher or push: `flush(setup: syncSetup)`.
Android tries a one-off `FluentBackgroundSync.syncWhenOnline` run again when it failed or was skipped (app syncing, offline); iOS does not.

Offline: changes made before `autoSync` starts (or after `stop`) are recorded for event routes once an auto sync ran on the
device; for work before the very first one set `FluentTableConfig(queueBeforeSync: true)`. A row created and deleted before the
server heard of it sends nothing (`collapse: false` keeps every step). A row whose new parent is not on the server, or was
refused, waits, the rest goes on (`waitForParents: false` turns it off; counted in `waitingForParent`). Never sort or hold
back parents and children by hand.

Urgent and heavy routes: `priority: 10` sends first in a run (`-10` last); parents before children, `after` and the order
inside a row stay; it does not change when a route sends (`window`). `sendUnmeteredOnly: true` holds a route's changes on
mobile data, in the app and in the background (`waitingForUnmetered` in status / stats / report; `syncNow` does not override).
It needs `FluentSyncSetup(unmetered: FluentBackgroundSync.isUnmetered)` (or the app's connectivity plugin), else
`FluentConfigException`. Loads, `onlineOnly` writes, own `syncWithServer` and signed-out accounts are not held. Never skip
heavy rows inside `onPush` by hand.

Photos and files: `final String ref = await notes.keepFile(path)` copies the file next to the database; store `ref` in a text field (or a
JSON list) and `save`. Show it with `await notes.fileOf(note.photo)` (`null`: load it from the server). Send it with
`onUpload: (FluentUpload f) async => (await api.upload(f.file, key: f.key)).url` on the route (or `syncWithServer`): it runs before the
row is sent, and what it returns replaces `ref` in the row. Always pass `f.key` to the server (the same for every try). A missing copy
(`fileMissing`) or a 4xx refuses the row (`rejectedChanges`). Never upload inside `onPush`, never store the picker's path. Text now and photos over
Wi-Fi: a table of its own for the photos with `sendUnmeteredOnly`. Drafts that must survive a restart belong in a table. Not in `FluentDb.backup`.

Screens: `FluentRoute.state(refreshAfter: Duration(minutes: 5), ...)` + a plain `watch` (or `watch(refreshAfter:)`, the shortest counts):
old rows show at once and are loaded behind them, one request for all screens. `FluentDb.refresh<T>()` loads now (pull-to-refresh,
never throws: check `isSuccess`). Run time: `sync.setRefreshAfter<T>(d)`. `watchRemote` only for queries of their own.
`FluentRoute.state(mode: FluentTableMode.onlineOnly)` (`sync.setMode<T>(mode)`): reads wait for the server, writes go there first;
without it `FluentErrorCode.offline` and nothing is saved. Not inside `FluentDb.transaction`. Default `offlineFirst`.

Live data (websocket, push notification): the app owns the connection and calls `FluentDb.applyLive<T>(items:, deletedKeys:, serverTime:,
account:)`. It follows the rules of a pull (the route's `conflicts` / `remoteDeletes`) and updates `watch`. Always pass `serverTime` (late
data is dropped) and the `account` the connection was opened for. Never `save` such rows: they would be sent back. After a reconnect call
`FluentDb.refresh<T>()`. Never throws: check `isSuccess`.

Types: `FluentAutoSync` (the handle), `FluentAutoSyncStatus`, `FluentSyncStats` / `FluentRouteStats`, `FluentOutboxEntry`
(`FluentOutboxStatus`: pending, sending, sent, failed, dead, discarded; `FluentOutboxKind`: row, delete, event),
`FluentSendResult` (`FluentSendOutcome`), `FluentSyncRunReport` (`FluentSyncRunner` app / worker, `FluentSyncSkip`
appActive / offline / notReady / budget, `retryLater`: a later try may fix the errors), `FluentRunRetention.untilSeen` / `.duration(d)`.

**Background callbacks run without the app** (own isolate): create the HTTP client and read the token (storage)
inside the callback, never from app state: `FluentSecrets` (fluent_sqflite_background) is made for this —
`final s = await FluentSecrets.account(id).session(); ... s.refresh('token', fetch: ...)` (one fetch over all
isolates, `null` after a sign-out). Own HTTP client: `return FluentSendResult.fromStatus(r.statusCode, retryAfter: d)`
(2xx sent, 408/429/5xx retry, 401/403 pause the route, other 4xx rejected). `FluentSend.ok(fn)` / `okBatch(fn, max:)` for a server that answers "200";
throw `FluentSyncException(statusCode:)` for HTTP errors. `FluentPushResult.accepted()` / `accepted(updated: echo)`.
`onError: (FluentSyncError e) => crashlytics.recordError(e.error, e.stackTrace)` (original error, entries, runner);
`account` on `FluentOutboxEntry` / `FluentSyncBatch` / `FluentPullRequest` / `FluentSyncError`: the account whose
database it is (`null`: not an account database) — pick the token by it, never log it.
`onSyncStarted(runner, waiting)` / `onSyncFinished(report)` (sent, failed, dead, pulled, duration); `logEntries: true`.
App at once + background every 30 min: `window: FluentWindow.immediate` on the routes and
`FluentBackgroundSync.schedule(every: Duration(minutes: 30))`.
`FluentSend.http((e) async => FluentHttpResponse(r.statusCode, headers: r.headers), success: {200, 201, 202})`
(`Retry-After` honoured; `response.ensureSuccess()` in `onPush`). Sign-out: `sync.reset()` (forgets entries, unsent
changes, pull state; `keepPending: true` keeps them; rows stay). `keepAttempts: 5` + `sync.attempts(entry)`
(`FluentSyncAttempt`). Status: `pending`, `waiting`, `failed`, `dead`. Background on Wi-Fi only:
`FluentBackgroundSync.schedule(unmeteredOnly: true)`; only for heavy routes: `sendUnmeteredOnly`.
Parallel: `FluentRoute.event(..., concurrency: 4)` + `FluentSyncSetup(maxConcurrency: 8)` (one row stays in order,
`after` holds). Live progress: `sync.progress` (`FluentSyncProgress`: running, route, inFlight, total, sent, failed,
dead, remaining; lazy, app only).
