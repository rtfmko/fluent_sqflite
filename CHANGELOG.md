## 2.0.0-dev.9

* Fixed (sync): `watchRemote` overwrote or deleted what changed while `fetch` ran: local edits (also ones already sent), rows created or deleted meanwhile, rows pulled meanwhile. Only those rows are skipped now, the rest of the answer is stored. Of two requests of one query the later one wins, whichever answers first.
* Changed (sync): when `watchRemote` cannot tell what changed (another isolate wrote to the file, or a related table the answer carries changed), it drops the answer and calls `fetch` again, at most twice; then the event is `failed` and the cache stays.
* Fixed (sync): `clearCacheOn` removed the rows but kept the `since` of `syncWithServer` and the time of `maxAge`, so they did not come back.
* Fixed (accounts): a `watchRemote` of an account's provider object made without `account:` stored the rows of the next user after a switch. It stops with `failed` (`syncCancelled`).
* Fixed (sync): `watchRemote` shows local changes while `fetch` runs, not only after it.
* Changed (sync): a paged `watchRemote` emits after the first page and at the end: 40 pages read the rows 3 times instead of 41. The last page and the deletions of `mirror` / `replace` are one transaction.
* Fixed (sync): `maxAge` ignored answers stored by a stream without `maxAge`, took a cache as fresh for good after the clock was set back, and did not see another `orderBy` with a `limit`. The times of the newest 1000 queries are kept.
* Fixed (sync): `replace` of a paged `watchRemote` moved rows to the trash; it deletes them permanently, like a single answer.
* Added (sync): after a crash or a kill on Android and iOS the next sync takes over at once; before, it waited for the claim of the dead run to run out (the app up to 1 min after a killed background run, a background run up to 5 min after a killed app).
* Added (sync): changes made before `FluentDb.autoSync` starts, or after its `stop()`, reach the event routes. `FluentTableConfig.queueBeforeSync` turns it on before the very first auto sync, or off.
* Changed (sync): a row created and deleted for good before the server heard of it sends nothing (`FluentRoute.event(collapse: false)`: every step). A new row in the trash is not sent.
* Changed (sync): a row the server refused is not sent again with every sync. It stays with its reason (`FluentPushResult.reasons`) until it changes; new `rejectedChanges`, `retryRejected`, `dropRejected`, `FluentSyncStatus.rejected`.
* Changed (sync): a row whose new parent row is not on the server, or was refused, waits; the rest goes on. `waitForParents: false` on a route turns it off; `waitingForParent` in the status and the stats counts them.
* Fixed (sync): with `coalesce`, an entry whose call got no answer could be replaced by a newer one as if the server had never seen it.
* Changed: new table `__fluent_outbox_waits` in databases that sync. A background run skips a file until the updated app opened it once.
* Added (sync): `refreshAfter` on `FluentRoute.state` and on `watch` / `watchById` / `watchValue`: how old the rows on a screen may get. Older rows show at once and are loaded behind them: when a screen opens, while it stays open, when the app comes back, when the network does. The shortest time counts, all screens share one request, the age survives a restart. `FluentAutoSync.setRefreshAfter` changes it at run time.
* Added (sync): `refresh()` / `FluentDb.refresh<T>()`: loads the rows now, for pull-to-refresh. A load that runs is shared.
* Added (sync): `FluentSyncStatus.refreshing`, `refreshedAt` and `offline`, so `watchSyncStatus` is all a screen needs.
* Added (sync): `FluentRoute.state(mode: FluentTableMode.onlineOnly)`: a read waits for the server, a write goes to the server first and is saved only when it took it. Without the network: an error (new code `offline`), nothing is saved or queued. `FluentAutoSync.setMode` switches at run time; the queue stays.
* Added (sync): `FluentRouteStats.loads`; `lastPullAt` is kept over restarts (new column `loaded_at` in `__fluent_sync_state`).
* Added (sync): `FluentConflictPolicy.mergeFields()`: a row changed on the device and on the server keeps both changes, field by field. A field both changed keeps the local value, or the server's with `serverWins: true`. The last server version is kept only for rows with an unsent change (new table `__fluent_sync_base`, made at the first use). The default stays `keepLocal`.
* Added (sync): `applyLive` on providers, `FluentDb` and `FluentDb.of(account)`: stores rows and deletions of your websocket or push notification by the rules of a pull and updates `watch`. With `serverTime:` late data is dropped.
* Added (sync): `FluentRouteStats.conflicts` and `live`.
* Added (tests): `FluentTestDb.network`: offline, server down and lost answers in one line.
* Added (sync): `priority` on `FluentRoute.state` / `event`: urgent routes send first; parents, `after` and the order inside a row stay.
* Added (sync): `sendUnmeteredOnly` on routes with `FluentSyncSetup.unmetered`: the changes wait for a network that costs nothing, in the app and in the background.
* Added (sync): `waitingForUnmetered` in `FluentAutoSyncStatus`, `FluentRouteStats`, `FluentSyncStats` and `FluentSyncRunReport`; `FluentSyncStats.conflicts`.
* Added (tests): `FluentTestDb.network.mobileData()` / `wifi()`.
* Added (sync): files of rows. `keepFile(path)` copies a photo next to the database and gives a text for a field of the row; `onUpload` on routes and `syncWithServer` sends it before the row, with the same key for every try, and what the server calls it takes its place. `fileOf` gives the copy for a screen. The files wait offline, survive a kill, follow sign-out, `moveAccount` and `previousName`, and are cleaned up; the original is never touched. New error code `fileMissing`, new table `__fluent_files` (made with the first file), `files` in `FluentSyncResult` and the stats.
* Added (sync), optional for the server: `FluentPullResult.startOver()`: a server that no longer knows what changed (deletion markers gone, database put back) has the table loaded from the start. Rows it does not send go with the last page only; unsent, refused and meanwhile changed rows stay. A load that breaks off goes on; a server that says it over and over makes the sync fail instead of loop.
* Added (sync), optional for the server: row versions. `FluentTableConfig(serverVersion: 'rev')` names the column; a push says which version a change was made from (`FluentSyncBatch.deletedVersions` for deletions), the server answers `FluentPushResult.accepted(conflicts:, deletedConflicts:)` instead of overwriting a newer row, the `conflicts` policy decides, and what is left is sent again in the same sync. `earlierKeys` / `deletedEarlierKeys` keep a lost answer from looking like a conflict. New issue kind `serverVersionIgnored`. Without the setting nothing changes: no column, no statement.
* Added (sync), optional for the server: a push it finds too large (HTTP 413) goes again in smaller parts, with the same idempotency keys. A single row that is still too large is refused with its reason, the rest goes on. Before, the whole batch waited until the app lowered `batchSize`.
* Fixed: after `deleteDatabases`, a `watch` could go on showing the deleted rows when closing the database took longer than a frame.
* Fixed (sync): a push the server applied without the device hearing of it, a newer change of the row by another device and a pull before the next push left device and server different for good: the server took the next push for a repeat. A local change a pull keeps over a newer server row or deletion gets a new idempotency key.
* Added (docs): a draft of the server contract, `doc/server_contract.md`. It says what is required and what is optional.

## 2.0.0-dev.8.4

* Added: `FluentSpace('package_name')`: databases of a package apart from those of the app and of other packages, with an own folder, providers, queue, accounts, settings, sync and `close`. `event.save()` and `FluentDb.find<Event>()` find the space by the model class; `space:` names it when a class is stored in several places. `private: true` leaves only the calls of the object. See `doc/spaces.md`.
* Added: `FluentSpace(previousName:)`: takes over the files of a renamed package (accounts, `-wal` files, secrets), or of one that called `FluentDb.init` itself. A start that was cut is continued by the next one.
* Added: `FluentDb.addGroups` / `addProviders` (also on a space): databases, and tables of an open database, added while the app runs.
* Added: every writable database file carries the name of its space (table `__fluent_owner`). A file of another space fails with `foreignDatabase` before anything in it changes, also with `resetOnSchemaError`. Existing files get the mark at their next open; nothing in them is migrated.
* Changed: a second `FluentDb.init` with other databases opens them and warns (`secondInit`); before, it did nothing. With an open database and other providers it logs an error (`secondInitRefused`), and calls of those models say why they fail.
* Added: error codes `spaceTaken`, `foreignDatabase`; issue kinds `spaceName`, `secondInit`, `secondInitRefused`, `unknownFile`, `previousFilesKept`.
* Fixed (sync): a background run kept to its budget, the app's wish to sync and the loss of its claim only between tables; now it does between any two calls: event entries, push batches and pages of a pull. A run whose claim another one took sends and stores nothing more.
* Fixed (sync): `syncWithServer` called by the app while a worker synced the same database sent the same changes next to it. The worker gives that database up after the call it is in; the app waits at most 3 s, then sends with the same idempotency keys.
* Added (accounts): `signOut(data: FluentAccountData.sendAndKeep)`: unsent changes are sent like with `delete`, then the account closes and its data stays for the next sign-in, also when `drainFor` ran out. `FluentDrainReport.kept` tells `onDrained` which of the two it was.
* Changed (accounts): after `signOut(data: FluentAccountData.keep)` nothing of the account is sent or pulled until it signs in again. Before, background runs and an open through `account:` went on syncing it. `delete` stays the default; `delete` and `deleteNow` did not change.
* Fixed (accounts): `signOut` with `keep` or `deleteNow` stops a background worker that still sends the account's changes.
* Added: `FluentDb.runSync(cancel:)`: ends a worker's sync when the system stops its task.
* Fixed (Android): a row over 2 MB could not be pushed by `syncWithServer`, and an event route failed the save of such a row or could not read its entry. They are read in chunks now.
* Fixed (sync): deletions a worker leaves for the app were stored after their page: a worker killed in between lost them for good. They are stored in the page's transaction. A kept deletion no longer removes a row the server sent again, or accepted from this device, later.
* Changed (sync): a paged pull that stopped goes on after its last stored page instead of starting over, so a big first pull ends also in short background runs. When the server refuses the kept cursor it starts from the first page; a missing answer, 401 / 403 / 408 / 429 and 5xx keep it (5xx for a day).
* Fixed (sync): after an older copy of the file was put back, a new change could get the idempotency key of an earlier one, and the server dropped it. Every local change sets a random mark (new column `sync_mark`), which is part of the key; it costs no extra statement.
* Changed (sync): between two calls a worker reads the claim of the database it sends for; the claims of its other databases are read at most twice a second instead of before every call, and not right after they were taken.
* Changed: a paged `watchRemote` with `mirror` / `replace` keeps the server keys of a big answer (over 5000) in a temporary table instead of memory. `FluentIssueKind.pageKeysHeld` is deprecated: nothing reports it any more.
* Fixed (Android): `FluentDb.moveAccount` failed with `rowTooBig` when a row or an unsent event entry was over 2 MB. They are read in chunks; the check before the move reads only keys and unique columns. Unsent entries are read about 4 MB at a time.
* Fixed (sync): the answer of a call that ended after another executor had taken the database (an app frozen past its claim, a worker that hung) could overwrite newer rows and move the pull back. It is dropped; only the server keys of pushed rows are kept.
* Fixed (sync): `syncWithServer` lost its claim when auto sync stopped or the app went to the background during the call, so a worker could send the same rows.
* Fixed (sync): a worker with a `leaseFor` under 5 minutes took the database from a sign-out, under 2.5 minutes also from a running `syncWithServer`.
* Fixed (sync): cancelling one of two `syncWithServer` calls that waited for a worker sent the other one at once, next to the worker.
* Fixed (background): a one-off run (`syncWhenOnline`) that gave a database back to the app halfway counted as done. It is tried again; `FluentSyncRunReport.retryLater` is `true` for such a run.
* Fixed (accounts): `removeAccount` and a sign-out that deletes removed the files of an account whose database was busy past `busyTimeout`, also under a running worker. They are deleted at the next start.
* Fixed (accounts): `accountStatus` of a closed account could show an old number of unsent changes when a background worker wrote to its file right after the count.
* Fixed (accounts): with auto sync running, an open account nobody used was not closed after `closeIdleAfter`.
* Fixed (accounts): an app killed during a sign-out or removal that deletes left the data and the secrets behind: the account is marked for deletion first, in one write.
* Fixed (accounts): `signOut()` dropped the unsent changes of an earlier sign-in (`signIn(fresh: true)`) without a word, and removed the token they are sent with. Only `deleteNow` and `removeAccount` drop them, and the secrets go with the last copy.
* Fixed (accounts): after a sign-out during a background sync the same user could not sign in until a restart.
* Fixed (accounts): a damaged account registry stopped every start. It is set aside and a new one is made (new issue kind `accountsRecreated`); signing in again finds the user's data.
* Fixed (accounts): a drain check that began before a later sign-out could end that one; a call into a deleted account after `deleteDatabases` could make its file again; `moveAccount` that failed at its end left the source usable, so its data was sent twice; a worker could send the source while it moved; files of an account group no longer declared stayed after a deletion.
* Fixed (accounts): a `signIn(id, fresh: true)` that a crash or a busy file had interrupted could, at a later start, set aside the database of the user who had signed in again meanwhile, and delete it once its changes were sent. Signing in without `fresh:` takes the database back and forgets the interrupted one; with `fresh:` it is finished.
* Fixed (accounts): a call with `account:` during `removeAccount` or a sign-out that deletes made the file again. It fails with `unknownAccount`; a call while the account opens again waits for it instead of failing with `databaseNotOpen`.
* Fixed (accounts): the `unsentChangesDiscarded` warning of a deadline that ran out while the app was closed said 0 changes. When the file cannot be read, it says that the number is not known.
* Fixed (accounts): `removeAccount` left an interrupted `signIn(fresh: true)` behind, which could still send the dropped changes.
* Fixed (accounts): after the clock was set back, a background run's claim held up a removal, a sign-out and a fresh sign-in until the old time came again.
* Added (background): one background task for the app and its packages (`fluent_sqflite_background`: `register`, `addFunction`, `status`, `wakeUps`, `runNow`, `flush`); see its changelog.
* Added: the open app hears which tables a background run changed: only their watches read again, and unsent changes go out. Every Flutter engine that opened the databases hears it. The check when the app comes back stays.
* Added (iOS / macOS): `FluentConfig.escapeNul`: keeps a text with a NUL character whole when the app wraps sqflite's `databaseFactory`; before, it was cut there without a word.
* Changed (sync): the open app waits at most 2 minutes between tries of a failing route or a missing network (before: 1 hour and 5 minutes), and a route's pause ends when the user comes back.
* Changed (sync): a syncable model with a column of its own named `sync_mark` fails at the start with a `FluentConfigException`; override `syncMarkColumn`.

## 2.0.0-dev.8.3 (in work)

