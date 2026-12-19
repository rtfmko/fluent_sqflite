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
- Sync engine 2 (`lib/src/sync/engine/`): `FluentDb.autoSync` / `runSync` run `FluentSyncEngine` (one per isolate) over
  `FluentRoute.state` (`syncWithServer`, change tracking stays `sync_version`; `sync_changed_at` set in the same
  statement) and `FluentRoute.event` (entries in `__fluent_outbox`, written by `parts/sync/fluent_outbox.dart` inside
  the write: `_writeRows` / `_setRows` / soft delete / restore / hard delete call `_capturing*` when the provider has
  captures; the outermost write captures). Typed callbacks live in the route classes (generic variance: never read
  `route.onPush` from the engine). Bookkeeping SQL goes through `provider.bookkeeping(write:)`; never `UPSERT` (old
  Android SQLite). One executor per file: the claim row in `__fluent_sync_owner` (one conditional `UPDATE`); entries
  being sent are leased. A worker sets `FluentLifecycleHooks.workerMode` (no schema change, telemetry, maintenance or
  deletion); the engine stops in `FluentLifecycleHooks.beforeClose`.
