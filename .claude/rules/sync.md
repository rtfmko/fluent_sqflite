---
paths:
  - "**/sync/**"
  - "lib/src/sync/**"
  - "test/provider/sync/**"
---

# Sync

- Mixins/extensions: `relations/`, `soft_delete/`, `timestamps/`, `sync/` (`FluentSyncable`). Sync internals live in
  `parts/sync/fluent_sync_core.dart` (versions, pull) and `fluent_sync_rows.dart` (sync tables, tombstones). Every local write of a syncable table must go
  through `_setRows` / `_writeRows` / `_hardDeleteWhere` so `sync_version` / tombstones stay right; writes received
  from the server pass `synced: true` (`TableHelper.syncWrite`). Rows and deletions are matched with the server by
  `_serverKey` (`FluentTableConfig.serverKey`, else the primary key); only a `syncWithServer` pull moves the `since`
  (`applyPull(rememberAs:)`). `watchRemote` (`parts/fluent_watch_remote.dart`) is the cache → server → cache stream;
  both share the retry rule in `utils/fluent_retry.dart`.
- `watchRemote` = `_RemoteWatch` (the load) next to `_LiveQuery` (the core of `watch`, in `crud/fluent_watch.dart`). An answer must never
  undo what changed since its request: `_FetchLog` (`parts/sync/fluent_fetch_log.dart`) logs changed keys with TEMP triggers on the main
  connection, asked inside the storing transaction. Code that removes cached rows on purpose runs in `_FetchLog.forgetting`; code
  that learns of a server deletion without changing a row calls `_FetchLog.note`. Own events are known by `FluentTask.origin` (a zone
  value, `FluentEngine.originKey`). Prepare rows before the transaction and pass them on (`prepared:` / `ready:`).
- Offline core. `synced_version`: 0 never sent, -2 first try running / without an answer, -3 later tries, -1 the server knows the row; a refusal
  turns -2 back to 0. Refused = `sync_changed_at` < 0 (minus the time); any local write clears it. Use the filters `_unsynced`, `_unsettled`,
  `_pending`, `_refusedRows`, `_sendable`, never compare the columns by hand. Event entries: `version` = 1 says "a try ended without a clear answer"
  (then the server may know it: no collapse, no coalescing). `parts/sync/fluent_early_changes.dart`: outbox records of status `early` (no route) from tables in
  `__fluent_event_tables`; `adopt` turns them into entries. `parts/sync/fluent_parent_waits.dart`: `__fluent_outbox_waits`, `fluentEntryWaits(alias)` (every
  query that picks or counts entries to send uses it), `_unsentLives` (collapse). A worker writes at open only when early records exist.
  `FluentSyncProcess` answers only "surely gone"; every callback of the app goes through `FluentNetworkGate` (`db.network` in tests).
- Sync engine 2 (`lib/src/sync/engine/`): `FluentDb.autoSync` / `runSync` run `FluentSyncEngine` (one per isolate) over
  `FluentRoute.state` (`syncWithServer`, change tracking stays `sync_version`; `sync_changed_at` and the random `sync_mark`,
  part of the idempotency key, set in the same statement) and `FluentRoute.event` (entries in `__fluent_outbox`, written by `parts/sync/fluent_outbox.dart` inside
  the write: `_writeRows` / `_setRows` / soft delete / restore / hard delete call `_capturing*` when the provider has
  captures; the outermost write captures). Typed callbacks live in the route classes (generic variance: never read
  `route.onPush` from the engine). Bookkeeping SQL goes through `provider.bookkeeping(write:)`; never `UPSERT` (old
  Android SQLite). One executor per file: the claim row in `__fluent_sync_owner` (one conditional `UPDATE`); entries
  being sent are leased. Between any two calls to the server the engine asks `_mustStop` (budget, `cancel`, claim lost or
  wanted); every outcome is stored only while the entry's lease is still ours. The app's own `syncWithServer` and sign-outs
  take the claim through `FluentManualClaim`; auto sync passes its claim on to calls still running (`_inherit`). Every transaction that stores rows of an
  answer asks `stillHeld` first and drops them when another executor had the database meanwhile. No claim may be longer than `clockWrongAfter` / 2. A worker reads the claim of the database it sends for before every call, the others every
  500 ms (`_lookForHandover`): no statement per database per call. `applyPull` stores a page, its deletions (`FluentPullDeletes`) and its cursor
  in one transaction. Internal reads of whole rows go through `_wholeRows` / `outboxRows` (Android's 2 MB window). A worker sets `FluentLifecycleHooks.workerMode` (no schema change, telemetry, maintenance or
  deletion); the engine stops in `FluentLifecycleHooks.beforeClose`.
