---
paths:
  - "lib/src/core/fluent_provider/**"
  - "lib/src/core/fluent_db/**"
  - "lib/src/utils/**"
  - "lib/src/models/**"
  - "test/provider/**"
  - "test/db/**"
  - "test/utils/**"
---

# Provider, filters, reads, writes, transactions, keys

- `lib/src/core/fluent_provider` — `FluentProvider<T>`, the per-table DAO, split into `part` files. CRUD:
  `parts/crud/fluent_read.dart` / `fluent_write.dart` / `fluent_remove.dart` / `fluent_watch.dart` (public API, builds
  a `FluentTask` with the final filter), `fluent_execute_crud.dart` (executors), `parts/fluent_crud_helper.dart` and `fluent_crud_{write_rows,delete,errors}.dart`
  (visibility, `_writeRows`, soft delete / restore cascade, `_updateFields`, `_sqlError`). The same API is mirrored
  by `FluentDb.*<T>` statics and the active-record extensions in `utils/fluent_extensions.dart`.
- `FluentSingle` (one row per table): `parts/fluent_single_rows.dart` points the stored row at the saved model, then
  `_writeRows` writes it as usual; the unique index `__fluent_single_<table>` is kept by the schema sync.
- Filters are type-safe via `FluentFilter` (`lib/src/utils/fluent_filter.dart`). Conditions that need the provider
  (`related`, `search`) are `FluentDeferredCondition`s: the clause holds `\u0001<n>\u0001` markers, `and` / `or`
  renumber them, the provider writes them as SQL when the task runs (`parts/relations/fluent_relation_filter.dart`,
  `_withDeferredResolved`; code that builds SQL itself calls `_resolveRelated`). Full-text indexes live in
  `parts/schema/fluent_full_text.dart` (FTS table + triggers, `__fluent_fts` meta).
- Reads: every read hides soft-deleted and expired rows through `_visibility()` (relations: `_relationVisibility`);
  the trash scope (`_TrashScope`, a zone value set by `provider.trash` / `withTrash`) shows trashed rows,
  `includeExpired: true` shows expired rows. Writes go through `_write` (open
  transaction or a new one, typed errors); never use `db.transaction` directly in provider code — use
  `_runInTransaction` / `FluentTransactionScope.inTransaction`, so calls inside join instead of deadlocking.
- Big rows: Android 7.0 to 8.1 returns a row over the `CursorWindow` as `NULL`s in every column, without an error. The
  connection wrapper turns that into the "Row too big" error of later versions (`fluent_engine/fluent_silent_window.dart`,
  on where `FluentSilentWindow.needed`), so read through the library's connections; `_readRows` then reads by `keyRows`
  in chunks (`fluent_big_rows.dart`). Test with `test/helpers/silent_window_factory.dart`.
- Transactions: `FluentTransactionScope` (zone value) holds the open transaction; `executor` returns it,
  `FluentDbInternals.executeTask` runs tasks directly inside it. `save` never writes `deleted_at` / timestamps (the row writer does).
  `auto` relations are decided in `_decideAuto` (graph pass 2) from all declarations + schemas; the resolved type
  lives on `FluentRelationLink.type` — use `link.type` / `link.isList`, never `link.relation.type`.
- Merging saves: every helper field that changes how a save writes (`saveStrategy`, `conflictOn`, `syncMode`,
  `syncWrite`) must be equal (`_adjacentSaves`). An action handled in `_executeInMain` must complete its caller on
  error too. Emptying a synced table also resets `__fluent_sync_state` / `__fluent_fetch_state`.
- `orderBy` from callers is checked when the task runs (`_checkedOrderBy` in `_queryTask`): columns only, never raw SQL.
  SQL words newer than the device's SQLite are rewritten where the
  statement is built (`fluentSqliteAtLeast`; `NULLS FIRST|LAST`: `_portableOrder`, every `ORDER BY` of an `orderBy`
  goes through it). Phones run SQLite with `DQS=3` (a double-quoted name that is no column is a string): `_checkNames`
  (`parts/fluent_name_check.dart`) fails such names in filters / `orderBy` before SQLite sees them; indexes the library
  creates are checked with `PRAGMA index_info`. Test that path with `test/helpers/dqs_factory.dart`. Prefer one `ALTER TABLE` over a
  rebuild (`_removeInPlace`); a rebuild recreates views, triggers (also of other tables) and the app's own indexes.
