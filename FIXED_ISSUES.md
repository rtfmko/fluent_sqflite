# fluent_sqflite: fixed issues

Bugs found and fixed, and work finished, during the 2.0 rework, kept as history. Open bugs live in `KNOWN_BUGS.md`,
planned work in `TODO.md`. When a known bug is fixed (with a test),
move it here.

## dev.9 server contract: "start over" and row versions (2026-12-26)

* `FluentPullResult.startOver` (`parts/sync/fluent_full_load.dart`) and `FluentTableConfig.serverVersion` with
  `FluentPushResult.accepted(conflicts:, deletedConflicts:)` (`parts/sync/fluent_row_versions.dart`), both optional for the server. Tests:
  `test/provider/sync/start_over_test.dart`, `row_version_test.dart`, `sync_contract_fuzz_test.dart` (random changes on both sides, lost
  answers, killed at random moments, against servers with and without versions).
* `FluentSecrets.deleteStore` / `reset` asked who uses the store before they locked it (since dev.8.4): a write made in between went into the store
  that was then deleted. `_clear` locks first. Tests: "right after" in `secret_final_audit_test.dart` and `space_secrets_test.dart`. Found by CI.
* A push that is too large (413) goes in halves: `pushBatch` in `fluent_syncable.dart`; test: `too_large_test.dart`.
* `deleteDatabases`: a watch read between the "empty" event and the deletion kept the old rows; the event is sent again after the files are gone.
  Test: `test/db/lifecycle_mutation_test.dart`. Found as a test that failed only on a busy machine.
* Found by the random test, also without versions: after a lost push answer, a newer change by another device and a pull, the next push counted as
  a repeat and both sides stayed different. `_renewKept` (`parts/sync/fluent_sync_rows.dart`); test: `lost_answer_test.dart`.

## dev.9 files of rows (2026-12-25)

* `keepFile`, `fileOf`, `onUpload`, `FluentUpload`, `fileMissing`, the `files` counters. Tests: `test/provider/sync/files_test.dart`,
  `files_routes_test.dart`, `files_crash_test.dart` (killed at every write), `test/accounts/account_files_test.dart`.

## dev.9 route priority and unmetered sends (2026-12-25)

* `FluentRoute.priority` and `sendUnmeteredOnly` with `FluentSyncSetup.unmetered`, `FluentBackgroundSync.isUnmetered`, the second Android
  task for held changes, the `waitingForUnmetered` / `conflicts` counters. Tests: `test/provider/sync/route_priority_test.dart`,
  `unmetered_test.dart`, `test/accounts/account_route_rules_test.dart`, `packages/fluent_sqflite_background/test/shared_run_test.dart`,
  `background_task_rules_test.dart`.

## dev.9 merge by fields and live data (2026-12-25)