- Loads and modes: `sync/engine/fluent_sync_engine_loads.dart` (`_loadDue`, `_load`: one load per route, joined by everybody; `_settle`) and
  `parts/sync/fluent_load_watch.dart`. The age is `loaded_at` in `__fluent_sync_state` (`pullState().loadedAt`), written only by a complete pull.
  Every open `watch` registers in `FluentLoadWatch`. `FluentOnlineGate` on the provider (set by the app's engine only) stands before the
  reads and writes of `_onlineReads` / `_onlineWrites` in `_run`: a new action of the app goes into one of these sets. Code of the library
  that reads or writes for itself runs in `FluentOnlineGate.locally` or `FluentEngine.libraryCall`.
- Route order: `_ordered` sorts by `FluentRoute.priority`, then `_neededFirst` pulls parents and `after` routes ahead.
  `sendUnmeteredOnly`: asked with `_askUnmetered` (only for `_ruled` routes: not retired accounts) before a route sends and
  between calls; `_Route.held` keeps `_nextDue` on the slow recheck. Manual calls, loads and online-only writes are not
  held. The background package arms a second task (`unmetered`) when only held changes are left, and the
  app does not set the usual one again after that run (setting `held`; a new write does).
- Server rows (`parts/sync/fluent_server_rows.dart`). `__fluent_sync_base`: the last server version of rows with an unsent change, only for tables
  that merge by fields (`_keepsServer`; the row with an empty key marks the table). A new way to change rows locally that does not go through
  `_setRows` / `_writeRows` calls `_keepBefore` first; one that updates metadata before `_setRows` calls it before that and passes `kept: true`. A kept
  version counts only while its `version` equals the row's `synced_version`. `__fluent_live`: server times of live rows, dropped by the next complete
  pull with a server time. `applyLive` runs in `_exclusive` (no sync of the table next to it) and never moves `since`.
- A push the server finds too large (413, `fluentIsTooLarge`): `pushBatch` in `_sync` halves it (`FluentSyncBatch.part`), `markUnsent` takes `markSent` back
  first (nothing was applied), so a row refused as too large counts as new. After a refusal the rest of the batch is read again: rows below it wait.
- Full load (`parts/sync/fluent_full_load.dart`, after `FluentPullResult.startOver`): rows not received yet have `sync_mark` = -1 (`_unseenMark`). Every
  write of a row takes the mark away, also a synced one (`_versionSet`); a new raw write of server data has to do the same. The last page
  (`applyPull(endsFullLoad:)`) removes what still has it. A pull without `since` looks for marks first.
- Row versions (`parts/sync/fluent_row_versions.dart`, only with `FluentTableConfig.serverVersion`): the column is the version the local row is
  based on. Local saves never write it (new rows: NULL). A row or tombstone kept over the server's one takes its version only where
  the conflict policy decided (`applyPull(based:)`), not for `watchRemote`. Keys of tries with an unknown outcome: `entry_key` of the `row` records
  of the outbox and `base` of tombstones (column added on demand). A row the server deleted has no version (`_forgetVersions`). After a conflict the
  change gets a new mark (a new idempotency key).
- A pull or `applyLive` that keeps an unsent change over a server row with other values, or over a server deletion, gives the change a new mark too
  (`_renewKept`, `_renewTombstones`; `beginFullLoad` for all unsent changes), with or without versions: the server may have applied it, lost the answer, and taken a
  newer change since; the old key would make the next push a repeat. A row that comes back equal keeps its key.
- Files (`parts/sync/fluent_files.dart`, folder: `utils/fluent_file_folder.dart`): copies in `<db path>-files`, records in `__fluent_files` (made with the first
  file, so a database without files runs no statement for them). Everything that renames, moves or deletes a database file does it to
  the folder too (`FluentFileFolder.move` last, `deleteOf`; `_mainFilesIn` counts a folder left alone). A pushed row never holds a local name: `pendingSyncBatch(withFiles:)`
  sets such rows aside, stage 2 of `_sync` and `_sendFiles` (event entries, alone in their call) upload, then `resolveFiles` / `resolvePayload`. `resolveFiles` is no
  change of the row (no version, mark or capture). Only `purgeFiles` deletes copies, never a worker, and none kept in this run (`_FileNames.kept`).