- Filter values stay Dart values (`FluentFilterArgs` keeps the column of each argument); they are converted per column
  only when SQL is built: every `whereArgs` sent to sqflite goes through `_sqlArgs` (`_args`). Long user lists
  (`FluentFilter.ids` / `inList` / `notInList` over `FluentFilterInternals.maxListArguments`) are deferred conditions
  that become a temporary table of the task (`parts/fluent_value_lists.dart`): code that resolves a filter itself
  calls `_flushValueLists` before its statement (SQL built before the task: `_resolveDetached`). The
  arguments of the written filter are counted over all levels (`_withinLimit`). Deferred conditions put
  every value into `fingerprint` (read collapsing). Lists of keys sent to SQL are chunked below `_maxParamsPerChunk`.
- Changes to the app's models that only hold after a commit (e.g. `deletedAt` after a save) go through
  `FluentTransactionScope.whenCommitted`; a rolled-back savepoint drops its pending events and those changes.
  Generated keys are injected at once (later calls of the same transaction need them).
- Key values: keys from users, models or the server are Dart values (converted once by the key column); values read
  from rows are stored values and are never converted again (`stored:` on `_keyFilterOf` / `_keysFilterOf` /
  `_tupleFilter`, `_storedId`, `_dartIdOf`). Match keys (`_valuesKey(columns, values)`) normalize by column affinity.
- Keys: `buildJson` wins over the key the library keeps (`metadata`); a key a `conflictOn` save replaced
  (`forceKey`) wins while `buildJson` still returns the value it replaced (`_keyValue`, used by `primaryKeyValue`,
  `key` and the row writer).
- Nested `FluentDb.transaction` calls run in a SAVEPOINT (`FluentTransactionScope.savepoint`); reads a transaction
  adopts run in their caller's zone and are awaited before the commit.
- Nested writes: `FluentTransactionScope.inTransaction` joins with a SAVEPOINT (sent lazily: `scope.txn` is a
  `_FluentLazyTxn` that prepends pending SAVEPOINT / RELEASE statements to the next statement or batch; a rollback is
  always its own `execute`, never batched, and always `FluentTransactionScope.rollbackToSql`: sqflite takes any statement
  starting with `ROLLBACK` for the end of the transaction, and iOS then drops it); a scope is `closed` after its body, and
  every task starts in a zone cleaned of the caller's task / read / transaction scope. `init` / `close` / `restart` /
  `deleteDatabases` are serialized. The `autoRelations` hint is published by `keepOneToOneSides` (after the stored
  one-to-one sides are read), not by the graph build.
- Types: built-in Dart ↔ SQLite conversions live only in `utils/fluent_type_codecs.dart` (`FluentTypeCodecs`, tags
  shared with `_fs_metadata` / `FluentValueKind`); a column has one path — explicit converter, enum converter from
  `enumValues`, or its value-kind codec. Never add type special cases to the sanitizer or the mapper.
  A stored number does not say its unit: `_microsecondColumns` names the columns in microseconds (`timestampMicros`), never the
  library's time columns; the snapshot records them and a start whose model reads another unit is refused (`schema.md`, "Time units").
  What a stored form cannot hold is a value note of the row (`FluentTypeCodecs.noteOf`, key `noteKey(column)` in `_fs_metadata`: code that
  copies, renames or replaces metadata keys handles both, `columnOfKey`); a text with a NUL marks itself (`escapeNul` / `unescapeNul`).
- Registry: one model type / provider class may serve several tables (`_FluentProviderIndex.allByModel` /
  `allByProvider`); lookups by type must fail with `ambiguousProvider` then. Change events and watchers are keyed by
  database + table (`FluentChangeEvent.dbName` / `table`), never by model type.
- Read path: the engine lends a pooled read-only connection to each read task (`FluentReadScope`, picked up by
  `FluentProvider.executor`); code running in a read task must never write (create bookkeeping tables at init, e.g.
  `prepareSyncTables`). Rows become models only through `_FluentRowPlan` (`parts/fluent_row_mapping.dart`,
  `_mapRows`): sliced across frames on the UI isolate (the background isolate was removed in dev.8.1); `_mapRows` pauses through `_FluentSlicer` (same rule as save preparation). Build the plan in the class (`_plan`), not
  in an extension — extensions only know the static `T`.