* `FluentConflictPolicy.mergeFields` and `applyLive` (`parts/sync/fluent_server_rows.dart`). Tests: `test/provider/sync/merge_fields_test.dart` (with
  random edits on both sides against a three-way merge in Dart), `live_data_test.dart`, `sync_big_rows_test.dart` (rows over Android's window).

## dev.9 loads on the route (2026-12-25)

* `refreshAfter`, `refresh`, the screen status and `FluentTableMode` (`lib/src/sync/engine/fluent_sync_engine_loads.dart`,
  `parts/sync/fluent_load_watch.dart`). Tests: `test/provider/sync/refresh_after_test.dart`, `online_only_test.dart`.
* An online-only write runs twice on the device: once rolled back to see what it changes, once for good after the server took it. No
  transaction is open while the server is asked.

## dev.9 offline core (2026-12-25)

* No wait after a crash or a kill: claims and leases name their process (`lib/src/sync/engine/fluent_sync_process.dart`: `/proc` start time on
  Android, `sysctl` on iOS); in doubt the claim runs out as before. Tests: `test/provider/sync/sync_takeover_test.dart`; kill, abort and power
  cut on the Android 8.0 and 16 emulators.
* Changes before auto sync (`parts/sync/fluent_early_changes.dart`), collapse of rows the server never got, children that wait
  (`parts/sync/fluent_parent_waits.dart`), refused rows kept with their reason. Tests: `offline_queue_test.dart`, `offline_edges_test.dart`,
  `offline_end_to_end_test.dart` (a kill before every write; `FLUENT_CRASH_ALL=1` checks every state), `test/accounts/account_offline_test.dart`.
  On the Android 8.0 and 16 emulators: 14 runs with a real kill in the edits before auto sync, in the edits offline (or a power cut) and
  during a call, with lost answers: server and phone held the same rows, each change applied once.
* Found on the way: an entry whose call got no answer looked "never sent" after a reset of its tries and could be replaced (`coalesce`).

## dev.9 watchRemote: new load core (2026-12-25)

* An answer undid what changed during the request (H1), also through a push, a pull or a newer request (M1); `clearCacheOn` kept `since`
  and the `maxAge` time (H2, M3); a stream of a provider object stored the next account's rows (H3); local writes did not show during
  a fetch (M2), every page read all rows again (M5); a load without `maxAge` did not count (M4); a clock set back (L1), another order
  with a limit (L2), paged `replace` into the trash (L3); the example made the stream in `build` (M6).
  Tests: `test/provider/sync/watch_remote_fetch_test.dart`, `test/accounts/watch_remote_account_test.dart`.
* Which rows changed is logged by temporary triggers while a request runs (`parts/sync/fluent_fetch_log.dart`). Measured on a Mac: about
  1 ms per load of one row, 0.3 ms at 100 rows, 40 ms at 10 000 rows (215 → 255 ms). Not measured on a phone.

## dev.8.4 spaces and databases added at run time (2026-12-25)

* `FluentSpace` (own folder, queue, accounts, settings, secrets), owner mark, `private`, `previousName`, `addGroups`, `addProviders`:
  `doc/spaces.md`. Tests: `test/spaces`, `packages/fluent_sqflite_background/test/secrets/space_secrets_test.dart`.
* Found on the way, Android: after a schema change of an open database each connection answered the next read with the old column
  names. Test: `test/spaces/growth_test.dart`, "reads made before an addition ..." (on a device).
* `FluentDb.accountStatus` of a closed account could keep an old count of unsent changes when another connection wrote to its file
  within the resolution of the file time (seen on Android 8.0). The count of a file written in the last 2 s is not kept. No data was
  at risk: `signOut` and `moveAccount` look into the open databases. Tests: `test/accounts/account_status_cache_test.dart`.

## dev.8.4 audits of spaces, accounts, secrets and the shared run (2026-12-25)

* Spaces: `previousName: ''` took a file of the app that had one table name in common; two spaces opening one file at once closed it
  for each other; `resetOnSchemaError` deleted a damaged file whose owner cannot be read; `accounts()` before `init` made the
  registry and so blocked its move; a `close` called right after a second `init` made that one fail; the app's registry was not
  taken over without declared account groups; a full disk failed the start of a file that only lacked the mark. Tests: `test/spaces/space_edges_test.dart`.
* Accounts, some older than 8.4: a killed sign-out left data and secrets; a plain sign-out dropped unsent changes of an earlier
  sign-in and their token; no sign-in after a sign-out during a background sync; a damaged registry stopped every start; a late drain
  check, a move cut at its end, a worker on a moving account. Tests: `test/accounts/account_edges_test.dart`, `account_registry_test.dart`.
* Account removal: a put-off split of `signIn(fresh: true)` took the database of the user signed in by then, and outlived `removeAccount`;
  a call with `account:` made a deleted file again, or failed while the account opened; the warning of a deadline that ran out while the app was
  closed counted 0 changes; a claim written before the clock went back held up removal and sign-in. Tests: `test/accounts/account_edges_test.dart`.
* Shared background run: `whenPending` waited for the slowest clock task; an unreadable list cancelled the task; a function hanging in a
  transaction kept the run open; one killed process switched a sync off. Tests: `packages/fluent_sqflite_background/test/shared_run_test.dart`.
* Secrets: a move made an expiring token permanent and could replace a newer one; a refresh wrote over a newer value. Test:
  `packages/fluent_sqflite_background/test/secrets/secret_life_test.dart`.

## dev.8.4 sync and background audit (2026-12-24)

* H1 / H2: a row over Android's window failed the push and the entries of an event route. Tests: `test/provider/sync/sync_big_rows_test.dart`; on a device `packages/fluent_sqflite_background/example/integration_test/worker_stop_test.dart`.
* H3: deletions a worker leaves for the app were stored after their page and could outlive the row's return. Test: `test/provider/sync/sync_deferred_deletes_test.dart`.
* H4, M2, M3, M6: budget, handover and a lost claim were looked at between tables only; an answer could be stored for an entry another run had taken. Tests: `test/provider/sync/sync_stop_rule_test.dart`, `test/db/busy_wait_test.dart`.
* M1: an interrupted paged pull started from the first page every time. Test: `test/provider/sync/sync_resume_pull_test.dart`.
* M5: a task WorkManager stopped went on syncing and kept the claim. Tests: `packages/fluent_sqflite_background/test/fluent_background_sync_test.dart`, `worker_stop_test.dart` (a device).
* L1: the app's `syncWithServer` and a worker sent the same changes at once. Test: `test/provider/sync/sync_give_way_test.dart`.
* L4: an idempotency key could repeat after an older copy of the file was put back. Test: `test/provider/sync/sync_mark_test.dart`.
* M4: a skipped one-off run (`syncWhenOnline`) counted as done and was lost. Test: `packages/fluent_sqflite_background/test/background_task_rules_test.dart`.
* L2: a task in the app's isolate (iOS) closed the `FluentSecrets` the app had open. Test: the same file.
* L3: a worker read the claim of every database before every call. Test: `test/provider/sync/sync_worker_cost_test.dart`.
* L5: a paged `watchRemote` held the answered keys in memory; over 5000 go to a temporary table. Test: `test/provider/sync/remote_pages_keys_test.dart`.
* The secrets store had a busy wait of its own that knew no budget and did not cover its open; it uses `FluentBusyWait`. Test: `packages/fluent_sqflite_background/test/secrets/secret_busy_wait_test.dart`.
* `FluentDb.moveAccount` failed on rows and entries over Android's window. Test: `test/accounts/move_big_rows_test.dart`.
* A worker went on sending an account after `signOut` with `keep` / `deleteNow`. Test: `test/accounts/account_worker_test.dart`.
* Android 8: after a database of dev.8.3 got the cursor columns, the next pull did not go on from its last page (a statement
  prepared before `ADD COLUMN` answers with the old columns once). Test: `test/provider/sync/sync_resume_pull_test.dart` on a device.
* Audit of the step: an executor that lost its claim during a call still stored the page or the `updated` rows it got; the claim is
  asked for in the storing transaction. A `syncWithServer` of the app lost the claim when auto sync gave it back; it counts as
  a user of it now. The limit for "a clock that went back" was `leaseFor` x 2, below the library's own claims of 5 and 10 min.
  A cancelled call ended the wait of another one. A worker that gave a database up reported a plain success. Tests: `test/provider/sync/sync_claim_test.dart`, `packages/fluent_sqflite_background/test/background_task_rules_test.dart`.
* Audit of the step: a 5xx answer to a kept cursor started the pull over. Test: `test/provider/sync/sync_resume_pull_test.dart`.
* Audit of the step: the files of a removed account were deleted when its database could not be asked who syncs it; the calls of auto sync
  kept idle accounts open past `closeIdleAfter`. Tests: `test/accounts/sign_out_drain_test.dart`.
* Audit of the step: `moveAccount` read up to 500 unsent entries at once, however big. Test: `test/accounts/move_big_rows_test.dart`.
* Audit of the step: a model's own column `sync_mark` was taken over without a word. Test: `test/provider/sync/sync_mark_test.dart`.
* Work finished: `FluentAccountData.sendAndKeep`, and `keep` sends nothing until the next sign-in. Tests: `test/accounts/sign_out_drain_test.dart`, `account_worker_test.dart`, `account_registry_test.dart`.

## dev.8.3 values (2026-12-24)

* `-0.0` read back as `0.0` (SQLite before 3.55), a local ISO time in the repeated hour one hour early; both get a note in `_fs_metadata`. Test: `test/provider/mapping/value_notes_test.dart`.
* iOS / macOS: sqflite cuts a text at a NUL; it is stored escaped. Test: `test/provider/mapping/nul_text_test.dart`.
* Audit: the first form of the escape needed the row's metadata, so a key with a NUL was changed by the second save of its model, pushed deletions and references carried the escaped key, and a renamed column or a group showed it. The escaped text marks itself now. Test: `nul_text_test.dart`.
* Audit: `oldName` renamed the column but not its keys in `_fs_metadata`: type tags (the UTC flag; before dev.8.3 too) and notes were lost. Test: `value_notes_test.dart`.
* Audit: a note of `x` took the metadata key of a column named `+x`. Test: `value_notes_test.dart`.
* Audit: an older version that wrote `0.0` over a `-0.0` left the note, so the value read back as `-0.0`; the note has the key such a version clears. Test: `value_notes_test.dart`.
* Audit: a raw write into the repeated hour was moved by the note of the old value. Test: `value_notes_test.dart`.
* `restoreColumns` into another name left the type tags and notes under the old one. They move with the values, also when the target had a value or the old name is in use again. Test: `value_notes_test.dart`.
* A field update of `created_at` / `updated_at` with a `DateTime` followed the table's `dateTimeFormat`; these columns are always milliseconds. Test: `test/provider/schema/time_unit_test.dart`.
* Work finished: `FluentDateTimeFormat.timestampMicros`; a table that holds times changes to or from it only with a step (`FluentDbMigration.dateTimeFormat`), else `migrationRefused`. Tests: `time_unit_test.dart`, `time_unit_relations_test.dart`.
* Audit: the first form of the format converted stored times by itself at the start. That deleted the children and links of a `DateTime` key as orphans, multiplied times by 1000 twice (a converter of the app that stored microseconds, a file without a snapshot), skipped them (an archived column in microseconds), and emptied a file with `resetOnSchemaError` when two times became equal in a `UNIQUE` column. The automatic conversion is gone; every case ends in right times or the error. Tests: `time_unit_test.dart`, `time_unit_relations_test.dart`.
* Audit: a read-only file with times in a column without a declared kind opened in the wrong unit and read wrong dates. Test: `time_unit_test.dart`.
* A `defaultValue` with a NUL failed the open (it ended the SQL statement). Test: `nul_text_test.dart`.
* The `precisionLost` text was built and redacted for every saved row (20 000 rows: 669 instead of 314 ms). Test: `value_notes_test.dart`.

## dev.8.3 second audit of dev.8.2 (2026-12-24)

* The chunk reader measured and cut texts with `LENGTH` / `SUBSTR`, which stop at a NUL character: the value came back cut and the next save stored it so. It reads bytes now (`_readChunks`, `_decodeText`). Tests: `test/provider/crud/big_rows_test.dart`, `silent_window_test.dart`.
* `insertOnly` left out the lookup of expired rows while this connection knew of none; a row another connection had written was skipped. The one lookup of existing rows tells the expired ones too. Test: `test/provider/crud/spared_calls_test.dart`.
* The 999 parameters were counted without the lists inside related conditions. The written filter is counted now (`_withinLimit`). Tests: `test/provider/crud/parameter_limit_test.dart`, `test/provider/relations/relation_filter_resolution_test.dart`.
* A generated rowid 0 counted as a skipped insert. Test: `test/provider/crud/ignored_insert_test.dart`.
* `FluentSingle`: another object kept the created-at time of the one it replaced. Test: `test/provider/crud/single_test.dart`.
* `FluentSilentWindow`: a write between a read and its count looked like a lost row. A read that cannot be repeated by key (a raw query, a search, an aggregate) runs once more before it fails (`_readRows`). Test: `test/provider/crud/silent_window_test.dart`.

## dev.8.2 old Android (2026-12-23)

* The 1.x link columns were renamed with `RENAME COLUMN` on every SQLite; before 3.25 the open failed. The link table is copied there. Test: `test/provider/schema/legacy_names_test.dart`.
* A rename onto the name of an archived column, on the rebuild path (SQLite before 3.25, or a rebuild for another reason), copied the archive over the renamed values. Now a `FluentArgumentException`. Test: `test/provider/schema/schema_guarantees_test.dart`.

## dev.8.2 limits (2026-12-23)

* Android 7.0, 8.0 and 8.1 return a row over the 2 MB window as `NULL`s in every column (the key too) without an error; Android 9 and later throw. The connections of the library count the real `NULL` rows when a result has one and raise the later versions' error (`FluentSilentWindow`), so `find*` reads in chunks and nothing is saved back as `null`. Test: `test/provider/crud/silent_window_test.dart`.
* `loadRelations` of a model whose own row is over the window failed with `rowTooBig` (related rows were read in chunks already). Test: `test/provider/relations/big_children_test.dart`.
* `findMaps(columns:)` and `pluck` read big values by key in chunks (also `distinct`). Test: `test/provider/crud/big_projection_test.dart`.
* `orderBy` with `NULLS FIRST` / `LAST` failed before SQLite 3.30; rewritten there (the default place only loses the words).
* 999 parameters are counted over a whole filter: lists in nested groups, `not` and related conditions, and several key lists.
* Caps removed, a `costlySetting` warning above them: `maxOpen` 16, `closeIdleAfter` 10 min, `readConnections` 4, `maxDepth` 8 (past 8, cycles in the data stop). Tests of all: `test/regressions/limits_dev82_test.dart`, `test/accounts/account_pool_test.dart`, `test/db/db_settings_mutation_test.dart`.

## dev.8.2 audit (2026-12-23)

* Re-audit before the commit: a new install failed `init` on an old migration step with several statements in one string, which never runs there; the check is for pending steps only. Test: `test/db/execute_multi_statement_test.dart`.
* Re-audit: `resetOnSchemaError` still recreated the file when `onMigrate` threw an error that was not an `IOException` or a `TimeoutException` (an HTTP client's). What `onMigrate` throws keeps the file now; a SQL error or constraint inside it still counts. Test: `test/db/reset_on_schema_error_failures_test.dart`.
* Re-audit: the fix of L5 reported the stored rowid -1 as skipped on every platform; only Android answers -1 for a skipped row. Test: `test/provider/crud/ignored_insert_test.dart`.
* Re-audit (found by the device run of the trigger test): Android builds SQLite with `legacy_alter_table`, so the upgrade from the 1.x names renamed a table and left the link table referencing the old name; every later save of a link failed with `no such table`. `_repointLinkTables` rebuilds such a link table. Test: `test/provider/schema/legacy_names_test.dart`.
* Re-audit: on SQLite before 3.25 the copy of a link table (1.x names) dropped the app's triggers on it. Test: `test/provider/schema/legacy_names_test.dart`.

* Event routes: `_capturingRows` read a skipped row before the write but not after it, so `insertOnly` of an existing row queued a `delete` entry. Test: `test/provider/sync/outbox_skipped_write_test.dart`.
* H1: the guard for a transaction SQLite ended itself read sqflite's `closed` from `_FluentBusyTxn`, which did not have it, so it was off on every file database (and with `FluentStatementCounter`). Test: `test/engine/sqlite_rollback_file_test.dart`.
* M1: `resetOnSchemaError` recreated the file on a full disk, an I/O error, a read-only file and `open_failed`; the causes that count are a list now (`_recreateFixes`). Test: `test/db/reset_on_schema_error_failures_test.dart`.
* M4: Android deleted damaged files whose header was intact (a damaged schema: silently, a new empty database). Checked through a read-only connection before every writable open (`FluentLifecycleHooks.openConnection`). `fullFileCheck: false` limits the check to header, size and schema (`KNOWN_BUGS.md`). Test: `test/db/android_corrupt_file_test.dart`.
* M5: account files in a relative `directory` were looked up from the process folder; every path comes from `FluentLifecycleHooks.databasePath` now. Test: `test/accounts/relative_directory_split_test.dart`.
* L1: `_renameDb` moved the side files first and took a `-wal` a crash had left at the target for a stale one. The main file goes first now, `_finishRename` brings a half-moved database together, and a split takes a key whose file names are free. Test: `test/accounts/split_crash_wal_test.dart`.
* H2: `androidWalEnabled: true` (dev.8.1) turned on Android's connection pool: `PRAGMA foreign_keys` and temporary tables of the library's connection were missing on the others (child rows deleted by a rebuild, `no such table: __fluent_list_…`). Every writable open says `androidWalEnabled: false`, and `_runSchemaTransaction` checks foreign keys on the transaction's own connection. Tests: `test/db/android_wal_pool_test.dart` (phone), `test/db/foreign_keys_guard_test.dart`, `test/db/open_path_audit_fixes_test.dart`.
* N1: a WAL file was switched to `truncate` at every open in real apps. The connection of the damage check stays open until the writable one is ready, so SQLite refuses the switch. This also fixed two tests that failed on the phone since dev.8.1 (a `-journal` left after a close, `journal_mode = WAL` sent again). Test: `test/db/android_wal_app_factory_test.dart`.
* Background sync: a worker's state route that met a held file reported `databaseBusy` as an error of the route (`_runState` took it for a failure; only errors thrown outside a route gave way). Found by `sync_isolates_fuzz_test` on the phone (4 of 50 runs on dev.8.1). Test: `test/provider/sync/sync_engine_audit_test.dart`.
* `planMigrations` of a damaged file gave a raw `DatabaseException` on iOS and the desktop (found on the iPhone simulator); now `databaseCorrupt`. Test: `test/db/android_corrupt_file_test.dart`.
* M2: `execute` with several statements ran only the first on the Android and iOS plugins. Refused now (a `;` in a trigger body does not count), also in a string of a migration's `rawSql`, as a `FluentArgumentException` so `resetOnSchemaError` keeps the file. Test: `test/db/execute_multi_statement_test.dart`.
* M3 and the iOS backup: `FluentDb.backup` copied the live file, which dropped SQLite's POSIX locks and gave a WAL copy that iOS could not open read-only. `VACUUM INTO` writes the copy (`_copyDatabase`). Tests: `test/db/posix_lock_test.dart`, `test/db/backup_checkpoint_test.dart`.
* L3: `REPLACE` through `execute` fires no delete trigger; the full-text indexes of the tables it names are rebuilt in the same transaction. Test: `test/provider/schema/full_text_replace_test.dart`.
* N2: nested parentheses of chained filters overflowed the parser before SQLite 3.46; a chain of one operator is flat. LM1 / L4: two short lists, or a long list with many updated columns, passed 999 arguments; lists move to temporary tables when joined, wide updates run by key chunks. Test: `test/provider/crud/parameter_limit_test.dart`.
* L5: an insert a trigger ignored gave the model the key -1 on Android. Test: `test/provider/crud/ignored_insert_test.dart`.
* Android 11: the failed FTS5 probe kept its table name, so the FTS4 probe failed with "already exists" and no full-text index was built (found by the device suite on an emulator). Tests: `test/provider/schema/full_text_*`.

## sqflite 2.4.8 round (2026-12-22)

* E6 (device probe): `FluentDb.transaction` returned normally with lost writes when SQLite ended the transaction itself (`ROLLBACK` conflict handling, `RAISE(ROLLBACK)`) and the body caught the error; now `transactionRolledBack`. SQLite errors are mapped by extended result code. Tests: `test/engine/sqlite_rollback_test.dart`, `test/provider/crud/sql_error_mapping_test.dart`.
* E4 / E5: WAL backups (`pauseQueue` + copy gave an empty / stale file) are `FluentDb.checkpoint` / `FluentDb.backup`; `execute` of PRAGMA and `RETURNING` ran as a statement and failed on Android (now a query); `execute` refuses `BEGIN` / `COMMIT` / `SAVEPOINT`. `_renameDb` hardening: no stale `-wal` / `-shm` after an account move, a failed rename restores the side files (no direct test of `_renameDb` yet: `TODO.md`). Test: `test/db/backup_checkpoint_test.dart`.
* Open path: a worker isolate shared the app's native connection and its close closed it; debug builds rolled back another isolate's transaction when a connection opened; Android plain opens switched a WAL file to truncate and deleted `-wal`; `user_version` stamped every time; `open_failed` before the first unlock failed every worker run. Tests: `test/db/open_path_audit_fixes_test.dart`, `packages/fluent_sqflite_background/test/secrets/secret_open_options_test.dart`, `example/integration_test/worker_connection_test.dart` (device: Samsung and iOS simulator pass).
* Busy waits blocked the holder's `COMMIT` in the same process (Android 12 / 12), and the layered retries (4 x 5 s, 250 ms / 5 s open budget) were unpredictable; fixed by `FluentBusyWait` (`busyTimeout` = total wait, `databaseLocked` warning, cancellation on close). `FluentDb.planMigrations` waits for a busy file (was in `KNOWN_BUGS.md`) and reports `databaseBusy`. Tests: `test/db/busy_wait_test.dart`, `test/db/busy_lock_test.dart`, `test/db/open_busy_audit_fixes_test.dart`, `example/integration_test/worker_connection_test.dart`. Device: a save waits 3 s for a holder (3121 ms Samsung / 3096 ms simulator); `busyTimeout` 1 s fails after 1026 / 1141 ms; `close` cancels.

## dev.8.1 audit rounds (2026-12-21)

* macOS NUL cut: the `precisionLost` warning for a text with a NUL also fires with the sqflite plugin on macOS (FFI stays off). Test: `test/utils/nul_cuts_default_test.dart`.
* Enum default / backfill: with `storeEnumsAsNames: false` the backfill and `defaultValue` were written as the index of the enum in the wrong form; `fluentSqlLiteral` and `FluentDbColumn.sqlDefinitionWith` take `enumsAsNames`. Test: `test/provider/schema/enum_backfill_test.dart`.
* `FluentStatementCounter`: uninstall, `txn.database`, `WHERE` null, `BEGIN` and `execute` classification. Test: `test/utils/fluent_statement_counter_test.dart`.
* Sync engine audit: `moveAccount` dropped unsent event entries of an account whose routes failed to join or whose engine stopped; a worker's locked open recognized by result code; `FluentReachability.stream` listened again after a restart (broadcast stream needed); `stableFor` in `FluentClock` time; `Retry-After` bounded to `[0, fluentMaxRetryDelay]`; deferred deletions removed only for applied keys. Tests: `test/provider/sync/sync_engine_dev8_audit_fixes_test.dart`, `test/accounts/move_account_routes_audit_fixes_test.dart`.
* Write path audit: rows of saves without relations, pulls and refreshes are prepared before `BEGIN` (once per row); no empty last slice, UTF-8 byte budget; no bookkeeping lookups on every main-connection read; `LIMIT 1` tombstone probe; push answers touch only `sending` records; graph save with a repeated owner reads children once; many-to-many to owned reports `relationChanged` on mismatching link columns; `fromJson` hint parenthesis; mapping cost no longer stored. Tests: `test/provider/crud/write_path_audit_fixes_test.dart`, `test/provider/sync/sync_write_path_audit_fixes_test.dart`, `test/provider/relations/relation_writer_audit_fixes_test.dart`, the group in `relation_storage_changes_test.dart`, `test/db/settings_test.dart`.
* Database layer audit: stale pending count of `accountStatus` for closed accounts; one `busyTimeout` deadline for the whole open and for read-only / pool / library-own connections; a worker finding the file held skips without `initFailed`; account ids with U+0001 usable again (new ones refused); `purgeArchivedColumns` after commit uses the live connection; `user_version = 1` set by the open step. Tests: `test/db/open_busy_audit_fixes_test.dart`, `test/accounts/account_status_cache_test.dart`, `test/accounts/account_ids_registry_test.dart`.
* Big-row fallback audit: many medium values too big together or a high `bigValueBytes` failed the by-key read again; a row changed between chunks, or a commit on the same connection between chunks, could assemble a value from two versions; relation reads failed with `rowTooBig` on big children. Fewer statements (per chunk of 900 keys). Tests: `test/provider/crud/big_rows_audit_fixes_test.dart`, `test/provider/relations/big_children_test.dart`.
* `row_decoding_mutation_test` ("local and UTC dates of an ISO table") read issues before they settled (timing-dependent); the test now settles first. Test: `test/provider/mapping/row_decoding_mutation_test.dart`.

## dev.8 (2026-12-17)

* Android: two connections opening a brand-new file at the same time (the app and a worker, or two isolates) could fail the second open with `database is locked` at `PRAGMA synchronous` (about half of the runs of `sync_worker_test` "two isolates starting at once" on the Samsung SM-S908B): SQLite did not run the busy handler there and only the journal-mode switch was retried. Now every pragma of the open (`busy_timeout` first, `synchronous`, `cache_size`, `temp_store`, `foreign_keys`, the journal mode) is tried again while the file is busy, within `busyTimeout` (default 5 s) and at most 60 tries, with the same wait seam as `fluentRetryBusy` (`_retryOpenBusy` in `fluent_db_lifecycle.dart`); other errors (ioError, full, readOnly) are not retried. Tests: `lifecycle_mutation_test.dart` (busy at each pragma, bounded tries with a fake sleep, other kinds not retried), `sync_engine_audit_test.dart` (a worker waits out a short lock; a lock past `busyTimeout` still gives `skipped: appActive`). The race test ran 40 times on the Samsung (80 races), green; the device-only skip is gone. Worker isolate tests also run on devices now (`useFfiOnPlatform`).
* Test-only: `FLUENT_FUZZ=500` failed `chaos_test.dart` G18 seed 80364 and G30 seeds 180054 / 180086 ("N call(s) never completed" after `die()`). Not an engine bug: an injected `SQLITE_BUSY` fails at once (no busy handler sleeps), and since the Linux fix (3275463) `fluentRetryBusy` waits the rest of `busy_timeout` (5 s) before each of 3 retries, so queued calls outlasted the test's 20 s limit. `FaultyDatabaseFactory.install` (`test/helpers/faults.dart`) now replaces `fluentBusySleep` with a 1 ms wait until `uninstall`; the weekly `fuzz.yml` uses the same helper. Verified: the 3 seeds, chaos default and `FLUENT_FUZZ=500` (601 tests), all `*_fuzz_test.dart` at 500, every test file using faults. Engine unchanged.
* Worker open: on Android a database file locked while the worker opened it (`database is locked` at `PRAGMA journal_mode`) made `FluentDb.runSync` return an error (`invalidConfiguration`, `retryLater`) where desktop and iOS returned `skipped: appActive`. A locked open is `appActive` now, any other open failure stays an error. Tests: `sync_engine_audit_test.dart` (injected busy / ioError / full / readOnly at the open, and the former device-only test, now on all platforms).
* iOS: `signIn(id, fresh: true)` while the account was retired failed (14 tests of `test/accounts` on the iOS simulator): the drain key `<id>\u0000drain<N>` held a NUL; sqflite_darwin binds texts as C strings and cuts them at the NUL, so the INSERT of the split record used the plain id and hit `UNIQUE constraint failed: __fluent_accounts.id`. The key now separates with `\u0001` (`FluentAccountIds`); keys with a NUL from dev.7 / dev.8 are still recognised, never written; user ids with NUL or SOH are refused. The other `\u0000` uses in `lib/` are not SQL text (the name-check cache key, the analyzer's internal markers, a hash input). Test: `test/accounts/account_ids_test.dart` (fails on the old key everywhere), plus the account suite on the simulator. Also the NUL tests of `provider/mapping` (`nul_warning_test`, `input_guarantees_test` G22) expected the desktop behaviour on iOS.
* Linux: a write waited far less than `busy_timeout` for a lock held by another connection (CI on Linux: `BEGIN IMMEDIATE` failed in 9–25 ms at 100 / 500 / 1500 ms; that SQLite build's busy handler does not sleep, Windows and Android do). The four tries with 20 / 40 / 60 ms pauses gave up after about 0.12 s, so `databaseBusy` came for any lock held longer. `fluentRetryBusy` now waits the rest of `FluentDbConfig.busyTimeout` itself when a try returned sooner (a try that already took the time gets no extra wait; the order of writes is unchanged). Tests: `test/db/busy_retry_test.dart` (the waits are recorded, not slept), `test/db/busy_lock_test.dart` (real second connection). Also the test `G6: DateTime / plain / timestamp` assumed a UTC+2 time zone (in UTC a local and a UTC DateTime of one moment are equal for a timestamp filter): fixed in the test.
* Query audit leftovers: (a) the trash purge after a start ran a BEGIN / DELETE / COMMIT on every soft-delete table even when the start's probe found the trash empty (`_purgeSoftDeletedGlobal(afterOpen: true)` skips those; test `schema_open_statements_test.dart`); (b) `moveAccount` read a one-page source table three times, now twice (check, plan; the copy reuses the plan's page; tests `move_account_safety_test.dart`: 1 / 100 / 499 rows 2 reads, 500 / 501 rows 6).
* Wide-row `saveAll` (Samsung): a long batch was sliced by build time only; the hand-over of 46-column rows to sqflite is the long block (44 gaps over 50 ms, worst 196 ms for 10 000 rows). `_SlicedBatch` now also closes a slice at 256 KB of arguments (`FluentProviderInternals.sliceBytes`) and halves the limit after a slow send; 5 gaps, worst 91 ms, faster in total (6.3 -> 5.1 s). A 64 KB limit was worse (7.8 s, 7 gaps). Tests: `test/provider/crud/sliced_batch_bytes_test.dart`.
* Device run of dev.8 (Samsung SM-S908B): a composite-key lookup (`_tupleFilter`, used by the upsert key lookup, the relation writer and the account move) nested `(a = ? AND b = ?) OR ...` by `and` / `or`; with a few hundred keys the Android SQLite parser failed with "parser stack overflow" (5 tests); it is one flat clause now (test: `upsert_lookup_test.dart`). Test fixes: the statement-counter test did not count the row-size sample of the first paged read on a phone; `setUpFluentTests` returns the app to `resumed` after every file on a phone (all files run in one process, and `lifecycle_guarantees` left it paused: no read pool was opened for the next files, 6 failures).
* Schema start reads: the fast-start check and the foreign-key switch probe each read `sqlite_master`, `__fluent_schema` and `__fluent_fts`; they share one read now (`FluentSchemaState`, compared in two contexts), 3 statements fewer per start that needs a sync. The re-check inside the exclusive lock is unchanged on purpose (another executor, also through the same native connection, may have synced while this one waited; `PRAGMA data_version` would not see it). Tests: `schema_open_statements_test.dart` (a new column, foreign keys switched on, an unchanged schema).
* Relation writer slicing: the graph writer (`_saveGraph`) had its own preparation loop, outside the sliced `_prepareSqlJsons`; a save of 5 500 rows with relations blocked the UI isolate for 86 ms on the Samsung. The loop shares the new `_FluentSlicer`. Tests: `test/provider/relations/relation_write_slicing_test.dart` (the loop runs midway, 299 / 300 boundary, `sliceAfterRows: 0`, a late failure rolls every slice back); the first two fail without the fix.
* Query audit, step 6: (a) a state-route push sent one outbox statement per row for the missing records and one per row for `sent` / `failed`; now multi-row `INSERT OR IGNORE` and `UPDATE ... row_key IN (...)` per chunk (only the per-row attempt update, which carries each row's version, and `synced_version` stay per row). Tests: `test/provider/sync/state_outbox_push_test.dart` (statement counts, rejected keys at the edges of a chunk, a resent record counts 1, a deletion, an empty push). (b) the schema run read `sqlite_version()` once per context and created / read the full-text meta once per table; now once per connection and once per schema transaction. Tests: `test/provider/schema/schema_open_statements_test.dart`.
* Growth scan (N = 100 … 100 000): a relation save of n owners with owned lists was O(n²) (`{...insertedNow, ...}` built per owner in `_saveManyList`): 2 000 → 8 000 articles took 163 → 2 601 ms (16x for 4x). Now one lookup in two sets: 163 → 370 ms (linear). Test: `test/provider/relations/relation_save_scaling_test.dart` (ratio between two sizes, plus stale children still removed).
* Query audit (`FluentStatementCounter`, desktop): an upsert of keyed rows sent an `UPDATE` per row first and an `INSERT` for each that missed, so every new row cost two statements (a pull of 1 000 new rows: 2 012). From 32 keyed rows the keys are looked up first (`_upsertLookupRows`, one query per chunk) and only existing rows are updated: 1 014. Shorter lists keep the one-statement-per-row optimism. Tests: `test/provider/crud/upsert_lookup_test.dart` (new, existing, mixed, the limit 31 / 32, a trashed row, duplicate keys, a UNIQUE clash rolls back, more keys than one chunk, a sync pull).
* UI freeze audit (`doc/device_performance_android.md`): `saveAll` of a long list prepared all rows and sent all statements in one block (840 ms for 100 000 rows on the Samsung). `_prepareSqlJsons` and `_SlicedBatch` now work in slices of `frameBudget` for lists of `sliceAfterRows` or more (the save, the sync pull / apply paths). Tests: `test/provider/crud/write_slicing_test.dart` (event loop runs in the middle, slice limit, same rows written, generated keys in order, a late failure rolls back every slice).
* Sync engine: a retry that fell due while the engine planned its next wake-up waited an idle back-off (up to 5 s; forever on a stopped test clock). `_schedule` compared the answer of `_nextDue` with a `now` read after the look, so an entry due only because the clock moved in between looked like "due, and runs find nothing". It now compares with the moment of the look (`plannedAt`); an entry that fell due meanwhile runs at once. This was the flaky `sync_engine_mutation_test` "a failed call that asked to wait is tried again ... when the time has come" (1 in ~10 alone; 0 in 50 after). Test: `a retry that falls due while the engine plans its next wake-up runs at once` (fails without the fix; `FluentSyncEngine.beforeScheduleUse` moves the clock between the look and its use).
* Audit (b), statements per call (`test/utils/statements_per_call_test.dart`): every read of the hot paths (`findById`, `findByIds`, `findAll`, `find`, `count`, `exists`) is one statement, an eager relation read is one per relation however many rows; a save is BEGIN, the row, COMMIT. Found and fixed: a syncable write sent two `CREATE TABLE IF NOT EXISTS` per transaction (`_ensureSyncTablesOnce`, once per database like the outbox). Left as designed: a `watch` re-read after a change is the read + the expiry look (`MIN(expiry_date)`).
* A1 follow-up (real devices): the first batch-1 numbers ("3–12 MB read whole on the Samsung and the Android 17 emulator") came from a run on the desktop SQLite (the device tests need `--dart-define=FLUENT_TEST_PLATFORM=true`); measured on the platform: rows fail from 2 MB (emulators, Android 16 / 17) or 4 MB (Samsung, Android 16) with a typed `DatabaseException`, and the chunk read answers up to 128 MB. Details in `doc/errors-and-logging.md`.
* Android rows over the 2 MB `CursorWindow`: a whole-row read that fails with `rowTooBig` is retried per row by key and
  the big text / blob columns are read in chunks (`LENGTH` + `SUBSTR`, one `PRAGMA data_version` check against a torn
  value, 4-byte UTF-8 safe). A save warns with `largeValue` when a row (the sum of its values) passes 1 MB. Tests:
  `test/provider/crud/big_rows_test.dart`, device case `example/integration_test/big_rows_test.dart`.
* A migration step's `rawSql` with `SELECT` / `VALUES` failed on Android (`execSQL` refuses queries): it runs through
  `rawQuery` now. `test/provider/schema/migration_select_test.dart`.
* A read connection of the pool that answers "no such table" for a table the main connection knows: the read is
  repeated on the main connection. `test/db/read_pool_missing_table_test.dart`.
* A paged `watchRemote` with `mirror` / `replace` now reports `pageKeysHeld` once per watch when it holds over 50 000
  server keys (`FluentProviderInternals.pageKeysWarnAt`). `test/provider/sync/sync_remote_pages_mutation_test.dart`.
* `accountStatus` of a closed account is counted from its file once and again only after the file (or its `-wal`)
  changed (size / modification time). The copies of earlier sign-ins, the memory lever, `restart` and the start in the
  background were found done already; their TODO lines are ticked.
* `moveAccount` drops event entries of routes the target account does not have (counted in `droppedEntries`) while the
  sync engine knows the target's routes. `test/accounts/move_account_test.dart`.
* A relation that changes its storage between versions moves its data for composite keys too (column by column).
  `test/provider/relations/relation_storage_changes_test.dart`.
* `purgeArchivedColumns` inside a transaction was skipped (`ignoredCall`); it runs after the commit now (never after a
  rollback). `test/engine/engine_fixes_test.dart` (group `engine_audit2`).
* `fluent_sqflite_test`: two tests of the helpers package failed. The test read `db.warnings` right after the call;
  issues are delivered by a stream, so it now calls `db.settle()` first (documented on `FluentTestDb.issues`). The
  second test only failed with the late warning of the first.
* `.gitignore` (`.*`) kept `.github/` out of git, so the CI workflow of dev.7 was never committed.

## Accounts follow-ups before dev.6 (2026-12-15)

Each with a test that fails without the fix (`test/accounts/account_fixes_test.dart`, the background package's
`test/secrets/account_secrets_test.dart`):

* Deleting an account `main` removed `FluentSecrets.main`; secrets of an account deleted before `FluentSecrets.open`
  stayed for good.
* `deleteDatabases()` kept account files, the registry and secrets.
* Writes into a retired (draining) account went through.
* A background worker used the default `drainFor`; what it sent was missing from `FluentDrainReport.sent`.
* A retired account without routes waited out `drainFor`.
* `restart` reopened every account that had been open; `accountStatus` of a closed account was 0 and counted the
  library's own tasks as queued.
* `runSync` from the app's isolate closed the app's databases; a background start opened read pools; restoring after
  a memory warning gave inactive accounts the full page cache.
* `planMigrations` skipped account files; trash calls with `account:` needed the account open and active; a watch on a
  held provider of an account failed with `database_closed` after a reopen.
* A group named `fluent_system` was accepted.

## Account kept open over maxOpen after an idle check during its open (2026-12-15, flaky A13 scenario)

**An account database being opened could be taken for an idle open account and stay open over `maxOpen`.** The
account was listed as open (`_accountDbs`) before the engine accepted its calls. An idle check that ran in that window
(an alarm of an earlier idle hook, a memory warning) counted its unsent changes on a database the engine had not
attached yet (`databaseNotOpen`), reported the error and put the account off for `unsentRecheck` (1 minute). With a test
clock that stands still it never closed: the "five accounts with maxOpen 2" scenario failed about once in 40 runs. The
pool now leaves a database that is being opened or closed alone (`_openingDbs`, `_closingDbs`); the end of the open
arms the next check. Test: `test/accounts/account_pool_test.dart` "an idle check during an open leaves the opening
account alone" (fails without the fix), plus 80 repeated runs of the scenario.

## Fresh sign-in of a retired account and unsafe moves (2026-12-15)

**`signIn(id, fresh: true)` of a retired account failed with `accountBusy`.** The retired database is now set aside
under a drain key and keeps sending; the account starts empty. Tests: `test/accounts/sign_out_drain_test.dart`.

**`moveAccount` could leave a source half moved and usable, read it whole into memory, and failed on a UNIQUE clash.**
Every group is checked first, the source is read in pages, an interrupted move keeps the source blocked until it is
finished, and a UNIQUE clash on another column is settled like a conflict. Tests:
`test/accounts/move_account_safety_test.dart`.

## Background runs of other databases not reported (2026-12-14, found in A13)

**`FluentAutoSync.backgroundRuns` missed worker runs stored outside the first database.** A worker stores each run in
the first database it synced; the app read reports only from its first database. With accounts each account's runs
live in that account's file, so the app showed only part of what the worker sent. The app now reads every database's
runs at start and those of a database that joins later. Also from A13: a worker run made only of empty runs now
reports why it was skipped (`appActive`) instead of `null`. Tests: `test/accounts/account_worker_test.dart` "worker
reports in the app", `test/accounts/account_scenarios_test.dart` "app and worker at once".

## Read connection left open on a close (2026-12-14, found in A6)

**A read connection could stay open after its pool was closed, so the database file could not be deleted (Windows,
account deletion).** When a pool closed while one of its connections was lent to a read, the free connections were
closed one by one with `await`, and only after each the lent one was marked to close when its read ends. A read that
ended during such an `await` gave its connection back to a pool that no longer existed: nobody closed it. The engine
now marks lent connections before the first `await` (`detachReaders`, `detachDatabase`, `shutdown`), and a database
close waits for the closes of such connections. Test: `test/accounts/account_pool_test.dart` "a read that holds a
reader while its pool closes".

## iOS simulator run, library bugs (2026-12-09)

From `doc/ios_simulator_report.md` (iOS 27.2, SQLite 3.54.0 with `DQS=3`). Each fix has a test that fails without it.

1. **A column the table lost while the model still declares it was read as a string on `DQS=3` (iOS, Android).**
   `count(where: isNull('qty'))` returned 0 and `find(where: eq('qty', 2))` returned `[]`, no error, after the column
   was dropped outside the library. `_checkNames` skipped every name of the model's columns. It now decides by the
   table's real columns (`PRAGMA table_info`, read once per provider and again after `refreshSchema`); a model
   column the table lacks is refused even when another table has that name, with a hint that names the cause, and a
   column that comes back is accepted again. Cost: one `PRAGMA table_info` at the first quoted clause of a provider.
   Tests: `test/provider/crud/unknown_names_dropped_test.dart` (6 tests: count, find, orderBy / updateWhere /
   deleteWhere, another table with the name, inside a transaction, the column coming back) and the cost test of
   `unknown_names_test.dart`.
2. **An empty `EXPLAIN QUERY PLAN` result gave no index hint and no log on iOS.** iOS answers an `EXPLAIN` with too
   few arguments with no rows instead of an error. An empty plan is now "plan not available": the debug line and the
   fallback hint (the unindexed filtered columns), as on an error. Test: `test/analyzer/analyzer_detectors_test.dart`
   "an empty plan counts as no plan".
3. **`-wal` / `-shm` after `FluentDb.close()` on iOS**: investigated, no connection stays open (a leaked read
   connection fails the new DB-10 test on the desktop); moved to "Known limits" in `KNOWN_BUGS.md`.

Test suite on the device (not library bugs). Order-dependent tests, reproduced on the desktop by running all files of
an area in one process as the device suite does:

- G9 (`crud_guarantees_test.dart`) and the trash-retention scope test (`settings_test.dart`): the soft-delete stamp
  is `max(now, last + 1)` per process; a test file that moved the clock far ahead left `last` in the future, so later
  deletes were stamped there and nothing was old enough to purge. `FluentDbInternals.reset()` (every test database
  open) now forgets the stamp.
- `engine_stats_mutation_test.dart` "report no wait": the engine counters belong to the process;
  `FluentEngine().resetCounters()` (test only) sets them back first.
- `reactivity_test.dart` query costs: slower shapes of other files pushed the shape out of the five slowest; the
  test drops the costs of other databases first.

Test suite on Android (Samsung SM-S908B, Android 16; SQLite without FTS5), not library bugs:

- `error_detection_dev34_audit_fixes_test.dart` "a real damaged file": a read-write open on Android goes through its
  default error handler, which deletes the damaged file; the test opens read-only (sqflite keeps the file then) and
  checks the file is still there.
- Same file, "a real lock held by another connection": the second connection was opened before the table existed;
  on Android such a connection answers "no such table" while the other holds the lock (now in Known limits). It opens
  after the table and reads it first.
- `failures_guarantees_test.dart` G20 (and the other raw connections of that file) opened through FFI: a second SQLite
  library in the process does not see the locks of the first (POSIX locks are per process). They use the platform's
  factory now.
- Full-text tests that expected FTS5 in `auto` mode expect the module the device has (`hasFts5()` /
  `autoFullTextModule()` in `test/helpers/platform.dart`); the ranking test checks the order only with FTS5. SCH5
  emptied the index with FTS5's `'delete-all'`; it uses `DELETE`, which works on FTS4 too.
- `schema_sync_test.dart` "an applied step that was edited afterwards": its `rawSql` was a `SELECT`, which Android's
  `execSQL` refuses (now in Known limits); the steps create tables, and the test checks the edited one never ran.

## Audit of dev.3 / dev.4 (2026-12-09)

The 25 items of the read-only audit of the dev.3 / dev.4 code, all fixed, each with a test that fails without it.

**High**

1. **A failure in the event-route round loop left calls in flight** (`_runEventGroup`): their answers were never
   stored and the entries were sent again after the lease. The loop now waits for the calls in flight, stores their
   answers, then rethrows. Test: `test/provider/sync/sync_engine_dev34_audit_fixes_test.dart`.

**Medium**

2. **Outbox `coalesce` changed the operation**: insert + edit became `update`, insert + delete sent a delete of a row
   the server never saw. The waiting entry's operation is now kept in one statement (insert + edit = insert, insert +
   delete = nothing, delete + insert = update). Test: `test/provider/sync/sync_outbox_dev34_audit_fixes_test.dart`.
3. **Trash / expiry flags ignored other connections**: a soft delete or an expiring row written by a worker isolate
   did not switch them on. `PRAGMA data_version` (start, sync runs) now switches them on when another connection
   committed. Test: `test/provider/crud/row_flags_test.dart` (group `row_flags_other_connection`).
4. **Read collapsing joined committed-only reads with regular reads**: the collapse key now includes `committed`.
   Test: `test/engine/engine_fixes_test.dart` (group `engine_dev34_audit_fixes`).
5. **Auto sync started its timers after a pause that came during a resume run** (`_lifecycle`). Test:
   `sync_engine_dev34_audit_fixes_test.dart`.
6. **`after:` of a route was not checked**: unknown names, itself, a state route, another table or a later route now
   fail at `autoSync` / `runSync` with `FluentConfigException`. Test: `sync_engine_dev34_audit_fixes_test.dart`.
7. **The count cache kept counts of filters that depend on the time** (`now`, `current_*`, `random()`, deferred
   conditions): `FluentEngine.dependsOnTime` keeps them out. Test: `test/engine/count_cache_test.dart`.
8. **Long composite-key `FluentFilter.ids` compared every row with every list entry**: the temporary table now gets an
   index. Test: existing value-list tests (statement plan).
9. **The `sqlInjection` scan was quadratic on long scripts**: one pass. Test: `test/analyzer/raw_sql_values_test.dart`
   (100 000 statements).
10. **Owned children removed by the FK cascade got no `delete` entry** in event routes: `_prepareCascade` now captures
    them. Test: `sync_outbox_dev34_audit_fixes_test.dart`.
11. **`FluentSend.batch`: one poison entry made the whole batch dead**: after a whole-call failure the entries are tried
    one per call. Test: `sync_engine_dev34_audit_fixes_test.dart`.
12. **Write groups: a failure while publishing after the commit left the callers waiting**: publishing is guarded and
    every caller completes. No test (publishing cannot throw today).
13. **A throwing `toString` of an app error hung the sync run**: `FluentLog.textOf` / `redactError` never throw and
    cut long texts. Test: `sync_engine_dev34_audit_fixes_test.dart`.

**Low**

14. Outbox capture order kept duplicates (a list): now a set. Test: `sync_outbox_dev34_audit_fixes_test.dart`.
15. Push bookkeeping created the outbox table check on every call: once per provider (`_ensureOutboxOnce`).
16. The `sqlInjection` comment check reported any comment: only one that starts with a quote. Test:
    `raw_sql_values_test.dart`.
17. A converter got `NULL` in the tagged mapping path: skipped like elsewhere. Test:
    `test/provider/mapping/converter_null_test.dart`.
18. **`FluentBackgroundSync.runTask` returned `false` for permanent errors** (401 / 403 / 4xx): WorkManager retried for
    nothing. `FluentSyncRunReport.retryLater` says whether a later try may help; only then the task fails. Test:
    `packages/fluent_sqflite_background/test/fluent_background_sync_test.dart`.
19. **The damaged-file check matched `(code 11` anywhere**, also in a user's migration error or in the statement text.
    It now reads SQLite's result code, else SQLite's message before `sql` / `args`, and never an app's error. Test:
    `test/db/error_detection_dev34_audit_fixes_test.dart`.
20. **`fluentIsBusy` retried `SQLITE_LOCKED`** (the same connection's table lock) and blamed another connection: only
    `SQLITE_BUSY` (result code 5) counts now. Test: `error_detection_dev34_audit_fixes_test.dart` (a real lock of a
    second connection).
21. Engine costs: the pause check scanned the queue on every enqueue, committed-only reads kept scanning timers, list
    fingerprints were joined on every access, `_countKeys` leaked an entry on a failed lookup. Test:
    `engine_fixes_test.dart` (group `engine_dev34_audit_fixes`) (2000 reads during a pause, memoized fingerprints).
22. A failed write group logged an error twice (in the group and on the rerun): parts run with `FluentLog.groupKey`.
    Test: `engine_fixes_test.dart` (group `engine_dev34_audit_fixes`).
23. Sync bookkeeping: an edit during a push keeps its window (`sync_changed_at` set), composite-key pushes resume after
    `after`, a queued `run()` keeps `only` / `budget`, a worker renews its claim during a long call. Test:
    `sync_engine_dev34_audit_fixes_test.dart`.
24. Small: `FluentDbConfig.withLimits` instead of a hand copy of 13 fields; `readConnections` has its own fallback
    callback; the analyzer's counters and raw SQL shapes are kept by last use (shapes by hash, new shapes still looked
    at past the cap); value lists of detached reads are released in `finally`; sync errors use `redactError`. Test:
    `test/analyzer/analyzer_dev34_audit_fixes_test.dart`.
25. Test helpers: `FluentTestDb.issues` holds only its database's issues (and global ones); `close()` puts back only
    its own clock. Test: `packages/fluent_sqflite_test/test/fluent_test_db_mutation_test.dart`.

## Review of dev.5 (2026-12-09)

A review of everything since dev.5 (performance, extra statements, memory, growth). Each fix has a test that fails
without it; new caches have tests of their edges (other connection, other account, concurrency, bounds).

1. **Column names were checked case-sensitively** (`DQS=3` check, `parts/fluent_name_check.dart`): `NAME` for the
   column `name` was refused, although SQLite accepts it. The check also asked SQLite for the table and column names
   on every filter it had not seen. Now names match case-insensitively (errors keep the caller's spelling), the schema
   names are kept per connection under `PRAGMA schema_version`, checked clauses per provider (at most 256). Tests:
   `test/provider/crud/unknown_names_test.dart` (case, one lookup per database, a table made from outside, 300
   clauses, a dropped column after `refreshSchema`).
2. **The damaged-file check missed relative paths** (`_refuseDamagedFile`): it read the path in the working directory,
   not the databases directory. Test: `test/db/fluent_db_lifecycle_edges_test.dart` (relative name).
3. **`no such column` of a column with a space named only its first word.** Test:
   `test/provider/crud/platform_error_text_test.dart`.
4. **Every saved text was encoded to UTF-8 to measure it** for `largeValue`; now only texts near the limit. Test:
   `test/provider/crud/large_values_test.dart` (limit edges, ASCII and two-byte characters).
5. **Sync progress was published once per answer**; now once per stored batch. Test:
   `test/provider/sync/sync_engine_test.dart` "progress: answers stored together are counted in one step".
6. **Paged reads** (new in this round): the largest row seen shrinks by at most a quarter per read, an empty table is
   sampled once, the sample is spread over the table. Tests: `test/provider/crud/big_reads_test.dart`.
7. **Secrets store** (`packages/fluent_sqflite_background`), tests in `test/secrets/secret_review_fixes_test.dart`:
   two key makings at once after a failed first one (one unlock in flight, key operations serialized); rotations
   overlapping; a pending rotation retried on every call (now at once, then every 30 s, dropped when another connection
   holds the key lease); a `data_version` check per step (now one per public call); the key read again on the first
   call after `open`; account keys derived again after every outside change (now kept by key id); an unbounded value
   cache (256) and account-hash cache (64); a waiting `refresh` writing the lease row on every turn; `endLease`
   deleting the row (now expired in place); the secret's name in a JSON error; `watch` polling in the background (now
   stopped while paused); the damaged-file name taken from the wall clock. Android: a call could stay unanswered when
   the native side threw outside the key code; the Keystore was loaded on every call (Kotlin test:
   `SecretsAnswerTest.aGoneKeyIsMissingAndOtherFailuresAreUnavailable`). Checked on the Samsung S22 Ultra (Android
   16): `example/integration_test/secrets_test.dart` 8/8, `sync_chain_test.dart` 5/5 (real WorkManager run).

## Device run (2026-12-08, Samsung S22 Ultra, Android 16, SQLite 3.44.5, in 2.0.0-dev.5.1)

1. **`FluentDb.clear` emptied `android_metadata`.** The list of tables to empty skipped `sqlite_*` and `__fluent_*`
   only, so Android's own table (the locale of the file) lost its row. Fixed: it is skipped too. Test:
   `test/db/fluent_db_statics_test.dart` "the platform table android_metadata keeps its row".
2. **The benchmark's `FluentStatementCounter` bypassed the plugin's error wrapping** (as the test helpers did, iOS
   item 4 below): on a device a SQL error reached the library as a raw `PlatformException`. It now calls the inner
   factory's `wrapDatabaseException`.
3. **Android deleted a damaged database file before the library saw it.** sqflite opens read-write files with
   Android's default `DatabaseErrorHandler`, which deletes a file SQLite reports corrupt: `init` started on a new empty
   file, no `databaseCorrupt`, the user's data gone. `init` and `planMigrations` now check the SQLite header before the
   file is opened (`_refuseDamagedFile`): a non-empty file that does not start with `SQLite format 3` fails with
   `databaseCorrupt` and stays untouched; `resetOnSchemaError: true` still recreates it (`databaseRecreated`).
   Corruption found later by a statement still goes to Android's handler (only sqflite can change that). Tests:
   `test/db/fluent_db_lifecycle_edges_test.dart` "on a platform that deletes damaged files (Android)", through
   `test/helpers/android_factory.dart` (deletes damaged files like Android).
4. **A row over ~2 MB was saved but could not be read back on Android, with the hint "check the SQL".** Android
   reads rows through a 2 MB `CursorWindow`. The read error is now `FluentErrorCode.rowTooBig` with a hint (keep large
   data in files, store the path), and a save of a value over 1 MB reports `largeValue` (once per column) before the
   data becomes unreadable. Test: `test/provider/crud/large_values_test.dart`.
5. **`FluentSyncProgress.inFlight` showed more calls than the route's `concurrency`** (second device run). A call
   left `inFlight` only when its outcome was stored, with the next round; on a slow phone a call answered meanwhile
   was still counted while new calls started (3 in flight at `concurrency: 2`). The calls themselves never exceeded
   the limit. Now an answered call leaves `inFlight` at once. Test: `test/provider/sync/sync_engine_test.dart`
   "progress: a call answered by the server leaves inFlight at once ...".
6. **A very large read crashed the app on Android** (stress run at scale 5). sqflite on Android sends a whole query
   result as one platform-channel message built in the Java heap (256 MB for the app); `findAll` on 25 000 rows with
   about 100 MB of values failed with `OutOfMemoryError` on sqflite's thread and the process was killed, nothing
   reached Dart. Now on Android and iOS every read that may return many rows (find / findAll / findMaps / search,
   relation loads, merged `findById`) goes through a cursor in pages of about 4 MB
   (`parts/crud/fluent_paged_reads.dart`). The page size in rows follows the table's rows: a sample of 16 rows on the
   first big read, then every paged read and every write; no page is sized past 32 MB even when its rows are all as
   big as the biggest seen. Reads that fit the first page and reads with a limit up to 16 stay one message; the
   desktop is unchanged. Test: `test/provider/crud/big_reads_test.dart` (`AndroidLikeDatabaseFactory` measures each
   read message).

## iOS checks on a Mac (2026-12-08, in 2.0.0-dev.5)

1. **HIGH, iOS: the periodic background sync never synced.** workmanager_apple 0.9 hands a BGAppRefresh run to Dart
   under the BGTask identifier, the unique name `fluent_sqflite.sync.periodic`, not the task name
   `fluent_sqflite.sync`; `FluentBackgroundSync.runTask` took it for an app task (`otherTasks`, or a success doing
   nothing). Now both names run the sync. Test: `packages/fluent_sqflite_background/test/fluent_background_sync_test.dart`
   ("iOS: a periodic run arrives under its unique name ...").
2. **The iOS device test hung and failed (test bug).** `example/integration_test/secrets_test.dart` and the example
   probe called `hasKeys`, which only the Android plugin has: on the main isolate a `MissingPluginException`, from a
   background isolate no answer at all (the run hung for 10 minutes). They now ask `readKey` on iOS (the Keychain
   item), the background runs have a 30 s limit, and the rotate / `deleteStore` key checks run on iOS too. 8/8 pass on
   the iOS Simulator. Report: `packages/fluent_sqflite_background/doc/ios_mac_report.md`.
3. **iOS: names in SQL error messages took the platform's quote.** The iOS plugin quotes the SQLite text inside its
   own (`Error Domain=SqfliteDarwinDatabase Code=1 "no such table: nope" UserInfo=...`), so `_sqlError` reported
   `Table "nope"" does not exist`, `no such column "x""`, and a constraint detail with the whole `UserInfo` (the
   failing column and more). The names now stop at a quote, and a quote right before the name is skipped (newer
   SQLite writes `no such column: "x"`). Test: `test/provider/crud/platform_error_text_test.dart`.
4. **The fault-injection and statement-counting helpers lost the plugin's error wrapping (test bug).**
   `test/helpers/faults.dart` and `test/helpers/query_counter.dart` called the inner factory's `invokeMethod` past
   its `wrapDatabaseException`, so on the sqflite plugin SQL errors reached the
   library as raw `PlatformException`s (FFI throws `DatabaseException` itself). It now calls through the inner
   factory's wrapping; the guarantee and N+1 tests run the same on a device.
5. **MEDIUM, iOS: a failing `ROLLBACK TO` ended the whole transaction.** sqflite flags every statement whose first
   word is `ROLLBACK` as leaving the transaction (`getSqlInTransactionArgument`). sqflite_darwin then forgets the
   transaction id (even on success: calls from outside are no longer held back) and, when the statement fails, rolls
   the whole transaction back (`leaveTransactionOnError`); the rest of the body ran in autocommit and the COMMIT
   failed. Savepoint rollbacks (lazy savepoints, the probe after a failed batch, the schema trigger check) now go
   through `FluentTransactionScope.rollbackToSql`: `/* savepoint */ ROLLBACK TO x` (sqflite reads only the first word).
   Test: `test/engine/lazy_savepoints_mutation_test.dart` ("savepoint rollbacks never look like the end of the
   transaction ..."); on the simulator `failures_guarantees_test.dart` G1 passes.
6. **MEDIUM, iOS / Android: a misspelt column was no error.** The system SQLite is built with `DQS=3`: a
   double-quoted name that is no column is a string literal, so a filter on it matched nothing, `updateWhere` changed
   0 rows, `orderBy: '"a,b"'` sorted by a constant, and an index on it was created on a constant. Now
   `_checkNames` (`parts/fluent_name_check.dart`) checks the quoted names a task compares or sorts by when it runs:
   a name outside the model's columns is looked up in the database (found names are remembered), and one that no
   table or view has fails with the "no such column" `FluentQueryException` before SQLite sees it. The tuner reads
   `PRAGMA index_info` after creating an index and drops one on a constant; a rebuild compares the columns of the
   app's own indexes before and after and drops one that lost a column. Tests: `test/provider/crud/unknown_names_test.dart`,
   DQS-simulated tests in `fluent_tuner_test.dart` and `schema_sync_test.dart` (`test/helpers/dqs_factory.dart`).

## Secrets round (2026-12-08, in 2.0.0-dev.5)

1. **HIGH, an app run that lost its claim kept sending.** The app checked its claim to sync only when a run started.
   A run that went on past `leaseFor` without a renewal (the app frozen by the OS, a clock jump) let a worker take
   the claim that ran out, and the app went on with new calls while the worker sent: two executors at once. The app
   now takes its claim again between calls when it may have run out (older than `leaseRenewEvery`, or a renewal
   failed) and stops the run when a worker holds it (the worker is asked to hand over). Found by
   `sync_isolates_fuzz_test.dart` (seed 722236); test: `sync_engine_audit_test.dart` ("an app run that lost its
   claim mid-run ...").
2. **Secrets store audit (before release, `fluent_sqflite_background`).** Two code audits and a coverage audit of
   the new store found: a rotation could leave the store without a key or mark a good key lost; another provider
   was taken for a lost key; a sign-out, `remove`, `reset` or a replaced lost key could be undone by a refresh,
   session or import that started before; swapped names / account ids were read; a call before `open()` made a key;
   `close()` did not wait; `runTask` in the app isolate kept the task's settings; Android took an unrecoverable
   key for a lost one. Tests: `test/secrets/secret_audit_fixes_test.dart`, `secret_mutation_test.dart` (gaps found
   by mutations, all mutations killed), Kotlin `android/src/test`, device `example/integration_test/secrets_test.dart`.
3. **Secrets store final audit (before release).** Three more audits found: iOS overwrote a Keychain key a read had
   missed (every secret lost); Android before 12 took a key it could not read for a lost one; `update` hung on a
   table dropped from outside; a rotation whose new wrap could not be stored lost the store; a dead app's key lease
   delayed every call by 40 s; a `deleteStore` could forget the key a call made meanwhile; `reset` dropped the key
   under running calls; `open` with new settings could keep the old store; `states` missed the first open;
   overlapping background runs restored the wrong settings; a passing failure ended a session. Tests:
   `test/secrets/secret_final_audit_test.dart`, `platform_keys_test.dart`, Kotlin `SecretKeyWrapperTest.kt`.

## Sync engine 2 (2026-11-21, in 2.0.0-dev.4)

Found while building auto sync and background workers (phases 1–6 of the plan in `TODO.md`):

1. **HIGH, two connections opening one new file at once.** `PRAGMA journal_mode = WAL` of the second one failed with
   "database is locked" (changing the journal mode needs the file alone, and SQLite does not apply `busy_timeout` to
   it), so `init` failed. Now the mode is read first (WAL is kept in the file: nothing to change) and a change is
   tried again within `busyTimeout`. Test: `sync_worker_test.dart` (two isolates starting at once, several rounds).
2. **MEDIUM, a schema sync racing another connection.** The up-to-date check ran before the transaction; a second
   connection that waited for the first would apply the same DDL again. The schema transaction is exclusive now and
   checks again under the lock. Test: same.
3. **Design, outbox queries.** Without an index on event entries, the per-row order check scanned the outbox for every
   entry (quadratic in the queue length). Partial indexes `__fluent_outbox_event` / `__fluent_outbox_due`. Test:
   `sync_engine_test.dart` (query plan, 2000 entries).
4. **HIGH, a long worker run lost its claim.** A worker renewed its claim only when it started: a run longer than
   `leaseFor` let it run out while the worker still sent, so the app could take it and both would send at once. The
   worker now renews it between calls and stops when it lost it. Found while planning the isolates fuzz.
5. **LOW, entry order of merged saves.** Unawaited saves the engine merged into one batch made their entries in "stored
   rows first, new rows after" order instead of call order. Found by `sync_engine_fuzz_test.dart`.

6. **HIGH, an app started again waited for its killed run's claim.** After the app was killed, the next start found the
   old run's claim alive and synced nothing for up to `leaseFor` (5 min). The app now takes a claim of an earlier app
   run at once (there is one app; a worker's claim is still respected and asked to hand over). Found by
   `sync_crash_test.dart`; test: `sync_engine_test.dart`.
7. **Design, a worker did runtime work.** A background run synced the schema, loaded and wrote telemetry, opened a read
   pool, probed full-text and row flags, could recreate the file (`resetOnSchemaError`) and ran `PRAGMA optimize`. It
   now only reads whether the schema matches (one statement) and syncs; a file the app has not migrated is skipped
   (`schemaOutdated`). Test: `sync_worker_test.dart` (statement log of a worker run).

8. **HIGH, parallel sending left entries leased but never sent.** While the scheduler leased the next entries (a
   database call), a call in flight could fail with a network error and stop the run: the leased entries were not
   sent and stayed "sending" until their lease ran out (5 min). They are given back now (waiting again, the try not
   counted). Found by `sync_engine_fuzz_test.dart` seed 700056 (fails 28 of 30 replays without the fix:
   `FLUENT_SEED=700056 FLUENT_REPEAT=30`).
9. **MEDIUM, parallel sending reached fewer calls in flight than allowed.** Each slot was leased with its own query, so
   the first calls ended before the last ones started (9 of 12). The free slots of a route are leased in one query
   now and split into calls. Test: `sync_engine_test.dart` (12 entries at once).

10. **MEDIUM, sending slowed down as the queue grew.** Taking the next entries sorted the whole waiting set and sent a
    growing `NOT IN` list of the entries tried in the run. A partial index of the waiting entries in queue order
    (`__fluent_outbox_queue`) and a run mark on each taken entry (`run_id`) replace both. Found by
    `test/stress/sync_stress_test.dart` (x10: 15 600 entries 44.6 s before).
11. **MEDIUM, one transaction per answered call.** Every answer was stored in its own transaction. Answers that arrive
    while the scheduler waits are stored together, one transaction per database (a kill before that leaves the
    entries leased: they go again with the same keys). x10: 44.6 s → 12.5 s for 15 600 entries (0.8 ms each with
    concurrency 8).

12. **HIGH, a write failed while another connection held the lock longer than `busy_timeout`.** The app's `BEGIN
    IMMEDIATE` failed with a raw `sqlError` ("database is locked") while a background worker (or any other connection
    on the file) held the write lock past `busy_timeout`. A transaction that has not started its body is now tried up
    to 4 times (each waits `busy_timeout` inside SQLite); meanwhile a signal next to the file
    (`<db>-fluent-app-waiting`) makes a worker yield before its next call, so the app's writes come first. A lock that
    never goes away fails with the typed, transient `databaseBusy`; a worker that meets the lock stops its run
    (`skipped: appActive`) instead of reporting an error. Found by `sync_isolates_fuzz_test.dart` (22 seeds of a 10k
    run under load); tests: `test/db/busy_lock_test.dart`, `sync_worker_test.dart`.
13. **MEDIUM, the start of every run and every take grew with the queue.** The run start and the status counted with
    `stats()` (a full pass over the outbox); taking the next entries used an index the planner swapped for one that
    sorted all waiting entries, and passed retries that were not due. Partial indexes per state
    (`__fluent_outbox_pending`, `__fluent_outbox_retry`, `__fluent_outbox_dead`) serve the takes and the counts;
    `stats()` stays the full report. Found by `test/stress/sync_stress_test.dart`; test: `sync_engine_test.dart`
    (query plans).
14. **HIGH, a big push of a mirrored table was quadratic.** 10 000 rows 540 µs a row, 20 000 rows 972 µs, 40 000
    rows 1 836 µs (73 s). The cause: the push records (`__fluent_outbox`) were updated with a bound `kind = ?`, so
    SQLite could not use their partial index (`WHERE kind <> 'event'`) and every update scanned the outbox. The kind is
    written into the statements now: 40 000 rows in 1.7 s, 43 µs a row at every size. Also, a batch now goes on after
    the last key of the one before (one key column), so the read of changed rows passes every row once. A row edited while the push runs, already passed, waits for the next
    sync (as documented) instead of being sent again in the same one. Found by measuring the slow stress step (the
    event routes were linear already); tests: `sync_bookkeeping_test.dart` ("push batches"). The same file's check
    "a local write costs no extra statement" counted nothing (the counter was installed after the database opened):
    fixed, it now counts.
15. **HIGH, a route with `after` was looked over after every call of the route it waits for.** Its entries are held
    row by row while that route sends; the scheduler took again after each finished call and each take passed every
    held entry: 3 210 takes of 12 ms (39 of 47 s) in the stress step "what is left" (10 000 held entries). The route
    now waits until the routes it names have sent everything they could in the run, then sends in the same run (each
    row's order is kept either way). Measured with timers in the scheduler phases (two earlier guesses — the fake
    server's bookkeeping and Windows timers — were wrong and are not changed in the library). Test:
    `sync_engine_test.dart` (804 takes before, under 20 now).
16. **HIGH, a server deletion could be lost when the app started while a worker pulled.** The app applied the
    deletions a worker had kept for it at start and on resume, without the claim: a worker still pulling stored a page
    it had fetched before the server deleted the row, after the deletion, and the row came back for good. The app now
    applies them only in its own run, after it took the claim (no worker writes then). Found by
    `sync_isolates_fuzz_test.dart` seed 711847 (4 of 10 replays failed, 0 of 20 now); test: `sync_worker_test.dart`.
17. **Tests, a kill that does not happen in real life.** The isolates fuzz killed a worker with `Isolate.kill` in the
    middle of parallel calls; that leaves its sqflite_ffi connection (it lives in its own isolate) with an open
    transaction for good, unlike the death of a process, and the app then got `databaseBusy` (correctly). A worker that
    hangs to be killed now sends one call at a time (no transaction while it waits); kills during parallel stores are
    the crash fuzz's (file copies). 12 of the 16 failures of a 20k run. Note for devices: a background engine stopped
    while a transaction is open must close its connection (device check in `TODO.md`).
18. **HIGH, one failed call stopped the whole run.** Any 5xx / 408 / 429 or lost connection counted as "the network is
    gone": no new call of any route started and the status said offline, so a server with 5 % failures got about 20
    entries per run (a worker runs every 15-30 min). A failure is about its entry now; 3 in a row stop the route (backoff,
    `Retry-After`), several routes without an answer end the run; a backed-off route starts no run before its time.
    Tests: `sync_engine_test.dart`, "one failure does not stop the rest" (a queue of 30: 1 sent before, 29 now).
19. **HIGH, offline tries made entries dead.** Calls without an answer counted for `maxAttempts`: without `reachability`
    a phone offline for about an hour (or a few `syncNow()`) made the first entries `dead`, which holds their rows until
    `retryFailed()`. They do not count now (like 401 / 403). Same test group.
20. **MEDIUM, `watchEntries()` could not be cancelled.** It was an `async*` generator: `cancel()` ended only at the next
    change (a screen that closed kept listening, `await cancel()` hung), and a change during the first read was lost.
    `watchEntries` and `status` are controllers now. Found by the test audit; tests: `sync_engine_audit_test.dart`.
21. **MEDIUM, `watch` / `watchValue` / `watchSyncStatus` lost a change that arrived while a failing query ran.** The error
    ended the loop and the waiting change with it: old data until the next change. Test: `watch_edges_test.dart`.
22. **Test package, `FluentTestDb.settle()` could return before a stream showed its value or error** (the refresh timer of
    the watch and settle's own in one tick of the Windows clock; after some 30 rounds almost always). Test:
    `packages/fluent_sqflite_test/test/settle_test.dart`.
23. **Tests, audit by mutation (2026-12).** 393 changes made to the library one at a time (347 that compile): 204 found
    by the tests of their area, 8 by a timeout, 38 more by the new tests, 14 by the rest of the suite. Closed: polling helpers that gave up without
    failing (4 files: the state of `watchSyncStatus` was never checked), a test without any check (ENG-3), dead skips;
    `coalesce`, run budget, `pullMinInterval`, run retention, reachability, the app lifecycle observer, the refresh
    after a worker, attempt history and reset had no real test (`sync_engine_audit_test.dart`,
    `test/regressions/mutation_audit_test.dart`). What is left is mostly speed, texts and equal code.
24. **HIGH, sync runs without a pause while nothing could go.** After each run the engine planned the next one for the
    moment the oldest waiting change was "due", also when it could not go now: a failed entry waiting for its retry,
    an entry held by a refused one of its row, `ready` answering false (signed out), the file held by a worker, rows
    the server refuses in a push. Runs followed each other at once (50–200 in 200 ms: battery, CPU, for rows the
    server refuses also network). The retry time is planned exactly now, and runs in a row that move nothing wait longer each time (5 s up to
    5 min); a new local change, `syncNow()`, resume and coming back online still run at once. Found by mutation tests.
    Test: `sync_engine_mutation_test.dart`.
25. **MEDIUM, entries a killed sync left leased were sent again only when something else started a run.** The end of
    their lease is planned now and counts as due. Test: same.
26. **MEDIUM, watchers got an error instead of the empty result of `FluentDb.deleteDatabases`.** A watch read again when
    the databases were closed and, after a reopen, not at all (a screen could keep showing the deleted rows). It now
    gets an empty list and goes on in the reopened database. Test: `lifecycle_mutation_test.dart`.
27. **Tests, audit by mutation of the whole library (2026-12).** 11 308 small bugs, 10 278 of them in code the tests run.
    Of 2866 tests, 96 noticed none of the bugs they reach: value classes, texts and documentation checks, plus a few empty
    ones, which were removed or rewritten (they read the source text, asserted what cannot change, or repeated another
    test). Tests for the bugs nobody noticed: 31 `*_mutation_test.dart` files, only tests that notice a bug no other
    test notices (233 written ones that did not were dropped); they notice 750 more bugs. The rest of the survivors
    is mostly equivalent: guards that only save work, caches, log texts, paths for old SQLite versions.
28. **Tests, second mutation round (2026-12), now with the libraries of `fluent_sqflite_test` and
    `fluent_sqflite_background`.** 11 475 small bugs; the tests notice 79 % of the ones they reach (70 % before). All 3221
    tests were judged: 88 notice none of the bugs they reach, all of them value classes, texts, documentation checks or
    guards the mutations cannot express (none empty). 34 new `*_mutation_test.dart` files (35 written tests that noticed
    nothing new were dropped) notice 282 more bugs, among them the `?` count of raw SQL in front of a related condition
    (`relation_filter_resolution_test.dart`). No library bug found; the second wipeAll broadcast of
    `deleteDatabases` (27) turned out redundant and was removed.
29. **HIGH, writes got slower the longer the sync queue grew (stress x1000).** Every change to a synced table looked
    at the windows again 50 ms later (`_nextDue`): a `COUNT(*)` over every waiting entry and row, on a read the next
    write had to wait for. At x1000 (1.5M entries, 2M rows waiting) that made writing 15x slower and quadratic in the
    queue (todos 14 → 228 µs a row over 2M rows). Now a change looks again only when it can make a route due sooner
    than the armed wake-up: `maxItems` reached, or a route that had nothing waiting whose window may end first
    (`_lookAgain`); a running sync looks again when it ends; the pause is no longer moved by every write (a steady
    stream of writes put the look off for good). Writes stay at 13–14 µs a row at x1000. Tests: `sync_engine_test.dart`
    ("writes while the next run is armed do not count the queue again ...", "maxItems is still reached by writes that
    come one by one ...").
30. **MEDIUM, every sync run read the whole syncable table.** The window, the counts at the start of a run and the
    push batches filtered `sync_version > synced_version` without an index: a full scan of the table, also when
    nothing waited (x1000: 130 ms per look, several per run). The partial index `idx_<table>_unsynced` (key columns +
    `sync_changed_at`, only waiting rows) serves them all. Test: `sync_engine_test.dart` ("the waiting rows of a
    mirrored table are found through their own index ..."); golden `ddl_models.sql`.
31. **LOW, nine schema statements in every sync write.** `_ensureOutbox` (`CREATE TABLE` / `CREATE INDEX IF NOT
    EXISTS`, two `DROP INDEX IF EXISTS`) ran in every bookkeeping transaction and every captured change: half of the
    statements of a worker. Now `_ensureOutboxOnce`: a look at `sqlite_master`, remembered per database after the
    commit. Test: `sync_engine_test.dart` ("sending writes no schema statements ...").
32. **Tests, step limits under load.** Fuzz steps of 10 s timed out when eight slices ran isolates at once (every seed
    passes 20 / 20 replays): 30 s now (`runSequence`, `waitAllSettled`, the engine fuzz).

Chaos round of the engine fuzz: the same object saved 2–4 times without waiting, several syncNow at once with a
trigger firing, writes while a sync runs, the app editing a row while its entry is sent, HTTP 300–504, broken answers
(a body that does not parse, a wrong number of results), slow answers, timeouts, the server sending back the rows
just pushed. `test/stress/sync_chaos_stress_test.dart`: 10 000 entries killed at random points of the whole sync
(also while a group of answers is stored) and recovered; a worker syncing thousands while the app starts, writes
1 000 more and presses sync now (never two senders).

Tests of parallel sending under chaos: `sync_crash_fuzz_test.dart` (a random parallel sync per seed — concurrency
1–8, batches, random answers and thrown network errors, the app or a worker with a random budget — killed before a
random write / commit statement and recovered), `sync_isolates_fuzz_test.dart` with random concurrency, worker budgets
that end mid-flight and workers killed at a random call, `sync_engine_fuzz_test.dart` with concurrency up to 8 and
random latency, and `test/stress/sync_stress_test.dart` (a big queue sent in parallel by the app and a worker).

New crash test: `sync_crash_test.dart` (the app and a worker killed before every write / commit statement of writes,
pushes, pulls, entry sends and deferred deletions; every copy recovered by the app: intact, entries a prefix of the
changes, everything sent with the same idempotency keys, the mirror equal to the server).

New random tests: `sync_engine_fuzz_test.dart` (one isolate: writes, bursts, rolled-back and committed transactions,
syncNow, clock, lifecycle, stop / start, network, random server answers; checked against a reference model) and
`sync_isolates_fuzz_test.dart` (the app and up to three workers in real isolates on one file, workers waking while
the app is in the background, the app coming back while they run, a worker killed in a call; a server in the test
isolate checks that two executors never send at once).

## Stress round (2026-11-19, in 2.0.0-dev.3)

New stress tests (`test/stress`, `FLUENT_STRESS` scale) found two limits; both fixed with regression tests first.
- `FluentFilter.ids` with more than 900 keys threw `FluentArgumentException` in every call (`deleteWhere`,
  `updateWhere`, `count`, `find`, `watch`, trash calls, `related`), and long `inList` / `notInList` bound one argument
  per value (old SQLite refuses more than 999). Long lists now go into a temporary table of the task's connection
  (`parts/fluent_value_lists.dart`): any number, any key type, composite keys, read pool, transactions. Test:
  `test/provider/crud/big_inputs_test.dart` (no statement binds more than 999 arguments).
- A burst of reads that cannot be merged took quadratic time: every finished read scanned, grouped, copied and filtered
  the whole waiting segment. The queue is indexed by (priority, weight) class (`fluent_engine_queue.dart`), same
  order. Test: `test/engine/engine_queue_complexity_test.dart` (comparisons stay linear).
- N+1 in graph saves: the stored children / links of every owner were read with one query per owner, and the links
  inserted with one batch per owner. Now per chunk of owners and one batch. Test: `query_count_test.dart` (saving 5 or
  40 graphs reads the same number of times).
- Optimization: savepoints of calls inside a transaction travel with the next statement (`_FluentLazyTxn`). Found on
  the way: the rollback must never be part of a batch (a failing batch then left a failed call's writes in the
  transaction; chaos seed 80017), and a failed batch must not lose the `SAVEPOINT` of a nested transaction that is
  still open (its later writes stayed after its rollback; chaos seed 140939). Test: `test/engine/lazy_savepoints_test.dart`,
  `chaos_test.dart`.
- Keyset paging scanned the index from the start on every page (the `OR` of the cursor condition kept SQLite from
  seeking): quadratic on big tables (stress x200). The cursor now adds `c >= v` (and `k1 >= v1` for composite keys).
  Test: `test/provider/crud/pagination_test.dart` (group `page_seek`, the query plan seeks).
- Optimization: a cache of expensive counts until the next write (guarded by `PRAGMA data_version` against other
  connections; checked when the task runs, so call order is kept). Test: `test/engine/count_cache_test.dart`.
- Debug builds: `FluentAnalyzer` pruned its burst counters on every call once they held 2000 keys. Now at most once
  per second.
- Optimization: saves skip the trash lookup while the table's trash is empty; batch writes build their statements
  once per row shape; row mapping copies a row once. Test: `test/provider/crud/row_flags_test.dart`.
- Optimization: reads of tables without rows that expire skip the expiry condition (a `count()` was a full scan).
  Test: `test/provider/crud/row_flags_test.dart`.
- Optimization: adjacent writes that cannot be merged run in one transaction (each call in a SAVEPOINT, completed after
  the commit, run again one by one when the transaction fails). Test: `test/engine/engine_write_groups_test.dart`.

## Guarantees round (2026-11-18, in 2.0.0-dev.3)

The 31 guarantees of `doc/guarantees.md` were tested with random sequences, injected failures, crash copies, chaos runs
and upgrade fixtures (plan and record: `TEST_PLAN.md`). The bugs found, by area, with the tests that cover them
(`test/engine/engine_guarantees_test.dart`, `engine_fuzz_test.dart`, `test/regressions/chaos_test.dart`,
`test/provider/{crud,relations,sync,schema,mapping}/*_guarantees_test.dart`, `test/db/*_guarantees_test.dart`,
`test/log/hints_guarantees_test.dart`).

### Engine and transactions
- Unawaited calls inside one transaction ran out of call order; each transaction now has a call chain. Test:
  `engine_guarantees_test.dart` (G7: unawaited writes inside a transaction apply in call order), `engine_fuzz_test.dart`.
- Two databases that call into each other (A to B while B to A) hung; the call that closes the wait cycle now fails with
  `FluentErrorCode.deadlock` (`FluentEngineException`) and the other side completes. Test: `engine_guarantees_test.dart`
  (G12: wait cycles between databases), `chaos_test.dart` (A to B and B to A at once).
- A cross-database read queued behind a pending write on the other database (which the watchdog cannot adopt) was no
  wait edge, so A-transaction → read on B while a B-transaction called A hung; such a read is now an edge while that
  write is queued, and the cycle-closing call fails with `deadlock`. Test: `engine_guarantees_test.dart` (G12 read gap,
  read first, watchdog off, no false positive, three databases), `chaos_test.dart` (cross reads, both directions).
- `pauseQueue()` waited for a running transaction on B that waited for its own call on the paused database A: pause,
  resume and the queued calls hung until `pauseWatchdog`. The drain no longer waits for transactions held by the
  pause. Test: `engine_guarantees_test.dart` (G12 pause), found by `chaos_test.dart` seeds 80052 / 80199.
- The same hang when B's call on A was a read answered by an identical read already queued on A (collapsed onto it):
  the queued read's caller was outside any transaction, so the pause did not see that B waits for it. The engine now
  remembers the callers collapsed onto a queued read. Test: `engine_guarantees_test.dart` (G12: read collapsed onto a
  read the pause holds), found by `chaos_test.dart` seeds 98265 / 98534 (20 000-seed run).
- A test clock move (`FluentClock.testNow`, `db.clock.advance`) ran the due trash purge / optimize in the zone of the
  caller: moved inside a nested transaction, the purge joined that transaction with a savepoint of its own and the
  savepoints were released out of order (`no such savepoint`). Timers now check in the zone they were created in,
  like their real timer. Test: `fluent_clock_test.dart` (a clock move runs due timers in their own zone), found by
  `crud_fuzz_test.dart` seed 57345.
- `trashPurgeInterval` / `optimizeInterval` below 1 s ran the job back to back: the library was never idle (a busy
  loop). They are raised to `FluentConfig.minMaintenanceInterval` (1 s) with a `configFallback` warning. Test:
  `misuse_guarantees_test.dart` (G27: purge and optimize every millisecond), found by G27 seeds 100402 / 102755.
- A local `DateTime` in the hour repeated when the clocks go back, stored as ISO text, read back one hour earlier
  without a word; it is reported as `precisionLost` now (KNOWN_BUGS limit). Test: `values_guarantees_test.dart`
  (G6 random values, wall-clock reference), found by G6 seed 81598.
- Under load a transaction ran longer than `transactionWatchdog` while still working, and the watchdog let reads
  called after it run inside it: they saw half of its writes, or a write that was then rolled back. Reads are let in
  only once the transaction has made no database call for a whole watchdog period (it waits for something outside
  it). Test: `engine_guarantees_test.dart` (G7: a slow transaction that keeps working), found by `engine_fuzz_test.dart`
  seed 55228 and `chaos_test.dart` seeds 95039 / 100030 (8 parallel slices).
- Test references fixed (no library change): G22 `startsWith` is case-insensitive for ASCII like `LIKE` (seed 80100);
  the sync fuzz reference marks a key the server deleted as known to the server (seed 36436).
- `cleanOrphans`, `schemaReport` and `purgeArchivedColumns` skipped a `dbKey` that is not open silently; they fail
  with `databaseNotOpen` like every other call. Test: `fluent_db_statics_test.dart`, `schema_rebuild_checks_test.dart` (was `schema_round3_test.dart`).
- SQL errors of `BEGIN` / `COMMIT` / `RELEASE` / `cleanOrphans` / `purgeArchivedColumns` are typed
  (`FluentQueryException`), and a failed nested `RELEASE` rolls the savepoint back. Test: `failures_guarantees_test.dart`
  (fault matrix), `crud_guarantees_test.dart` (every `FaultKind` at a write and at the commit).
- `save(new)` then `delete(new)` without awaiting left the row; merged saves inserted rows out of call order
  (`saveAll([id 6, new])` gave the new row a lower key than a serial run). Test: `engine_guarantees_test.dart` (G7: a new
  model saved and then deleted; merged saves give new models the same keys as a serial run).
- `updateAll` now returns the number of distinct rows updated. Test: `crud_guarantees_test.dart` (G29: updateAll with the same key twice).
- An exception thrown by app code inside a write (e.g. `buildJson`) is a `FluentArgumentException`
  with the original as `cause`. Test: `misuse_guarantees_test.dart` (G28: buildJson throws).

### Relations
- A child added to a list was removed by another loaded view over the same column (`FluentLoad.all`). Test:
  `relations_guarantees_test.dart` (G3: a child added to one list is not removed by another loaded list),
  `relations_fuzz_test.dart`.
- G3 limit: a model rebuilt from a read (`copyWith`) lost `unloadedRelations`, so its empty / default lists removed
  every stored child. Reads now keep load info by list instance; an empty list on a model the app built removes
  nothing (`relationListKept`) unless `relationSync: replace`. Tests: `relations_guarantees_test.dart` (G3: a model
  rebuilt with copyWith ..., an empty list on a model the app built ...), `relations_fuzz_test.dart` (rebuildOwner,
  builtOwner).

### Sync
- Three lost deletions: delete, save, delete before a push; a push whose answer was lost (a "sent" marker,
  `synced_version` -1, is committed before `onPush`); a local change kept over a server row, then deleted. Test:
  `sync_guarantees_test.dart` (G10 group), `sync_fuzz_test.dart`.
- `keepServer` did not restore a trashed unpushed row; a server row sent again after a pushed delete did not come back
  from the trash; `merge` touched trashed rows; a page answered after a cancel was stored. Test:
  `sync_guarantees_test.dart` (G24 group and the mode / policy matrix), `sync_fuzz_test.dart`.
- Sync result errors are `FluentSyncException` (original as `cause`); the `failed` event of `watchRemote` carries one
  too. Test: `sync_guarantees_test.dart` (G13: a failed sync reports a typed error), `test/docs/doc_examples_test.dart`.
- Lost update (chaos seed 81828 of the night run): the transaction watchdog let a waiting `pendingSyncBatch` read into
  a long transaction on the same database; the push sent that transaction's change, the transaction rolled back, the
  row's version no longer matched (nothing marked) and its committed state counted as synced: the server kept the
  rolled-back value, the device's row was never sent again (same for a rolled-back deletion; a merge could be built
  from a rolled-back local row). Root fix: internal `FluentTask.committedOnly` reads (`pendingSyncBatch`,
  `unpushedCounterparts`, `lastPull`, watchRemote's fetch time) are never adopted by the watchdog; they wait for the
  commit and are always an edge of the cross-database wait graph (cycles stay `deadlock`); after the new
  `FluentConfig.committedReadTimeout` (30 s) while a write runs they are refused with the new transient
  `databaseBusy` (a transaction awaiting a sync started outside it never hangs; `retries` sync later). Test:
  `sync_guarantees_test.dart` (group "G10 sync never sends or merges a rolled-back change": waiting and refused modes,
  the G12 same-database test, success with retries), `chaos_test.dart`.

### Schema
- `oldName` onto a name a live column holds: the old holder is archived ("replaced by ...") and the rename
  runs. A swap (`a` from `b`, `b` from `a`) exchanges the values once. Test: `schema_guarantees_test.dart` (G4: two columns
  that swap names; oldName onto a name an existing column holds), `schema_fuzz_test.dart`.
- A `foreign_key_check` failure after the schema `COMMIT` no longer fails the start. Test:
  `schema_guarantees_test.dart` (G4 / G19 quarantined parent), `failures_guarantees_test.dart` (a failure at every
  statement of a migration).
- Children of rows moved to a quarantine table: they stay in place and are reported as `danglingReferences` (naming the
  quarantine table, with a fix). Test: `schema_guarantees_test.dart` (G4 / G19: the children of a quarantined parent).

### Values and input
- Non-numeric text, or an integer beyond int64, into an `INTEGER` / `REAL` column is refused
  (`unsupportedValue`; numeric text still converts); value-kind and converter columns are judged by their own type. A
  `String` with a lone UTF-16 surrogate is refused (it would have been changed to U+FFFD). Test: `input_guarantees_test.dart` (G22).
- `missingColumns` overriding a `buildJson` field (a converter) warned. Test: `values_guarantees_test.dart` (G25 / G26).
- `fromCacheJson` received `expiry_date` / `sync_version` / `synced_version`; `findMaps()` without columns returned them.
  Test: `input_guarantees_test.dart` (G29: findMaps without columns), `relations_guarantees_test.dart` (G29).
- `FluentCursor` encode / decode tags bytes and non-finite doubles. Test: `values_guarantees_test.dart` (G17: the
  cursor text matches the golden), `input_guarantees_test.dart` (G22: cursors).

### Settings, models, logging
- Negative or huge `trashRetention` / `archiveRetention`, negative `historyLimit` / `busyTimeout` and an out-of-range
  `readConnections` fall back with `configFallback`. Test: `misuse_guarantees_test.dart` (G27).
- Duplicate column names did not warn (`schemaFallback`); an empty table name is refused. Test: `misuse_guarantees_test.dart`
  (G28 catalogue).
- Issues without a fix; title / details / fix delivered through `onIssue` / `report()` not redacted; `FluentDb.clear`
  failures without an I/O hint. Test: `hints_guarantees_test.dart` (G26), `failures_guarantees_test.dart` (G15, G1 clear).

## Audit 2 (2026-11-17, fixed in 2.0.0-dev.2)

Eight areas audited in parallel, every finding checked against the code; all fixed with a regression test and edge
cases. Tests: `test/provider/relations/relations_audit2_test.dart`, `test/engine/engine_fixes_test.dart` (group `engine_audit2`),
`test/provider/schema/schema_audit2_test.dart`, `test/provider/crud/crud_audit2_test.dart`,
`test/provider/sync/sync_audit2_test.dart`, `test/db/lifecycle_audit2_test.dart`,
`test/provider/mapping/mapping_audit2_test.dart` (numbered like the items below).

### Relations
1. **HIGH.** Saving a model loaded through a `limit` / `where` relation removed the children the view did not show.
   Now a `limit` relation removes nothing, a `where` relation only rows matching it, trashed / expired children and
   targets are never "missing". Found on the way: links to trashed tags were deleted by a save of the owner.
2. **HIGH.** Saving an `includeDeleted` list restored its trashed children; they now stay in the trash.
3. **MEDIUM.** The writer ignored `unloadedRelations` and deleted children of relations that were never loaded.
4. **MEDIUM-HIGH.** `findParents` through `oneOf` returned parents of other types (or threw); now filtered by type.
5. **Decision.** `insertOnly` on an existing root writes nothing for its relations.

### Engine and transactions
6. **HIGH.** Two adjacent saves of the same new model merged and inserted two rows; one instance never merges twice.
7. **HIGH.** Keys generated in a rolled-back transaction / savepoint stayed on models (rowid reuse overwrote another
   row); `FluentTransactionScope.whenRolledBack` takes them back. Found on the way: a failed merged batch rerun call
   by call kept the keys of its rolled-back attempt.
8. **HIGH.** `FluentDb.clear()` / `purgeArchivedColumns()` inside a transaction deadlocked. `clear` runs in the open
   transaction; inside another task (and `purgeArchivedColumns` inside a transaction) the call is skipped with
   `ignoredCall`.
9. **HIGH.** A transaction on A inside a transaction on B deadlocked on the next write to B: transaction scopes are
   kept per database, a task clears only its own.
10. **MEDIUM.** Merged patch saves of one row lost a patch (`_matchKeys` now uses `keyValueOf`).
11. **LOW-MEDIUM.** A re-entrant `_processNext` could start reads before a taken write; nested passes are deferred.
12. **LOW-MEDIUM.** `cleanOrphans` ran outside the queue without events; now a queued write with `update` events.
13. **LOW.** The tuner counted an earlier run's auto index again (`_servedShapes` refilled at start).

### Schema and migrations
14. **HIGH.** `oldName` + a new column under the old name broke the table; renames are resolved first (chains work),
    the freed name is added empty, a fast start with a snapshot missing a model column takes the full sync, and a
    table missing a model column after the steps is refused (`schemaConflict`).
15. **HIGH, data loss.** Children of a parent quarantined in `__fluent_rejected_*` were deleted by the start-up orphan
    clean-up; references into quarantine tables are kept and reported (`danglingReferences`).
16. **MEDIUM.** The fast start ignored a missing FTS module; it now compares the stored definition with this SQLite.
17. **LOW.** 1.x type values were adopted on every full sync; now only with their table's rename. Unquoted 1.x
    indexes are the model's; found on the way: duplicate 1.x column indexes of renamed tables are dropped.

### CRUD
18. **MEDIUM, regression of the dev.2 cursor check.** ISO text on DateTime columns of `iso8601` tables is accepted.
19. **MEDIUM.** `FluentDb.deleteAll` / `Iterable.deleteAll()` / base-type deletes set `deletedAt` now.
20. **MEDIUM.** `delete` / `restore` change the models after the commit (`whenCommitted`).
21. **MEDIUM.** The soft-delete stamp is always epoch milliseconds; old ISO stamps are converted once at start
    (`storedFormatAdopted`, new issue kind).
22. **LOW.** The `watch` expiry timer follows the library clock (`FluentClockAlarm`).
23. **LOW.** Updates by key skip expired rows (`includeExpired` on `updateById` / `updateWhere`); upsert renews an
    expired row, insertOnly writes over it.
24. **LOW.** Active-record calls all resolve the provider by the runtime type.

### Sync
25. **MEDIUM.** `FluentDb.clear()` kept tombstones (a next user pushed old deletions).
26. **LOW-MEDIUM.** `clearTable()` kept the table's tombstones; they are dropped and counted.
27. **MEDIUM.** A save of a tombstoned key kept the tombstone (push sent upsert + delete); it is dropped in the write.
28. **MEDIUM, confirmed.** `replaceLocally` / `clearLocally` removed unsynced children through FK cascades; found on
    the way: the same through `oneOf` references. Parents of unsynced descendants are kept.

### Lifecycle, settings, logging
29. **MEDIUM.** `init` after a queued `close` / `restart` shared the pending init and was dropped.
30. **MEDIUM.** File paths were not redacted (`<path hidden>` now, also in `FluentGroup.toString`).
31. **MEDIUM.** Per-database config (diagnostics) was unknown during init.
32. **LOW-MEDIUM.** Zero / negative intervals made a busy loop; fallback + `configFallback`, no overlapping runs.
33. **LOW.** `init(config:)` / `planMigrations(config:)` nullable (keep the settings in use); `$e` redacted;
    `setupLogging(removeOnRecord:)`; the test package resets logging per test; `busy` no longer blocks a recreate.

### Values and mapping
34. **MEDIUM.** `defaultValue` is stored like a saved value (converter, dateTimeFormat); NaN fails typed.
35. **MEDIUM.** `aggregate` with groupBy / several min-max keeps the UTC flag.
36. **LOW.** Cursors round-trip bytes and non-finite doubles; garbage text fails typed.
37. **LOW.** ISO-8601 text has six fraction digits; old values are padded once at start (`storedFormatAdopted`).
    Found on the way: `FluentIsoDateTimeConverter` had the same problem.
38. **LOW.** Unquoted column names with spaces get a quoting hint.

### Docs
39-40. Fixed by the docs pass (non-compiling `oldName` examples, install line, wording).

## Known bugs of 2.0.0-dev.1 (fixed 2026-11-17, in 2.0.0-dev.2)

1. **LOW.** A damaged `_fs_metadata` value lost the UTC flag of a `DateTime`. Now the tag pairs still readable in the
   damaged text and the tags intact rows of the table gave the column are used before the column kind
   (`_FluentRowPlan._seenTags`). Test: `test/provider/mapping/mapping_edges_test.dart` ("damaged metadata keeps the
   UTC flag"). What is left (no intact row, unreadable text) is a known limit in `KNOWN_BUGS.md`.
2. **LOW.** `FluentTask.staticWeight`: a `find` without a helper weighed 40, with a helper and no `limit` 80, so an
   unfiltered find looked cheaper. The unbounded weight now applies with or without a helper. Tests:
   `test/engine/engine_test.dart` (order of weights), `test/models/models_misc_test.dart`.
3. **LOW.** `findPage` cursor values were not checked against the columns; a wrong value failed later in SQL (or read
   a wrong page). Now a cursor with a missing key column, a non-stored value or text for a numeric column fails with
   a `FluentArgumentException` and a hint before any SQL. Test: `test/provider/crud/pagination_test.dart`.
4. **LOW.** The maintenance timers (trash purge, `PRAGMA optimize`) were real `Timer.periodic`. Now
   `FluentClockTimer` runs them by library time: moving `db.clock` runs them, a failing run is reported and the timer
   keeps going, a clock moved back never stalls it, `close` cancels it. Tests:
   `test/db/fluent_db_lifecycle_edges_test.dart` (group "timers").

## Audit 1 (2026-11-04, was `KNOWN_BUGS.md`)

The item numbers are used by `test/regressions/known_bugs_test.dart`.

Audit of `lib/` (working tree, uncommitted v2.0.0 refactor).

### Status (2026-11-04)

Worked through. Regression tests: `test/regressions/known_bugs_test.dart` (numbered like the items below) and
`test/regressions/audit_bugs_test.dart` (items 1, 2). 562 tests pass, analyzer clean.

* **Fixed, with a test:** 1, 2, 3, 4, 5, 8, 9, 11, 12, 16, 19, 22, 23, 24, 26, 28, 32, 33, 39, 40, 41, 42, 43, 44,
  45, 46, 47, 49 / 67, 50, 54 (missing `removedAt`), 58, 60, 61 (`FluentGroup`, `FluentDbColumn`), 62, 65, 66.
* **Fixed, checked by reading** (hard to reproduce in a test): 6, 7 (link rebuild keeps every link, asides get a free
  name), 10 (no reset for busy / locked / read-only files), 13 (post-commit work outside the retry), 14 (borrowed read
  connections closed after their read), 15 (factory errors come back as text, only isolate failures switch it off),
  18, 20, 21 (registry copied before awaiting), 25 (docs: `null` leaves the expiry alone; how to clear it), 29, 30,
  31, 34 (cached per schema), 35, 36, 37, 38, 48, 51 (debug logs), 53 (`Expando`), 55, 56, 57 (default folder only),
  64 (deletes before upserts), 68 (only links to the deleted table), 69 (one sample per schema compile).
* **Not a bug / by design:** 17 (`_closeAll` already clears the registry), 52 (text keys match SQLite affinity),
  54 bootstrap part (no older date exists), 59 (a running app cannot read its code; documented), 61 `TableHelper`
  (internal, never cleared), 63 (sqflite serializes PRAGMA / EXPLAIN with open transactions; documented), 27 / 70
  (mirror must compare the whole scope; paged in round 3), the `autoCorrectAllowed: false` part of 4 (the user's
  explicit choice).
* **Found on the way, fixed:** sqflite's `insert` / `update` / `query` / `delete` helpers quote only SQL keywords, so
  tables and columns with a quote, a space or a dash could not be saved; the library now passes quoted names (tests
  58b, 58c).

Status: **confirmed** = reproduced by a failing test or checked directly; **read** = found by reading the code only.

### Confirmed

1. **HIGH, confirmed.** `buildJson` is called in the scheduler (`_matchKeys`, `lib/src/core/fluent_engine/fluent_engine.dart` ~602), outside the error handler. A throwing save never completes its Future, and later writes of that database wedge.
2. **MED, confirmed.** `fluentValueKey` (`lib/src/utils/fluent_filter.dart` ~489-494) falls back to the text form of the value. Distinct objects with the same `toString` share a read-collapse key.
3. **HIGH, read.** `FluentKey`: `==` uses `mapEquals` (order-free), `hashCode` depends on entry order (`lib/src/models/db/fluent_key.dart` 52-55). Equal keys in different order end up duplicated in `Set` and `Map`.
4. **HIGH, read.** Empty primary key falls back to `id` via `putIfAbsent`, which returns an existing non-PK `id` column (`lib/src/core/fluent_provider/parts/fluent_schema.dart` ~208). The key becomes a non-PK column, so upserts and updates by key stop finding rows. Same pattern near ~230 when `autoCorrectAllowed` is false.
5. **HIGH, read.** `FluentProvider` `hashCode` and `==` use mutable `_dbName` and `_db` (`lib/src/core/fluent_provider/fluent_provider.dart` 355-359). `FluentGroup.providerList` is a `Set`, and `_getSortedProviders` uses `contains`, so membership breaks after `setDbName` or `setDb`.

### Read: data loss and corruption

6. **HIGH, read.** `_rebuildLinkTable` (`lib/src/core/fluent_provider/parts/relations/fluent_relation_graph.dart` ~1152-1181): `INSERT OR IGNORE` silently drops links when a new NOT NULL key column is not among the common columns.
7. **MED-HIGH, read.** Same function, no-common-columns path (~1156): `DROP TABLE IF EXISTS __fluent_old_<table>` deletes links kept aside by an earlier rebuild.
8. **MED-HIGH, read.** External-content FTS is tied to rowid (`lib/src/core/fluent_provider/parts/schema/fluent_full_text.dart` ~166-184). For tables without an INTEGER PK, `VACUUM` may renumber rowids, and there is no rebuild on VACUUM. Search can return wrong rows.
9. **MED, read.** Schema rebuild (`fluent_schema_sync.dart` ~721-727): archived columns on disk that are missing from `snapshot.archived` are not carried into the new table and are lost without a warning.
10. **MED, read.** `resetOnSchemaError` (`lib/src/core/fluent_db/parts/fluent_db_lifecycle.dart` ~223-246) deletes the file on any error except `migrationRefused`, including busy or locked files.
11. **MED, read.** `deleteDatabases(reopen: false)` (lifecycle ~519-521) stores all groups in `_lastConfig`, including deleted ones. A later `restart()` recreates the deleted files.
12. **MED, read.** Auto list relation with two owners (`fluent_relation_graph.dart` ~957-963): the `otherOwners` check runs before the column check, so the relation becomes `manyToMany`, its columns are ignored, and cascades do not run. Confidence medium.

### Read: wrong behaviour without data loss

13. **MED, read.** `_executeInMain` (`fluent_engine.dart` ~935-973): post-commit work runs inside the `try`. An exception there re-runs every call of a batch, so inserts and increments happen twice.
14. **MED, read.** `initMultiple` (`fluent_engine.dart` ~242) closes read connections that running reads still borrow.
15. **MED, read.** `_mapInIsolate` (`lib/src/core/fluent_provider/parts/fluent_row_mapping.dart` ~251): any error, including one thrown by a user factory, permanently disables isolate mapping for the provider.
16. **MED, read.** `_FluentRowPlan.build` (row mapping ~37-52) catches only `TypeError` from user factories; other exceptions escape untyped.
17. **MED, read.** `_init` (lifecycle ~219-258): a non-retry failure does not call `_reset()`, so groups registered earlier stay in the registry while `_isInitialized` is false.
18. **MED, read.** `_init` (lifecycle ~274, ~282): read-pool opening and `FluentTuner().start` run outside `try`. A failure leaves the engine and databases open.
19. **MED, read.** `_restart` (lifecycle ~447-450): the user `update` callback runs after the engine shut down, without error handling; `_isInitialized` stays true if it throws.
20. **MED, read.** `planMigrations` is documented as serialized but is not (lifecycle ~14-15; `fluent_db.dart` ~804).
21. **MED, read.** Iterating `_groupedRegistry` across `await` while `close` or `register` modify it can throw `ConcurrentModificationError` (maintenance ~98-110; `schemaReport` ~703-718).
22. **MED, read.** Composite-key rebuild (`fluent_schema.dart` ~255-267) drops `valueKind`, `indexed` and `isUnique`: enum, bool and DateTime key columns filter wrongly.
23. **MED, read.** `_prepareSqlJson` (`lib/src/core/fluent_provider/parts/fluent_mapper.dart` ~21): `addAll(metadata)` into an unmodifiable map returned by `buildJson` throws `UnsupportedError`.
24. **MED, read.** Filter value encoding (`fluent_mapper.dart` ~101-107): `on Object` silently uses the raw value when the converter fails, so filters return wrong rows.
25. **MED, read.** `timeToLive` null (`fluent_mapper.dart` ~80-85): the expiry column is not written, so an upsert keeps the old expiry. The docs contradict themselves (`lib/src/interfaces/fluent_storable.dart` ~187-189).
26. **MED, read.** `findPage` (`lib/src/core/fluent_provider/parts/crud/fluent_read.dart` ~298): the sort-column check uses `tableColumns`, which includes internal columns; the error appears later, in `_storedValue`.
27. **MED, read.** `watchRemote` with `mirror` (`lib/src/core/fluent_provider/parts/fluent_watch_remote.dart` ~323): reads all visible keys without a limit on every fetch.
28. **MED, read.** `_executeSave` (`lib/src/core/fluent_provider/parts/crud/fluent_execute_crud.dart` ~114-129): `_syncDeletedAt` changes user models before commit; a rollback leaves them changed.
29. **MED, read.** `_tupleFilter` (`fluent_relation_graph.dart` ~224-227): `as Object` on a null id throws a `TypeError`; for composite keys a null silently matches nothing.
30. **MED, read.** `_zipKey` (`fluent_relation_graph.dart` ~202): a plain id for a composite key goes into the first column only; the rest become NULL.
31. **MED, read.** `_findRelations` (`fluent_relation_graph.dart` ~779-781): a `buildJson` error silently disables auto relations.
32. **MED, read.** `_throughLink` (`fluent_relation_graph.dart` ~751-755): a self-through without `parentVia` or `childVia` is dropped silently.
33. **MED, read.** Relation REFERENCES (`fluent_relation_graph.dart` ~1074-1076): a PK column gets no REFERENCES; a user REFERENCES suppresses the declared `onDelete`. The library then assumes a cascade that SQL does not perform.
34. **MED, read.** Full-text helpers: `fullTextColumns` (`fluent_full_text.dart` 24-45) logs issues on every access.
35. **MED, read.** Tuner `_drop` (`lib/src/core/fluent_tuner/fluent_tuner.dart` ~248-260) decrements the counter and reports "Dropped" even when the provider is null.
36. **MED, read.** Tuner index name `fluent_auto_<table>_<cols>` (~197) ignores the query shape, so two shapes share one index and dropping it hurts the other (~251).
37. **MED, read.** Tuner `_checking` entries (~50, ~191, ~238) are removed only on measurement or failure; a shape that never reaches the sample count keeps its entry forever.
38. **MED, read.** `_isWrite` (`lib/src/core/fluent_table_stats_tracker/fluent_table_stats_tracker.dart` ~249) scans all enum values on each call from `slowest` and `measuredHints`.
39. **MED, read.** Log redaction (`lib/src/core/fluent_log/fluent_log.dart` ~241): the `args [...]` regex matches only at the end of the text. Confirmed by reading.
40. **MED, read.** Log sink (`fluent_log.dart` ~110-119): `onRecord` receives unredacted `message`, `context` and `error`. Confirmed by reading.
41. **MED, read.** `FluentLogRecord.format` (`lib/src/models/fluent_log_record.dart` ~71-84): `message`, `hint` and `context` are printed without redaction.
42. **MED, read.** `json` codec (`lib/src/utils/fluent_type_codecs.dart` ~56-63): corrupt JSON silently returns the raw string.
43. **MED, read.** Locale codec (`fluent_type_codecs.dart` ~45-46): three-part tags such as `zh-Hant-TW` lose script and region.
44. **MED, read.** `FluentEpochDateTimeConverter.fromSql` (`lib/src/models/db/fluent_converter.dart` ~109): returns a local DateTime, so a UTC value does not compare equal after a round trip.
45. **MED, read.** `FluentGroup.providerList` is built with `toSet()`, which silently merges two equal provider instances (`lib/src/models/fluent_group.dart` ~105).
46. **MED, read.** `deleteDatabases` checks `_lastConfig` rather than the open registry (lifecycle ~436-519).
47. **MED, read.** `keyFilter(null)` returns a null-safe filter while `keysFilter` rejects null (`fluent_provider.dart` ~422, ~230-239).
48. **MED, read.** `_polymorphicCascade` (`fluent_crud_helper.dart` ~917) converts owner arguments with the child's table settings.
49. **MED, read.** Owned-children load (`fluent_relation_reader.dart` ~112-127) loads all children and truncates by `limit` afterwards.
50. **MED, unverified.** `FluentClock.isReplaced` (`lib/src/utils/fluent_clock.dart` ~15) relies on `identical` over a static tear-off. If tear-offs are not canonical, the flag is always true.

### Low

51. Silent catches: `fluent_watch.dart` ~116, `fluent_crud_helper.dart` ~720, `fluent_watch_remote.dart` ~159.
52. `_valuesKey` (`fluent_crud_helper.dart` ~543) compares text forms, so `1` and `'1'` collide.
53. Static `_hubs` and `_running` in `lib/src/sync/fluent_syncable.dart` 58-62 are never cleared.
54. Archive `removedAt` is reset to now at bootstrap (`fluent_schema_sync.dart` ~530). `FluentArchivedColumn.fromJson` defaults `removedAt` to epoch 0, so an archive with missing JSON expires at once (`lib/src/models/schema/fluent_schema_report.dart` 29).
55. `_reset` (`lib/src/core/fluent_db/parts/fluent_db_locator.dart` 11-19) does not cancel the trash and optimize timers.
56. Read-only groups still get trash purge and optimize writes (maintenance ~95-111).
57. The fixed legacy file name `fluent_system.db` is deleted in the shared folder (lifecycle ~356-367).
58. `orderBy` validator (`fluent_crud_helper.dart` 114-124) rejects valid `""`-escaped identifiers.
59. `FluentDbMigration.contentHash` (`lib/src/models/db/fluent_db_migration.dart` 71-87) ignores the body of `onMigrate`, so an edited step is not reported.
60. `fluentRetryDelay` (`lib/src/utils/fluent_retry.dart` 15) has no cap and produces an infinite delay for very large attempts (`2^attempt`).
61. `copyWith` on `FluentDbColumn`, `TableHelper` and `FluentGroup` cannot set nullable fields to null.
62. `FluentTableSnapshot.fromJson` (`fluent_schema_report.dart` 81-97) uses bare casts, so a corrupt snapshot fails at start with an unhelpful `TypeError`.
63. Tuner `_pragma` and analyzer `explain` run outside the queue; their behaviour under concurrent writes is untested.
64. Telemetry: the stats batch writes upserts before deletes (`fluent_table_stats_tracker.dart` ~214, `fluent_engine.dart` ~875).
65. `FluentDbKey` implementation has no `==` or `hashCode`; the library keys databases by string, so this is only a usability gap.
66. `_changesData` (`lib/src/models/task/fluent_task.dart` 115-117) matches keywords anywhere in a `WITH` statement, and `isStreamOp` misses SQL that starts with a comment.

### Performance

67. Relation `limit` is applied after loading all children (see item 49).
68. Link-table orphan `DELETE` scans the whole table on every hard delete when foreign keys are not enforced (`fluent_relation_graph.dart` ~1287-1293).
69. `modelSample` (a user getter that builds a model) is read about five times per schema recompute (`fluent_schema.dart` 126-141) and once per provider on each trash purge (maintenance ~101).
70. `watchRemote` `mirror` reads all visible keys per fetch (item 27).

### Could not confirm

- `case FluentRelationType.one` in the relation graph switch has no `break` (`fluent_relation_graph.dart` 499-512). `fvm dart analyze` on that file reports no issues, so it is not a compile error; keep watching it.
- Auto list with two owners (item 12) is not reproduced by a test.
- Rejected: `linkSource` drops the soft-delete filter when visibility has arguments. Visibility never produces arguments, so the filter is applied.

## Fixed and finished, by area (was `TODO.md`)

### Review order (top → down)

1. Base types: models, configs, enums, filter, sanitizer ✅ (round 2 done)
   Done out of order: 7. Relations ✅, 4. Schema & migrations ✅
   Next: 2. Errors & logging ← **next**
2. Errors & logging (unified "what → why → how to fix" format)
3. Model layer: `FluentStorable`, columns, schema inference, mapper
4. Schema & migrations ✅ (sync v2)
5. `FluentDb.init` & lifecycle
6. CRUD
7. Relations & soft delete
8. Engine: queue, ordering, transactions, batching
9. Sync: `reactiveSync`, `syncWithServer`
10. Telemetry: stats tracker, system DB

---

### 1. Base types & model layer

#### Done
- [x] `ExecutionPolicy` value equality; one default chunk size (`ExecutionPolicy.defaultChunkSize`).
- [x] `FluentEngineConfig ==` includes `alertPauseDuration`.
- [x] `FluentDbColumn` immutable (`copyWith` instead of mutation); FK clause appended to user `customSql` instead of replacing it.
- [x] Primary key auto-correction actually applied (in `getFullSchema`), with hint.
- [x] `closeAll()` safe after a failed `init`; `dropDatabase` uses the `.db` path; invalid DB name message not duplicated.
- [x] New test harness (`test/helpers/`), old tests removed.

#### Done (round 2 — all covered by tests in `test/models`, `test/<component>`)
- [x] Identifiers always quoted in generated SQL (reserved words like `order` work); `FluentFilter` quotes plain column names.
- [x] Registration checks with hints: unknown index columns, default value vs column type, composite key + AUTOINCREMENT,
      duplicate key columns, missing key column added, relations to composite-key tables disabled, anonymous / duplicate relations.
- [x] Column: typed `defaultValue` (auto-escaped) + `FluentSqlExpression`; `collation`; boolean `CHECK (x IN (0,1))`.
- [x] `FluentIndex`: multi-column, unique, partial; created on existing DBs at startup; duplicate data → hint, init continues.
- [x] Table-level `CHECK` constraints (`FluentCheck`).
- [x] Composite primary key: `primaryKeys`, `FluentKey`, `item.key`, `PRIMARY KEY (a, b)`, `withoutRowId`;
      CRUD by key through `keyFilter` / `keysFilter` / `matchFilter` in `FluentProvider`.
- [x] Relations keyed by name (`mapToKey`): `relations` is a `List`; several relations to one type get `<name>_id` columns.
- [x] Per-column converters (`FluentConverter` + enum / ISO date / epoch date / JSON).
- [x] Versioned migration steps: `rawSql`, `dropColumns`, `onMigrate` (`__fluent_migrations`; fresh tables only record versions).
- [x] DB config: `FluentGroup.directory`, `FluentGroup.readOnly`, `SQLitePerformanceConfig.busyTimeout`.

#### Known limits of round 2 (keep in mind)
- [x] Changed `CHECK`s rebuild the table; rows the new schema rejects (CHECK / UNIQUE) go to `__fluent_rejected_<table>_r<rev>`
      with a warning + restore hint, never deleted; when every row would be rejected the change fails (2026-10-26).
- [x] One conversion table `FluentTypeCodecs` (built-in types, same tags as before) for writing and reading; `enumValues`
      creates a `FluentEnumConverter` (name or index, reads both); converter columns ignore old per-row tags (2026-10-26).
- [x] Writes on a `readOnly` database fail with the raw SQLite error — now `FluentQueryException` (`readOnly`) + hint.

#### Deferred (decided, do later)
- [x] `primaryKeyValue`: key column names cached per instance (`Expando`), one `buildJson()` per access, falls back to
      the generated id recorded after insert (2026-10-20).
- [x] `FluentDbColumn.timestamp` maps to `BLOB` (docs say INTEGER). Change only together with the migration fixes (type change triggers a table rebuild).
- [x] Multi-column foreign keys (relations to composite-key tables) — done in the relations module (2026-10-20).
- [x] `Color` / `Locale` come from `dart:ui`; only `TimeOfDay` is imported from material (2026-10-26).

### 2. Errors & logging — reworked (2026-10-25), tests: `test/log/diagnostics_test.dart` (group `errors_logging`)

Decisions: errors the caller receives are logged as warnings (errors only for failures nobody receives);
`FluentErrorCode` is an enum; SQL arguments / paths hidden by default; release default level = warning.

#### Fixed
- [x] Default output lost the cause and stack trace → `FluentLogRecord.format` prints the cause (redacted) and, for
      errors, the first stack lines.
- [x] Merged-batch failures logged twice → errors are logged once in `FluentProvider.internalExecute` (skipped for the
      merged batch itself); `FluentLog.raise` defers inside provider calls; a `reported` flag prevents repeats.
- [x] Raw `SqfliteFfiException` from reads → mapped by `_sqlError` (no such table / column, constraints, read-only).
- [x] `setupDefaultDebug` ignored after the first log → `setupLogging(level:)` applies at any time.
- [x] Cancellations → `FluentCancelledException` (`cancelled` / `engineClosed` / `engineReset`).
- [x] Doubled not-initialized messages; `toggleLogging(false)` printing; hint only in the log (now on the exception).

#### Done
- [x] One hierarchy: `FluentException` (`message`, `code`, `hint`, `cause`, `stackTrace`) + 9 classes by meaning; old
      classes removed; no raw `ArgumentError` / `StateError` / `UnimplementedError` / `DatabaseException` to users.
- [x] Logging API: `FluentDb.setupLogging({level, onRecord, console, colors, showSqlArguments, enabled})`,
      `FluentLogRecord`, `FluentLogLevel.hint`, `debugPrint`, colors only on desktop, release default warning.
- [x] `FluentHint` + `FluentDb.onHint` (once per key and run, always printed in debug); slow-filter index hint uses it.
- [x] Masking: `FluentLog.redact` (args, FFI parameters, database path) in exceptions' `toString` and log output.
- [x] Every warning / error has a hint; levels aligned; outdated texts rewritten ("what → why → how to fix").
- [x] Dead `FluentDbSummary` / `FluentDbHealthReport` removed (were the 15 analyzer infos).

#### Later
- [x] Error codes table with fixes in the AI docs: `doc/ai/error-codes.md` (a test checks every code is listed).
- [x] More analyzer hints → §10 "Analyzer / optimizer" (2026-10-27).
- [x] `FluentDb.*` statics threw lookup errors synchronously (`.catchError` missed them) → `Future.sync` /
      `_safeStream`: failed futures and stream error events (also `transaction`, `reactiveSync`, relation ops).

### 4a. Schema sync v2 — done (2026-10-20), covered by `test/provider/schema/schema_sync_test.dart`

**Snapshot & sync**
- [x] `__fluent_schema` (same DB file): per table — column definitions, key, CHECKs, WITHOUT ROWID, our indexes,
      revision, archived columns, pending NOT NULL, applied steps (label + content hash). Replaces `__fluent_migrations`.
- [x] Model == snapshot → no DDL (fast start). First start on an existing DB bootstraps the snapshot from PRAGMA.
- [x] New column → `ADD COLUMN`; rename (`oldName`) → `RENAME COLUMN` (SQLite ≥ 3.25) else rebuild;
      type / key / constraint change → safe rebuild; changed index → drop + create; removed index → drop (ours only).
- [x] NOT NULL without default on a non-empty table → added nullable + warning; enforced on a later start once no NULLs remain.
- [x] `FluentDbColumn.timestamp` → INTEGER (one rebuild for existing tables).
- [x] No double work on first start (tables are created by the sync, not in `onCreate` + sync).

**Removed columns**
- [x] Default soft: rename to `__fluent_removed_<name>_r<revision>`, constraints dropped, never read/written.
- [x] Hard: `dropColumns` (removes the live column AND its archives) or `FluentGroup(removedColumns: FluentColumnRemoval.drop)`.
- [x] Restore only explicitly: `restoreColumns: {'name': 'title'}` (type must match); `oldName` maps live columns only,
      with a hint when an archive of that name exists.
- [x] Auto purge: `FluentGroup(archiveRetention: Duration(days: 30))` default, `null` disables;
      `FluentDb.purgeArchivedColumns(olderThan: ...)` (required parameter).

**One-time steps**
- [x] Label `version` (int) or `id` (String), one of them required; run in declaration order; label = "applied".
- [x] Content hash per applied step: changed after applying → warning (won't rerun, use a new label).

**History & report**
- [x] `__fluent_schema_history`: every applied change and every failure (written after rollback);
      `FluentGroup(historyLimit: 100)` per table.
- [x] `FluentDb.schemaReport()`: current state + history, readable `toString()`.

**Safety & maintenance**
- [x] User triggers / views saved before a rebuild and recreated after (warning with SQL when impossible).
- [x] No silent DB deletion: only `FluentGroup(resetOnSchemaError: true)`.
- [x] Start-up orphan clean-up only with FKs off or after `foreign_key_check` found violations; partial index on `expiry_date`.

### 4. Schema & migrations — confirmed bugs
- [x] 🔴 Table rebuild cascaded deletes into child tables — fixed: FKs are switched off before the schema transaction, `PRAGMA foreign_key_check` after (test: relations_test "Schema rebuild keeps related data").
- [x] 🔴 A column removed from the model is silently dropped with its data (also when a relation fails to resolve). Default must keep unknown columns; dropping only via explicit migration step.
- [x] 🟠 Adding a `NOT NULL` (no default) or `UNIQUE` column fails `init` (`ALTER TABLE ADD COLUMN` limits). Fall back to rebuild / clear error with hint. In `isDev` this currently deletes the whole DB file.
- [x] 🟠 `FluentDbDataType.custom` columns rebuild the table on every start (`CUSTOM` vs disk type).
- [x] 🟡 Constraint changes (NOT NULL / UNIQUE / DEFAULT / FK / CHECK) are never migrated on existing tables.
- [x] 🟡 Removed indexes are never dropped.

- [x] 🟠 Changed index definition is ignored (`CREATE INDEX IF NOT EXISTS` keeps the old one); removed indexes stay (probe 2026-10-20).
- [x] 🟠 Primary key changes are never applied (single → composite key left `pk` as before).
- [x] 🟡 Every start re-analyses every table (PRAGMA + index DDL) even when nothing changed; on first start tables are
      created in `onCreate` and then analysed again.
- [x] 🟡 Start-up maintenance runs `cleanupOrphans` (`NOT EXISTS` scans) and `clearExpiredItems` (unindexed
      `expiry_date`) on every table every start.
- [x] 🟡 A rebuild silently drops user triggers / views on the table.

### 4b. Migrations review (2026-10-28), tests: `schema_sync_test.dart`, `schema_features_test.dart`, `relation_migration_test.dart`
- [x] 🔴 `dropColumns` removed a column that was still in the model (the `FluentDbMigration.columns` overlay in
      `getFullSchema`): later writes to it were silently lost. Now kept with a warning; the overlay and
      `FluentDbMigration.columns` were removed (`oldName` on the model's column renames).
- [x] 🟠 A rebuild dropped the app's own indexes; triggers of **other** tables using the rebuilt table made the rename
      fail ("error in trigger … no such table"). Both are recreated now (warning when one no longer fits).
- [x] 🟠 Link tables were never migrated (only `CREATE IF NOT EXISTS`): a new shape is rebuilt keeping the links; a
      relation that changes its kind (many-to-many ↔ owned list) copies the data (`relationDataMoved`, or
      `relationChanged` when children are shared); unused link tables get a hint (`unusedLinkTable`), never dropped.
- [x] 🟡 `onMigrate` ran with a raw transaction: provider calls inside would wait for the start forever. It runs in a
      transaction scope now. `PRAGMA table_info` is quoted.
- [x] ⚡ Fast start: a fingerprint per table (model, steps, relations, settings) → an unchanged schema costs three
      reads, no write transaction, no `foreign_keys` switching; `foreign_key_check` only after a change. Removed
      columns are archived with `RENAME COLUMN` / dropped with `DROP COLUMN` when SQLite can (else rebuild); a step's
      `dropColumns` of a just removed field drops at once instead of archive + rebuild. Stats load without a DDL.
- [x] Hints / warnings: `columnTypeChanged`, `possibleRename` (keys and library columns are never candidates),
      `columnRestorable` (decided: never restore by itself, the name may mean something else), `stepOnNewTable`.
- [x] Full audit, second pass (2026-10-28), every module (engine, CRUD, transactions, watch, sync, mapping, tuner,
      analyzer, lifecycle, extensions), fixed with tests in `test/regressions/regressions_test.dart`: merged saves mixed
      `relationSync` / `syncWrite` (preserveLocal lost, children deleted); `FluentDb.clear` hung forever on any error
      and failed on RESTRICT rules (passes now); `clearTable` / `clear` kept the pull cursor and `maxAge` (emptied tables
      were never pulled in full again); `watch` saw only the first relation level, one `oneOf` target, no `through`
      link model, and never dropped expired rows; a running sync answered calls for other rows; a push looped while a
      row was edited; no hint for pulls without `serverTime` (`pullClock`); `watchRemote` mirror wrote in two steps and
      compared server keys as different types (date / enum keys: every row deleted); `save` through a base-type
      variable used the base table; touched-table events of a merged batch carried the first call's tag.
- [x] Debug-only `EXPLAIN` of the analyzer runs through the queue as a background read; the isolate fallback tries the
      isolate again after a back-off (2026-11-05, `round3/engine_test.dart`).
- [x] Audit (2026-10-28), fixed with tests: a column archived in place kept `REFERENCES … ON DELETE CASCADE` and deleted
      rows of the old owner (now any column with REFERENCES / UNIQUE / CHECK / key is rebuilt); a refused
      `onMigrationPlan` wiped the file with `resetOnSchemaError`; `autoRelations: false` dropped model fields silently;
      the `autoRelations` hint code was not equivalent (`foreignKey`, `onDelete`, `via`); a failing database left the
      others of the same `init` open; `orderBy` accepted any SQL (now columns only, checked when the task runs);
      found relations built the json once per relation; the polymorphic cascade loaded every key (sub-query now);
      `planMigrations` threw for a failing step (`plan.failure`); `foreign_key_check` skipped after link / relation
      changes; manual DDL on model tables was missed by the fast path (the table's SQL is part of the snapshot).
- [x] Full project audit (2026-11-03), six areas, ~65 findings, all fixed with tests (`engine_fixes`, `read_fixes`,
      `write_fixes`, `relation_fixes(_storage)`, `schema_fixes`, `sync_fixes`, `sync_filter_conversion`); the list is in
      CHANGELOG. Decisions: filter values convert per column at run time; `rawQuery` refuses writes; `conflictOn`
      matches trashed rows like keys; strategies apply to root models only; an auto 1-1 pair keeps its stored side; a
      shared `one` + owned column uses the declared rule, else the reference's; `close` never abandons running calls.
- [x] Comment review (2026-11-04): every comment checked against the code by area, public docs with checked
      examples; bugs found on the way fixed with tests in `comment_review_fixes_test.dart`,
      `sync_filter_conversion_test.dart`, `write_fixes_test.dart` (see CHANGELOG).
- [x] Audit 2 (2026-11-04, eleven areas): every finding fixed or decided; regression tests in
      `test/*/…_audit_probes_test.dart` and `test/*/…_audit_fixes_test.dart`.
- [x] Round 3 (2026-11-05, `test/*/…_round3_test.dart`): new naming rule with adoption of 1.x names; `precisionLost` for cut
      microseconds; OBS-8 / DB-11 / ENG-3 / ENG-10 tested in full (ENG-3 found a real hang: `close` inside a
      transaction); converters on key columns applied once; typed match keys; `FluentBatchKeys`; paged
      `watchRemote` and mirror; `brokenTrigger`; foreign keys off → on; `schemaReport` queued; benchmark scenarios;
      `syncWithServer(cancel:)` with `FluentCancelToken` (`round3/sync_cancel_test.dart`).
- [x] Coverage by component (2026-11-05): tests moved into `test/<component>/`, about 99 % line coverage; fixed on the
      way: wrong-typed relation values (raw `TypeError`), a failing analyzer EXPLAIN hung its caller (it ran in
      `Zone.root`; errors do not cross error zones), false `polling` hints in rebuild storms, `toString` of models.
- [x] Dead code removed after the coverage round (`eventFailed`, a stats timer cancel, unreachable throws in the
      provider / aggregate / update / relation reader and writer, `byModel`); non-model values of `one` / `oneOf` /
      list relations are reported (`relationValue`).
- [x] Audit 1 (2026-11-04, the first section of this file): every item checked; fixes with regression tests in
      `test/regressions/known_bugs_test.dart` and `test/regressions/audit_bugs_test.dart`; status per item above.
- [x] Names sqflite's own helpers do not quote (quotes, spaces, dashes in table / column names): every `insert` /
      `update` / `query` / `delete` of the library gets quoted names (`quotedKeys`, `quotedAll`), internal filters
      quote their columns (2026-11-04; `known_bugs_test` 58b, 58c).

### 5. Lifecycle
- [x] `FluentSystemDb` (telemetry DB) stays open after `closeAll()` — closed on shutdown (engine review).
- [x] `FluentGroup(inMemory: true)`: no file, each group its own database, data gone on close (2026-10-26).

### 6. CRUD
#### Read API review (2026-10-20), tests: `test/provider/crud/read_api_test.dart`, `test/provider/mapping/serialization_test.dart`
- [x] 🔴 `findAll` / `findOne` returned soft-deleted rows; `findById` / `exists` saw them too, while `count`,
      `findItemsBy`, `find`, raw lookups hid them. Now every read hides soft-deleted rows; `findDeletedItems` is the trash.
- [x] `FluentDb` facade dropped parameters: `orderBy` (findAll / findItemsBy / findDeletedItems),
      `where` / `whereArgs` / `orderBy` (findValidItems).
- [x] Identifiers in `count`, soft-delete and expiry conditions are quoted.
- [x] Four copies of "fast path / relational path" hydration in the find executors replaced by `_assembleRows`.
- [x] Type safety: only plain SQLite values are written; column kinds (`FluentValueKind`) restore types even for rows
      without `_fs_metadata` (raw SQL, older versions); UTC dates keep their zone; Dart values (bool, DateTime, enum,
      Duration) work as query arguments; raw maps never expose internal columns; `fromCacheJson` type errors name
      the received types with a hint; non-JSON values in collections fail with the field name and a hint.
- [x] Raw `where` strings replaced by `FluentFilter` everywhere (raw SQL stays available via `FluentFilter(sql, args)`).
- [x] `limit` / `offset` without `orderBy` give an unstable order — documented (doc/reading.md) + a hint; `findPage`
      (keyset pagination) added (2026-10-26).

#### Write API & consolidation (2026-10-20), tests: `write_api_test.dart`, `transaction_test.dart`, `read_api_test.dart`
- [x] 🔴 `FluentDb.transaction(action, {dbKey})` (static, no `modelTypes`): a zone-scoped `FluentTransactionScope`
      replaces the shared `_transactionExecutor` field; the transaction is one exclusive engine task, calls inside run
      directly in it (no deadlock), nested calls join, change events are published after the commit (none on rollback).
      Internal multi-statement operations use the open transaction too (`_runInTransaction`).
- [x] 🔴 Upsert: `UPDATE` by key, then plain `INSERT` for missing rows (two batches per call, any SQLite version):
      a conflict on another UNIQUE column throws `FluentConstraintException` with a hint and rolls the save back.
      Duplicate keys in one call are written once (last wins; first for `insertOnly`).
- [x] 🔴 Soft delete: one stamp format (`DateTime` per table config, INTEGER column), strictly increasing stamps,
      re-deleting keeps the first stamp, `delete(item)` no longer rewrites the row, `save` never changes the deleted state,
      `deletedAt` is loaded into models, owned soft-deletable children are deleted / restored with the same stamp,
      purge matches legacy ISO stamps too and cleans orphans.
- [x] 🟠 Batch parameters (`batch`, `sharedBatch`, `executor`) removed: transactions cover them.
- [x] 🟠 Field updates keep type metadata exact (stale tags removed, one SELECT only for rows that carry metadata);
      unknown / key columns fail with a hint instead of returning 0.
- [x] 🟠 All writes map SQLite errors to typed exceptions with hints (`_writeError`: UNIQUE, FOREIGN KEY, NOT NULL,
      CHECK, read-only, missing table).
- [x] 🟠 `patch` updates existing rows without touching `null` fields; `insertOnly` / `updateOnly` report skipped rows.
- [x] ⚡ Row JSON built once per save; `noResult` batches when no generated key is needed; no extra metadata SELECT.
- [x] Compact API (provider = `FluentDb.*<T>` = active record): `findById`, `find`, `findFirst`, `findAll`,
      `findDeleted`, `count`, `exists`, `findMaps`, `rawQuery`, `execute`, `watch`; `save` / `saveAll` →
      `FluentSaveResult` (`conflictOn`), `update` / `updateAll` (`withRelations`), `updateById`, `updateWhere`;
      `delete` / `deleteAll` / `deleteById` / `deleteWhere` (`hard`), `restore` / `restoreById` / `restoreWhere`,
      `purgeDeleted({olderThan})`, `clearExpired`, `clearTable`. Old names removed (2.0).
- [x] Expired rows are hidden from every read (also related rows) unless `includeExpired: true`.
- [x] `FluentTimestamps` mixin (`createdAt` / `updatedAt` managed by the library).
- [x] `watch(...)`: live query re-run after changes of the table or its relation tables (coalesced).
- [x] Change events are not published for writes that changed nothing.
- [x] Schema: a key column also listed in `tableSchema` (or inferred from `buildJson`) no longer loses its PRIMARY KEY.
- [x] Engine: merged saves keep their strategy / `conflictOn` and every caller gets its own outcomes.
- [x] `patch` merges type tags exactly: patched fields get their new tags, untouched fields keep theirs (`_mergePatchTags`).
- [x] Mixed-type collections (`FluentDb.saveAll` / `updateAll` / `deleteAll`) of one database run in one transaction;
      several database files → warning + one transaction per file.
- [x] `watch` skips changes whose rows are neither shown nor matching (one `count` by key); other changes re-run it.

### 6b. Soft delete review (2026-10-21) — fixed, tests: `test/provider/crud/soft_delete_test.dart`, `write_api_test.dart`
- [x] 🔴 UNIQUE on soft-deletable tables = partial unique index `WHERE deleted_at IS NULL` (column UNIQUE and
      `FluentIndex.unique` without `where`): the trash keeps no values; restoring a taken value → typed error.
      `conflictOn` matches live rows only.
- [x] 🟠 `save` onto a trashed key brings the row back (with the children deleted together with it), writes the new
      data, outcome `restored` + warning; `insertOnly` too; `updateOnly` / `patch` / `update` / `updateById` skip the trash.
- [x] 🟠 Init warning + hint for owned relations soft-deletable owner → non-soft-deletable children.
- [x] 🟠 `findDeleted` owners load the children deleted together with them (same stamp).
- [x] 🟠 Restoring a row whose owner is still in the trash is skipped with a warning + hint (also on revive).
- [x] 🟡 Partial trash index `idx_<table>_deleted_at WHERE deleted_at IS NOT NULL`.
- [x] 🟡 Periodic trash purge (`FluentEngineConfig.trashPurgeInterval`, default daily) + `FluentSoftDeletable.softDeleteRetention`.
- [x] 🟡 `includeDeleted: true` on `find` / `findFirst` / `findAll` / `findById` / `count` / `exists` / `findMaps` / `watch`.
- [x] 🟡 A `deletedAt` set by hand is reported on save (warning + hint); saved models drop `deletedAt`.

### 6c. Reactivity & telemetry — reworked (2026-10-21), tests: `test/provider/crud/reactivity_test.dart`
- [x] 🔴 Every table a call changes publishes an event: graph saves (children, link targets), attach / detach,
      soft-delete / restore cascades, hard deletes through foreign keys (children, cleared references, link rows).
      Zone-scoped collector (`FluentEngine.touch`); inside a transaction they come after the commit.
- [x] 🔴 `loadRelations` / `ensureLoaded` / `countOf` (reads) and `attach` / `detach` (writes) run as engine tasks.
- [x] 🟠 `execute` publishes an event when the SQL changes rows (INSERT / UPDATE / DELETE / REPLACE).
- [x] 🟡 `wipeAll` carries the model type.
- [x] `watch` coalesces changes within one frame (`coalesce`, default 16 ms); `watchById` (+ `FluentDb.watchById`).
- [x] Telemetry = cost model per query shape (table + action + caller's condition without values + order / limit /
      depth): moving average (forgets gradually), shapes unused for `telemetryRetention` (30 days) dropped, at most 500
      (LRU). Persisted only when changed, while the queue is idle (at most every `saveInterval`), and on `closeAll`.
      No table scans. Old per-table stats (rowCount, complexity, ...) and the `__fluent_table_stats` table removed.
- [x] Read weights use the learned average of the shape (after 3 runs); `engineStats().slowestQueries`.
- [x] Slow-read hint (≥ 100 ms, once per shape and session) with the index code to add; `FluentDb.optimizationReport()`
      ("can be made faster": indexes, relation depth, paging, batched saves — each with example code).
- [x] `PRAGMA optimize` on `closeAll` and every `optimizeInterval` (6 h).
- [x] Index tips ignore LIKE (a leading % cannot use an index) → `like` hint + full-text search (§10, 2026-10-27).

### 7. Relations — rewritten (2026-10-20), covered by `test/provider/relations/relations_test.dart`

#### Done
- [x] New API: `FluentRelation<P, C>` with full constructor + shortcuts `one` / `oneOwned` / `many` / `manyToMany`;
      optional `foreignKey`, `linkTable`, `linkParentKey`, `linkChildKey`, `onDelete`, `lazy`, `keepMissing`,
      `orderBy`, `where`, `limit`, `includeDeleted`.
- [x] Relations resolved once at init into `FluentRelationLink`s (user declarations never mutated); invalid declarations
      (empty / duplicate name, unknown type, unregistered provider) are skipped with a hint;
      relation tree in the debug log.
- [x] One naming source: `<name>_id` for references, back-reference column or `<model>_id` for owned children,
      `<table>_<table>` link tables (sorted, shared by both sides). Old `owner_uuid` heuristic removed.
- [x] Save order referenced → self → owned children → links, one transaction, generated ids from batch results;
      instances deduplicated by identity; `null` = don't touch; lists replace (owned children deleted / soft-deleted,
      links removed) unless `keepMissing`.
- [x] Loading: one batched query per relation and level for all rows (find/findAll no longer N+1), depth limit,
      soft-deleted rows hidden, `orderBy` / `where` / `limit`, values passed to `fromCacheJson` and `getRelation`.
- [x] Self-references (trees, `Person.manager`) save and load.
- [x] Deletes via SQLite FK (`CASCADE` for owned / links, `SET NULL` for references); `cleanupOrphans` only fixes truly
      dangling references (also at start-up, and after deletes when FKs are disabled).
- [x] `loadRelations`, `ensureLoaded`, `countOf`, `attach`, `detach` (provider + `FluentDb`).
- [x] Registry: per-DB indexes by model / provider / table, cached `modelType` (also fixed double soft-delete purge).

- [x] `FluentRelation.auto` (2026-10-20): two-pass resolution over the whole database — select shape (list / single, read from
      the function type), explicit / auto back-references, models listed by several owners (shared → manyToMany),
      `<model>_id` columns; fallback `prefer` → `FluentGroup.autoRelationFallback` (default manyToMany) / `one`;
      reason in the debug tree. Explicit types are checked against the select shape (warning + hint).
      Tests: `test/provider/relations/auto_relations_test.dart`.
- [x] Relations to / from composite-key tables (2026-10-20): one reference column per key column (`<name>_<key>`),
      table-level `FOREIGN KEY (a, b) REFERENCES t(a, b)` + index, link tables with all key columns of both sides;
      writer / reader / `countOf` / `attach` / `detach` / orphan clean-up work on column tuples.
      Tests: `test/provider/relations/composite_relations_test.dart`.

#### Later
- [x] Query by relation ("articles where author.name = …") — `FluentFilter.related` (EXISTS subqueries, §10, 2026-10-27).
- [x] Data on many-to-many links (2026-10-28): `FluentRelation.through<P, L, C>` (read-only list through the link
      model's `one` relations, `parentVia` / `childVia`), `attach(link:)`, `detach` through the link provider (trash,
      sync), links in the trash / expired hidden; an automatic link table becomes a link model by its table name.
      Tests: `test/provider/relations/through_relations_test.dart`.
- [x] Polymorphic relations (2026-10-28): `FluentRelation.oneOf<P>(types:)` (`<name>_type` + `<name>_id`, no SQL FK),
      owner lists with `many(via:)` or found in `buildJson`; the library cascades hard / soft delete and restore, clears
      references of non-owning targets, cleans orphans. Tests: `test/provider/relations/polymorphic_relations_test.dart`.
- [x] Polymorphic follow-ups (2026-10-28): composite target keys (one column per key column, `<name>_<key>`);
      `FluentFilter.related<R>` / `notRelated` / `relatedCount` on the `oneOf` side (an OR over the targets, `R` picks
      one, paths follow the targets that have the next relation).
- [x] Relations without declarations (2026-10-28): fields of `buildJson` holding stored models (`FluentConfig` /
      `FluentDbConfig` / `FluentTableConfig.autoRelations`, default on); one-to-one pairs store one key; ambiguous
      back-references warn; the `autoRelations` hint lists every decision with declarations to copy.
      Tests: `test/provider/relations/auto_relations_test.dart`.
- [x] Reactive streams that also fire when related rows change — touched-table events (reactivity review).
- [x] Query-count test (`test/provider/relations/query_count_test.dart`, `test/helpers/query_counter.dart`): relation loads take the
      same number of statements for 5 or 40 rows, also two levels deep.
- [x] `update(withRelations: true)` returns the number of updated owner rows (checked, test in `query_count_test`).

### 8. Engine
#### Engine correctness review (2026-10-21) — fixed, tests: `test/engine/engine_test.dart`
- [x] 🔴 Collapsing only within one write epoch: a read called after a write is never answered by an earlier read.
- [x] 🔴 Timeouts removed from `ExecutionPolicy` (a started operation is never abandoned; an abandoned write could
      still commit). `chunkSize` removed too (dead option).
- [x] 🔴 `closeAll` stops the engine first: calls already made finish (up to 5 s), telemetry is flushed, the system DB is
      closed, then the files; calls after closing fail with a clear `FluentEngineException` + hint.
- [x] 🟠 One queue per database; the scheduler only looks at the head (20 000 unawaited saves: ~0.6 s, was quadratic).
- [x] 🟠 Expected failures (`Fluent*Exception`, already logged with a hint) are logged at debug, without an alert.
- [x] 🟠 `hardReset` uses a generation counter: tasks still running when it happened no longer touch new counters.
- [x] 🟡 Transaction watchdog (`FluentEngineConfig.transactionWatchdog`, default 2 s): warning + hint, and reads waiting
      behind the transaction run inside it (resolves "awaits a call made outside"); writes keep waiting.
- [x] 🟡 `pauseQueue` from inside a task / transaction: warning + hint, the pause is cancelled (the task goes on).
- [x] 🟡 System telemetry DB: one shared open, `FluentGroup.directory` respected, closed on shutdown.
- [x] Adopted reads see the transaction's uncommitted data (by design, only after the watchdog fired) — the watchdog
      warning now says so, with a hint. Document in the guide.

#### Scheduling / batching / weights — reworked (2026-10-20), tests: `test/engine/engine_test.dart`
- [x] 🔴 Writes are barriers per database: a write starts after every earlier task of its database, runs alone, and no
      later task overtakes it (delete → save and save → findById keep call order; writers are never starved).
- [x] 🔴 Read collapsing works again: the expiry check uses SQLite's `now` (no argument), so identical reads keep one
      fingerprint; "now" is taken when the query runs. Collapsed callers get their own copy of a list result.
- [x] 🟠 Merged saves: only directly adjacent saves of one table with the same strategy / conflictOn are merged; a failing
      batch is re-run call by call (only the faulty call fails); every call publishes its own event (items, tag).
- [x] 🟠 Aging by real waiting time (`SQLitePerformanceConfig.readAgingPerSecond`), applied when the next read is
      chosen; the timer-based queue rewrite is gone. Priorities / weights only order reads between two writes.
- [x] 🟡 No-op background analysis (`analyzeTable` tasks, unused `analyzeStats`, `analyzeInterval`) removed.
- [x] 🟡 Weights: static cost + moving average per `table + action` + relations; merged batches split their duration.
- [x] 🟡 `FluentDbExecutionStrategy` is `concurrent` / `sequential`; queue strategies `fifo` (call order),
      `smartPriority` (priority + aged weight), `smartBatching` (+ merging).
- [x] `findById` batching: queued lookups of one table (same options) share one `IN (...)` query (DataLoader).
- [x] `FluentDb.engineStats()`: queue length, running tasks, waits, collapsed / merged / batched / split counters.
- [x] `clearTable` / `clearDatabase` no longer cancel tasks queued after them (they were called later, they run later).
- [x] One model type (or provider class) for several tables: registry keeps all; init warning with hint; calls by type
      fail with `ambiguousProvider` + hint; relations to such a type are skipped with a hint; change events and
      `watch` are keyed by database + table (`FluentChangeEvent.table` / `dbName`) (2026-10-26).

- [x] 🔴 `FluentDb.transaction` deadlock — fixed in the CRUD rework (zone-scoped transaction, see section 6).
- [x] 🟡 Writes ordered by weight — fixed (write barriers, see above).
- [x] 🟡 Auto-batched saves: isolation of failures — fixed (see above). Merged calls still share the first call's timeout.
- [x] Reads that keep the UI smooth (2026-10-26), tests: `read_performance_test.dart`, `benchmark_test.dart`:
      * `SQLitePerformanceConfig.readConnections` (default 2, 0–4) replaces `maxConcurrentReads`: a pool of read-only
        WAL connections, one read per connection (`FluentReadScope`); reads inside transactions use the transaction;
        no pool for in-memory / non-WAL databases. Sync bookkeeping tables are created at init (never by reads).
      * Big lists are sliced across frames on the UI isolate (`sliceAfterRows` 300, `frameBudget` 4 ms).
      * `FluentEngineConfig.isolateMapping` smart / always / never + `FluentProvider.isolateFactory` (static factory):
        `smart` measures the mapping cost per table and moves lists over half a frame to a background isolate; without
        a factory it shows a hint with the code to add. One mapping plan (`_FluentRowPlan`) for both paths.
      * `package:fluent_sqflite/benchmark.dart` (`FluentBenchmark.run()`) for real devices. FFI, 5000 rows:
        4 parallel reads 8 ms → 2 ms with the pool; longest UI stall of findAll 38 ms → 5 ms sliced → 3 ms isolate.

### 9. Sync
#### Sync — reworked (2026-10-21), tests: `test/provider/sync/sync_test.dart`
- [x] 🔴 Automatic change tracking: `sync_version` (raised by every local write) / `synced_version` (version sent);
      a push marks only the version it sent, so edits made meanwhile stay pending.
- [x] 🔴 Server rows (pull, reactiveSync) are stored as synced: no echo.
- [x] 🔴 `reactiveSync` stores every API row (decided against the database, not the cached page).
- [x] 🟠 Conflicts: a local change not sent yet wins by default; `onConflict(local, remote)` merges (the result is a
      local change to send). Checked again inside the write transaction.
- [x] 🟠 Deletions: trashed rows go in `FluentSyncBatch.deleted`; permanent deletes of rows the server knows leave
      tombstones (`__fluent_tombstones`, `batch.deletedKeys`); the trash purge keeps deletions not pushed yet;
      clearTable / clearExpired / cache resets leave no tombstones. Remote deletes: `FluentRemoteDeleteBehavior`
      auto / soft (no soft delete → warning + kept) / hard / keep; rows with local changes are not deleted.
- [x] 🟠 `syncDeletions` only without a page limit (warning otherwise); cache clears never remove unsent changes;
      `replace` is one transaction; persistence errors are logged and reported as an error event.
- [x] 🟡 Strategies push / pull / full (default); `batchSize`; one sync per provider at a time (a concurrent call
      shares it); no retries for 4xx (except 408 / 429); `FluentFilter` instead of raw where strings.
- [x] Added: `onPull(since)` with the stored last pull (`__fluent_sync_state`, `FluentPullResult.serverTime`),
      `pullConflictOn`, `pendingChanges()`, `reactiveSync(keepWatching: true)`, `saveAll(relationSync: ...)`.
- [x] Owned children of a permanently deleted syncable owner get tombstones before the cascade removes them
      (`_tombstoneCascade`, recursive) (2026-10-26).

### 10. Roadmap — agreed ideas (2026-10-21)

#### Stage 1 status (2026-10-26)
Module reviews are finished: models, schema, relations, CRUD, soft delete, engine, reactivity / telemetry, sync, errors &
logging, lifecycle, reads (pool, slicing, isolate, findPage), docs (README, guide, AI docs, skills, example), analyzer
(2026-10-27), model-level features + sync freshness / status + schema hints (2026-10-27), settings + query stats +
public surface (2026-10-27), API simplification (2026-10-27), issues + diagnostics + tuner (2026-10-27), CRUD + engine review (2026-10-27). 307 tests.
Left in stage 1: quality & infrastructure, device checks of the tuner, and the doc items
in "Docs & examples".

#### Open items to close first
- [x] Errors & logging module review — done (§2).
- [x] Lifecycle: shared model types, in-memory databases, read-only hint — done (2026-10-26).
- [x] Schema: CHECK migration with quarantine, unified converters — done (2026-10-26).

#### Analyzer / optimizer (hints)
- [x] A dedicated hint type (`FluentHint`: title, why, copy-paste code, key for once-per-session dedupe) and log level
      (`FluentLogLevel.hint`), always printed with `debugPrint` in debug builds.
- [x] `FluentDb.onHint` stream.
- [x] `FluentAnalyzer` (2026-10-27, `core/fluent_analyzer/`): observes engine calls, never changes scheduling. Sources:
      `EXPLAIN QUERY PLAN` of slow read shapes (debug / profile, once per shape, outside the queue; index only on a full
      scan with a filter or a temp B-tree for the order; equality → range / order column order; fallback: filtered
      columns no index starts with); measured: unpaged reads ≥ 1000 rows, offset ≥ 1000, slow `LIKE '%…'`, slow nested
      relation loads, writes ≥ 1 s; patterns: ≥ 50 awaited single saves / 2 s, ≥ 30 awaited `findById` / 2 s (N+1),
      ≥ 1000 queued calls, the same read 10× spread over time with unchanged data (polling → `watch`), queue waits ≥ 1 s
      naming the slow call before. Thresholds are constants on `FluentAnalyzer`. The engine's ">300 ms" warning is gone
      (debug log + the analyzer).
- [x] One mechanism: `FluentDb.optimizationReport()` = hints of this run + hints derived from the persisted cost model
      (same keys); `FluentOptimizationTip` removed.
- [x] `setupLogging(hints: false)` (out of console / onRecord, still on `onHint` and in the report) and
      `muteHints: {'key', 'prefix:*'}` (dropped everywhere); printed hints show their key and the mute snippet.
- [x] Hints reach `onRecord` (level `hint`, `analyzerHint`) whatever the level; never printed in release.
      `FluentEngineConfig.analyzeInRelease` (default false): cheap checks only, for Sentry / Crashlytics via `onHint`.
- [x] Schema sources (2026-10-27, `FluentAnalyzer.onSchema` at init): `enumValues`, `redundantIndex`, `syncKey`;
      foreign keys are indexed by `indexReferences` (`refIndex` when off); soft delete / owned-children combinations
      were already init warnings.

#### Model-level features (less raw SQL)
- [x] Queries by relation (2026-10-27): `FluentFilter.related` / `notRelated` / `relatedCount`, paths, deferred
      conditions in `FluentFilter.deferred` resolved by the provider at execution (`_withDeferredResolved`).
- [x] Aggregates (2026-10-27): `sum` (0 when empty) / `avg` / `min<V>` / `max<V>` / `countDistinct` / `aggregate`
      (outer query for `having` / `orderBy` on result names); `watchValue`.
- [x] Projections (2026-10-27): `findMaps(columns:, distinct:)` (decoded values), `pluck<V>`.
- [x] `indexReferences` global + per database (database wins), `refIndex` hint (2026-10-27).
- [x] Cursor (keyset) pagination: `findPage(orderBy: ..., after: page.next)` (2026-10-26).
- [x] Full-text search (2026-10-27): `FluentIndex.fullText`, `search` (FTS5 rank), `FluentFilter.search`; FTS5 → FTS4
      fallback (info log), `fullText: off` → `LIKE` + hint; triggers keep the external-content table in step; rebuilt
      on schema revision change.
- [x] `reactiveSync` `FluentSyncOptions.maxAge` (2026-10-27): fetch time per query in `__fluent_fetch_state`, marked only
      after the answer was stored.
- [x] `watchSyncStatus` (2026-10-27) + `syncWithServer(retries:, retryDelay:)` (backoff × 2, ±50 % jitter). "On reconnect"
      stays the app's job (no connectivity plugin in the core); documented with connectivity_plus.

#### Bigger features (later)
- [x] Many-to-many with data on the link (`through:` model) — §7.
- [x] Polymorphic relations — §7.
- [x] Heavy row → model mapping in an isolate for big lists (2026-10-26).
- [x] Migration preview (2026-10-28): `FluentDb.planMigrations(groups, runCode:)` → `FluentMigrationPlan` (typed
      `FluentSchemaChange`s, captured issues, `losesData`, `rebuilds`, `skippedCode`): the real sync in a rolled-back
      transaction, before init; `FluentGroup.onMigrationPlan` refuses a start (`migrationRefused`);
      `FluentTestDb.plan`. Tests: `test/provider/schema/migration_plan_test.dart`.

#### Settings, hints and analysis — one model (before 2.0)
The knobs grew one by one and overlapped; reviewed together, centralized and simplified.
- [x] Settings (2026-10-27, `test/db/settings_test.dart`): three levels, the narrower wins — global `FluentConfig`
      (was `FluentEngineConfig`; `init(config:)`, `FluentDb.configure`) → database `FluentDbConfig` (was
      `SQLitePerformanceConfig`, `FluentGroup.config`) → table `FluentTableConfig` on the model (moved from the
      provider). `trashRetention` / `indexReferences` / `fullText` on all levels, `readConnections` global + database.
      Removed: `purgeDuration`, `isDev`, `softDeleteRetention(Period)`, `globalPolicy` (→ `defaultPolicy`),
      `maxPauseDuration` + `alertPauseDuration` (→ `pauseWatchdog`, auto-resume + warning; `pauseTimeout` code gone),
      `saveInterval`, `telemetryRetention`, `enableConcurrentReads`, `queueStrategy`, `FluentDbExecutionStrategy`,
      `readAgingPerSecond` (constant), `bulkImport` / `readOnlyOptimized`, `changeCurrentPerformanceConfig`,
      `sanitizeTypes`. `restart` keeps the global settings (it used to fall back to the defaults).
- [x] Query stats (2026-10-27): kept per database in `__fluent_stats` (only changed shapes, idle database, ≥ 5 min apart,
      on close; in-memory / read-only in memory); rows returned + per-table mapping cost (smart isolate mapping knows
      it right after start); `fluent_system.db` removed and deleted at start; `FluentDb.queryStats()` replaces
      `report()` / `dumpReport()`. One wall clock `FluentClock` (`testNow`) for timestamps, trash, expiry, sync, stats.
- [x] Public surface (2026-10-27): extensions on `String` / `Map` / `DateTime`, `ExecutionPolicy.withTag`,
      `FluentDbAction.isWriteOp`, `FluentUtils`, `fluentSqlLiteral` hidden from the export; the registry index is
      private; dead `SortDirection`, `TableComplexity`, `FluentSyncOptions.sortDirection`, task / policy `toMap` removed.
- [x] One place that decides "observe / suggest / act" (2026-10-27): `FluentDiagnostics` (global + per database:
      cost model, hints, hints in release, tuner) replaces `analyzeInRelease` + `hints` + scattered checks.
- [x] One issue pipeline (2026-10-27, `test/log/diagnostics_test.dart`): `FluentIssue` for hints / automatic changes /
      warnings / background errors (every former warning has a kind, a key and a required fix), `onIssue`, `report()`
      grouped by impact, `mute`; one set of thresholds in the analyzer (reads 100 ms average, writes 500 ms, queue 1 s);
      the engine alerts and `FluentSystemAlert` / `onAlert` removed; exceptions without a hint closed (source test).

#### DB tuner — first version done (2026-10-27), tests: `test/log/diagnostics_test.dart`
- [x] `FluentDiagnostics.auto` / `FluentTuning` levers (each switchable): indexes (verified, reverted, capped),
      readConnections (cores), memory (pressure → shrink + small cache, restored), background (maintenance on pause,
      periodic maintenance deferred), checkpoints (after writes / on pause), frameBudget (refresh rate).

Original plan:
Do it after the settings review above; the analyzer already observes, the tuner would also act.
- Modes, global + per database (database wins): `off` (no suggestions, no actions — the cost model keeps running for
  scheduling), `recommend` (default: hints only, as today), `auto` (applies safe changes at run time and reports them).
- `auto` levers (reversible, bounded, with hysteresis, never inside a transaction, each change logged and listed in a
  report, learned values persisted for the next start): read connections (cores, real parallelism), page cache size
  (memory; `PRAGMA shrink_memory` on memory pressure), frame budget (display refresh rate), maintenance frequency
  (`PRAGMA optimize`, trash purge, telemetry flush; less in background), WAL checkpoints (write volume).
- Automatic indexes in `auto` (on by default there, may change): from `EXPLAIN` findings, created when idle after
  several slow runs, capped in number, reported with the code to make them permanent in the model.
- At database creation: choose what can only be set then (`auto_vacuum = INCREMENTAL`, page size) and review the
  schema (suggestions).
- Device signals: without plugins — CPU count, app lifecycle, memory pressure, refresh rate; battery / thermal through
  a hook the app calls (`FluentDb.reportDeviceState(lowPower: ...)`, e.g. from battery_plus).

#### API simplification review — done (2026-10-27), tests: `test/provider/crud/api_test.dart`, `test/docs/doc_examples_test.dart`
- [x] Public / internal split: `lib/fluent_sqflite.dart` exports only the public API (explicit `hide` list); the library
      imports `src/internal.dart`. Provider internals (`db`, `executor`, key helpers, `internalExecute`, registration)
      live in the hidden `FluentProviderInternals`, model internals in `FluentStorableInternals`, registry internals in
      `FluentDbInternals`; internal enums in `utils/fluent_internal_enum.dart` (`FluentDbAction`). Dead code removed
      (`mapToModel*`, `transformResponseAsync`, `createTable`, `generate*Sql`, `defaultForeignKey`, `setTableName`, ...).
- [x] `FluentDb` static only; lookups `providerOf<T>()` / `provider<P>()`; lifecycle `init`, `close`, `restart`,
      `clear`, `deleteDatabases`, `isOpen`; `cleanOrphans` / `forgetQueryStats` statics; `toggleLogging` removed.
      `clear` no longer skips user tables whose names match `__fluent_%` with `_` as a wildcard (LIKE now escaped).
- [x] Calls follow the model's mixins: trash calls only for `FluentSoftDeletable`, relation calls only for
      `FluentRelations` (relations moved from the provider to the model) — on the provider, `FluentDb` and the model.
- [x] Reads: `relations: FluentLoad.none / eager / all` (replaces `ignoreLazy`, `maxDepth: 0` = unlimited is gone);
      `model.loadRelations()` returns a loaded copy (`ensureLoaded` / `getRelation` / dynamic fields removed);
      `findRelated`, `findParents(via:)`, `countRelated`, `findByIds`, `FluentFilter.ids`, `isDeleted`.
- [x] `tag:` on every write (provider too), `ExecutionPolicy` = priority + collapsing + 3 presets; change events carry
      `FluentChangeKind`; `timeToLive` replaces `expiryDate` / `expiryDuration`; `FluentDataEvent` helpers trimmed.
- [x] Reads honour `FluentClock.testNow` for expiry (they used SQLite's clock only).
- [x] `includeDeleted:` / `delete(hard:)` removed: soft-delete models get `provider.trash` (find / count / watch /
      restore* / deleteForever* / empty) and `provider.withTrash` (reads that see the trash); `FluentDb.trash<T>()`,
      `withTrash<T>()`, `note.deleteForever()`. Tests: `soft_delete_test.dart`.
- [x] Sync reviewed together (see "Sync review" below).

#### Sync review (2026-10-27), tests: `sync_test.dart`, `sync_status_test.dart`
- [x] Fixed: `reactiveSync` moved the `since` of `syncWithServer` (now `applyPull(rememberAs:)` only from a pull); the
      next `since` is taken before `onPull` (rows changed during a slow pull are not skipped); mirror deleted every row
      when fetched rows carried no local key (now matched by `serverKey`, refused without one); errors logged twice.
- [x] `FluentTableConfig.serverKey`: pull, `deletedKeys` (both ways), tombstones and `watchRemote` match by the server's
      id; `serverKeyIgnored` / `tombstoneWithoutKey` issues; the `syncKey` hint is skipped with a server key.
- [x] `FluentPushResult` (`updated` stored as synced by key, `rejected` stay pending and are skipped in the same sync),
      `FluentPullRequest` / paged pulls (`hasMore`, `cursor`; `since` moves after the last page),
      `FluentConflictPolicy` (`keepLocal`, `keepServer`, `merge`).
- [x] Optimized: conflicts of a pull read in a few queries (was one per row), mirror reads only key columns, push
      batches in key order with a default size of 500, one retry rule for both APIs (exponential + jitter, no retry
      on 4xx except 408 / 429).
- [x] `reactiveSync` → `watchRemote` with flat parameters; `FluentSyncOptions` and the pipeline enums removed.

#### CRUD + engine review (2026-10-27), tests: `api_test.dart`, `engine_test.dart`
- [x] Fixed: `FluentLoad.none` weighted as unbounded depth; `FluentDb.clear` doc (no cancellation, ordered write);
      `conflictOn` hint code.
- [x] Dead code removed: `cancelTask`, `hardReset`, `destroy`, `FluentErrorCode.cancelled` / `engineReset`, task
      `isSystem` / `force` / `relations` / `statsKey`, `_dbTables`, `FluentDbAction.none` / `readSchema`, five
      `TableHelper` fields, `hasRelationLinks`, `matchFilter`.
- [x] Hot paths: model facts cached in the provider (no model sample per call), lazy task fingerprint / weight / cost
      key, one task copy in `executeTask`, debug lines built only when debug is on, read selection without sorting the
      queue, lookup grouping in one pass.
- [x] `FluentUpdate` (increment / decrement / now / toggle) in `updateById` / `updateWhere`; `existsWhere`.
- [x] Keys of batched lookups from the stored rows, decoded per column (`FluentBatchKeys.fromRows`, default;
      `fromModels` reads them from `buildJson`) (2026-11-05).

#### Quality & infrastructure
- [x] Query-count test guarding against N+1 in relation loading.
- [x] Benchmarks (queue, save, relation loads, deletes) to catch performance regressions:
      `FluentBenchmark.runScenarios` with baselines and N+1 detection (2026-11-05).
- [x] Test helpers for users (2026-10-27): package `packages/fluent_sqflite_test` (`setUpFluentTests`, `FluentTestDb`
      in memory / persistent + `restart`, `FluentTestClock`, `settle`, `issues` / `failOnWarnings`); the library's own
      tests use it. The benchmark moved to `packages/fluent_sqflite_benchmark`.

### Docs & examples
- [x] Documentation for AI assistants (2026-10-26): `llms.txt`, `doc/ai/` (README with the ten rules, `migrations.md`
      in the "search for / before → after" format, `error-codes.md`, `agents-snippet.md`) and agent skills in
      `skills/fluent-sqflite-*` (Dart package skills + agentskills.io spec; `test/docs/docs_test.dart` checks names,
      descriptions, sizes, links, reference copies and the error-code table; `doc_examples_test.dart` runs the examples).
- [x] 2.0 ships without `@Deprecated` aliases for 1.x names (decided 2026-10-26): the migration table and the
      upgrade skill cover the move.
- [x] Deprecation policy from 2.0 on (rule, in CLAUDE.md): renames keep the old name with `@Deprecated` for at least
      one minor version and get a row in `doc/ai/migrations.md` (+ the copy in the upgrade skill).
- [x] README with installation, quick start, positioning (2026-10-26).
- [x] `example/` app (REST → cache → paged list with `reactiveSync` / `findPage`, benchmark screen) (2026-10-26).

### ✅ Completed earlier
- [x] Stream-based data fetching.
- [x] SoftDelete.
- [x] syncWithServer.
- [x] Fluent engine / system DB refactor.

## Archive: TODO.md before the dev.8.1 cleanup (2026-12-20)

The full plan with finished items (dev.5 to dev.8, sync engine 2 design notes, device checks), moved here unchanged when `TODO.md` was cut down to the open work.

## 🧭 Principles

1. **Simple and clear.** A user who knows nothing about SQL declares a model and calls methods.
2. **Model-driven.** Keys, schema, filters come from the model. Composite keys are convenient, and a fully custom key is possible.
3. **Raw escape hatch.** Experienced users / complex logic → raw SQL API, no models required.
4. **Smart engine, optionally simple.** Weighted queue, stats, aging, batching — but FIFO must stay available.
5. **Hint and continue.** Misconfiguration with a sane fallback → warning + `hint` + keep working.
6. **Never crash the host app.** Errors reach the user only through the returned Future/Stream as typed `Fluent*Exception` with a `hint`. Nothing escapes from timers, streams or background work.
7. **No destructive self-healing.** Dropping columns/tables/files happens only on explicit request.

### Order of work

1. **First: fix, complete, optimize** what exists — known bugs, the analyzer / optimizer, the model-level features that
   replace raw SQL, the API simplification, quality & infrastructure.
2. **Then the rest** — bigger features, code generation, DevTools extension, encryption add-on.

### Guiding direction (from the user)

- **Models and methods instead of raw SQL.** Every common need gets a model-level API; `rawQuery` / `execute` stay as
  the escape hatch, not the normal path. Each new feature is checked against "can a user without SQL do this?".
- **Simple calls.** Existing calls are simplified where possible; new ones start simple (one obvious way, sane
  defaults, options only when needed).
- **Database analyzer / optimizer:** the library watches schema, queries and usage, and wherever something is not
  optimal suggests a fix with copy-paste-ready code.
- **Documentation for AI assistants** (`llms.txt`, `doc/ai/`, skills) stays in step with the API.

### 2.0.0-dev.5 – dev.7: secrets, several users, sending after sign-out (agreed 2026-12-07)

One feature per version, so each is tested alone. Design with the API and every decision:
`packages/fluent_sqflite_background/doc/secrets_design.md` (API agreed 2026-12-07).

#### dev.5: secrets + groundwork for users and sending after sign-out

The background task needs the API token, but the app and a task reaching `flutter_secure_storage` at the same time lose
data. Decided: the store lives in `fluent_sqflite_background` (own folder, the package becomes a plugin), own minimal
native key store, pluggable `FluentKeyProvider` (wrap / unwrap), `pointycastle`, envelope encryption with one data key
per account, no recovery of a lost key, accounts and the sign-out epoch from the start, small failures never delete,
one key-store call per isolate and no timers in a task. Plan, each step starting with its tests:

- [x] Final review of the API: names agreed; `deleteDatabases` leaves secrets alone, `FluentSecrets.deleteStore()`
      removes the store, its key and its file; `rotateKey(to:)` moves the store to another provider.
- [x] Dart crypto (2026-12-07; `lib/src/secrets/`, tests in `test/secrets/`): key chain KEK → store key → account DEKs, HKDF subkeys, AES-GCM values with AAD, kind and format
      version, HMAC names, key ids per row; `FluentKeyProvider` (`memory()`, `fromKey()`), `FluentKeyException(missing:)`.
- [x] The store core (2026-12-07; `fluent_secret_store_core.dart`, the public API on it comes in its own step; cost guards
      with the tests step): `fluent_secrets.db` on `sqflite` directly (`user_version`), outside backups and outside `FluentDb`'s
      lifecycle; key making serialized by a lease row; accounts table (epoch,
      `state` with `retired` reserved, `db` empty until dev.6); memory cache checked by `data_version`.
- [x] States `ready` / `noKey` / `unavailable` / `keyLost` (2026-12-08; `test/secrets/secret_store_states_test.dart`):
      passing failures tried 3 more times (50 / 200 / 800 ms) and again on the next call, nothing deleted; the app
      replaces a lost key (old slot `lost_at`, rows kept for `keepLostFor`, then purged with `secretsLostPurged`; null:
      forever); a task waits for the app's key without asking the provider again; a store key replaced by another
      connection is noticed through `data_version`; a dropped table made again, a row that does not open skipped and
      kept (`secretsRepaired`). Issue kinds `secretsNoKey`, `secretsUnavailable`, `secretsKeyLost`, `secretsRepaired`,
      `secretsLostPurged`, `secretsTooLarge` in `FluentIssueKind`. Android finding: sqflite opens read-write files with
      the platform's default `DatabaseErrorHandler`, which deletes a corrupted file → handled in the API / native
      steps (see below).
- [x] A store file lost under us (2026-12-08): `open` checks the SQLite header and moves a damaged file aside
      (`fluent_secrets.db.corrupt-<time>`, `secretsRepaired`), also when SQLite reports it corrupt; on Android a new
      file while the Keystore holds a key of ours is reported (`secretsKeyLost`, "the store file was lost").
- [x] API (2026-12-08; `fluent_secrets.dart` + `fluent_secret_store.dart`, `test/secrets/fluent_secrets_api_test.dart`):
      `FluentSecrets` (open / close / account / main / accounts / state / states / rotateKey(to:) / reset /
      deleteStore + calls on main), `FluentSecretStore` (read*, write*, writeAll, update, delete, watch, refresh with a
      lease row, session, importOnce, signOut, remove), `FluentSecretSession`, `FluentSecretsConfig`,
      `FluentSecretEntry`, `FluentSecretsState`. App-only calls in a task: `ignoredCall`, nothing done.
- [x] Native `FluentKeyProvider.platform()` (2026-12-08): the package is a plugin (`FluentSecretsPlugin`); Android
      Keystore AES-GCM (a new alias per key, off the main thread, `noBackupFilesDir`), iOS Keychain
      (`AfterFirstUnlockThisDeviceOnly`; Application Support excluded from backups, `completeUntilFirstUserAuthentication`).
      Android compiles (`example`, debug APK); iOS not built here (needs a Mac).
- [x] Background (2026-12-08): `handleTasks` / `runTask(keyProvider:, secretsDirectory:)`, the store opened lazily and
      closed after the run; `FluentSendResult.fromStatus` in the main package. Dropped: a `schedule()` check (it cannot
      tell whether the app uses secrets; the task reports `secretsNoKey` itself).
- [x] Tests (2026-12-08): isolates (`secret_isolates_test.dart`: one fetch over four isolates, writes of several,
      sign-out during a refresh), cost guards (`secret_costs_test.dart`: ≤ 4 statements for a first read, 1 for a
      cached one, ≤ 5 for a session, ≤ 7 for a write; one provider call per isolate; no timers of ours in a task).
- [x] Audit round (2026-12-08; two audits + coverage audit, fixes in `secret_audit_fixes_test.dart`, mutation-found
      gaps in `secret_mutation_test.dart`, Kotlin JVM tests `android/src/test`): rotation safety, epochs and import
      marks (schema 2), provider mismatch, only `open()` makes a key, `close()` waits; see `doc/secrets_design.md`.
- [x] Android device checks (2026-12-08, emulator Android 17): `example/integration_test/secrets_test.dart` — a real
      background isolate reads the app's key and makes none, a task before `open`, a wiped key store, a lost file.
- [x] Android phone (2026-12-08, Samsung S22 Ultra, Android 16): the device tests (8/8); a real WorkManager run (the
      example's probe task) reads the app's token with the Keystore key in its own isolate; the same with the app's
      process killed and the screen locked (the system starts a new process for the job): `ready`, no key made; an
      update install keeps the token; an uninstall + install starts a clean store with a new key, no issue, no crash.
- [x] iOS: simulator (2026-12-08, iPhone 16e, iOS 27.2; report `packages/fluent_sqflite_background/doc/ios_mac_report.md`):
      the device tests (8/8), backup exclusion of the store directory, the Keychain item attributes (XCTest in the
      example's `RunnerTests`), uninstall + install (clean store, Keychain key kept, no crash), a background run in a
      headless engine (background fetch) reads the app's token and makes no key. The simulator refuses BGTask requests,
      so a BGTaskScheduler launch was not run. Not checkable without an iPhone, kept as known limits: a locked Keychain
      before the first unlock, file protection classes, a real BGTaskScheduler schedule / `_simulateLaunch`, a restore
      to another phone.
- [x] iOS build of the plugin (2026-12-08): Swift Package only, no podspec, no CocoaPods in the example; no warnings
      from `FluentSecretsPlugin.swift`; the privacy manifest is bundled.
- [ ] iOS on an iPhone: `_simulateLaunchForTaskWithIdentifier:@"fluent_sqflite.sync.periodic"` from Xcode (the
      example registers it), a run with the phone locked after the first unlock, a restore to another phone.
- [x] Docs (2026-12-08): `packages/fluent_sqflite_background/doc/secrets.md` (guide + dio / http recipes), package
      README, `doc/sync.md`, `doc/security.md`, sync skill, issue kinds and error codes, CHANGELOGs.
- [ ] workmanager_android still applies the Kotlin Gradle Plugin (Flutter warns it will stop building): follow its
      update.

#### dev.6: several users over the whole library

Today the same model in two databases works only with `dbKey:` on every call (checked 2026-12-07):

- [x] Open and close one database at run time (A1, 2026-12-13): `FluentDbInternals.openDatabase(group)` /
      `closeDatabase(dbKey, drainTimeout:)` (internal until the accounts API), engine `attachDatabase` /
      `detachDatabase` (drain like `shutdown`, for one database), hooks `FluentLifecycleHooks.afterOpenDatabase` /
      `beforeCloseDatabase`; tests in `test/db/open_close_database_test.dart`. Left for later steps:
  - [x] Opening needs a completed `init`: init with only account groups starts with no database (A3).
  - [x] `openDatabase` from inside a task still fails with `deadlock`; `openAccount` opens from inside a task while no
        lifecycle call is queued (A3).
  - [x] The sync engine lets a closed database go (A9, `beforeCloseDatabase`).
        `FluentOutboxCore.accountsByDb` is set / removed by account databases on open / close (A3).
  - [x] Watches of account tables made by type or with `account:` are silent while their database is closed (A5).
        A watch on a provider object you hold (no `account:`) stays bound to that object: after its database closed
        it fails at its next refresh (only a row expiry triggers one), and a reopen has new provider objects.
- [x] Engine priority for the active account (A7, 2026-12-13): `FluentEngine.setBackground(db, background:)` /
      `isBackground`; tests in `test/engine/background_databases_test.dart`. The accounts step (A4) marks every
      account database except the active one on `signIn` / `switchTo` and again after a reopen (a close drops the mark).
- [x] Account groups (A3, 2026-12-13): `FluentGroup.account(name:, providers: [X.new])` (`FluentAccountGroup`, public;
      `FluentProviderFactory`), no file at init; `FluentDbInternals.openAccount(id, group:)` opens
      `<name>_<short hash>.db` on first use (created / migrated; fingerprint fast start when unchanged), fast path
      without the lifecycle queue when open; `closeAccount(id)`, `accountGroups`, `accountGroupOf(modelType: /
      providerType: / tableName:)` (O(1), template index), `accountOf(dbName)`. The id is stored in the file
      (`__fluent_account`); another account's file is refused and never recreated. A model type in a shared group and
      an account group (or two account groups) fails init; a shared group named `<accountGroup>_<12 hex>` is refused.
      restart reopens open accounts, close forgets the groups, deleteDatabases keeps them, planMigrations skips them.
      Tests: `test/accounts/account_groups_test.dart`. Left for later steps:
  - [x] Each open builds its providers, schema and relation graph again (P1/P4): measured in A6 on a Samsung S22
        (2026-12-14): a switch to a closed account takes 12 ms median (18 ms p90), under the 30 ms target. No cache.
  - [x] Docs for `FluentGroup.account` (guide, skill, doc examples): A14.
- [x] A current account: calls without `dbKey` (`model.save()`, `FluentDb.find<T>()`) go to the active account's
      database instead of `ambiguousProvider`.
- [x] The account on `FluentOutboxEntry`, batches, errors and pull requests (`account`, `null` until a database is an
      account database: `FluentOutboxCore.accountsByDb`, filled by the accounts step).
- [x] Sync per account (A9, 2026-12-13): `FluentSyncSetup.accountRoutes: (FluentAccount) => routes | null` (shared
      routes stay in `routes`; an account model there fails `autoSync`). Account databases join a running auto sync when
      they open and leave before they close (a close from inside a route callback does not wait for the run); the
      active account's routes run first; event groups never span two databases; `retry` / `discard` / `attempts` use
      the entry's own database; `FluentRouteStats.account`. Tests: `test/accounts/account_sync_test.dart`.
- [x] Sign-out drain (A10, 2026-12-13): `signOut()` (delete) deletes at once without unsent changes, else retires the
      account (push only; `FluentRoute(afterSignOut: FluentAfterSignOut.drop)` drops a route's changes), deletes it
      once drained (`FluentSyncSetup.onDrained(account, FluentDrainReport)`) or after
      `FluentAccountsConfig.drainFor` (7 days, `null` forever; `unsentChangesDiscarded` warning); signing in again
      takes it back; `FluentDb.removeAccount`; a worker's live claim keeps the files, deletions left by a crash or a
      worker finish at the next start; retired accounts reopen at start. Tests: `test/accounts/sign_out_drain_test.dart`.
  - [x] `signIn(id, fresh: true)` on a retired account (2026-12-15): the retired database is set aside under a drain
        key of its own (`FluentAccountIds.drainKey`, its own files, record and drain with the same deadline; the app's
        callbacks see the user id) and the account starts empty. Crash-safe (`splitting` record, finished at start);
        a worker's claim or a file that cannot move: `accountBusy`, nothing changes; `removeAccount` drops the copies.
        Tests: `test/accounts/sign_out_drain_test.dart` "fresh sign-in while retired", `account_worker_test.dart`.
  - [x] `accountStatus(id)` counts the copies of earlier sign-ins that still drain (found done in dev.8, tests in
        `account_fixes_test.dart` and `account_status_test.dart`).
  - [x] Writes with `account:` into a retired account fail with `accountClosed` (reads work).
  - [x] Secrets of a deleted account are removed (A12: `FluentLifecycleHooks.accountDeleted`, hooked by `FluentSecrets.open`).
  - [x] A background worker syncs accounts and drains retired ones (A12); the start-up deletion of marked files checks
        a worker's claim (A12).
  - [x] Only the app's sync engine ends a drain; without one an account waits for `drainFor` (decided 2026-12-19 by the owner: the documented
        behaviour stays, `doc/accounts.md`).
- [x] Open account databases (A6, 2026-12-14): `FluentAccountsConfig(maxOpen: 4, closeIdleAfter: 5 min)` (clamped to
      1..16 / at most 10 min with a `configFallback` warning; `null` or zero closes as soon as idle). An inactive account
      closes when idle for `closeIdleAfter`, or at once while more accounts are open than `maxOpen` or than the
      connection budget (32 with the reserve); the one used longest ago first. Never closed: the active account,
      retired or moving ones, and busy ones (calls queued or running, unsent outbox entries: looked at again a minute
      later, watches); over the limit with only busy ones an `accountsOverLimit` warning. Memory warnings close every
      idle inactive account. Read pools only for the active account and the shared zone, and only in the foreground:
      closed on a switch away and when the app goes to the background, opened in the background after a switch or a
      resume (reads use the main connection meanwhile). Inactive accounts run with a 256 KiB page cache. A call into a
      closing account waits and opens it again. `switchTo` of a known account stores the active id behind the switch
      (registry writes stay in call order). Samsung S22 (profile, 5 accounts, 400 KB each): switch to an open account
      0.13 ms median (target < 5), to a closed one 12 ms (target < 30), first read after it 2.9 ms, reader warm-up after
      a resume 4.7 ms, no file descriptor growth over 50 switches with idle closes, memory warnings and pause / resume
      (`example/integration_test/account_switch_probe_test.dart`). Tests: `test/accounts/account_pool_test.dart`. Left:
  - [x] The tuner's memory lever keeps the small page cache of inactive accounts (`account_fixes_test.dart`).
  - [x] `restart` reopens the active account and the draining ones only (`_reopenAccounts`).
  - [x] `init` / `restart` read the app state first: no read pools in the background (`_readAppState`).
  - [x] Android "could not change the database journal mode ... from 'wal' to 'TRUNCATE'" (2026-12-15, Samsung S22): seen once, only for `no_backup/fluent_secrets.db` (the platform's own secrets store, not a sqflite database of the library) when the worker ran in the app's still-living process and both opened it at once; never for the databases or read pools, and not after a killed process. Harmless: the store stays in WAL, no error, no data touched.
  - [x] Docs (guide, accounts page, skill, doc examples): A14 (`doc/accounts.md`, `fluent-sqflite-accounts`).
- [x] Account scenarios (A13, 2026-12-14): `test/accounts/account_scenarios_test.dart`: two accounts through a session
      (watch follows, keep and back, sign-out with data), five accounts with `maxOpen: 2` (own rows on every switch, at
      most two open once idle, files free after close), 60 switches overlapping calls (each call lands in the account
      active when it was made), an app isolate killed after the first of two files was deleted (the next start finishes
      it), app and worker isolates at once (the worker waits while the app syncs, sends once it stopped, the app sends
      nothing again and sees the worker's runs). The worker's runs are now read from every database (`backgroundRuns`,
      also when an account joins later). Device suite: `example/integration_test/core/accounts_test.dart` (generated);
      Samsung S22, Android 16: 253 passed, the 2 isolate tests skipped (FFI SQLite next to the platform's breaks POSIX
      locks in one process). Left:
  - [x] App + worker on a phone with the platform's sqflite (2026-12-15, Samsung S22 Ultra, Android 16; probe `packages/fluent_sqflite_background/example/lib/accounts_probe.dart`, see its header): two accounts + one retired with unsent rows, a real WorkManager job (a one-off task scheduled 45 s ahead, app put away), once in the app's still-living process and once after the app process was killed (`run-as kill -9`; the system starts a new process). The worker sent b (last active), c (retired), a, in that order, read every token, deleted no file; the app then saw the 3 worker runs, ended c's drain, deleted c's files and secrets, kept a and b (16 checks, 0 failures, both runs). `fvm flutter build apk --debug -t lib/accounts_probe.dart`.
- [x] Background worker and accounts (A12, 2026-12-14): `FluentDb.runSync` (and `FluentBackgroundSync.runTask`) with
      `accountRoutes` syncs the shared routes, then every known account from the registry, one at a time within the
      budget: the last active one, then retired ones (push only), then the others (most recently used first). Each
      account's existing files are opened (nothing created; in-memory groups left out), its routes join, one run, then
      it closes. Skipped: deleting accounts, retired ones whose drain ran out (the app deletes them), files without sync
      tables (the app never synced them; a debug log). The app's claim, no network or `ready` saying no ends the run.
      The worker deletes nothing: a drained account is deleted by the app (`onDrained` there). Reports are added up.
      Deleting an account runs `FluentLifecycleHooks.accountDeleted` (marked for deletion, and again when a crash left
      it); `FluentSecrets.open` hooks `FluentSecrets.account(id).remove()` there. The start-up finish of a marked deletion
      first reads the file's `__fluent_sync_owner`: a live worker claim keeps it for a later start. Tests:
      `test/accounts/account_worker_test.dart`, `packages/fluent_sqflite_background/test/secrets/account_secrets_test.dart`. Left:
  - [x] The worker uses the app's `drainFor` (stored in the account registry).
  - [x] `FluentDrainReport.sent` includes the worker's sends (stored in the registry).
  - [x] Secrets of an account deleted at a start before `FluentSecrets.open` are removed when the store opens.
  - [x] `runSync` in the app's own isolate keeps the app's databases open. `runTask` called from the app still closes
        the app's `FluentSecrets` store (the task opens its own).
- [x] Account status (A11, 2026-12-14): `FluentDb.accountStatus(id)` → `FluentAccountStatus` (state, queued calls,
      pending / sending / failed / sent / dead, `unsent`, `isBusy`, `isDraining`, last send / pull / sync) counted in the
      account's open databases (a closed account is not opened: counts 0; 2 reads per synced table + 2 for the outbox);
      `FluentDb.accountStatusChanges` → `Map<String, FluentAccountStatus>` of every known account, made only while
      listened: counted again when a write ended on an account database (once it is idle: the engine's `onDatabaseIdle`
      now says whether a write ended since its last call, so the counts' own reads never trigger a count), on every
      account signal, after a database closed and after every app sync run; only dirty accounts are counted, one count
      at a time, emitted when a status changed. Tests: `test/accounts/account_status_test.dart`. Left:
  - [x] A closed account with unsent changes is counted through a read-only open of its file, cached by the size and
        modification time of the file and its `-wal` (dev.8).
  - [x] `queued` no longer includes the library's own bookkeeping (a sync run's report and purge), so a run
        does not make `isBusy` flicker.
  - [ ] A background worker's progress is not in the status (A12).
  - [x] Docs (guide, accounts page, skill, doc examples): A14 (`doc/accounts.md`, `fluent-sqflite-accounts`).
- [x] Watch and accounts (A5, 2026-12-14): a stream of a call by type (`watch`, `watchById`, `watchValue`,
      `watchSyncStatus`, `watchRemote`, the model and `FluentDb.of` mirrors) follows the active account: on a switch the
      old account's stream stops and the new account's result is emitted at once (an empty one too); a sign-out of the
      active account emits an empty list (`watchById`: `null`; decided 2026-12-14), then silent while nobody is signed
      in (`watchValue` / `watchSyncStatus` / `watchRemote` have no empty value: silent). With `account:` (also on provider calls) it is pinned: silent while that account's database is
      closed, a fresh result when it opens again, `accountRemoved` error + end when the account is deleted (sign-out with
      data, `removeAccount`, `moveAccount` from it). Internal signals `_accountSignals` (sync): active change, run-time
      open / close of an account database, `close`, `init`, deletion. Tests: `test/accounts/account_watch_test.dart`. Left:
  - [x] `watchValue`'s query closure resolves calls by type itself: pinned, it must pass `account:` too (documented in A14).
  - [x] Docs (guide, accounts page, skill, doc examples): A14 (`doc/accounts.md`, `fluent-sqflite-accounts`).
- [x] Moving a guest's data into an account (A15, 2026-12-14): `FluentDb.moveAccount(from:, to:, onConflict:)` →
      `FluentMoveReport`; `FluentMoveConflicts..on<T>((moved, kept) => row)`. Same row = same server key, else same
      primary key unless the key is `AUTOINCREMENT` (then a new key, references / link tables / event payloads follow);
      default keeps the target's row. Moved rows are unsent in the target, unsent event entries carried over (same
      `entry_key`), waiting deletions dropped. One transaction per account group in the target with a marker in
      `__fluent_sync_meta` (a retry after a crash changes nothing); the source is deleted after all groups committed;
      calls into the source fail with `accountBusy` while it moves; a failure lets it sync and take calls again.
      Tests: `test/accounts/move_account_test.dart`. Left:
  - [x] Several account groups (2026-12-15): every group is checked before the first write; a move interrupted after a
        group committed is stored in the registry (`__fluent_account_moves`), the source stays blocked (`accountBusy`,
        left out by workers) until the next `moveAccount` call of the same accounts or the next start finishes it (a
        move with `onConflict` rules waits for the app's call: `moveUnfinished` warning). Two SQLite files cannot
        commit together: this is the closest to atomic. Tests: `test/accounts/move_account_safety_test.dart`.
  - [x] The source is read in pages of 500 rows (keys of the whole table stay in memory for the references).
  - [x] A UNIQUE column other than the key / server key that clashes is settled like a conflict (`onConflict`, else the
        target's row is kept); a row matching two different target rows fails the move before anything is written
        (`uniqueViolation`).
  - [ ] A merge rule's result that breaks a UNIQUE index fails that group's transaction (the check cannot run the
        app's rules ahead).
  - [x] Event entries of routes the target account does not have are dropped and counted in
        `FluentMoveReport.droppedEntries` (dev.8; only while the sync engine runs and knows the target's routes, else
        they are carried over).
  - [ ] Merge rules are synchronous and get models without relations; references in a merged model that still hold
        the moved row's values follow the new keys, the others stay.
  - [x] Composite keys and `oneOf` references: `test/accounts/move_account_safety_test.dart`.
  - [x] Docs (guide, accounts page, skill, doc examples): A14 (`doc/accounts.md`, `fluent-sqflite-accounts`).
- [x] Background: setups built from `FluentSecrets.accounts()`, all accounts synced; the account's `db` in the store.
- [x] Tests with two account databases syncing at once; docs.

##### dev.6 follow-ups

- [x] A test for `attach` / `detach` refused into a retired account (`accountClosed`).
- [x] `accountRoutes == null`: a retired account waits only while something is unsent (the app may send it itself);
      the sync engine deletes it at its next run once nothing is left. Without a sync engine it waits for `drainFor`.
- [ ] A background worker's progress is not in `accountStatus`.

#### dev.7: public API, phase 1

- [x] Split public imports (`accounts`, `sync`, `schema`, `diagnostics`), hide list, `SQLite*` settings → `Fluent*`.

#### dev.7: done (2026-12-16)

- [x] Default `dbKey` (`fluent.db`), `FluentProvider.table`, mirror parity, `Fluent` names, reserved member names,
      typed columns / `FluentOrder` / new filters, `findOne`, dev.6 tails.
- [x] One word for model ↔ row mapping: `fromJson` / `isolateFromJson` (old names deprecated).
- [x] CI: analyze with `--no-fatal-infos`, `master` in the triggers.

#### dev.8

All limits, fixes and audits go here (decided 2026-12-16).

- [x] Big files split into `part` files (code moved only; private methods into private extensions).
- [x] Clean up the 82 analyzer infos, then drop `--no-fatal-infos` in `.github/workflows/ci.yml`.
- [x] Limits batch 1 (A1 chunked reads of big rows + early `largeValue` warning, A2 `rawSql` SELECT, A3 pool "no such table", A6 purge after commit).
- [x] Limits batch 2 (A7 `pageKeysHeld`, B2 closed-account count cache, B8 move drops entries of missing routes, C3 composite relation storage moves).
- [x] 2.5 `FluentStatementCounter` (statement counts without `sqflite_common/src`).
- [x] C4: `FluentDbColumn.backfill` (rebuild with NOT NULL, old rows filled).

### Next feature: sync engine 2 — outbox, auto sync, background workers

Agreed 2026-11-21. One engine for every server exchange; `syncWithServer` stays as its one-shot call. Plan only: each
phase starts with its regression tests, ends with the "Definition of done" of `ROADMAP.md` §4 and a fuzz / chaos run.

#### Decisions

- **One mechanism, two kinds of route.** Every local change that must reach a server becomes an entry of the outbox
  (`__fluent_outbox`), written **in the same transaction** as the change. A route says how entries are sent:
  - `state` route (today's mirror): one pending entry per row (coalesced), payload = the row at send time, deletions
    as tombstone entries. `syncWithServer` / `FluentSyncJob` are this route plus the pull.
  - `event` route: one entry per matching change (`when: (old, now) => ...`), payload = snapshot at write time
    (order status changes, "completed" calls to another API).
  - "A local change not sent yet" (conflict rule of the pull) = a pending entry of a state route for that row: one
    definition instead of `sync_version` / `synced_version` arithmetic.
- **Why one engine:** the safety for two executors (app + worker: lease, idempotency key, per-row order, persisted
  retry schedule) and the observability (entries, stats, retention) are needed by both kinds; written twice they
  would drift. Pull, `since` / cursor, `serverKey`, conflict policies, `remoteDeletes`, `watchRemote` stay as they are.
- **`syncWithServer` stays** (same signature, same results) on top of the engine: a manual one-shot sync without
  `autoSync`. No rename, so no migration row for the call; behaviour changes get rows in `doc/ai/migrations.md`.
- **Delivery guarantee: at least once.** Every entry has an idempotency key (`entry.key`, stable across retries and
  isolates); exactly once needs the server to drop duplicates by that key (documented, shown in examples).
- **No plugin in the core.** Background workers: the core is safe to run in any isolate and has one entry point;
  `workmanager` integration is a separate package `fluent_sqflite_background` (Android WorkManager, iOS
  BGTaskScheduler), built after the core.
- **One declaration for app and worker.** A worker isolate has none of the app's objects, so sync is declared by a
  top-level function both call:

```dart
// sync_setup.dart — top-level, used by main() and by the worker
FluentSyncSetup syncSetup() => FluentSyncSetup(
  groups: [FluentGroup(dbKey: appDb, providerList: [ProjectProvider(), OrderProvider()])],
  routes: [
    FluentRoute.state<Project>(push: api.pushProjects, pull: api.pullProjects),            // mirror + pull
    FluentRoute.event<Order>('status', when: (old, now) => old?.status != now.status,
        send: FluentSend.one((e) => api.setStatus(e.model, key: e.key))),                  // one at a time
    FluentRoute.event<Order>('complete', when: (old, now) => now.isDone && !(old?.isDone ?? false),
        send: FluentSend.batch((b) => api.complete(b.models), max: 10), after: ['status']),
  ],
  reachability: FluentReachability.check(() => api.ping()),   // or .host('api.example.com') / .stream(...)
  ready: () => auth.isSignedIn,                               // nothing is sent while false
  keepSent: const Duration(days: 2),
);

await FluentDb.autoSync(syncSetup);                               // app: init + triggers
await FluentDb.runSync(syncSetup, budget: const Duration(seconds: 25)); // worker / CLI: init → sync → close
```

#### Outbox entry (`__fluent_outbox`)

`id`, `key` (idempotency, UUID v4), `db`, `table`, `row_key` (stored key text), `route`, `kind` (`state` / `event` /
`delete`), `payload` (snapshot JSON for event routes, null for state), `status` (`pending` / `sending` / `sent` /
`failed` / `dead` / `discarded`), `attempts`, `created_at`, `first_attempt_at`, `last_attempt_at`, `next_attempt_at`,
`sent_at`, `last_error` (redacted text + code), `lease_owner`, `lease_until`. Indexes: (status, next_attempt_at),
(table, row_key, route, id). Waited time = `sent_at - created_at` (item 11). Payload never in logs.

#### Sending rules

1. Entries of one row and route are sent in `id` order; a failed one holds the later ones of that row (other rows go
   on). `after: [...]` holds a route until the named routes have nothing pending for the same row.
2. Window per route (item 4): send when `maxItems` are waiting, or nothing new came for `quiet` (default 10 s), or
   the oldest waits `maxWait` (default 30 s); `syncNow()` and going to the background flush at once.
3. `FluentSend.one` (item 5): one call per entry, each result stored on its own. `FluentSend.batch(max:)`: the
   callback answers per entry (`sent`, `retryLater(after:)`, `rejected(reason)`); a thrown error retries the batch.
4. Errors: network / 5xx / 408 / 429 → `failed`, `next_attempt_at` = backoff (`fluentRetryDelay`, `Retry-After`
   wins); 401 / 403 → the route pauses (`needsAttention`, issue with hint) until `syncNow()` or `ready` changes; other
   4xx / `rejected` → `dead` after `maxAttempts` (default 1 for rejections, 10 for failures). Never an endless loop.
5. Lease: an entry is taken (`sending`, owner, `lease_until` = now + lease) in a write transaction before its call;
   another isolate skips leased entries; an expired lease (process killed) returns it to `pending` with the same key.
6. Retry schedule, window and leases live in the table, not in timers: a restart or a worker continues where the
   last run stopped.

#### Auto sync (app)

- Push triggers: committed local write (window above), back online, `resumed`, `syncNow()`.
- Pull triggers (`pullEvery: null` by default): start, `resumed` (not more often than `pullMinInterval`, 1 min), back
  online, `syncNow()`; `pullEvery` adds a timer.
- Reachability: `host(name, port: 443)` (TCP connect, no data), `check(fn)`, `stream(Stream<bool>)`; none given →
  sync on triggers and treat network errors as offline. Probe only with work waiting and in the foreground; offline
  waits 5 s → 5 min with jitter; `stableFor` 2 s against flapping. One run at a time; a trigger during a run = one
  more run after it.
- Lifecycle: `close` / `restart` / `deleteDatabases` stop it (a started call is awaited, its lease released);
  `clear` of a table drops its entries; a second `autoSync` replaces the first (`configFallback`).

#### Background workers (core, item 2 of the questions)

- `runSync(setup, budget:)`: init with `FluentConfig.background()` (no tuner, no analyzer hints, stats in memory,
  no maintenance timers), push + pull in route order, stops starting calls when the budget ends, closes.
- Two isolates on one file: WAL, `busy_timeout`, `SQLITE_BUSY` → transient `databaseBusy` with retry; schema sync
  under `BEGIN IMMEDIATE`, fingerprint checked again after the lock (two starts never migrate twice).
- Change events do not cross isolates: on `resumed` the app compares `PRAGMA data_version` and publishes change
  events for synced tables, so screens show what the worker sent / pulled.
- Tests: two real isolates on one FFI file (app writes while a worker syncs; kill the worker mid-call; both start at
  once on an old schema).

#### Who syncs: app or worker (agreed 2026-11-21)

- **Executor lease, not a flag.** One row in `__fluent_sync_owner`: `owner` (isolate id), `kind` (app / worker),
  `alive_until`. Taken in a `BEGIN IMMEDIATE` transaction, renewed by one single-row `UPDATE` (no other work in that
  statement). Defaults: renewed every 2 min, lease 5 min (`FluentSyncSetup.leaseRenewEvery` / `leaseFor`, any value
  the app wants; `leaseFor` at least 2 x `leaseRenewEvery`, else `configFallback`). Written **only while `autoSync`
  runs in the foreground**: without `autoSync` nothing of this is written. A killed app never has to clear it: the
  lease simply expires (a worker waits at most `leaseFor` after a kill: fine, Android's minimum period is 15 min).
  A worker that finds a live app lease does nothing (and writes nothing, see the report below).
- **Handover:** an app starting while a worker holds the lease writes `wanted`; the worker starts no new call,
  finishes the running one, releases; the app takes over (and waits at most the worker's budget). The per-entry
  leases stay as the second line of defense.
- Clock jumps: a lease is never longer than its length from now (a lease set in the future after the clock went back
  is shortened); tests move `db.clock` both ways.
- **Concurrent writes from both isolates:** WAL (readers never block writers or each other), `busy_timeout` (a write
  waits for the other's short transaction instead of failing), worker transactions kept short (one batch each), no
  long transaction in worker code. SQLite allows one writer at a time: writes queue for milliseconds, never fail.
- **Worker never deletes:** in `runSync` hard deletes, trash purge, retention, orphan clean-up, `cleanupOrphans` and
  archive purges are off; remote deletions received by a worker's pull are stored as pending and applied by the app
  on its next run. Test: a worker run leaves every row count >= before.
- **Report of background work:** only runs that did something (sent, failed, dead or pulled > 0, or an error) are
  rows of `__fluent_sync_runs`; an empty or skipped run writes nothing. One row per run (counters, not one row per
  entry). `FluentDb.backgroundRuns()` returns them at app start, `autoSync` publishes them once on its status stream.
  Retention `keepRuns`: `FluentRunRetention.untilSeen` (default: read by one app start, deleted at the next start),
  or `FluentRunRetention.duration(d)`; always capped at 100 rows (oldest first); removed by the existing maintenance
  purge, never by a worker.

#### `fluent_sqflite_background` (separate package, after the core)

`FluentBackgroundSync.register(syncSetup, every: 15 min, requiresNetwork: true)` + the `callbackDispatcher`
boilerplate; Android periodic minimum 15 min, iOS `BGAppRefreshTask` (~30 s, the system decides when): budgets per
platform, setup steps (manifest, `Info.plist`, `AppDelegate`) in its README; example app.

#### Observability (items 7–11)

- `syncNow({routes})` → `FluentSyncRun` (per route: sent, failed, dead, pulled); `retry(entry)`, `retryFailed()`,
  `discard(entry)`.
- `entries({route, table, status, since, limit})` / `watchEntries(...)` → `FluentOutboxEntry` (all columns above,
  `waited`, `model` for event routes).
- `stats({route})` → `FluentSyncStats`: created, sent, pending, failed, dead, attempts, last sent, next attempt,
  average / max waited, last pull; per route.
- `status` stream → `FluentAutoSyncStatus` (online, running, pending, needsAttention, last error); `FluentSyncState`
  gets no new value (exhaustive switches in apps).
- Retention (item 9): `keepSent` (default 7 days), `keepDead` (default 30 days), purged by the maintenance timer.

#### Migration of existing data

At start, rows with `sync_version > synced_version` become pending state entries and `__fluent_tombstones` become
delete entries, once (`storedFormatAdopted`); 1.x tables (`pushOnlyUnsynced` era) included. `sync_version` columns
are kept until a later major version (the pull of older apps still reads them). Upgrade fixtures: dev.3 database with
pending changes and tombstones → nothing lost, nothing sent twice.

#### Phases

1. [x] **Bookkeeping foundation** (refined 2026-11-21: state routes keep the proven `sync_version` tracking; no
       outbox row per local write): `sync_changed_at` set in the statement that raises `sync_version`,
       `__fluent_outbox` records written by the push (attempt / sent / failed / pending after cancel, waited time),
       dropped by `clearTable` / `FluentDb.clear`; every sync test unchanged and green
       (`test/provider/sync/sync_bookkeeping_test.dart`). Event routes write real entries in phase 3.
2. [x] **Executors:** claim to sync (`__fluent_sync_owner`), entry leases, idempotency keys (entries; deterministic for
       state rows), per-row order, `after`, backoff in the table, error classes (network / auth / client).
3. [x] **Routes:** `event` routes (`when`, snapshot payload, `coalesce`, captured in the write transaction by
       `_writeRows` / `_setRows` / soft delete / restore / hard delete), `FluentSend.one` / `batch`, windows, `ready`.
4. [x] **Auto sync:** `FluentSyncSetup`, `FluentDb.autoSync`, triggers (writes, lifecycle, reachability, `pullEvery`,
       `syncNow`), stop on close / restart / deleteDatabases (`FluentLifecycleHooks.beforeClose`).
5. [x] **Observability:** `entries`, `watchEntries`, `stats`, `status`, run reports, retention, `retry` / `discard`.
6. [x] **Workers:** `FluentDb.runSync` (`FluentLifecycleHooks.noDeletes`: no start-up clean-up / purges / timers;
       deferred server deletions), exclusive schema transaction re-checked under the lock, journal mode retried when
       another connection opens the file, cross-isolate refresh on resume (`data_version`); real two-isolate tests
       (`test/provider/sync/sync_worker_test.dart`). Instead of a `FluentConfig.background()` preset the worker flag
       turns everything that deletes off.
7. [ ] **`fluent_sqflite_background`** package: done (`packages/fluent_sqflite_background`, workmanager 0.10,
       `FluentBackgroundBudget`, `handleTasks` / `runTask`, tests). Left: example app and the device check on Android and
       iOS (real WorkManager / BGTaskScheduler runs, the iOS setup steps). Also check on Android that a background engine
       stopped in the middle of a transaction (WorkManager timeout) releases the SQLite lock: an isolate killed inside
       a transaction keeps a sqflite_ffi lock for good (tests); the app would then get `databaseBusy` until it restarts.
8. [ ] **Docs and tools:** `doc/sync.md` rewritten (mirror, events, auto, background), sync skill, `llms.txt`,
       `doc_examples_test`, issue kinds / error codes, `fluent_sqflite_test` helpers (`FakeServer`,
       `FakeReachability`, `runWorker`), migration rows; outbox fuzz (random writes / routes / server answers /
       crashes against a reference model) and chaos with two isolates.

**Open:** default `keepSent` (7 days proposed); whether `FluentRoute.state` may also have `when` (partial mirror);
how much of `FluentSyncJob` survives as a name (it may become `FluentRoute.state`).

### Before 2.0

- [x] CI: analyze + tests + coverage (`.github/workflows/ci.yml`; the first run on GitHub is left).
- [x] CI: the normal suite + a scheduled `FLUENT_FUZZ=500` run of the `*_fuzz_test.dart` files and `chaos_test.dart` (`.github/workflows/fuzz.yml`, weekly +
      on demand; written in dev.8, the first run on GitHub is left).
- [ ] Guide (`doc/*.md`, written 2026-10-26): review it together and extend with screenshots / diagrams if needed.
- [ ] API reference (`dart doc`) and architecture notes. Mac (2026-12-20): `fvm dart doc --dry-run` finds 0 errors and 1 kind of warning ("ambiguous reexport" of `internal`, `utils`,
      `fluent_utils`, `fluent_sqflite_internal`: the four entry files re-export them); the `RangeError` in `DocumentationComment._stripDocImports` (dartdoc 9.0.6) is Windows-only (also on the dev.7
      commit). Left: decide whether the ambiguous re-export warning matters for pub.dev (a try: entry files that export the real barrels instead of `internal.dart`), and check the pub.dev build.
- [ ] Before publishing: both packages depend on `fluent_sqflite` by path and say `publish_to: none`; switch to
      `fluent_sqflite: 2.0.0` (test package: the exact version, it uses internals) and publish after the library.
- [ ] Release: versions `2.0.0-dev.N` → `2.0.0` (library + both packages), the CHANGELOG heading "2.0.0-dev.N" (merged) →
      "2.0.0" with a short summary on top.
- [x] `example/` app to exercise the library on devices (in the repository since 2.0.0-dev.5; device suite via
      `tool/device_suite.py`).

### Device checks

- [ ] Run `FluentBenchmark.run()` / `runScenarios` on a real Android and iOS device; tune the defaults
      (`readConnections`, slicing thresholds). Android done (2026-12-08, S22 Ultra, profile:
      `example/integration_test/benchmark_test.dart`, results in `doc/device_report_android.md`); iOS: simulator only (2026-12-20, `doc/device_performance_ios.md`; a simulator is not a phone), a real iPhone is left.
- [x] D6: a locked open of the worker gives `skipped: appActive`, no error (done in dev.8.1; test `sync_engine_audit_test.dart`, green on macOS, the iOS simulator and the Samsung; other open failures stay errors with `retryLater`). Still open: what a real workmanager worker (another process) returns on Android and iOS.
- [ ] On real devices: a bounded probe of the tuner and analyzer (Samsung done for the library suite only): false-positive rate of the analyzer thresholds on real workloads and the gain of the tuner levers (auto indexes, memory give-back, frame-rate budget); results into `doc/device_performance_android.md` and `doc/device_performance_ios.md`.
- [x] Test files merged (dev.8 audit, approved by the owner): `engine_audit2`, `engine_audit_fixes` and `engine_dev34_audit_fixes` are groups of
      `engine_fixes_test.dart` (56 tests, as before), `mapping_audit_fixes` is a group of `mapping_edges_test.dart` (20 tests); no test changed.
      Not merged on purpose: the `sync_engine_*` files (each has lines of its own), `values_guarantees` / `input_guarantees` (guarantee tests).
- [x] Test audit leftovers (dev.8, mutation check): of the six surviving mutants three got a test that kills them (a removed column
      without a recorded type before the next one: `schema_edges_test`; secrets of an earlier account of the same id: `account_fixes_test`;
      a oneOf of the same name in another model is no back link: `relation_graph_declarations_test`), two are equivalent
      (`fluent_legacy_names.dart:85`: an identity type value is dropped by the later `renamedTables` guard and a null `typeValue` only
      pairs with a null one; `fluent_db_account_status.dart:69`: a closing database counted through its connection or its file gives the
      same numbers, tried with a gate in `beforeCloseDatabase`), one cannot be pinned without a hook (`watchEntries` re-read: the window
      is between two reads of one FIFO connection or two databases; 6 rounds x 12 concurrent saves and 8 rounds over two databases never
      reached it). Both were pinned later with test seams (`FluentSyncEngine.afterWatchRead`, `FluentDbInternals.countedThroughFile`; each test kills its
      mutant on the mirror). Overlap clusters are listed in the dev.8 test audit report; no test is removed without the owner's confirmation per group.
- [x] Reopen without changes: the 17 writes (TTL clean-up of every table) are gone (probes first, clean only tables with expiring rows).
- [x] Reopen: the six flag probes are one query (14 statements, now 9). Not done, on purpose: `PRAGMA journal_mode` is read once for the setting (before the open) and once for the read pool (after it); another process (a worker) can change the mode between them, so the second read is not provably redundant. `__fluent_fts` is read even without full-text tables: its rows say which indexes of earlier versions are to be dropped, and an existing meta table cannot be known empty without the read.
- [x] Isolate: removed in dev.8.1 (`isolateMapping`, `FluentIsolateMapping`, `isolateFromJson`, issue kinds `isolate` / `isolateFallback`); it never beat the sliced UI isolate on the Samsung, the iOS simulator or Windows.
- [x] saveAll pauses cost wall time: the plain loops pause after 12 ms (3 budgets); +3 to +15% for 100 000 rows with the worst gap at 30 to 77 ms.
- [x] saveAll with the pauses off shows a 1.5 s gap in the isolated probe (100 000 rows, Samsung): explained, not a new step. Stage times with `PHASE=0`: prepare 1129 ms (own slicer), `_writeRows` 7827 ms, `_injectKeys` 751 ms, the rest 59 ms; the gap ends at the end of the call and is the unsliced tail of `_writeRows` plus `_injectKeys` back to back, i.e. exactly the loops the factor 0 switches off. With the default factor 3 the worst gap is 30 to 77 ms. (The 155 to 190 ms of the earlier edit-off runs could not be reproduced; they had left part of the loops sliced.)
- [ ] Query audit leftovers (dev.8): done for the push bookkeeping (multi-row insert, set-based `sent` / `failed`) and for the repeated
      `sqlite_version` / `__fluent_fts` reads. Done too: the fast-start check and the foreign-key probe share one schema read; the re-check inside the lock stays
      (a cheaper form, reading only `__fluent_schema` and comparing it with the pre-lock snapshots, was planned and left out). Done: the attempt update of a state push is one UPDATE per chunk (179 records: CASE lists carry each record's version and pending-since), Samsung: 1 000 rows push 272 ms -> 177 ms (-35%), 10 000 rows 2796 ms -> 2354 ms (-16%, two runs each). Left on purpose: the `synced_version` update of `markPushed` (it needs the result per row to find rows edited or deleted during the push; one UPDATE per chunk would need a second read whose result is not provably the same). The relation writer's
      slicing is done (dev.8); measure it on the Samsung with the freeze probe.
- [x] Serialization (dev.8): the `smart` isolate threshold is moot: the isolate was removed in dev.8.1 (it never beat the slices on any platform; numbers kept in `doc/performance.md`).
- [x] Wide-row `saveAll` slices (dev.8, Samsung; done: slices close by bytes too, `FluentProviderInternals.sliceBytes`, test `sliced_batch_bytes_test.dart`; 44 -> 5 gaps over 50 ms for 10 000 rows of 46 columns; what is left is the part of the hand-over that bytes do not shorten, 100 000 rows of 14 columns still have 3 to 5 gaps of 140 ms). Original note: the batch slice is counted in rows, but the hand-over to sqflite grows with the bytes of a row: `saveAll`
      of 10 000 rows with 46 columns (JSON and list columns) has 44 gaps over 50 ms (worst 196 ms), 100 000 rows of 14 columns 4 gaps (214 ms). Slice by
      the measured bytes (the row-size sample of the paged read) or by time as well as by rows; `doc/performance.md`, "Samsung SM-S908B".
- [x] Android: a UI-stall benchmark of the sync engine on a big queue (`runSync` / `autoSync`, 10 000+ entries). Desktop done
      (2026-12-17, `test/stress/sync_ui_stall_test.dart`, FFI): the longest UI stall is 40-44 ms writing 10 000 / 50 000 entries (batches of
      500) and 9 ms sending them, the same at both sizes (it does not grow with the queue). Samsung done (2026-12-17, SM-S908B: 71 / 30 ms writing 10 000 / 50 000, 36 ms sending, exactly once;
      `doc/device_performance_android.md`). The
      chaos stress run reported thousands of skipped frames per step (`doc/device_performance_android.md`, finding 2).
- [x] Android: read large results without one huge platform message: cursor pages (`fluent_paged_reads.dart`).
- [ ] Measure the tuner levers on real devices (gain of auto indexes, memory restore, refresh-rate budget).
- [x] FTS4 path (2026-12-08): the library's suite on an Android phone (`tool/device_suite.py`); full-text works on
      FTS4 (no FTS5 on Android).
- [x] The library's suite on a device: the Android findings are fixed (damaged files: header check before open; rows over 2 MB: `rowTooBig` / `largeValue`; missing columns read as text: `_checkNames`); run again on the Samsung (2026-12-20, all areas green) and on the iOS simulator (all areas green after the NUL fix).
- [ ] Search follow-ups: `search(columns:)`, highlight / snippets, per-column weights, read-only groups (FTS state is
      only set by schema sync; they search with `LIKE`).
- [ ] Backup / restore (`VACUUM INTO`).
- [ ] Encryption (SQLCipher) — decided: an add-on package `fluent_sqflite_cipher` (sqflite cannot encrypt, SQLCipher is
      another native plugin adding a few MB, so it must not be forced on everyone). The core gets a pluggable database
      factory; usage is one parameter `FluentGroup(encryption: FluentEncryption(password))`; without the add-on →
      warning + hint "add fluent_sqflite_cipher". The add-on also migrates an existing plain database to encrypted.
- [ ] Code generation — decided: optional only. A separate dev package `fluent_sqflite_generator` (`@FluentModel()` +
      build_runner → buildJson / fromCacheJson / provider boilerplate, also the boilerplate of found relations). The
      core stays plain Dart, manual models stay the first-class way. Build it once the API is stable.
- [ ] Flutter DevTools extension — decided: a "fluent_sqflite" tab shipped in the package (`extension/devtools/`,
      `devtools_extensions`). The app registers service extensions in debug / profile only (nothing in release); the tab
      shows tables + schema, engine queue / `engineStats()`, cost model (slowest queries), all current hints with
      copy-paste code, and read-only queries. No setup for users (DevTools asks once to enable it).
- [x] Tuner: read pool resizing at run time: **decided against** (2026-12-17, dev.8 D2). The pool stays fixed: default 2, `readConnections` up to 4 at start. Measured on desktop and Samsung: 1 → 2 readers ×2.7–5, 2 → 4 only +1–3% in read-heavy loads; a resize would add races in the engine for a few MB. Numbers and the race list: `doc/read_pool_sizing.md`.
- [ ] Tuner, not done on purpose: settings that only apply to a new database file (`auto_vacuum`, page size) or are
      stored for the next start — risky; revisit with device data. Battery / thermal hook (`FluentDb.reportDeviceState`).
- [ ] Migration check script for Mac and Windows: run by hand or in CI, it checks the migrations when a project moves to a
      new version of the library (schema changes, `FluentDbMigration` hashes and bodies) and reports what needs attention.
- [x] `findOne(where)`: the only match, throws when several match (`findFirst` takes the first).
- [x] `FluentFilter.allOf([...])` / `anyOf([...])`.
- [ ] Pre-launch check script: one command that checks that everything is right before the app starts. It runs all
      checks at once, prints every warning together, and for each one says how to fix it (idea only, not built yet).
- [ ] A query counter for users (N+1 guards) in `fluent_sqflite_test`, through an own hook instead of
      `sqflite_common/src`