* Fixed: `-0.0` reads back with its sign on every SQLite version (before 3.55 it came back as `0.0`).
* Fixed (iOS / macOS): a text with a NUL character was cut at the NUL; it is stored escaped and reads back whole, also as a key, a reference, a group of an aggregate and a deleted key sent to the server.
* Fixed: a local `DateTime` stored as ISO text in the hour repeated when the clocks go back read back one hour earlier.
* Added: `FluentDateTimeFormat.timestampMicros`: `DateTime`s are stored as integer microseconds, so nothing is cut and filters and the order are exact. A table that already holds times changes to or from it only with a step of the app: without one the start fails with `migrationRefused` before anything is changed, and the hint shows the step.
* Added: `FluentDbMigration(dateTimeFormat: ...)`: says that a step brings the stored times into this format. Its `rawSql` / `onMigrate` run only where times are stored in the other unit; without them it only names the unit the numbers already have (a converter of the app, a file of another tool).
* Fixed: `restoreColumns` into a column with another name lost the type tags and notes of the restored values (the UTC flag, the sign of `-0.0`, the repeated hour).
* Fixed: a time column of the library (`created_at`, `updated_at`) set by a field update in an `iso8601` table was written as text; it is stored in milliseconds like everywhere else.
* Fixed: a column renamed with `oldName` lost the type tags of its rows (e.g. the UTC flag of a `DateTime` in a column without a declared kind).
* Fixed: saving many `DateTime`s with microseconds in the timestamp format was about twice as slow: the text of the `precisionLost` warning was built for every row.
* Changed: the sign of `-0.0` and the repeated hour are kept as notes in `_fs_metadata` of the rows that need them; `precisionLost` is no longer raised for the NUL and the repeated hour. Values saved before keep what they lost.
* Fixed: Android: a text over 2 MB with a NUL character was read only up to the NUL, so saving the model again cut the stored text. Big texts are read as bytes now, also in a UTF-16 file made by another app; a big text takes a quarter of the queries.
* Fixed: `insertOnly` skipped an expired row that another connection (a background worker, the app's own sqflite) wrote after the start; it is written over, with one lookup instead of two.
* Fixed: a filter with conditions on related models (`related`, `notRelated`, `relatedCount`, also through `oneOf`) could pass 999 arguments on Android 11 and older when its lists were long only together.
* Fixed: a model saved without a key got no key back when SQLite gave it the rowid 0 (the one after -1), and the row was reported as skipped.
* Changed: `FluentSingle` with `FluentTimestamps`: an object that replaces one with another key (or another server key) gets its own `created_at`; before it kept the date of the old object.
* Fixed: Android 7.0 to 8.1: a raw query could fail with `rowTooBig` when a row was written while the query was being checked; it is read once more first.

## 2.0.0-dev.8.2

* Fixed: Android (every version): after the upgrade from the 1.x names a many-to-many link table still referenced the old table name, so every later save of a link failed with "no such table". The link table is rebuilt with the new name.
* Fixed: Android 10 and older: a database written with the 1.x names, with a many-to-many relation whose link columns were renamed, failed to open (`RENAME COLUMN` needs SQLite 3.25). The link table is copied there; its indexes and your own triggers on it are kept.
* Fixed: Android 10 and older: a column renamed onto the name of an archived column lost the renamed values; it is refused, as on newer versions.
* Fixed: Android 7.0 to 8.1: a row over 2 MB was read as `null` in every column, without an error, so saving the model again could write `null` over the data. `find*`, `findMaps`, `pluck` and relation reads return the real value now; raw queries, ranked searches and aggregates fail with `rowTooBig`. The check runs on these versions only.
* Fixed: Android: `loadRelations` of a model whose own row is over 2 MB failed with `rowTooBig`; the row is read in chunks now, as related rows already were.
* Changed: Android: `findMaps(columns:)` and `pluck` read values over 2 MB in chunks, as `find` does; before they failed with `rowTooBig`.
* Changed: no upper limits on `FluentAccountsConfig.maxOpen`, `closeIdleAfter`, `readConnections` and `maxDepth`. Past the old limits (16 accounts, 10 min, 4 readers, 2 on Android) the value is used with the new `costlySetting` warning; a `maxOpen` above 16 raises the budget of 32 connections with it. Past 8 relation levels, rows of a cycle in the data stop loading relations.
* Fixed: `orderBy` with `NULLS FIRST` / `LAST` failed on SQLite before 3.30 (Android 11 and older); it is rewritten there.
* Fixed: several value lists in nested groups or in `not`, and two long `FluentFilter.ids`, could pass 999 arguments on Android 11 and older.
* Changed: `FluentFilter.jsonPath` on a SQLite without JSON functions fails with a `FluentQueryException` that says so.
* Changed: the `FluentSingle` error about referencing rows names accounts and re-linking in its hint.
* Changed: the read connections open behind `init`, `restart` and account opens instead of delaying them; reads made before they are ready use the main connection, and a `readPoolFallback` warning can arrive after `init` returned.
* Changed: fewer database calls: `updateById` / `updateWhere` need one round trip less, `insertOnly` does not look for expired rows and a watch does not ask for the next expiry while no row of the table can expire, the SQLite version is asked once per database factory, and adding a known account reads it once.
* Changed (`fluent_sqflite_test`): `FluentTestDb.open` / `restart` return once the read pool is open.
* Added: `findLast` (provider, `FluentDb`, account view, `withTrash`): the first row of the reversed `orderBy`; without `orderBy` the highest key, for single numeric keys only.
* Added: `FluentSingle`, a provider mixin for a table that holds one object: `save` replaces it in place (also under another key), a unique index refuses a second row. New issue kind `singleExtraModels`.
* Fixed (sync): an event route took a row a save skipped (`insertOnly` of an existing row) for deleted and queued a deletion for the server.
* Fixed: `FluentDb.transaction` on a database file: the `transactionRolledBack` error of dev.8.1 (SQLite ended the transaction itself and the body caught the error) only worked in memory; on a file the call still returned normally with its writes lost.
* Fixed: `FluentGroup.resetOnSchemaError` deleted the file after any failed start. Only a damaged file, or one whose schema or rows do not take the models (a SQL error in a migration step, a violated constraint), is recreated now. A full disk, an I/O error, a file that is read-only or cannot be opened now (an iPhone before the first unlock), any error the app's `onMigrate` throws itself (a network error, a timeout, a bug), and models refused before the file was opened keep the file and throw.
* Fixed: Android: a file with a damaged schema was silently replaced by a new empty database, and one with a damaged data page was deleted. A damaged file now fails `init` with `databaseCorrupt` and stays on disk. The library checks every page through a read-only connection before it opens the file: 1 ms per MB at each open for a file in the system's cache (Galaxy S22 Ultra: 0.1 s for 100 MB, 0.55 s for 600 MB), up to 5 to 10 ms per MB in other runs.
* Added: `FluentConfig.fullFileCheck` (default `true`) / `FluentDbConfig.fullFileCheck`: `false` checks only the header, the size and the schema (about 10 ms for any size); Android can then still delete a file with a damaged data page, which the new `fileCheckOff` warning says (`FluentDb.setupLogging(mute: {'fileCheckOff:*'})` mutes it). No effect on other platforms.
* Fixed: Android: dev.8.1 opened WAL databases with `androidWalEnabled`, which keeps a pool of native connections behind one database: a table rebuild could delete child rows (foreign keys were switched off on another connection; seen on Android 11), and long value lists failed with `no such table`. The library keeps that pool off now, whatever the manifest or the app's factory says.
* Fixed: Android: a WAL file stays in WAL through every open. In an app every open switched it to `truncate` and back (the dev.8.1 fix worked only in tests, where `databaseFactory` is `databaseFactorySqflitePlugin`).
* Changed: a schema change is refused with `migrationRefused` when foreign keys stay on inside its transaction (a database factory that runs statements on several connections), instead of deleting child rows.
* Fixed (sync): a background worker whose state route found the file held by the app past its wait reported a `databaseBusy` error; it gives way now (`skipped: appActive`, no error, no warning).
* Fixed: `FluentGroup.account(directory:)` with a relative folder: `signIn(fresh: true)` opened the old data, `accountStatus` counted nothing for closed accounts and side files of deleted accounts stayed. `FluentGroup.resolvePath()` returns the full path for a relative `directory` (under the databases folder) now.
* Fixed: `signIn(fresh: true)`: a crash while the files of the last sign-out were renamed could lose the commits that were only in the `-wal`. Every interrupted state is finished at the next start.
* Fixed: `planMigrations` of a damaged or unreadable file threw sqflite's `DatabaseException` on iOS and the desktop; now `FluentConfigException` (`databaseCorrupt` for a damaged file).
* Fixed: `execute` with several statements ran only the first one on Android and iOS, without an error. It throws `FluentArgumentException` now, and so does a pending migration step with several statements in one `rawSql` string (on a new install, where steps do not run, it does not).
* Fixed: `FluentDb.backup` dropped SQLite's file locks by opening the live file, and on iOS its copy did not open read-only. SQLite writes the copy now (`VACUUM INTO`; SQLite before 3.27 still copies the file).
* Fixed: after `execute` with `REPLACE`, full-text search still found the words of the replaced rows.
* Fixed: long filters on old SQLite: about 90 `and` / `or` conditions or updated columns overflowed the parser (Android 14 and older), and two long value lists, or a long list with many updated columns, passed the 999 argument limit (Android 11 and older). A chain of one operator is written flat now (`(a) AND (b) AND (c)`).
* Fixed: a save that a trigger skipped with `RAISE(IGNORE)` gave the model the key `-1` on Android; it gets no key and counts as skipped.
* Fixed: Android with SQLite without FTS5 (seen on Android 11) never got a full-text index, searches used `LIKE`: the probe for FTS5 left its name taken, so the FTS4 probe failed too.

## 2.0.0-dev.8.1 (in work)

* Changed: requires `sqflite ^2.4.8` (`sqflite_common` 2.5.19, `sqflite_android` 2.4.8) and `sqflite_common_ffi ^2.4.8`; `fluent_sqflite_background` no longer pins `sqflite` 2.4.6 exactly.
* Fixed: `FluentDb.transaction`: when SQLite ends the transaction itself (`INSERT OR ROLLBACK`, `ON CONFLICT ROLLBACK`, trigger `RAISE(ROLLBACK)`) and the body catches the error, the call returned normally with the writes lost; it now throws `FluentQueryException(transactionRolledBack)`, and `whenCommitted` / change events do not run.
* Changed: SQLite errors are mapped by the extended result code first (2067 / 1555 unique, 787 foreign key, 1299 not null, 275 check); an unknown constraint gives `FluentConstraintException(sqlError)`; a closed database gives `databaseNotOpen`; a closed transaction gives `transactionRolledBack`. New `FluentErrorCode.transactionRolledBack`.
* Added: `FluentDb.checkpoint({dbKey})` merges the WAL into the database file (`wal_checkpoint(TRUNCATE)`, queued as a write) and returns whether it completed. `FluentDb.backup(to, {dbKey})` pauses, checkpoints, copies and resumes (keeps a pause the caller already holds). With WAL, `pauseQueue` plus a file copy gave an empty or stale copy.
* Fixed: `execute` of a `PRAGMA` (and of `INSERT ... RETURNING`) failed on Android; both run as a query now (0 for a PRAGMA, the row count for `RETURNING`).
* Fixed: account moves no longer leave a stale `-wal` / `-shm` next to a moved file; a failed rename puts the side files back.
* Changed: `execute` refuses `BEGIN` / `COMMIT` / `END` / `ROLLBACK` / `SAVEPOINT` / `RELEASE` with `FluentArgumentException` (use `FluentDb.transaction`).
* Fixed: a background worker (`FluentDb.runSync`) in another isolate of the app's process opens its own connection (`singleInstance: false`); before, the plugin handed it the app's native connection and the worker's close closed it, so the app's next save / transaction failed with `database_closed`.
* Fixed: every library connection passes `rollbackActiveTransactionOnOpen: false` (debug builds rolled back another isolate's transaction on the shared connection when one more connection opened), except the app's main single-instance connection outside worker mode, which keeps sqflite's debug default (hot-restart recovery).
* Fixed: Android: WAL databases open with `androidWalEnabled` (non-WAL ones with `false`; helper connections follow the file's mode); before, every plain open switched a WAL file to truncate before `onConfigure` and deleted `-wal`. `synchronous` / `busy_timeout` / `foreign_keys` still apply.
* Fixed: `user_version` is stamped 1 only when it is 0.
* Fixed (sync): `runSync`: `open_failed` (iOS before the first unlock) ends the run with `retryLater: true` and a hint, logged as info (was an error and `initFailed` on every run).
* Changed: `FluentDbConfig.busyTimeout` defaults to `null` and is the total wait of one call for a file another connection holds. `null` waits as long as it takes, with a `databaseLocked` warning after 5 s and every 30 s; a duration fails with `databaseBusy`; zero fails at once. SQLite waits 100 ms at a time; the rest runs in Dart. `close` / `restart` / `deleteDatabases` / account sign-out cancel waiting calls with `FluentCancelledException`. The layered retries (4 x 5 s, 250 ms / 5 s open budget) are gone. A background worker never waits past its run budget, and at most 3 s when `busyTimeout` is `null`.
* Fixed: Android / desktop: a write waiting for a lock held by a worker isolate of the same process always waited the full `busy_timeout` and failed (the holder's `COMMIT` was stuck behind the native wait). A native open that fails busy is retried. `planMigrations` waits for a file another connection writes to and reports a busy file as `databaseBusy`.
* Added: `FluentIssueKind.databaseLocked`.

* Fixed: opening a database that another connection holds busy (a worker or isolate switching a new file to WAL; seen on Android as `database is locked` at `PRAGMA synchronous`) is tried again within `busyTimeout`, for every pragma of the open, not only the journal mode. Other open errors are not retried; a lock that outlasts `busyTimeout` still ends the open (a worker maps it to `skipped: appActive`).
* Tests: injected `SQLITE_BUSY` faults no longer wait the real `busy_timeout` between retries (`FaultyDatabaseFactory` swaps `fluentBusySleep`), which made `FLUENT_FUZZ=500` chaos seeds 80364 / 180054 / 180086 time out. No library change.
* Fixed: macOS (sqflite plugin, FFI stays off): the NUL-cut `precisionLost` warning is reported there too.
* Fixed: an enum backfill / `defaultValue` is written as the index when `storeEnumsAsNames: false` (it wrote the name text); `fluentSqlLiteral` and `FluentDbColumn.sqlDefinitionWith` take an optional `enumsAsNames`.
* Fixed: `FluentStatementCounter`: uninstall, `txn.database`, `WHERE` null, `BEGIN` and `execute` are classified correctly.
* Fixed (sync): an account whose `accountRoutes` failed to join (wrong `after`, a state route on a non-syncable provider, a failing preparation) or whose engine stopped made `FluentDb.moveAccount` drop all its unsent event entries. A database counts as routed only once its routes joined; `stop()` takes back every database it marked.
* Fixed (sync): a worker meeting a locked database while opening it recognizes it by the SQLite result code (busy / locked), not by the error text.
* Fixed (sync): `FluentReachability.stream` was no longer listened to after auto sync stopped or a worker run ended, and a single-subscription stream reused on restart gave a `configFallback` warning. Pass a broadcast stream.
* Fixed (sync): `stableFor` waits in `FluentClock` time; `stop()` ends the wait at once.
* Fixed (sync): `Retry-After` / `retryLater(after:)` stay within `[0, fluentMaxRetryDelay]` (no overflow).
* Fixed (sync): the app removes from the deferred-deletion list only the keys it applied.
* Changed: `FluentHttpResponse.retryAfter` is capped at `fluentMaxRetryDelay`.
* Fixed: saves without relations, pulls (`applyPull`) and cache refreshes (`replaceLocally`) prepare their rows before the write transaction opens; pulls and refreshes prepare each row once instead of twice.
* Fixed: long batches of row writes no longer send an empty last slice; the slice byte budget counts UTF-8 bytes.
* Fixed: reads on the main connection no longer look up the sync bookkeeping tables on every call.
* Fixed: the "any tombstone?" probe on every synced save is one `LIMIT 1` query instead of `COUNT(*)`.
* Fixed (sync): a push answer only updates outbox records still in flight (`sending`).
* Fixed: a graph save with an owner listed twice no longer reads the stored children once per owner.
* Fixed: a many-to-many relation that became owned reports `relationChanged` when the old link columns do not match the keys (count or affinity) instead of skipping or moving silently.
* Fixed: unclosed parenthesis in the `fromJson` failure hint.
* Changed: the per-table mapping cost is no longer measured or written to `__fluent_stats` (`recordMapping` / `mappingMicros` are internal and gone); old `map` rows are dropped on load.
* Fixed: `accountStatus` no longer reports a stale pending count for a closed account: a closed-file cache keyed by file and model set, verified around the read, forgotten on close / restart / removal.
* Fixed: opening a busy database file waits at most `busyTimeout` in total (one deadline for all PRAGMAs, no hidden 60-try cap; `Duration.zero` still retries briefly, 250 ms). Read-only and read-pool connections, the file version stamp and the library's own connections to closed account files (deletion checks, fresh sign-in claim, status counts) wait for locks too.
* Fixed: a background worker that finds the file held by the app skips without an `initFailed` warning.
* Fixed: accounts whose id contains U+0001 (stored before it became the drain-key separator) can be signed out, removed and deleted by `deleteDatabases` again; new ids with U+0001 are refused.
* Fixed: `purgeArchivedColumns` queued after a commit uses the connection that is open when it runs, and fails with `FluentCancelledException` if the database was closed.
* Fixed: big-row fallback (`rowTooBig`): many medium text / blob values too big together, or a `bigValueBytes` above the window, no longer fail the by-key read again; the largest values are chunked until the rest of the row fits 2 × chunkBytes (1 MB).
* Fixed: big-row fallback: a row that changed while its chunks were read is read again (up to 3 times, then the typed `rowTooBig`) instead of silently missing.
* Fixed: big-row fallback: a commit on the same connection between two chunks (main connection, `readConnections: 0`) is noticed (`total_changes()` next to `PRAGMA data_version`), so a value is never assembled from two versions.
* Fixed: relation reads (owned lists, limited lists, many-to-many) read a child too big for the Android `CursorWindow` by key in chunks, like `find`, instead of failing with `rowTooBig`.
* Changed: the big-row fallback reads per chunk of up to 900 keys: one size probe, one query for rows without big values (one per set of big columns otherwise), chunks only for big values (was 4+ statements per row).
* Changed: a new database file gets `user_version = 1` from `FluentDb`'s own open step instead of sqflite's version transaction (one transaction fewer).

* **Breaking (pre-release): the background isolate for mapping rows is removed.** Gone: `FluentProvider.isolateFromJson` (and the old `isolateFactory`),
  `FluentConfig.isolateMapping`, `FluentTableConfig.isolateMapping`, the enum `FluentIsolateMapping` (`never` / `smart` / `always`), the issue kinds
  `FluentIssueKind.isolate` and `isolateFallback`, and the isolate path with its retry / back-off in the row mapping. Big lists are still turned into
  models in slices across frames (`sliceAfterRows`, `frameBudget`). Why: in every measurement (Samsung SM-S908B, iOS simulator, Windows desktop,
  Android emulator) the isolate never beat the slices, because rows and models are copied between isolates. The numbers stay in `doc/performance.md`,
  `doc/device_performance_android.md` and `doc/device_performance_ios.md` as history. Not affected: the isolates of the sync worker and of the
  background package. Migration rows in `doc/ai/migrations.md`. Tests of the removed feature are deleted (see the report of this change).

## 2.0.0-dev.8 (in work)

* Fixed: `FluentDb.runSync` of a background worker reported an error (`invalidConfiguration`, "could not be opened ... database is locked", `retryLater`) when
  the app held the database file and the lock already failed the worker's open (seen on Android: `PRAGMA journal_mode`); the desktop and iOS meet the lock
  at the first write and returned `skipped: appActive`. A locked open now gives `skipped: appActive`, no error, on every platform; any other failure of
  the open stays an error. Tests: `sync_engine_audit_test.dart` (an injected `SQLITE_BUSY` at the open: `appActive`, nothing lost, the next run sends;
  `ioError` / `full` / `readOnly` at the open stay errors). Confirmed on the Samsung SM-S908B (the former device-only skip of the test is gone).
* Fixed: `signIn(id, fresh: true)` of a retired account failed on iOS with `engineError` ("The account registry could not split: UNIQUE constraint
  failed: __fluent_accounts.id"): the key of the copy set aside (`<id>\u0000drain<N>`) held a NUL, and sqflite on iOS cuts a text at the NUL, so the
  key read as the plain id. The key now uses `\u0001` as the separator; keys with a NUL written by dev.7 / dev.8 on desktop or Android are still
  recognised. A user id may not hold NUL or SOH (`\u0001`) (`invalidArgument`). Tests: `test/accounts/account_ids_test.dart`. The NUL tests of
  `provider/mapping` follow the platform (iOS reports the NUL and stores the cut text).
* Tests: more merged files, no test changed (`fluent_identifier` into `sql_building`, `row_flags_other_connection` into `row_flags`, `page_seek` into
  `pagination`, `errors_logging` into `diagnostics`; `schema_round3` is `schema_rebuild_checks`, `mapping_round3` is `mapping_policy_precision`). Not merged:
  `auto_relations` into `relations_test` (both define models of the same names; the expected texts follow the type names). Two test seams
  (`FluentSyncEngine.afterWatchRead`, `FluentDbInternals.countedThroughFile`) pin the last two surviving mutants.
* Tests: the device-suite files get `@Timeout` 5 minutes (a file's own annotation is not seen through the wrapper: `sync_crash_test` ran into 30 s on a phone);
  the `account_pool` busy-account test waits for conditions, not a fixed time; `sync_isolates_fuzz_test` is left out of the device suite and one `sync_engine_audit_test` test is skipped on devices
  only, with the reason (`KNOWN_BUGS.md`). Version numbers of the four packages follow the changelog (2.0.0-dev.8).
* Added: a text with an embedded NUL saved on iOS is reported (`precisionLost`, subject `<column>:nul`; sqflite there stores the text only up to the
  NUL); `FluentSqlSanitizer.nulCuts` overrides the platform in tests. The value is saved unchanged.
* Fixed: on a SQLite build whose busy handler does not sleep (CI on Linux) a write gave up after about 0.12 s with `databaseBusy` instead of
  waiting `FluentDbConfig.busyTimeout`; the retry now waits the rest of the timeout itself (`test/db/busy_retry_test.dart`).
  The test `G6: DateTime / plain / timestamp` assumed a UTC+2 time zone and is time-zone independent now.
* Tests: the API snapshot tests share one analysis context (81 to 13 s), the G20 lock tests use a 250 ms busy timeout (43 to 17 s). A
  mutation check of the suite (`tool/mutation_check.py`, see `doc/testing.md`) found two missing tests, now written: key chunks at their
  boundaries (`key_chunks_test.dart`) and one route losing its connection must not stop the others (`sync_engine_mutation_test.dart`).
* Changed: `FluentConfig.isolateMapping` defaults to `never`, and `smart` no longer picks a background isolate (it is the same as `never`;
  no `isolate` hint any more unless `always` is set without an `isolateFromJson`). Samsung and emulator measurements: the isolate never
  beat the sliced UI isolate (its copies cost more than the mapping and are not sliced). `always` stays, documented as not recommended.
  Row in `doc/ai/migrations.md`.
* Changed: the start of an unchanged database no longer writes: the row-flag probes run before the maintenance, and `clearExpired` runs only
  for tables whose probe found a row with an expiry; the maintenance transaction is not opened when nothing needs it (a reopen of five
  tables was 17 writes, now 0; the hygiene of other tables is unchanged).
  The expiry and trash flags of all tables are read with one query (`SELECT EXISTS(...) AS p0, ...`, up to 50 probes each) instead of one per
  probe: a reopen of five tables is 9 statements instead of 14; a failing combined query falls back to the single probes.
* Tests: `engine_audit2`, `engine_audit_fixes` and `engine_dev34_audit_fixes` are groups of `engine_fixes_test.dart`, `mapping_audit_fixes` a group of
  `mapping_edges_test.dart` (same tests, fewer files).
* Sync: the attempts of a state push are recorded with one UPDATE per chunk of records instead of one per record (same result per record, tested
  for every chunk size); on a Samsung a push of 1 000 rows is about 35% faster, of 10 000 rows about 16%.
* Fix: a long `saveAll` gave the event loop no turn in three places: the match-key loop, the handling of the existing-keys lookup, and
  the hand-back of keys to the models (`_injectKeys`, now async). These loops pause after 3 frame budgets (12 ms), not 4: one pause costs about
  1 ms (measured: 0.3 to 1 s of pauses in a 100 000-row save), but fewer pauses keep the total time near that of an unpaused save. Samsung,
  100 000 rows, separate runs of the same probe with the pauses off / on: S 5.7 s, worst gap 1 500 ms to 5.9 s, 30 ms; M 8.0 s, 1 650 ms to 8.7 to 9.2 s, 64 to 77 ms.
* New: `FluentDbColumn.backfill` (also on the `text` / `integer` / `real` / `boolean` factories): the value old rows get when a
  column is `NOT NULL` without a default; the schema sync rebuilds the table with `NOT NULL` and fills them instead of
  keeping the column nullable (`columnKeptNullable`).
* Fix: the trash purge that follows a start (`init` and a database opened at run time) skips a soft-delete table whose start probe found no trashed
  rows; it was a BEGIN, a DELETE that found nothing and a COMMIT at every start. The timer and `purgeTrash()` still purge everything (another executor may
  have trashed rows).
* Fix: `moveAccount` read a source table that fits one page (under 500 rows) three times (check, plan, copy); the copy now reuses the page of the plan,
  read inside the move transaction (the source is blocked by then). Bigger tables are read page by page in all three passes as before.
* Fix: the slices of a long `saveAll` batch also close by the bytes of their arguments (256 KB), not only by the time spent building them: handing
  wide rows to sqflite is the long block, not building the operations (Samsung: 10 000 rows of 46 columns went from 44 gaps over 50 ms and a
  196 ms worst gap to 5 and 91 ms, and from 6.3 to 5.1 s; narrow rows are unchanged). A slice that takes over three budgets to send halves the limit.
* Fix: a composite-key lookup nested its parentheses per key and failed with "parser stack overflow" on Android's SQLite at a few hundred keys (upsert key lookup, relation writer, account move); it is one flat clause.
* New: `FluentStatementCounter` (`diagnostics.dart`, also exported by `fluent_sqflite_test`): counts the SQL statements of the
  library's connections (N+1 guards) with public sqflite types only; the benchmark no longer imports `sqflite_common/src`.
* Fix: a start that needed a schema sync read `sqlite_master`, `__fluent_schema` and `__fluent_fts` for the fast-start check and again for
  the foreign-key probe; one read (`readFluentSchemaState`) now serves both (the re-check under the lock stays a read of its own: it guards
  against another executor that synced while this one waited).
* Fix: the relation writer prepared the rows of all owners of a save in one block (86 ms for 5 500 rows on a phone); it now gives the
  event loop a turn after every `frameBudget`, from `sliceAfterRows` owners (like the plain save and the mapping of a read).
* Fix: the state-route push wrote its outbox bookkeeping one statement per row and kind (insert, attempt, `sent`): the missing records are now
  one multi-row `INSERT OR IGNORE` per chunk and `sent` / `failed` one `UPDATE ... IN (...)` per chunk (a push of 1 000 rows: 4 020 statements,
  now about 2 020; order, idempotency, retries and at-least-once unchanged).
* Fix: the first open read `sqlite_version()` twice and created and read `__fluent_fts` once per table; both once now (115 statements for five
  tables at the first open, 106).
* Fix: saving many owners with owned lists (`many` relation) was quadratic: the stale-children check copied the set of rows the save
  inserted for every owner (8 000 articles with 3 comments: 2.6 s, now 0.37 s; 32 000: 1.5 s).
* Fix: an upsert of 32 or more keyed rows (`saveAll` with keys, a sync pull) looks the existing keys up first and sends an `UPDATE` only
  for those: a new row cost an `UPDATE` that touched nothing, then its `INSERT` (a pull of 1 000 new rows: 2 012 statements, now 1 014).
* Fix: a long `saveAll` (and a sync pull) blocked the UI isolate while it prepared and sent its rows (840 ms for 100 000 rows on a
  phone); both now run in slices of `frameBudget` like the mapping of a read (`sliceAfterRows`).
* Fix: the sync engine waited an idle back-off for a retry that fell due while it planned the next wake-up (up to 5 s late).
* Fix: a write of a `FluentSyncable` table sent two `CREATE TABLE IF NOT EXISTS` statements (tombstone and sync-state tables) inside every
  write transaction; they are looked for once per database now (a save is BEGIN, the row, the tombstone count, COMMIT).
  Statement counts of the hot paths are pinned in `test/utils/statements_per_call_test.dart`.
* New: `bigValueBytes` (`FluentConfig`, `FluentDbConfig`, `FluentTableConfig`; table over database over global): the size from
  which text / blob values are read in chunks at once, without the failing whole-row attempt (Android `rowTooBig`).
  Default `null`: unchanged. `FluentDb.configure` changes it while the app runs. The write-time size check
  (`largeValue`) is now O(columns) for rows that cannot reach 1 MB.
* New: `pageKeysHeld` warning (a paged `watchRemote` with `mirror` / `replace` holds over 50 000 keys).
* A relation that changes its storage moves its data for composite keys too; `moveAccount` drops event entries of routes
  the target account lacks; `accountStatus` of a closed account is cached by its file.
* Android: a whole-row read that hits the 2 MB `CursorWindow` (`rowTooBig`) re-reads the row in chunks; `largeValue` also
  warns when the values of one row add up to over 1 MB.
* Android: a `rawSql` migration step with `SELECT` / `VALUES` runs through `rawQuery`.
* A read connection that answers "no such table" for a table the main connection knows: the read is repeated there.
* `purgeArchivedColumns` inside a transaction runs after the commit instead of being skipped.

## 2.0.0-dev.7 (pre-release for testing)

* **Breaking:** the public API is split. `fluent_sqflite.dart` keeps models, providers, `FluentDb`, reads / writes,
  relations and exceptions; the rest is in `accounts.dart`, `sync.dart`, `schema.dart` and `diagnostics.dart`.
* **Breaking:** `SQLiteJournalMode` / `SQLiteSynchronous` / `SQLiteCacheSize` are `FluentJournalMode` /
  `FluentSynchronous` / `FluentCacheSize`, the types of `FluentDbConfig`.
* **Breaking:** no longer exported: `FluentValueKind`, `FluentUpdateOperation`,
  `FluentRedactedError` (see `doc/ai/migrations.md`).
* New: typed columns (`FluentColumn`, `FluentTextColumn`, `FluentOrder`); filters `not`, `allOf`, `anyOf`,
  `compareColumns`, `jsonPath`, `ignoreCase:` (new hint `asciiCaseOnly`); `findOne(where)`.
* New: `FluentProvider.table` (no subclass); `FluentDb.providerOf<T>(table:)`; `FluentGroup` without `dbKey`
  (`fluent.db`).
* New: `FluentDb.syncWithServer(cancel:)`, `coalesce:` on `FluentDb.watch` / `watchById` / `watchSyncStatus` /
  `watchValue`, `FluentDb.watchRemote(fetchPage:)` with `fetch:` optional, `includeExpired:` / `policy:` on the model
  `refresh` / `findParents` / `findRelated`; `findPage` accepts a direction inside `orderBy`.
* Deprecated: `MigrationPlanCallback` (now `FluentMigrationPlanCallback`).
* Deprecated: `FluentProvider.fromCacheJson` (now `fromJson`) and `isolateFactory` (now `isolateFromJson`); old
  overrides keep working.
* Accounts: without `accountRoutes` a retired account is deleted once nothing is left unsent.

## 2.0.0-dev.6 (pre-release for testing)

* New: accounts, several signed-in users in one app, each with its own database files (guide: `doc/accounts.md`,
  skill: `fluent-sqflite-accounts`):
  * `FluentGroup.account(name:, providers: [Ctor.new])` declares per-user tables once; shared groups stay as they are.
    Files are named by a hash of the id; ids never reach logs.
  * `FluentDb.signIn` / `switchTo` / `signOut` / `removeAccount` / `accounts()`, `FluentDb.account`,
    `accountChanges`; `FluentAccountsConfig` (`startAccount`, `drainFor`, `maxOpen`, `closeIdleAfter`) on `init`.
  * `account:` on every call and `FluentDb.of(id)` (`FluentAccountDb`) to work in another account without switching;
    `watch` follows the active account (empty on sign-out), `watch(account:)` is pinned.
  * Sign-out with unsent changes retires the account: it keeps sending (push only), then is deleted
    (`FluentSyncSetup.onDrained`, `FluentDrainReport`); `FluentAfterSignOut.drop` per route; deletions survive a crash.
  * `FluentDb.moveAccount` (guest → user, `FluentMoveConflicts`, `FluentMoveReport`): every account group is checked
    before the first write, the source is read in pages, a UNIQUE clash on another column is settled like a conflict,
    and a move interrupted between groups keeps the source blocked until the next call or start finishes it (new issue
    `moveUnfinished` for a move with rules).
  * `signIn(id, fresh: true)` of a signed-out account that still sends its changes starts empty; the old database
    keeps sending on its own and is deleted when done.
  * `FluentDb.accountStatus` / `accountStatusChanges` (`FluentAccountStatus`: queued, pending, sending, failed, sent,
    dead, last sync) for badges per user.
  * Sync: `FluentSyncSetup.accountRoutes`; `account` on `FluentOutboxEntry`, `FluentSyncBatch`, `FluentPullRequest` and
    `FluentSyncError` (`null` outside account databases). `FluentDb.runSync` syncs the shared routes, then every known
    account in turn (last active, retired, others) within the budget; a start leaves files a worker is syncing.
  * New error codes `noActiveAccount`, `unknownAccount`, `accountBusy`, `accountRemoved`, `accountClosed`; new issue `accountsOverLimit`.
* Accounts, before release:
  * `deleteDatabases()` without `dbKey` also deletes every account, the registry and their secrets (not
    `FluentSecrets.main`); `restart` reopens the shared databases, the active and the sending accounts only.
  * A retired account is read-only (`accountClosed`); one without routes is deleted at once; a background worker uses
    the app's `drainFor`, and what it sent is in `FluentDrainReport.sent`.
  * `accountStatus` counts closed accounts from their files and no longer counts the library's own tasks as `queued`.
  * `planMigrations` includes account files; `FluentDb.trash(account:)` / restore / deleteForever open a closed
    account; a watch on a held provider of an account follows its database after a close and reopen.
  * `runSync` in the app's isolate keeps the databases open (skipped `appActive` while auto sync runs); a start in the
    background opens no read pools; a memory warning keeps the small cache of inactive accounts.
  * A shared group named `fluent_system` is refused. Tests: `test/accounts/account_fixes_test.dart`.
* Fix: an account database being opened could be taken for an idle open account by the account pool and stay open
  over `maxOpen` for a minute (the flaky "five accounts with maxOpen 2" scenario). Test:
  `test/accounts/account_pool_test.dart`.
* Fix: `FluentAutoSync.backgroundRuns` read worker runs only from the first database; runs stored in other databases
  (with accounts: every account's) are now read too, also when the database opens later. Test:
  `test/accounts/account_worker_test.dart` "worker reports in the app".
* Fix (iOS, Android): a column the table lost while the model still declares it (dropped outside the library, an
  older file) was read as a string by the `DQS=3` SQLite of phones, so filters on it matched nothing without an error.
  The column-name check now uses the table's real columns and fails such a call with `no such column` and a hint.
* Fix (iOS): an empty `EXPLAIN QUERY PLAN` result is treated as "plan not available", so the missing-index hint falls
  back to the unindexed filtered columns, as on an error.
* iOS keeps `-wal` / `-shm` after `FluentDb.close()`: investigated, every connection is closed; this is the platform's
  SQLite and is listed under "Known limits".
* Tests: the device suite no longer fails on desktop-only tests: tests of the desktop read path and of repository
  files (`lib/`, `doc/ai/`, goldens, fixtures) are skipped on phones; FTS4 and the iOS NUL limit have per-platform
  expectations; four tests that depended on state left by other files in the same process reset it; relation query
  counts measure the first read's one-time statements separately; the fault helper follows cursor pages; the
  background worker test detects the iOS simulator by its paths. On Android: the damaged-file, busy and G20 lock tests
  use the platform's sqflite as the app does, full-text tests expect FTS4 where the device has no FTS5, and a
  migration test no longer runs a `SELECT` through `rawSql` (Android refuses it; listed under "Known limits").

## 2.0.0-dev.5.2 (pre-release for testing)

* Fix: `FluentSyncProgress.inFlight` could show more calls than the route's `concurrency` on a slow device (a call
  left it only when its outcome was stored); an answered call now leaves it at once.
* Tests: the stress tests run on a device too (`stress_test.dart` of `tool/device_suite.py`,
  `--dart-define=FLUENT_STRESS=<n>`); phone vs desktop numbers in `doc/device_performance_android.md`.
* Fix (Android): one read of a very large result (about 100 MB) crashed the app with an `OutOfMemoryError` inside
  sqflite (it sends a whole result as one platform message). On Android and iOS reads that may return many rows now
  go through a cursor in pages of about 4 MB, sized from the table's rows; small reads stay one message and the
  desktop is unchanged.
* Fixes from the code review of dev.5 (each with tests, `FIXED_ISSUES.md` "Review of dev.5"):
  * the check of column names (`DQS=3` phones) treats names case-insensitively, as SQLite does, and reads the schema
    once per connection and schema version instead of on every new filter;
  * `init` on a relative database path checks the damaged-file header in the databases directory (it looked in the
    working directory and missed the file);
  * the `no such column` error of a column whose name has a space names the whole column;
  * a saved text is measured in UTF-8 only near the `largeValue` limit;
  * a sync run reports progress once per stored batch of answers, not once per answer.

* Fixes from the audit of dev.3 / dev.4 (25 items, each with tests, `FIXED_ISSUES.md` "Audit of dev.3 / dev.4"):
  * sync: a failure in a round no longer leaves calls in flight unstored; `coalesce` keeps insert / delete right;
    owned children removed by the cascade get `delete` entries; one bad entry no longer kills a whole
    `FluentSend.batch` (retried one per call); `after:` of routes is checked at start; a throwing `toString` of an
    error no longer hangs a run; a worker renews its claim during long calls;
  * new `FluentSyncRunReport.retryLater`; `FluentBackgroundSync.runTask` fails a task (WorkManager retries) only when a
    later try may help, not for 401 / 403 / refused data;
  * `databaseCorrupt` / `databaseBusy` are recognized by SQLite's result code, never by statement text or an app's
    error; `SQLITE_LOCKED` is no longer retried as busy;
  * soft-delete / expiry rows written by another connection (worker) are seen; counts of time-dependent filters are
    not cached; committed-only reads never join regular reads;
  * test helpers: `FluentTestDb.issues` holds only its database's issues; `close()` resets only its own clock.

## 2.0.0-dev.5.1 (pre-release for testing)

Fixes from the first run of the library's suite on an Android phone (Samsung S22 Ultra, Android 16, SQLite 3.44.5).

* Fix (found on an Android phone): `FluentDb.clear` emptied Android's own `android_metadata` table (the locale of the
  file); it now leaves it alone.
* Fix (Android): a damaged database file was deleted by Android's default error handler when sqflite opened it, and
  the app started on an empty database. `init` and `planMigrations` now check the SQLite header before opening: such a
  file fails with `databaseCorrupt` and is left untouched (`resetOnSchemaError: true` still recreates it).
* New error code `rowTooBig`: a row does not fit into Android's 2 MB `CursorWindow` and cannot be read there (it was
  `sqlError` with a misleading hint).
* New issue kind `largeValue` (warning): a saved value is over 1 MB, which Android may not be able to read back.
* Tests on a device: `python tool/device_suite.py` wraps the library's tests into `example/integration_test/core/`;
  run them with `--dart-define=FLUENT_TEST_PLATFORM=true` (platform sqflite and SQLite, see `doc/testing.md`). Report of
  the first run: `doc/device_report_android.md`.

## 2.0.0-dev.5 (pre-release for testing)

* New error codes for the secrets store of `fluent_sqflite_background`: `secretsKeyLost` (the key is gone: sign in
  again) and `secretsUnavailable` (the key cannot be reached for now: a later call tries again).
* New issue kinds for the secrets store: `secretsNoKey`, `secretsUnavailable`, `secretsTooLarge` (warnings),
  `secretsKeyLost` (error), `secretsRepaired`, `secretsLostPurged` (autoFix).
* `FluentSendResult.fromStatus(statusCode, retryAfter:)`: the result of an HTTP status of your own client (dio, http),
  decided as `FluentSend.http` does (2xx sent; 408 / 429 / 5xx tried again; 401 / 403 throw so the route pauses;
  other 4xx rejected).
* Fix: an app sync run frozen longer than `leaseFor` (a worker took the claim meanwhile) went on sending after it woke;
  it now checks its claim again between calls when the claim is older than `leaseRenewEvery` (found by the isolates
  fuzz test).
* Fix (iOS / Android): a misspelt column was no error on the system SQLite of the phone (built with `DQS=3`: a
  double-quoted name that is no column is read as a string). `FluentFilter.eq('no_such_column', 1)` matched nothing,
  `updateWhere` changed 0 rows and `orderBy: '"nope"'` sorted by a constant. The provider now checks such names when
  the task runs and fails with the same `FluentQueryException` ("no such column") as on desktop; an automatic index or
  an app index replayed after a rebuild that came out on a string is dropped and reported.
* Fix (iOS): a nested call whose savepoint rollback failed lost the whole outer transaction (sqflite takes any
  statement starting with `ROLLBACK` for the end of the transaction). Savepoint rollbacks are now sent so they are
  never read that way.
* Fix (iOS): table and column names in SQL error messages no longer carry the quote of the iOS plugin's error text.

## 2.0.0-dev.4 (pre-release for testing)

### Sync engine 2 (phase 1: bookkeeping)

* Every synced row knows since when its oldest unsent change waits (`sync_changed_at`, new column kept by the
  library in the same statement that raises `sync_version`: no extra statement per write; `syncChangedAtColumn`
  renames it).
* Every push leaves a record per row and deletion in `__fluent_outbox`: attempts, status (`sending`, `sent`,
  `failed`, `pending` after a cancel), last error (redacted), when it was sent and how long it waited. Written by
  syncs only; `clearTable` and `FluentDb.clear` drop them. Foundation of auto sync and background workers.

### Sync engine 2 (phases 2–6: auto sync and background workers)

* `FluentDb.autoSync(setup)` syncs on its own: after local writes (per-route `FluentWindow`), when the server can be
  reached again, on resume, every `pullEvery`, on `syncNow()`, and at once when the app goes to the background.
  `FluentSyncSetup` (a top-level function shared by the app and workers) lists the groups and `FluentRoute`s.
* `FluentRoute.state` mirrors a `FluentSyncable` table; `FluentRoute.event` sends changes as events: an entry per change
  `when(old, now)` accepts, written in the change's transaction, with the row as it was; several routes per table,
  `after:` dependencies, `coalesce`, `FluentSend.one` / `FluentSend.batch`, `FluentSendResult.sent / retryLater /
  rejected`, `maxAttempts`.
* Error classes: network / 5xx / 408 / 429 back off (jitter) entry by entry; three in a row stop their route, no answer
  at all ends the run (offline status; such tries do not count for `maxAttempts`); 401 / 403 pause the route until
  `syncNow()`; other 4xx make entries `dead` (`retry`, `retryFailed`, `discard`).
* Runs that can move nothing (not ready, the file held by a worker, entries held by a refused one, rows the server
  refuses) are tried again after 5 s, longer each time, up to 5 min; a new change, `syncNow()`, resume or coming back
  online runs at once.
* Idempotency keys: `FluentOutboxEntry.key`, `FluentSyncBatch.idempotencyKey(model)`, `deletedIdempotencyKeys` (stable
  across tries and isolates; delivery is at least once).
* `FluentReachability.host` (TCP), `.check` (the app's own call), `.stream` (the app's plugin); no plugin dependency.
* Observability: `FluentAutoSync.status` (`FluentAutoSyncStatus`), `stats()` (`FluentSyncStats` per route), `entries()` /
  `watchEntries()` (`FluentOutboxEntry`), `backgroundRuns()` (`FluentSyncRunReport`); retention `keepSent`, `keepDead`,
  `keepRuns`.
* `FluentDb.runSync(setup, budget:)` for background workers (any isolate): nothing deletes (start-up clean-up, purges,
  timers off; server deletions are applied by the app), a claim to sync shared through the database (renewed every 2
  min for 5 min while auto sync runs in the foreground) so app and worker never sync at once, leases on entries being
  sent (a killed worker's entry is sent again with the same key), reports of runs that did something.
* The schema sync takes the write lock first and checks again under it: two isolates starting at once migrate once.
* Two connections opening one new file at once no longer fail with "database is locked" (`PRAGMA journal_mode`).
* A worker renews its claim between calls (a run longer than `leaseFor` kept sending after its claim ran out).
* A background run only syncs: no schema sync or migration (a file the app has not migrated is skipped:
  `FluentSyncSkip.schemaOutdated`), no telemetry, hints, tuner, read pool, clean-up, `PRAGMA optimize`, never a
  recreated file.
* An app started again after being killed syncs at once (it no longer waited up to 5 min for its old run's claim).
* `FluentSend.ok` / `okBatch` for servers that answer "200"; `onError` (`FluentSyncError`: the original error, stack,
  route, runner, entries), `onSyncStarted` / `onSyncFinished` (`FluentSyncRunReport.waiting`, `duration`),
  `logEntries`. A failed call of a worker logs a hint that background callbacks run without the app's objects.
* `FluentSend.http` + `FluentHttpResponse` (success codes, `Retry-After`, `ensureSuccess`); `FluentAutoSync.reset`
  for sign-out (`keepPending`); status counts `waiting` / `failed` / `dead`; `keepAttempts` + `attempts(entry)`
  (`FluentSyncAttempt`).
* Parallel sending: `concurrency` per event route, `maxConcurrency` per setup (rows stay in order, `after` holds,
  answers stored as they arrive; a crash mid-flight leaves leased entries sent again with the same keys).
  `FluentAutoSync.progress` (`FluentSyncProgress`): live progress of a run, made only while listened to.
* Faster sending of big queues: the waiting entries are taken in queue order through a partial index, and the
  answers that arrive together are stored in one transaction (x10 stress: 44.6 s → 12.5 s for 15 600 entries).
* A write no longer fails when another connection (a background worker) holds the lock longer than `busy_timeout`:
  it is tried up to 4 times while a signal makes the worker yield; a lock that never goes away is the transient
  `databaseBusy`. A worker meeting the lock stops quietly (`skipped: appActive`).
* A big `syncWithServer` push is linear and 40 times faster at 40 000 rows (73 s → 1.7 s): the push records used their
  index only with the kind written into the statement; each batch goes on after the last key of the one before.
* A route with `after` waits until the routes it names have sent what they could, instead of looking its held
  entries over after each of their calls (stress: 47 s → see the report).
* Partial indexes of the outbox per state: the start of a run, the status and taking entries no longer grow with the
  queue.
* Tests of parallel sending under chaos: a crash fuzz (random parallel scenarios killed at random statements), the
  isolates fuzz with concurrency, budgets ending mid-flight and kills at random calls, and a sync stress test.
* New package `fluent_sqflite_background`: background sync on `workmanager` (WorkManager / BGTaskScheduler),
  `FluentBackgroundBudget` per platform.
* New fuzz tests of the engine: one isolate against a reference model, and the app with background workers in real
  isolates (never two executors sending at once, nothing lost, order per row).

### Security

* Raw SQL is checked for values written into its text (SQL injection): `sqlValues` (hint) when the same raw SQL runs
  with changing text values (free text, or many name-like values; constants and enum names stay quiet), with the SQL
  rewritten with `?`; `sqlInjection` (warning, every build) for SQL that looks like an injection (`OR 'a' = 'a'`, a
  comment swallowing a quote, a second statement in a filter). Both only observe; mute them with
  `setupLogging(mute: {'sqlValues:*'})`. New guide: `doc/security.md`.

### 🐛 Fixed

* Auto sync no longer runs again and again without a pause when a run can move nothing (see above): it waits 5 s,
  longer each time, up to 5 min.
* Entries a killed sync left leased are sent again by themselves once their lease ends (they waited for some other
  reason to start a run).
* Watchers get an empty list after `FluentDb.deleteDatabases` and go on in the reopened database (they got an error
  and could keep showing the deleted rows).
* Writes no longer slow down as the sync queue grows: auto sync counted the whole queue after every change to a synced
  table. It now looks again only when a change can make a route due sooner (`maxItems`, or a window that may end
  before the armed wake-up). At `FLUENT_STRESS=1000` (2 million waiting rows) writes stay at 13–14 µs a row instead of
  slowing to 228.
* A sync no longer reads every row of a syncable table to find what waits: the new partial index
  `idx_<table>_unsynced` holds only the waiting rows (created at the next start). Counting, the window and the push
  batches cost what waits, not the size of the table (a worker run at x1000 counted 2 million rows, 130 ms, several
  times per run).
* Sync writes no longer run the nine `CREATE ... IF NOT EXISTS` statements of the outbox in every transaction: the
  outbox is looked for once per database (it was half of the statements of a worker).

### Tests

* Two rounds of mutation testing over the whole library and the packages `fluent_sqflite_test` and
  `fluent_sqflite_background` (11 475 small injected bugs): the tests notice 79 % of the ones they reach (70 % before);
  every test was checked to notice at least one bug or to guard what mutations cannot express. 65 new
  `*_mutation_test.dart` files keep only tests that notice a bug no other test notices.
* The sync stress test has no cap any more: `FLUENT_STRESS=1000` is 2 million entries and 2 million rows (peak memory
  253 MB); `tool/mirror_test.sh` gives stress runs more time per scale step.
* `tool/fuzz_parallel.sh` starts the slices a few seconds apart and starts a slice again when Flutter itself failed to
  start (several Flutter starts at once on Windows).

## 2.0.0-dev.3 (pre-release for testing)

No renames or removals; every call of 2.0.0-dev.2 still compiles. An app on dev.2 may notice these behaviour changes
(listed in `doc/ai/migrations.md`, "Behaviour changes"):

* `FluentFilter.ids` / `inList` / `notInList` take any number of values (dev.2 refused more than 900 keys in `ids`);
  adjacent deletes / updates share one transaction (each call in its own SAVEPOINT).
* A `dbKey` that is not open fails with `databaseNotOpen`, a damaged file fails `init` with `databaseCorrupt` (see
  "Error codes").
* An empty relation list on a model the app built (no read behind it) no longer removes the stored children / links
  (`relationListKept`).
* Sync reads wait for a running transaction to commit instead of being let into it (`databaseBusy` after
  `committedReadTimeout`).
* Guarantees round: a wait cycle between databases fails with `deadlock`; the `failed` event of `watchRemote` carries a
  `FluentSyncException`; non-numeric text for a numeric column is refused; `fromCacheJson` no longer receives
  `expiry_date` / `sync_version` / `synced_version`; exceptions of app code inside a write arrive as
  `FluentArgumentException`.

### Error codes

* New `FluentErrorCode.databaseNotOpen`: a call that names a database (`dbKey`) that is not open (`find` / `save` / `providerOf` with `dbKey:`, `clear`, `deleteDatabases`, `transaction(dbKey:)`, extensions with `dbKey:`; `cleanOrphans`, `schemaReport` and `purgeArchivedColumns`, which skipped it silently) fails with it instead of `providerNotFound`, `databaseNotFound` or a `FluentArgumentException`. `databaseNotFound` now means only a missing read-only file; `providerNotFound` a model / table without a provider.
* New `FluentErrorCode.databaseCorrupt`: SQLite reporting a damaged / non-database file (`SQLITE_NOTADB`, `SQLITE_CORRUPT`) fails `init` (was `invalidConfiguration`) and later statements (`FluentQueryException`) with it; the hint says restore a backup or use `resetOnSchemaError: true`; the file is never deleted implicitly.
* New issue kind `clearRetried` (warning): `FluentDb.clear` publishes it when a table's delete failed once (not a restricting foreign key) and a later pass emptied it, so an absorbed I/O error is no longer silent.
* Migration table rows in `doc/ai/migrations.md` for both codes.
* New `FluentErrorCode.databaseBusy` (`FluentEngineException`, transient): a sync read waited longer than the new
  `FluentConfig.committedReadTimeout` (default 30 s) for a transaction on its database and was not run (see "Sync").

### ⚡ Performance and limits (stress tests)

* Long value lists work in every public call: `FluentFilter.ids` / `inList` / `notInList` with more than 900 values go
  into a temporary table of the connection (read-only pool connections and transactions included), so no statement
  binds more than 900 arguments on any SQLite version. `deleteWhere(FluentFilter.ids(10000 keys))` used to throw.
* The scheduler no longer scans every waiting read for each read it starts: a burst of thousands of reads that cannot
  be merged took quadratic time (8000 distinct reads: 9.8 s, now 1.8 s). The queue keeps reads by (priority, weight)
  class; the order is unchanged.
* Adjacent writes that cannot be merged into one statement (deletes, updates, saves of other tables of the database)
  run in one transaction of up to 64 calls, each in its own SAVEPOINT: a loop of `deleteById` no longer commits once
  per call. A failing call fails alone; when the transaction itself fails, the calls run again one by one.
* Reads of a table whose rows have no expiry skip `expiry IS NULL OR expiry > now` (no index serves it: a `count()`
  read every row). The table is checked at start (one probe of the partial expiry index); a save with `timeToLive`
  and raw `execute` bring the check back.
* Saving owned lists and many-to-many lists read the stored children / links once per owner (N+1): now once per
  chunk of owners, and the links of all owners are inserted in one batch (2000 article graphs: 4000 reads and 2080
  batches before, 20 reads and 90 batches now; 2.4 times faster).
* Saves on a soft-delete table skip the trash lookup while the trash is empty (checked at start by the partial trash
  index; every soft delete and raw `execute` bring it back): one statement less per save.
* Batch writes build each `UPDATE` / `INSERT` once per row shape instead of once per row; rows become models with one
  copy instead of up to three (bulk insert about 1.5 times faster).
* Calls inside a transaction (`FluentDb.transaction`, write groups) send their `SAVEPOINT` with their first statement
  and their `RELEASE` with the next statement of the transaction (the commit releases the last one): two round trips
  to SQLite less per call. A failing call is still rolled back to its savepoint at once (a statement of its own).
* `findPage` seeks to the cursor in the index of its `orderBy` column (`c >= v AND (...)`): the cursor condition alone
  made SQLite scan the index from the first row on every page, so walking a big table was quadratic (1 000 000 rows:
  25 ms per page at the end, now about 2 ms for every page).
* Expensive counts (2 ms or more on average) read again before anything changed are answered from the engine's
  cache: one `PRAGMA data_version` instead of a scan (a `count()` of 300 000 rows). Every queued write empties the
  cache; a commit of another connection on the same file (another isolate or process) changes `data_version`, so a
  count is never served stale; counts inside a transaction or with an expiry condition are never kept.
* The transaction watchdog starts one timer per transaction (periodic checks only for the ones still open after
  `transactionWatchdog`); key and relation name sets are built once per schema instead of once per row.
* Debug builds: the usage-hint counters were pruned on every call once they held 2000 keys (reads of distinct keys:
  ~40 µs per call); now at most once per second.
* New stress tests (`test/stress`, scaled by `FLUENT_STRESS`): big tables of wide rows, deep relation graphs, 200
  tables in 10 databases under concurrent callers.

### 🐛 Fixed

* `pauseQueue()` no longer waits for a transaction whose read on the paused database was answered by an identical
  queued read (it hung until `pauseWatchdog`).
* `trashPurgeInterval` and `optimizeInterval` are at least 1 s (`FluentConfig.minMaintenanceInterval`); a shorter one
  is raised to it with a `configFallback` warning (it kept the library busy all the time).
* A local `DateTime` saved as ISO text in the hour repeated when the clocks go back reads back one hour earlier (ISO
  text without an offset names two instants there); this is now reported as `precisionLost`.
* The transaction watchdog lets waiting reads into a transaction only when it has made no database call for
  `transactionWatchdog` (it waits for something outside it). A slow transaction that keeps working no longer shows
  its uncommitted changes to reads called after it.
* `db.clock.advance` inside a transaction no longer runs the trash purge inside that transaction (`no such
  savepoint` errors in tests).
* G3 for rebuilt models: a read remembers, by list instance, what it put into each relation list, so a model rebuilt
  from a read (`copyWith`, or a new instance given the same list) removes only what the read showed (nothing for a
  list the read did not load). An **empty** list on a model the app built (no read behind it or its list, e.g. a
  `const []` default) no longer removes the stored children / links: they are kept and reported (new issue kind
  `relationListKept`, warning); clear on purpose with `relationSync: FluentRelationSyncMode.replace`, `detach` or
  `delete`. Non-empty lists of built models still replace the owned set.

### 🛡️ Guarantees round

The 31 guarantees of the library are now tested (random sequences against a reference model, injected failures, crash
copies, chaos runs, upgrade fixtures) and written down in [`doc/guarantees.md`](doc/guarantees.md). The tests found
these bugs; all are fixed. Where an app must act, `doc/ai/migrations.md` ("Behaviour changes") says so.

**Engine and transactions**

* Unawaited calls inside one `FluentDb.transaction` run in call order (a call chain per transaction).
* A call that would close a wait cycle between databases (a transaction on A waits for B while B's waits for A) fails
  with the new `FluentErrorCode.deadlock` (`FluentEngineException`) instead of hanging; the other side completes.
* SQL errors of `BEGIN`, `COMMIT`, `RELEASE`, `cleanOrphans` and `purgeArchivedColumns` are typed
  (`FluentQueryException`); a failed nested `RELEASE` rolls the savepoint back.
* `save(new)` then `delete(new)` called without awaiting deletes the row. Merged saves insert rows in call order
  (`saveAll([id 6, new])` gives the new row 7). `updateAll` returns the number of distinct rows it updated.
* Exceptions thrown by app code inside a write (e.g. `buildJson`) reach the caller as `FluentArgumentException` with the
  original as `cause`.

**Relations**

* A child added to a list is no longer removed by another loaded view over the same column (`FluentLoad.all`).

**Sync**

* Three lost-deletion cases: delete, save, delete before a push; a push whose answer was lost; a local change kept
  over a server row and then deleted. A push commits a "sent" marker (`synced_version` -1) before `onPush`.
* `keepServer` restores a trashed unpushed row; a server row sent again after a pushed delete comes back from the
  trash; `merge` skips trashed rows; a page answered after a cancel is not stored.
* Sync result errors are `FluentSyncException` (the original is the `cause`). The `failed` event of `watchRemote`
  carries a `FluentSyncException`: code that matched `TimeoutException` (or another fetch error) on `event.error` reads
  `event.error.cause` now.
* A sync never reads uncommitted data: the transaction watchdog no longer lets its bookkeeping reads (what to push,
  local rows to merge, the last pull / fetch time) into a running transaction. Before, a push could send a change
  that was rolled back afterwards, and the committed row then counted as synced (the server kept the rolled-back
  value). Such a read waits for the commit, also past `transactionWatchdog` (a 5 s import with a background sync just
  delays the sync); after `FluentConfig.committedReadTimeout` (30 s) it is refused with the transient
  `FluentErrorCode.databaseBusy` (nothing is lost; `retries` run the sync later), so a transaction that awaits a sync
  started outside it never hangs.

**Schema**

* `oldName` onto a name a live column holds is applied: the old holder is archived (`columnArchived`, "replaced
  by ...") and the rename runs. A swap (`a` from `b`, `b` from `a`) exchanges the values once.
* A `foreign_key_check` failure after the schema `COMMIT` no longer fails the start.
* Rows a new `CHECK` / `UNIQUE` rejects: their children stay in place and are reported as `danglingReferences` (naming
  the quarantine table) until the parent row is moved back.

**Values and input**

* Non-numeric text, or an integer beyond int64, into an `INTEGER` / `REAL` column is refused (`FluentArgumentException`,
  `unsupportedValue`); numeric text still converts. Value-kind and converter columns are judged by their own type.
  A `String` with a lone UTF-16 surrogate is refused.
* `missingColumns` may override a `buildJson` field (a converter) without a warning.
* `fromCacheJson` no longer receives `expiry_date`, `sync_version`, `synced_version`; `findMaps()` without `columns`
  drops them too.

**Settings, logging and hints**

* Negative or huge `trashRetention` / `archiveRetention`, negative `historyLimit` / `busyTimeout` and an out-of-range
  `readConnections` fall back with `configFallback`. Duplicate column names warn (`schemaFallback`); an empty table
  name is refused.
* Every issue has a fix. Title, details and fix of issues delivered through `onIssue` / `report()` are redacted unless
  `showSqlArguments`. `FluentDb.clear` failures are logged with an I/O-specific hint.

**Known limits** (`KNOWN_BUGS.md`): `-0.0` is stored as `0.0`; a soft-delete stamp is `max(now, last + 1)`; the FTS4
path is untested.

### Documentation

* New guide page [`doc/guarantees.md`](doc/guarantees.md): the 31 guarantees, how each is tested, their limits.
## 2.0.0-dev.2 (pre-release for testing)

No renames or removals; every call of 2.0.0-dev.1 still compiles. An app on dev.1 may notice these behaviour changes
(listed in `doc/ai/migrations.md`, "Behaviour changes"):

* `FluentDb.init(groups)` / `planMigrations(groups)` without `config:` keep the settings in use (last `configure` /
  `init(config:)`) instead of resetting to the defaults.
* `deletedAt` of a model changes after the commit for `delete` and `restore` (like `save`).
* Expired rows: `updateById` / `updateWhere` / `update` / `updateAll` / `patch` skip them (new `includeExpired:` on the
  first two); `insertOnly` writes a new row over one, `upsert` renews it.
* A save removes fewer relation children / links (see "Relations" below).
* Soft-delete stamps and ISO-8601 dates stored in an older form are rewritten once at start (`storedFormatAdopted`).
* `fluent_sqflite_test` resets logging after every test; tests that move `db.clock`: see the timer note below.

### 🐛 Fixed

* `findPage`: a cursor that does not fit the table (a missing key column, a value SQLite cannot store, text for a
  numeric column) fails at once with a `FluentArgumentException` and a hint instead of later in SQL.
* Damaged type metadata (`_fs_metadata`) no longer loses the UTC flag of a `DateTime` when the tag is still readable
  or other rows of the table show it.
* The scheduler weighs a `find` without any filter or limit like any other unbounded find (it looked cheaper than a
  filtered one).
* The trash purge and `PRAGMA optimize` timers follow the library clock: `db.clock.advance` in `fluent_sqflite_test`
  runs them without waiting. A test that moves the clock past `trashRetention` (and `trashPurgeInterval`) now sees
  the trash purged; set `FluentConfig(trashPurgeInterval: null)` in such a test to keep the rows.

### 🔧 Fixed and changed (second audit)

**Relations**

* A save never removes children / links for a relation with `limit`; with `where` only rows that match it; trashed or
  expired children and targets are not treated as missing; relations in `unloadedRelations` (`FluentLoad.none`, lazy,
  depth cut-off, failed load) remove nothing (new children are still saved). Children read from the trash are not
  restored by saving the parent (use `trash.restore`). `insertOnly` on an existing row writes nothing for its relations.
* `findParents` works for every type of a `oneOf` relation, also without `via`.
* Start-up and manual orphan clean-up keep references into rows quarantined in `__fluent_rejected_*` and report them as
  `danglingReferences`.

**Engine and transactions**

* Two saves of the same model instance are never merged (a double tap stores one row).
* Keys generated in a transaction / savepoint that rolls back are taken back from the models.
* `FluentDb.clear` inside `FluentDb.transaction` runs in it (a rollback keeps the rows, the `clear` event comes after the
  commit). `clear`, `cleanOrphans` and `purgeArchivedColumns` called from inside another running task of the same
  database are skipped with an `ignoredCall` warning; `purgeArchivedColumns` inside a transaction too.
* `cleanOrphans` is ordered with other writes and publishes `update` events.
* A transaction on database A opened inside one on B: writes to B join B's transaction.

**Schema**

* `oldName` plus a new column under the old name renames and adds the new column empty; two columns with the same
  `oldName`: the first gets the data, the second stays empty (`schemaFallback`).
* A migration step that leaves a model column missing fails the start (`schemaConflict`), nothing changes.
* The fast start probes the full-text module (a copied file or restored backup); 1.x type values are adopted only when
  their table was renamed; unquoted 1.x indexes are adopted as the model's, duplicate 1.x column indexes are dropped.
* A `defaultValue` is stored like a saved value (converter, enum converter, table `dateTimeFormat`): existing databases
  get the new `DEFAULT` text on the next sync. A NaN default throws `FluentSchemaException`; infinity is allowed.
* Unquoted column names with spaces get a quoting hint.

**Reading and writing**

* The soft-delete stamp is always epoch milliseconds; old ISO-text stamps are converted once (`storedFormatAdopted`,
  new `autoFix` issue kind). ISO-8601 text written by the library has six fraction digits; old three-digit values are
  padded once at start (read-only databases get a `mappingValue` warning).
* `deletedAt` changes only after the commit for delete and restore. `FluentDb.deleteAll`, `Iterable.deleteAll()` and
  deletes through a base type set `deletedAt`.
* New `includeExpired` parameter on `updateById` / `updateWhere` (provider and `FluentDb`).
* Expired rows: `update` / `updateAll` / `patch` skip them, `insertOnly` writes a new row over one, `upsert` renews it
  (the model's `timeToLive`, or clears the expiry).
* `findPage` cursors on `DateTime` columns of iso8601 tables work; `FluentCursor` encode / decode round-trips bytes and
  non-finite doubles, garbage text fails with `FluentArgumentException`. `aggregate` keeps the UTC flag.
* `watch` expiry follows `db.clock`. Active-record `refresh` / `exists` / `restore` / `deleteForever` resolve the provider
  by the runtime type.

**Sync**

* `FluentDb.clear()` and `clearTable()` drop pending deletions (tombstones) too (counted in `unsentChangesDiscarded`).
* A local save of a key with a pending tombstone cancels the deletion (the push sends only the upsert).
* `replaceLocally` / `clearLocally` (also used by `watchRemote`) keep parent rows that have unsynced descendants (foreign
  key cascade and `oneOf`), so a refresh may leave a few old parents.

**Lifecycle and logging**

* `FluentDb.init(config:)` and `planMigrations(config:)` are nullable: omitted means the settings in use. `init` after a
  queued `close` / `restart` runs in call order.
* New `setupLogging(removeOnRecord: true)` / `FluentLog.configure(removeOnRecord:)` removes the `onRecord` sink.
* Paths in messages show as `<path hidden>` unless `showSqlArguments`; `FluentGroup.toString` hides the directory.
* Zero or negative `trashPurgeInterval`, `optimizeInterval`, `pauseWatchdog`, `transactionWatchdog` fall back to the
  defaults (`configFallback`); `null` still switches them off.
* `fluent_sqflite_test` resets logging after every test: configure logging in `setUp` or the test, not `setUpAll`.

### Documentation

* `FluentDbColumn(name:, type:, oldName:)` is the only way to set `oldName` (the factories have none); the README shows
  how to depend on the pre-release; the schema skill lists the `renameTable` change kind.

## 2.0.0-dev.1 (pre-release for testing)

**Note: This release has breaking changes.** Every rename and removal is listed in `doc/ai/migrations.md`.

Plugin now requires the following:

* Dart SDK `>=3.12.0` and Flutter `>=3.44.0`.
* `sqflite: ^2.4.5` (on Android, `sqflite_android` 2.4.5 needs Android Gradle Plugin 9.0 or newer).
* `path: ^1.9.0`.
* The package no longer has native code of its own (the `android/`, `ios/` and `macos/` plugin folders are gone);
  sqflite brings the native part.

### ✨ New

* **Relations without declarations:** fields of `buildJson` that hold other stored models (`List<Post> posts`,
  `Profile? profile`, with a typed value in the sample) become relations; the kind is decided from both sides
  (one-to-many, many-to-many, one-to-one with a single key column) and listed in one `autoRelations` hint with the
  declarations to copy. `FluentConfig` / `FluentDbConfig` / `FluentTableConfig.autoRelations` turns it off.
* **`FluentRelation.through<P, L, C>`:** many-to-many with data on the link (a `Membership` with a role); read-only
  list, `attach(..., link: (g) => Membership(role: 'admin'))`, `detach` through the link model (trash, sync).
* **`FluentRelation.oneOf<P>(types: [...])`:** polymorphic references (`target_type` + `target_id`), owner lists with
  `many(..., via: 'target')`; deletes, the trash and restore cascade like owned lists.
* **Migrations keep relation data:** a relation that changes its kind between versions copies its links; link tables of
  a new shape are rebuilt with their links; unused link tables are reported, never dropped.
* **Faster start:** an unchanged schema costs three reads (fingerprints per table) instead of a write transaction with
  several statements per table; removed columns are archived / dropped in place when SQLite can.
* **`FluentDb.planMigrations(groups)`:** what `init` would change, without changing it: typed `FluentSchemaChange`s,
  the issues it would report, `losesData`, `rebuilds`. `FluentGroup(onMigrationPlan:)` can refuse a start
  (`migrationRefused`); `FluentTestDb.plan` in `fluent_sqflite_test`.
* `oneOf` references to models with composite keys; `FluentFilter.related<R>('target', ...)` on a `oneOf` reference
  (any type, or the type `R`).
* Agent docs: new `fluent-sqflite-setup` skill (init, groups, all settings levels and SQLite pragmas, diagnostics and
  tuner, priorities, pause / resume, lifecycle); the other skills, `llms.txt`, the rules and the AGENTS.md snippet
  cover relations found in `buildJson`, `through`, `oneOf`, migration plans, `orderBy`, column types and converters.
  `docs_test` fails when a public type is not mentioned in the agent docs.
* Fixed in the second audit pass: adjacent saves with different `relationSync` were merged (preserveLocal lost);
  `FluentDb.clear` hung on errors and failed on RESTRICT rules; `clearTable` / `clear` kept the pull cursor; `watch`
  followed only the first relation level and never dropped expired rows; a running sync answered calls for other
  rows; `watchRemote(store: mirror)` is one transaction and compares date / enum server keys correctly; `save` of a
  subclass held in a base-type variable uses the subclass's table. New hint `pullClock`.
* Fixed in the final audit: a column archived without a rebuild kept its `ON DELETE CASCADE` reference (deleting the
  old owner deleted rows); a refused `onMigrationPlan` no longer triggers `resetOnSchemaError`; fields holding models
  are reported when `autoRelations` is off; the `autoRelations` hint copies the exact declaration; a failing `init`
  closes the databases it opened; `planMigrations` reports a failing step in `plan.failure`; a table changed outside
  the library is synchronized again.
* New schema issues with copy-paste fixes: `possibleRename`, `columnTypeChanged`, `columnRestorable`, `stepOnNewTable`.
* Fixed in the full project audit (2026-11-03), each with a regression test (`test/*/*_fixes*_test.dart`):
  * reads: identical-looking reads with different `ids` / `search` / `related` values shared one result; filter values
    ignored column converters, enums stored by index and ISO dates; `aggregate(orderBy:)` was not checked; `rawQuery`
    ran `WITH … DELETE` and writing PRAGMAs; LIKE helpers treated `%` / `_` as wildcards; `watch` missed changes in
    front of an `offset` window and of children in its own table, and kept querying after cancel; `findByIds` and
    relation loads were not chunked (lists over the SQLite variable limit came back unloaded);
  * writes: `update(withRelations: true)` / `updateOnly` dropped new children and cleared references; deep tombstone
    cascades failed with "no such column"; emptying the trash left no tombstones for cascaded children; the same new
    model twice in one save lost its links or deleted itself; `oneOf` rows kept pointing at rows removed by a cascade;
    `conflictOn` added a second row next to a trashed one; long owned / link lists overflowed the variable limit; a
    caught error inside a transaction committed half a batch (savepoints now); library columns could be updated;
  * schema: a rebuild into `NOT NULL` with a default failed every start; tables from older databases never got the
    model's constraints and archived columns kept `NOT NULL`; `purgeArchivedColumns` ran outside the queue with foreign
    keys off and broke the full-text index; concurrent `init` registered providers twice; app indexes named `idx_…`
    were lost on rebuild; rebuilds reset `AUTOINCREMENT`; read-only files ignored their full-text index; quarantine
    failed for a changed key; lost views / triggers did not count in `losesData` (`viewOrTriggerLost`);
  * relations: an auto one-to-one pair switched its key table when an unrelated relation was added; a shared column
    acted on `cascade` while SQL said `SET NULL`; relation `where`s with deferred conditions failed in many-to-many
    loads and `countRelated`; `countRelated` counted hidden rows and loaded every link row;
  * sync: `watchRemote(store: replace)` overwrote unsent edits; a push answer for a row edited meanwhile lost its server
    key (duplicates on the server); a delete during the first push was never sent; concurrent `syncWithServer` calls
    ran together; a merge result overwrote an edit made during the callback; `watchRemote` retried after cancel;
  * engine: code left running after a transaction used the closed transaction; writes started from a read task ran on
    the read-only connection (automatic indexes failed with a read pool); merged saves of one key lost a patch;
    `close` abandoned running calls; a global `resumeQueue` left database pauses waiting; background reads could
    starve; the page cache stayed small after memory pressure; warnings with counts in their title repeated.
* First audit (now in `FIXED_ISSUES.md`) worked through, with regression tests in `test/regressions/known_bugs_test.dart`:
  a save whose `buildJson` throws no longer blocks the queue of its database; read keys of values without their own
  `toString` no longer collide; `FluentKey` hashes ignore the column order; a model without `primaryKeys` uses its
  `id` column as the key; providers are equal by instance (group membership survives `setDbName`, two providers of
  one table fail clearly); link table rebuilds never drop links (the old table is kept aside under a free name);
  full-text indexes are rebuilt after `VACUUM` on tables without INTEGER key; archives the snapshot does not know
  survive a rebuild; a damaged schema snapshot no longer stops the start (steps never run twice);
  `resetOnSchemaError` never deletes a busy / locked or read-only file; `deleteDatabases(reopen: false)` is not undone
  by `restart`; a failure while starting the engine closes what was opened; `restart(update:)` callback errors leave
  the databases open; `planMigrations` is serialized; the bookkeeping after a committed write never runs the calls
  again; a read connection a running read borrows is closed after the read; factory errors of any type arrive as
  `FluentSchemaException` and no longer switch isolate mapping off; composite key columns keep their value kind;
  unmodifiable `buildJson` maps save; a filter value the converter fails on throws instead of matching wrong rows;
  `findPage` refuses columns the model does not carry before reading; model changes of a save (`deletedAt`) wait for
  the commit, and rolled-back savepoints publish no events; a plain id for a composite key is refused instead of
  filling one column; auto list relations with their own column on the child stay `many` when another model lists the
  same type; self-`through` relations without `parentVia` / `childVia`, failing `buildJson` of samples and own
  `REFERENCES` with another delete rule are reported; a key column referencing another table gets a `FOREIGN KEY`;
  relation `limit` is applied by SQLite per owner (`ROW_NUMBER`, SQLite 3.25+); with foreign keys off a hard delete
  checks only the links to its table; corrupt stored JSON is reported; locales keep script and region;
  `FluentEpochDateTimeConverter(utc: true)`; SQL arguments are hidden anywhere in log texts, also for `onRecord`;
  the tuner shares one automatic index between read shapes, forgets unmeasured checks after an hour and never
  reports a drop it did not do; retry delays are capped (`fluentMaxRetryDelay`); `copyWith` of `FluentGroup` /
  `FluentDbColumn` clears nullable fields with `null`; `FluentDbKey(name)` keys compare by name; raw SQL writes are
  found after comments and behind `WITH`; `orderBy` accepts `""`-escaped identifiers; maintenance skips read-only
  databases; tables and columns whose names hold a quote, a space or a dash save, read, delete, link and sync (sqflite's
  own helpers quote only keywords).
* Tests by component (`test/engine`, `test/db`, `test/provider/{crud,mapping,relations,schema,sync}`, `test/models`,
  ...), coverage from 89 % to about 99 %: wrong-typed relation values no longer throw a raw `TypeError` (skipped with
  `relationValue`), the analyzer's query plan no longer hangs when it fails, the `polling` hint ignores rebuild storms,
  `FluentStorable.toString` prints the key; relation selects that return a non-model are reported; dead code removed.
* Remaining limits removed (round 3, tests in `test/*/…_round3_test.dart`): names derived from type names follow a word
  rule (`HTTPAuthor` → `http_author`, `Item2` → `item2`, `Box<Note>` → `box_note`) and 1.x databases are renamed at
  start with their data; cut microseconds are reported (`precisionLost`); converters on key columns are applied once
  everywhere (encrypted keys work); keys match by the column's stored form; merged lookups read keys from rows
  (`FluentBatchKeys`); `watchRemote(fetchPage:)` pages server answers and `mirror` compares in pages; app triggers
  broken by a rebuild are reported (`brokenTrigger`); switching foreign keys on cleans dangling rows at once;
  `schemaReport` and the analyzer's query plans run through the queue; `close` / `restart` / `shutdown` inside a
  transaction no longer hang; background mapping retries after a failure; observer / tuner hooks can never break a
  task; the benchmark package measures queue, save, relation loads and deletes (`FluentBenchmark.runScenarios`);
  `syncWithServer(cancel: FluentCancelToken())` stops a running sync (`isCancelled`).
* Second audit worked through, with regression tests in `test/*/…_audit_probes_test.dart` and
  `test/*/…_audit_fixes_test.dart`: limited relation lists without `orderBy` load again (regression of the window read); `includeDeleted`
  relations show trashed children; trash scopes no longer leak into relation loads; pulls never restore a row deleted
  locally whose deletion is not pushed; one provider in two groups is refused; customSql `NOT NULL` / `UNIQUE` on an
  added column no longer fails the start; nested transactions use savepoints; `conflictOn` saves give the model the
  matched key; unknown stored enum values and bad stored data no longer break every read; `deleteDatabases` keeps
  read-only files and fails loudly when a file stays; SQL arguments no longer leak through multi-line or `]` values
  or through `FluentLogRecord.error` (`FluentRedactedError`); `dropColumns` of a step stay readable in that step;
  duplicate step labels, NaN values, negative limits, `FluentFilter.ids` over 900 keys and too few filter arguments
  fail with typed errors; app indexes of the same name are never replaced; FTS indexes are dropped where no FTS
  module exists; every provider call reports errors through its Future / Stream; `FluentWithTrash.pluck` /
  `countDistinct`; plus about forty smaller fixes (see `doc/ai/migrations.md`).
* Code comments reviewed against the code (every public member: what it does, defaults, errors, a checked example).
  Fixed on the way: concurrent `syncWithServer` calls with different `ids` / `search` / `related` filters shared one
  run, and `watchRemote(maxAge:)` shared one fetch time between such filters; a server write into a trashed row reset
  the models' `deletedAt`; `countRelated` of a `one` ignored the relation's `where`; `having` with related / search /
  ids conditions sent markers to SQL (now `FluentArgumentException`); `watchById` with a key that does not fit threw
  instead of a stream error; `FluentKey({})` threw a raw `ArgumentError`; `toSnakeCase` doubled existing
  underscores; `FluentDb.clear` reported success for a closed database; task descriptions in logs showed SQL
  arguments.

* `FluentUpdate.increment` / `decrement` / `now` / `toggle` in `updateById` / `updateWhere`: computed by SQLite in the same
  statement (atomic counters, no lost updates). `existsWhere(filter)` on the provider and `FluentDb` (first row is enough).
* Engine and CRUD hot paths: model facts (soft-delete / expiry / timestamp columns) read once instead of building a
  model sample per call; task fingerprints, weights and cost keys computed lazily once; debug lines built only when
  debug is on (saves called `buildJson` twice per model); the scheduler picks the next reads without sorting the whole
  queue and groups lookups in one pass.

* **Issues:** everything the library tells you besides the errors of your calls is a `FluentIssue` — `hint`, `autoFix`
  (a change the library made by itself), `warning`, `error` (background failures) — with a stable `FluentIssueKind`,
  `title`, `details`, `fix`, `code` and a mutable `key`. `FluentDb.onIssue(types:, kinds:)` routes them (e.g. only
  warnings and errors to Crashlytics), `FluentDb.report()` groups them (hints by impact, automatic changes, warnings,
  errors), `setupLogging(mute:)` drops any of them. All kinds are documented in `doc/ai/issues.md`.
* **Diagnostics in one place:** `FluentDiagnostics` (`FluentConfig.diagnostics`, per database `FluentDbConfig.diagnostics`)
  switches the cost model, hints (also in release) and the tuner; presets `none`, `quiet`, `recommend` (default), `auto`.
* **Tuner** (`FluentDiagnostics.auto`, every lever switchable in `FluentTuning`): automatic indexes for slow reads
  (checked, dropped when they do not help, capped), read pool by cores, memory pressure, background maintenance, WAL
  checkpoints, frame budget by refresh rate. Every change is reported (`tuned`) and taken back when it fails or does not
  help (`tuningReverted`).

* `findRelated<R>(name, where:, orderBy:, limit:)`, `findParents<P>(via:)`, `findByIds`, `FluentFilter.ids`,
  `model.loadRelations()`, `isDeleted`, calls on the model for relations and the trash (`article.attach(...)`,
  `note.restore()`), `FluentDb.findByIds` / `findRelated` / `findParents`.
* **Separate packages for tests and measuring:** `fluent_sqflite_test` (`setUpFluentTests`, `FluentTestDb` in memory or
  persistent with `restart`, `db.clock` to move time, `db.settle()` for streams, `db.issues` / `failOnWarnings`) and
  `fluent_sqflite_benchmark` (`FluentBenchmark`, was `package:fluent_sqflite/benchmark.dart`).
* `FluentClock.testNow` also moves the expiry check of reads.
* **Trash as its own API** (soft-delete models only): `provider.trash` (`find`, `count`, `watch`, `restore`, `restoreById`,
  `restoreWhere`, `deleteForever`, `deleteForeverById`, `deleteForeverWhere`, `empty`) and `provider.withTrash` (reads,
  aggregates, search and watches that also see trashed rows); `FluentDb.trash<T>()` / `withTrash<T>()`, `note.deleteForever()`.
* **`watchRemote`** (replaces `reactiveSync`): cache → server → cache in one stream of `FluentRemoteEvent`s (`cached`,
  `fetching`, `fresh`, `failed`; `items` are always the rows to show, read back after storing). Flat parameters instead
  of `FluentSyncOptions`: `store` (`merge` / `mirror` / `replace` / `none`), `source` (`cacheThenRemote` / `remoteOnly` /
  `cacheOnly`), `retries`, `retryDelay`, `clearCacheOn`, `maxAge`, `keepWatching` (default on), `includeExpired`.
  `fetch` returns `FluentRemoteResponse` (`(items)`, `.single`, `.failed(status)`).
* **Sync:** `FluentTableConfig.serverKey` (match server rows, deletions and tombstones by the server's own id);
  `FluentPushResult` (`accepted(updated:, rejected:)` / `failed`); paged pulls (`FluentPullRequest.cursor`,
  `FluentPullResult.hasMore` / `cursor`); `conflicts: FluentConflictPolicy.keepLocal / keepServer / merge`;
  `FluentSyncResult.rejected`.

### ⚠️ Breaking changes

* `orderBy` only names columns (`'created_at DESC, id'`, `COLLATE`, `NULLS LAST`, `lower(name)`); other SQL fails with
  `FluentArgumentException`, so a sort order from user input can never inject SQL. Use `rawQuery` for expressions.
* `FluentDbMigration.columns` removed: columns live in the model only (`oldName` on the column renames it).
* `dropColumns` keeps a column that is still in the model (with a warning) instead of dropping it from the schema.
* `FluentRelationType.oneOf` added: exhaustive `switch`es over `FluentRelationType` need a case for it.
* `buildJson` fields holding stored models are relations now (a list was a JSON column, a single model failed the start).

* `FluentErrorCode.cancelled` and `engineReset` removed (nothing produced them); internal dead code removed
  (`cancelTask`, `hardReset`, unused task / helper fields, `FluentDbAction.none` / `readSchema`).

* Diagnostics: `FluentHint` → `FluentIssue`, `onHint` → `onIssue`, `optimizationReport` → `report` (`FluentReport`),
  `setupLogging(hints:, muteHints:)` → `setupLogging(mute:)` (hints follow `level`), `analyzeInRelease` →
  `FluentDiagnostics(hintsInRelease:)`, `FluentLogRecord.analyzerHint` → `issue`, hint kind `index` → `missingIndex`.
  `FluentDb.onAlert` / `FluentSystemAlert` removed (slow queries are hints, background failures `error` issues).
  New log level `autoFix`. One set of thresholds: reads ≥ 100 ms on average over 3 runs, writes ≥ 500 ms, queue wait ≥ 1 s.

* **One public API, the internals hidden.** `package:fluent_sqflite/fluent_sqflite.dart` exports only what apps use;
  the engine, registry, schema sync, row mapping, internal extensions and enums live in `src/internal.dart`. Hidden:
  `FluentProvider.db` / `executor` / `keyFilter` / `keysFilter` / `modelType` / `relationLinks` and the schema / mapping
  helpers, `FluentDb.executeTask`, `FluentDbAction`, `ExecutionPolicy.merge` / `flatten`. Removed as dead code:
  `mapToModel*`, `transformResponseAsync`, `createTable`, `generateCreateTableSql`, `generateIndicesSql`,
  `defaultForeignKey`, `setTableName`, `FluentStorable.clearSchemaCache`.
* **`FluentDb` is static only:** `FluentDb.init`, `FluentDb.close` (was `closeAll`), `FluentDb.restart(update:)`,
  `FluentDb.clear({dbKey})` (was `clearSelectedDatabase` / `clearAllDatabases`), `FluentDb.deleteDatabases({dbKey,
  reopen})` (was `destroyAllDatabases`, `destroyAllDatabasesAndRestart`, `dropDatabase`, `dropAll`),
  `FluentDb.isOpen({dbKey})` (was `isInitialized`, `isDatabaseOpen`, `isModelStorageReady`). Provider lookups:
  `FluentDb.providerOf<T>()` (was `providerByType`) and `FluentDb.provider<P>()`, both with `dbKey:`;
  `getProviderByTable`, `providerByModel`, `providerForType` removed. `cleanOrphans({dbKey})` and
  `forgetQueryStats({dbKey, table})` (was `resetPerformanceStats`) are statics. `toggleLogging` / `isLoggingEnabled`
  removed (`setupLogging(enabled:)`).
* **Relations are declared on the model** (`with FluentRelations`), not on the provider (`FluentRelationsMixin`
  removed). The relation calls exist only for such models; `countOf` → `countRelated`; `ensureLoaded`,
  `getRelation`, `getDynamicValue`, `isFieldLoaded` removed (`loadRelations` returns a loaded copy,
  `isRelationLoaded`).
* **Calls follow the model's mixins:** the trash calls (`provider.trash`, `provider.withTrash`) exist only for
  `FluentSoftDeletable` models (provider, `FluentDb` and model).
* **Reads take `relations: FluentLoad.none / eager / all`** instead of `ignoreLazy`; `maxDepth: 0` no longer means
  unlimited (at most 8). `FluentSyncOptions(ignoreLazy:)` → `watchRemote(relations:)`.
* **Tags:** every write takes `tag:` (provider too); `ExecutionPolicy(customTag:)` removed. `ExecutionPolicy` keeps
  `priority`, `cancelIfDuplicate` and the presets `fast`, `background`, `fresh`.
* **Change events:** `FluentChangeEvent.kind` (`FluentChangeKind`: `save`, `update`, `delete`, `restore`, `clear`)
  replaces `action`; `tag` replaces `customTag`; `onEvent(kinds:)` replaces `actions:`.
* **Expiry:** `FluentStorable.timeToLive` (a `Duration`, per instance or per table) replaces `expiryDate` /
  `expiryDuration`; `fromJsonWithExpiry` removed.
* `reactiveSync` → `watchRemote`: `FluentSyncOptions`, `FluentApiResponse`, `FluentDataEvent` (and its helpers),
  `FluentPipelinePhase`, `FluentDataSource`, `FluentMergeStrategy`, `FluentExecutionStrategy`, `FluentEmptyApiBehavior`,
  `FluentApiErrorBehavior`, `onSuccess` / `onError` / `beforeSave` / `awaitPersistence` / `validStatusCodes` removed
  (see the migration table).
* `syncWithServer`: `onPush` returns `FluentPushResult` (was `bool`), `onPull` takes a `FluentPullRequest` (was
  `since`), `pullConflictOn` → `FluentTableConfig.serverKey`, `onConflict` → `conflicts: FluentConflictPolicy.merge`,
  `batchSize` defaults to 500; `deletedKeys` are server keys. A failed sync is logged once.
* `findMaps` returns Dart values (`DateTime`, enums, `bool`, lists, converted values) instead of stored values.
* **Settings: three levels, the narrower wins.** Global `FluentConfig` (was `FluentEngineConfig`;
  `init(groups, config:)`, `FluentDb.configure` replaces `changeFluentEngineConfig`) → database `FluentDbConfig` (was
  `SQLitePerformanceConfig`; `FluentGroup(config:)` replaces `performanceConfig:`) → table `FluentTableConfig` on the
  model (`FluentStorable.tableConfig`, moved from the provider). `trashRetention`, `indexReferences`, `fullText` exist
  on every level, `readConnections` globally and per database. Removed: `init(purgeDuration:, isDev:)`,
  `FluentDb.softDeleteRetentionPeriod`, `FluentSoftDeletable.softDeleteRetention` (→ `trashRetention`),
  `FluentDb.globalPolicy` (→ `FluentConfig.defaultPolicy`), `maxPauseDuration` / `alertPauseDuration` (→ `pauseWatchdog`,
  resumes with a warning; `FluentErrorCode.pauseTimeout` removed), `saveInterval`, `telemetryRetention`,
  `enableConcurrentReads`, `queueStrategy` / `FluentQueueStrategy`, `FluentDbExecutionStrategy`, `readAgingPerSecond`,
  `bulkImport()` / `readOnlyOptimized()` (`highIntegrity` is a constant), `changeCurrentPerformanceConfig`,
  `FluentTableConfig.sanitizeTypes`.
* **Query stats live in each database** (`__fluent_stats`), not in `fluent_system.db` (deleted at start): written only
  when they changed, while the database is idle, at most every 5 minutes and on close; in-memory / read-only databases
  keep them in memory. `FluentDb.queryStats({dbKey, table})` (`FluentQueryStats`, `FluentQueryCost.averageRows`)
  replaces `FluentDb.report()` / `dumpReport()`.
* Internal helpers are no longer exported: `String.quotedIdentifier` / `quotedIfPlain`, color getters on `String`,
  `Map.tryGetDateTime`, `DateTime.toFluentTimestamp`, `ExecutionPolicy.withTag`, `FluentDbAction.isWriteOp`,
  `FluentUtils`, `fluentSqlLiteral`. Removed as unused: `SortDirection`, `TableComplexity`,
  `FluentSyncOptions.sortDirection`, `ExecutionPolicy.toMap` / `fromMap`.
Every renamed or removed member, with search text and before → after: [doc/ai/migrations.md](doc/ai/migrations.md).

* The package is no longer a Flutter plugin (it had no native code): the `flutter: plugin:` section is removed.
* **Errors: one hierarchy.** Every error is a `FluentException` with `message`, `code` (`FluentErrorCode`, for UI texts
  / localization), `hint` (how to fix it), `cause` (the original error, was `originalError`) and `stackTrace`.
  Classes: `FluentConfigException`, `FluentSchemaException`, `FluentArgumentException`, `FluentConstraintException`,
  `FluentQueryException`, `FluentRelationException`, `FluentSyncException`, `FluentCancelledException`,
  `FluentEngineException`. Removed: `FluentNotInitializedException`, `ProviderNotFoundException`,
  `AmbiguousProviderException`, `FluentDatabaseNameException`, `FluentDatabaseNotFoundException`,
  `FluentConfigurationException` (→ `FluentConfigException` + code), `MigrationFailedException` (→
  `FluentSchemaException`, `migrationFailed`), `InvalidSqlTypeException` (→ `FluentArgumentException`,
  `unsupportedValue`), `FluentSQFLiteException` (→ `FluentQueryException`), `FluentApiException` /
  `FluentSyncableException` (→ `FluentSyncException`), `FluentTaskCancelledException`, `FluentBatchException`,
  `FluentBaseException`. SQLite errors of reads (`rawQuery`, raw filters) are typed too (no raw `DatabaseException`).
* Cancelled calls (`cancelTask`, calls after `closeAll`, `hardReset`) fail with `FluentCancelledException`
  (`cancelled` / `engineClosed` / `engineReset`).
* **Logging reworked.** `FluentDb.setupLogging({level, onRecord, console, colors, showSqlArguments, enabled})`
  replaces `setupLogging(userLogger:, internalLogger:)`, `setupDefault()` / `setupDefaultDebug()`; `FluentTelemetry` and
  `FluentLogger` are removed — `onRecord` receives structured `FluentLogRecord`s (level, message, tag, hint, context,
  error, stackTrace, code). `FluentLogLevel` gained `hint` and is ordered `sql < debug < info < hint < warning < error`.
  Defaults: `info` in debug / profile, `warning` in release; output via `debugPrint`; ANSI colors only on desktop.
  `isLoggingEnable` → `isLoggingEnabled`. `FluentDbSummary` / `FluentDbHealthReport` (unused) removed.
* SQL arguments and database paths are hidden in logs and error texts by default (`showSqlArguments: true` to see them).
* `maxConcurrentReads` removed (one connection runs its statements in turn); use `readConnections`.
* `FluentChangeEvent` carries `table` and `dbName` (required); `FluentEngine.broadcastSystemAction(action, provider)`.
* `FluentEnumConverter<E>` is `FluentConverter<E, Object>` with `byName` (default `true`); reading accepts a name or an index.
* One model type (or provider class) registered for several tables: calls that find the provider by type
  (`FluentDb.find<T>()`, `FluentDb.provider<P>()`, `model.save()`) fail with `ambiguousProvider` + hint instead of
  silently using the last registered provider; relations to such a type are skipped with a hint.
* Sync rewritten: `FluentSyncStrategy` is push / pull / full; `onPush(FluentSyncBatch)` (changed, deleted,
  deletedKeys), `onPull(since) → FluentPullResult`; `is_synced` / `syncCompleteState` / `markAsSyncedFields` /
  `pushOnlyUnsynced` / raw where strings removed (change tracking is automatic through `sync_version` /
  `synced_version`; existing rows are pushed once). `watchRemote(where:, orderBy:)` replaces
  `localWhere` / `localWhereArgs` / `localFilter` / `localOrderBy`.
* Telemetry: per-table stats replaced by a cost model per query shape (see `FluentDb.queryStats()` above).
* Soft delete: UNIQUE columns of soft-deletable models are partial unique indexes over live rows (tables are rebuilt
  once); `save` of a key in the trash restores the row (outcome `FluentRowOutcome.restored`); updates skip the trash.
* `ExecutionPolicy.timeout` and `ExecutionPolicy.chunkSize` removed (operations are never abandoned once started).
* Calls made after `FluentDb.close()` fail with `FluentCancelledException` (`engineClosed`) until the next `init`.
* Engine: `queueAgingPercentage` / `queueAgingSubtract` and `analyzeInterval` removed (reads age automatically,
  `optimizeInterval` runs `PRAGMA optimize`).
* **Compact CRUD API** (provider, `FluentDb.*<T>` and active record share it): `findById`, `find`, `findFirst`,
  `findAll`, `findDeleted`, `count`, `exists`, `findMaps`, `rawQuery`, `execute`; `save` / `saveAll` (return
  `FluentSaveResult`), `update` / `updateAll` (`withRelations`), `updateById`, `updateWhere`; `delete` / `deleteAll` /
  `deleteById` / `deleteWhere` (`hard: true` for permanent), `restore` / `restoreById` / `restoreWhere`,
  `purgeDeleted({olderThan})`, `clearExpired`, `clearTable`. Removed: `saveItem(s)`, `findOne`, `findItemsBy`,
  `findValidItems`, `findDeletedItems`, `rawGetItemBy(s)`, `hardDelete*`, `deleteBy`, `deleteItemsByIds`, `updateByKey`,
  `updateFieldsMultiple*`, `updateWithRelations`, `updateAllWithRelations`, `updateAndFetch`, `restoreAndFetch*`,
  `restoreAll`, `restoreItemsByIds`, `purgeSoftDeleted`, `forcePurgeSoftDeleted`, `clearExpiredItems`, and the
  `batch` / `sharedBatch` / `executor` / `dbName` parameters of provider methods.
* Filters are `FluentFilter`s (`where:`); raw SQL conditions: `FluentFilter('a = ?', [1])`.
* Expired rows (`timeToLive`) are hidden from every read unless `includeExpired: true`.
* `save` never changes the soft-delete state (it used to restore deleted rows); use `delete` / `restore`.
* No `includeDeleted:` on reads and no `hard:` on deletes: use `withTrash` / `trash.deleteForever*`; `restore*` and
  `purgeDeleted` moved to `trash` (`trash.restore`, `trash.empty`). `delete` of other models is permanent as before.
* `deleted_at` is an INTEGER timestamp (existing tables are rebuilt once; old ISO values keep working).
* `FluentDb.transaction(action, {dbKey})` is static and needs no `modelTypes`.
* `FluentDbAction` lists the new operations (`find`, `findMaps`, `updateFields`, `hardDelete`, `purgeDeleted`, ...).
* **Schema sync v2.** The applied schema is stored per table in `__fluent_schema` (replaces `__fluent_migrations`,
  adopted automatically). Columns removed from a model are **archived** (`__fluent_removed_<name>_r<revision>`)
  instead of being dropped; use `FluentGroup(removedColumns: FluentColumnRemoval.drop)` or a `dropColumns` step to delete.
* One-time migration steps need a `version` or an `id` and run in declaration order (previously sorted by version).
* `FluentDb.init(isDev:)` is gone (it deleted the database file on errors); use `FluentGroup(resetOnSchemaError: true)`.
* `FluentDbColumn.timestamp` is `INTEGER` (was `BLOB`); existing tables are rebuilt once.
* **Relations rewritten.** `FluentDbRelation`, `FluentModelCast`, `FluentDbRelationType`, `FluentRelationUpdateMode`
  are replaced by `FluentRelation<P, C>` with four types (`one`, `oneOwned`, `many`, `manyToMany`), a full constructor
  and shortcuts (`FluentRelation.one/oneOwned/many/manyToMany`). Columns, link tables and delete rules are derived
  automatically; `foreignKey`, `linkTable`, `onDelete`, `lazy`, `keepMissing`, `orderBy`, `where`, `limit`,
  `includeDeleted` are optional overrides. Relations load eagerly one level by default (`lazy: true` to opt out).
* `FluentDbColumn.defaultValue` is an `Object?` written as a plain Dart value and escaped automatically
  (`'active'` → `DEFAULT 'active'`). Use `FluentSqlExpression` for SQL expressions such as `CURRENT_TIMESTAMP`.
* `FluentDbColumn` is immutable; derive changes with `copyWith`.
* `FluentDbMigration.columns` is optional (defaults to `[]`).
* All generated identifiers are quoted, `FluentDbColumn.sqlDefinition` now returns `"name" TYPE ...`.

### Added

* Filters by relations: `FluentFilter.related(name, [where])`, `notRelated`, `relatedCount(min:, max:)`, paths
  (`'author.company'`); every relation type, every read / count / aggregate / `deleteWhere` / `watch`.
* Full-text search: `FluentIndex.fullText([...])`, `provider.search(text)` (ranked with FTS5), `FluentFilter.search`;
  FTS5 with FTS4 fallback, `fullText` setting (`auto` / `fts4` / `off` → `LIKE`).
* Projections and aggregates: `findMaps(columns:, distinct:)`, `pluck<V>`, `sum`, `avg`, `min<V>`, `max<V>`,
  `countDistinct`, `aggregate(groupBy:, values: {...: FluentAggregate.sum(...)}, having:, orderBy:)`; `watchValue`.
* `watchRemote(maxAge:)` skips the fetch while the same query's stored answer is younger.
* `watchSyncStatus()` / `FluentDb.watchSyncStatus<T>()` (`FluentSyncStatus`: `idle` / `syncing` / `failed`, `pending`,
  `lastSyncedAt`, `lastError`); `syncWithServer(retries:, retryDelay:)` with exponential backoff and jitter.
* Schema hints at `init`: enum fields without `enumValues`, redundant indexes, auto-increment keys on synced tables.
* `indexReferences` setting: relation reference columns are indexed (default on); off, a hint appears when a relation
  needs the index.
* **Keyset pagination:** `findPage({orderBy, descending, limit, after})` → `FluentPage<T>` (`items`, `next`,
  `hasMore`); `FluentCursor` (`encode` / `decode`). Pages never repeat or skip rows while rows change.
* A hint (`FluentHint`) for paged reads (`limit` / `offset`) without `orderBy`.
* Filters by keys, also composite (`FluentFilter.ids` since the API review).
* **Documentation:** README, a guide in `doc/`, docs for AI assistants (`llms.txt`, `doc/ai/` with the 1.x → 2.0
  migration table and the error-code reference) and agent skills in `skills/` (`dart run skills@ get -p fluent_sqflite`).
* `example/`: a REST → cache → paged list app with an on-device benchmark screen.
* **Reads that keep the UI smooth.** A pool of read-only WAL connections runs reads in parallel
  (`readConnections`, default 2); big lists are turned into models in slices across frames
  (`FluentConfig.sliceAfterRows` / `frameBudget`); with `FluentProvider.isolateFactory` (a static factory) lists
  are mapped in a background isolate — `isolateMapping` `smart` (default: measured per table, kept across restarts,
  moved when over half a frame, with a hint when the factory is missing) / `always` / `never`.
* `package:fluent_sqflite/benchmark.dart`: `FluentBenchmark.run()` measures parallel reads and UI stalls on a device.
* `FluentGroup(inMemory: true)`: a database without a file (tests, throw-away caches); each group is its own database.
* Schema changes never drop rows: rows a new CHECK / UNIQUE rejects are moved to `__fluent_rejected_<table>_r<rev>` with
  a warning that says how to fix and restore them.
* Analyzer (`FluentAnalyzer`): hints (`FluentHint`: title, why, code to copy, key) printed once per run in debug /
  profile builds, sent to `onRecord` and published on `FluentDb.onHint`. Index advice from `EXPLAIN QUERY PLAN` of slow
  reads; hints for big unpaged reads, deep offsets, `LIKE '%…'`, nested relation loads, slow writes, loops of awaited
  `save` / `findById`, flooded queues, polling (→ `watch`) and long queue waits. `setupLogging(hints:, muteHints:)`;
  `FluentConfig.analyzeInRelease` to collect hints from release builds.
* Sync: conflicts (`onConflict`, local wins by default), remote deletes (`FluentRemoteDeleteBehavior`), tombstones for
  permanent deletes, incremental pulls (`since`), `batchSize`, `pendingChanges()`, `saveAll(relationSync:)`.
* `watchById`; `watch(coalesce:)`; `FluentDb.optimizationReport()` (every hint, `FluentOptimizationReport.hints`);
  `FluentEngineStats.slowestQueries`; `FluentConfig.optimizeInterval` (`PRAGMA optimize`).
* `trashRetention` setting; periodic trash purge
  (`FluentConfig.trashPurgeInterval`); `FluentSaveResult.restored`.
* `FluentConfig.transactionWatchdog` (default 2 s): warns about transactions that block other calls and runs the
  waiting reads inside them, so a transaction awaiting a call made outside it no longer hangs forever.
* `FluentDb.engineStats()` (`FluentEngineStats`): queue, running tasks, waits, collapsed / merged / batched counters.
* Queued `findById` calls of one table are answered by one `IN (...)` query.
* `FluentDb.transaction` works: every call inside uses one SQLite transaction (nested calls join it), change events
  are published after the commit, nothing is published on rollback.
* `saveAll(conflictOn: ['email'])`: match existing rows by unique columns instead of the key (e.g. server ids).
* `FluentSaveResult` (`inserted` / `updated` / `skipped`, per-item `outcomes`).
* `updateWhere(filter, fields)`, `deleteWhere(filter)`, `restoreWhere(filter)`, `findMaps(where: ...)`.
* `watch(...)` / `FluentDb.watch<T>(...)`: live query stream, re-run after changes of the table or its relations.
* `FluentTimestamps` mixin: `createdAt` / `updatedAt` filled by the library.
* Soft delete cascades to owned soft-deletable children; restore brings back those deleted together with the owner.
* `FluentRelation.auto` / `FluentRelationType.auto`: the relation type is decided at init from the whole database
  (select returns a list or a model, declarations on the other side, shared models, `*_id` columns), with `prefer`
  per relation and `FluentGroup.autoRelationFallback` (default `manyToMany`, never deletes shared data).
  Explicit relation types are checked against the select shape.
* Schema sync v2: unchanged models start without any DDL; column renames via `RENAME COLUMN`; type / key / constraint /
  index changes applied with a safe rebuild that keeps data, triggers and views; NOT NULL columns without default
  on existing rows stay nullable until filled; `restoreColumns` steps; content hash warnings for edited steps.
* `FluentGroup.removedColumns`, `archiveRetention` (default 30 days), `historyLimit` (default 100), `resetOnSchemaError`.
* `FluentDb.schemaReport()` (state + `__fluent_schema_history`) and `FluentDb.purgeArchivedColumns(olderThan:)`.
* Relations to and from composite-key tables (multi-column foreign keys and link tables).
* `FluentProvider.rawQuery` / `FluentDb.rawQuery` for read-only SQL returning clean maps.
* Relation operations: `loadRelations`, `countRelated`, `attach`, `detach` (provider, `FluentDb` and model), relation tree in the debug log.
* Composite primary keys: `FluentStorable.primaryKeys`, `FluentKey` value object, `item.key`;
  CRUD by key (`findById(FluentKey({...}))`, `exists`, `update*`, `delete*`, `restore*`), optional `withoutRowId`.
* `FluentIndex` (multi-column, unique, partial) via `FluentStorable.indexes`; indexes are added to existing databases on start.
* Table-level `CHECK` constraints via `FluentStorable.checks`.
* Column options: `collation` (`FluentCollation`), boolean columns guarded by `CHECK (x IN (0, 1))`,
  convenience parameters on `FluentDbColumn.text/integer/real/boolean` factories.
* Column converters: `FluentConverter`, `FluentEnumConverter`, `FluentIsoDateTimeConverter`,
  `FluentEpochDateTimeConverter`, `FluentJsonConverter`, `FluentDbColumn.converted`.
* Versioned one-time migration steps: `FluentDbMigration(version:, rawSql:, dropColumns:, onMigrate:)`,
  tracked in `__fluent_migrations`.
* `FluentGroup.directory` (custom database folder) and `FluentGroup.readOnly`.
* `FluentDbConfig.busyTimeout` (default 5 s).
* `FluentIdentifier` string extension (`quotedIdentifier`, `quotedIfPlain`).

### Fixed

* Reads with `relations: FluentLoad.none` were scheduled as the heaviest reads (depth 0 was weighted as unbounded).
* `FluentDb.clear` documented a cancellation of pending calls it does not do (it is an ordered write).
* The `conflictOn` warning suggested a `FluentIndex` constructor that does not exist.
* SQLite errors were classified by the statement text too (a read-only error of `CREATE TABLE ... PRIMARY KEY` became a
  "UNIQUE violation"); only SQLite's own messages are matched now.
* Sync: owned children removed by the cascade of a permanently deleted owner get tombstones (the server learns about them).
* `watch` of a table no longer re-queries on writes to another table (or database) with the same model type.
* Built-in type conversions live in one table (`FluentTypeCodecs`) for writing and reading; `enumValues` columns use an
  enum converter; rows written by older versions (index, name, per-row tags) still read back.
* Errors are logged once: a failing call of a merged batch is no longer logged twice, errors are not logged again by
  the engine / init / maintenance; the default output prints the cause (and the stack of background errors), which
  was lost before; `setupLogging(level: debug)` works after the first log line; `toggleLogging(false)` prints nothing;
  a failing `onRecord` callback never breaks a database call.
* `FluentDb.*` statics (and the active-record extensions) no longer throw synchronously when no / several providers
  match: the error arrives as a failed future (`watch` / `reactiveSync`: an error event), so `.catchError` sees it.
* Sync: local edits after a push are sent again; edits made during a push are not lost; pulled rows are not sent back;
  `reactiveSync` stores rows beyond the cached page, never wipes unsent changes, reports persistence errors, does not
  retry 4xx; `syncDeletions` does not delete on paged answers; concurrent syncs do not push twice.
* Reactivity: related tables (children, link targets, cascades, foreign-key deletes) publish change events, so their
  `watch` streams update; relation operations run in the engine queue (call order, events); `execute` that changes
  rows publishes an event; `wipeAll` reaches `onEvent<Model>`.
* Soft delete: deleted rows no longer block unique values; the trash view loads the children deleted with an owner;
  restoring a child of a deleted owner no longer creates a visible orphan; the trash has its own index.
* Engine: a read called after a write is never answered by an earlier identical read; `closeAll` lets calls already
  made finish before closing the files (no raw `database_closed` errors) and flushes telemetry; queue cost is linear
  (thousands of unawaited calls); `pauseQueue` inside a transaction no longer hangs; expected errors are not
  reported twice as critical; the telemetry database is opened once, in the configured directory, and closed.
* Engine: operations of a database keep call order around writes (a later read or write never overtakes a write);
  writes are no longer starved by reads; identical reads in flight are collapsed again (each caller gets its own list);
  a failing call in a merged save batch no longer fails the other calls; merged saves publish one event per call.
* Upsert no longer drops a row silently on a conflict with another UNIQUE column (it throws a typed error).
* `FluentSaveStrategy.patch` leaves `null` fields untouched; `insertOnly` / `updateOnly` report skipped rows.
* Soft delete: one stamp format, re-deleting keeps the first stamp, `delete(item)` no longer overwrites the row,
  `deletedAt` is loaded; purge also removes rows stamped by older versions.
* Field updates keep type metadata exact (UTC dates in bulk updates were read back as integers).
* All write errors are typed `Fluent*Exception`s with hints (updates threw raw SQLite errors).
* A key column also listed in `tableSchema` / `buildJson` no longer creates a table without PRIMARY KEY.
* Auto-batched saves keep each call's strategy and results; writes that change nothing publish no event.
* `patch` keeps the type tags of untouched fields and replaces those of patched ones.
* `FluentDb.saveAll` / `updateAll` / `deleteAll` with several model types of one database are atomic.
* `watch` no longer re-runs for saved / deleted rows that are neither shown nor matching.
* Read API: `findAll` / `findOne` / `findById` / `exists` no longer return soft-deleted rows (all reads agree;
  use `findDeletedItems` for the trash). The `FluentDb` facade passes `orderBy` (and `where` for `findValidItems`).
* Serialization: UTC dates keep `isUtc`; rows without type metadata (raw SQL, older versions) are restored from column
  kinds; `bool` / `DateTime` / enum / `Duration` work as query arguments; raw maps no longer contain `_fs_metadata` or
  archived columns; `fromCacheJson` type errors and non-encodable values report the field and a hint.
* Relations: references (`author`, `editor`) are stored on the model instead of overwriting the referenced rows;
  deleting a model no longer deletes unrelated rows; many-to-many links survive auto-increment ids; shared
  instances are saved once; self-references (trees) save and load; reading no longer runs queries per row.
* Table rebuilds (renames / type changes) no longer cascade-delete child rows: foreign keys are switched off
  outside the schema transaction and checked afterwards.
* Provider registry: real per-database indexes (no duplicates, no linear scans); `modelType` is cached.
* SQL keywords (`order`, `group`, ...) can be used as table/column names.
* Primary key auto-correction is actually applied; FK clauses no longer overwrite a column's `customSql`.
* `ExecutionPolicy` value equality; single default chunk size.
* `closeAll()` after a failed `init`; `dropDatabase` path; duplicated invalid-name message.
* A unique index over duplicate data no longer breaks `init` (error with a hint instead).

## 0.0.1

* Initial release.
