---
name: fluent-sqflite-setup
description: >-
  Use when the user configures or controls fluent_sqflite databases: FluentDb.init and FluentGroup (several databases,
  dbKey, inMemory, readOnly prebuilt files, directory, removedColumns, archiveRetention, resetOnSchemaError,
  autoRelationFallback, onMigrationPlan), the three settings levels FluentConfig / FluentDbConfig / FluentTableConfig
  (SQLite pragmas journalMode, synchronous, cacheSize, busyTimeout, foreign keys, highIntegrity, read connections,
  isolate mapping, watchdogs, maintenance intervals), FluentDiagnostics and FluentTuning, ExecutionPolicy priorities,
  pauseQueue / resumeQueue (file backups), and the lifecycle: isOpen, configure, close, restart, deleteDatabases.
license: Apache-2.0
metadata:
  package: fluent_sqflite
  version: "2.0.0"
---

# fluent_sqflite: setup, settings and lifecycle

Imports: `package:fluent_sqflite/fluent_sqflite.dart`; column types, converters and migrations are in `schema.dart`,
logging, diagnostics and tuner settings in `diagnostics.dart`.

## Rules

- `await FluentDb.init([...])` once, before `runApp` and before any database call
  (after `WidgetsFlutterBinding.ensureInitialized()`). Calls before it fail with `notInitialized`.
- One `FluentGroup` per database file. Every provider a relation uses must be in the same group.
- Settings live on three levels; the narrower one wins: table (`FluentTableConfig` on the model) → database
  (`FluentGroup(config: FluentDbConfig(...))`) → global (`FluentDb.init(config: FluentConfig(...))`). Override fields
  are `null` by default on the narrower levels.
- Keep the defaults (WAL, `synchronous: normal`, foreign keys on) unless there is a measured reason. A crash or a kill
  loses nothing, a power loss can lose the last commits (new saves too). Data that must survive it, such as payments:
  `FluentDbConfig(synchronous: FluentSynchronous.full)` on that database (slower writes, WAL stays).
- `resetOnSchemaError: true` deletes the database when it is damaged or its schema cannot be applied: only for caches that can be downloaded again.
- Never copy, replace or delete the database file while it is in use: `FluentDb.backup` to copy it, `deleteDatabases` to remove it.
- Wrong settings never crash the app: the library falls back to a safe value and reports a `configFallback` warning.

- Never call `FluentDb.close` / `restart` / `deleteDatabases` inside a transaction or provider callback (ignored,
  `ignoredCall`). `ExecutionPolicy get policy` on a provider sets the default of its calls. `bigValueBytes` (a table with big values on Android: read them in chunks at once), `fullFileCheck`
  (Android, default `true`: every page is checked before a file opens, 1 to 10 ms per MB; `false` risks the whole file on damage and warns with `fileCheckOff`), `batchKeys`
  (`FluentBatchKeys.fromRows` default / `fromModels`) chooses where merged lookups read their keys.

## Opening databases

```dart
abstract final class AppDb {
  static final FluentDbKey main = FluentDbKey('main');   // letters, digits and _ only (it is the file name)
  static final FluentDbKey cache = FluentDbKey('cache');
}

await FluentDb.init([
  FluentGroup(dbKey: AppDb.main, providerList: [users, posts], config: FluentDbConfig.highIntegrity, onMigrationPlan: (plan) => !plan.losesData),
  FluentGroup(dbKey: AppDb.cache, providerList: [images], resetOnSchemaError: true, config: const FluentDbConfig(trashRetention: Duration(days: 1))),
], config: const FluentConfig(diagnostics: FluentDiagnostics.recommend));
```

| `FluentGroup` | Meaning |
|---|---|
| `dbKey`, `providerList` | the database (optional for a single one: `fluent.db`) and its tables |
| `config` | `FluentDbConfig` of this database |
| `directory` | folder of the file (default: the platform's databases folder; a relative one lies under it) |
| `inMemory` | no file; gone on close (tests, throw-away caches) |
| `readOnly` | open a prebuilt file as it is: no schema sync, no maintenance (`databaseNotFound` when missing) |
| `removedColumns` | `FluentColumnRemoval.archive` (default: keep the data) or `drop` |
| `archiveRetention` | how long archived columns stay (default 30 days; `null`: keep) |
| `historyLimit` | schema history entries kept per table (default 100) |
| `resetOnSchemaError` | recreate the file when it is damaged or its schema cannot be applied (never for a full disk, an I/O error, a busy or read-only file, a refused `onMigrationPlan`) |
| `autoRelationFallback` | kind of `auto` lists without any signal (default `manyToMany`) |
| `onMigrationPlan` | decide on the schema changes before a start applies them (see the schema skill) |

With several databases, statics take `dbKey:` when a model lives in more than one (`FluentDb.find<Post>(dbKey: ...)`);
`FluentDb.transaction(dbKey: ...)` covers one file.

## Settings

| `FluentConfig` (global) | Default | Meaning |
|---|---|---|
| `diagnostics` | `FluentDiagnostics.recommend` | what is measured, suggested, tuned (below) |
| `defaultPolicy` | `ExecutionPolicy()` | policy of calls that set none |
| `readConnections` | `null` (2, or by cores with tuning) | read-only connections per database (WAL only) |
| `sliceAfterRows`, `frameBudget` | 300, 4 ms | lists mapped on the UI isolate yield to frames |
| `transactionWatchdog` | 2 s | a transaction idle this long (no database call: it waits for something outside it) gets the reads waiting for it (with a warning) |
| `committedReadTimeout` | 30 s | sync reads wait this long for a transaction, then fail with `databaseBusy` (transient) |
| `pauseWatchdog` | 60 s | a forgotten `pauseQueue` is resumed |
| `trashPurgeInterval`, `trashRetention` | 24 h, 7 days | the trash is emptied of rows older than the retention |
| `optimizeInterval` | 6 h | `PRAGMA optimize` while idle |
| `indexReferences` | `true` | index relation reference columns |
| `autoRelations` | `true` | `buildJson` fields holding models become relations |
| `fullText` | `FluentFullText.auto` | `auto` (FTS5, else FTS4), `fts4` (same everywhere, unranked), `off` (search with LIKE) |
| `escapeNul` | `null` (yes with sqflite's own factory) | iOS / macOS: keeps a text with a NUL whole; set `true` when the app wraps `databaseFactory` |

| `FluentDbConfig` (per database) | Default | Meaning |
|---|---|---|
| `journalMode` | `FluentJournalMode.wal` | `wal` (parallel reads), `delete`, `truncate`, `persist`, `memory`, `off` |
| `synchronous` | `FluentSynchronous.normal` | `off`, `normal` (the file is safe with WAL, the last commits not on a power loss), `full` (every commit is written), `extra` |
| `cacheSize` | about 10 MB | `FluentCacheSize.megaBytes(20)`, `.kiloBytes(...)`, `.pages(...)` |
| `busyTimeout` | `null` (no limit) | total wait of one call for a file another connection holds; `databaseLocked` warning after 5 s and every 30 s; a duration fails with `databaseBusy` after it, `Duration.zero` at once; `close` / `restart` / `deleteDatabases` cancel waiters (`FluentCancelledException`) |
| `enableForeignKeys` | `true` | relation deletes rely on it (off: the library cleans dangling references) |
| `tempStoreInMemory` | `true` | sorting / grouping temp data in memory |
| `readConnections`, `trashRetention`, `indexReferences`, `autoRelations`, `fullText`, `diagnostics` | `null` | override the global value |

`FluentDbConfig.highIntegrity` = `journalMode: delete, synchronous: full, tempStoreInMemory: false`.

| `FluentTableConfig` (on the model) | Meaning |
|---|---|
| `dateTimeFormat` | `FluentDateTimeFormat.timestamp` (default, epoch ms), `timestampMicros` (epoch µs, exact) or `iso8601` text |
| `storeEnumsAsNames` | enums stored by name (default) or index |
| `serverKey` | columns that match server rows (sync) |
| `serverVersion` | nullable column with the server's version of a row, for servers that detect conflicts (optional) |
| `trashRetention`, `indexReferences`, `autoRelations`, `fullText` | override the database / global value |

```dart
@override
FluentTableConfig get tableConfig => const FluentTableConfig(trashRetention: Duration(days: 90));
```

`FluentDb.configure(FluentConfig(...))` replaces the global settings at run time (timers restart). `init(groups)` and
`planMigrations(groups)` without `config:` keep the settings in use (last `configure` / `init(config:)`), not the defaults.
An `init` after a queued `close` / `restart` runs in call order. Zero or negative `trashPurgeInterval`, `optimizeInterval`,
`pauseWatchdog`, `transactionWatchdog` fall back to the defaults (`configFallback`); `null` switches them off.

## Diagnostics and the tuner

`FluentDiagnostics(hints:, hintsInRelease:, costModel:, tuning:)`; presets `none` (nothing measured), `quiet` (measure,
no hints), `recommend` (default: hints with code to copy), `auto` (also `tuning: FluentTuning.full`).
`FluentTuning` levers, each switchable: `indexes` (+ `maxIndexes`), `readConnections`, `memory`, `background`,
`checkpoints`, `frameBudget`; presets `off`, `full`, `noIndexes`; `FluentTuning.full.copyWith(indexes: false)`.
Every change of the tuner is a `tuned` issue and is taken back (`tuningReverted`) when it fails or does not help.

## Scheduling

Calls run through one queue per database. Writes keep call order and run alone; reads between two writes run in
parallel (read connections) by priority. `ExecutionPolicy(priority:, cancelIfDuplicate:)` on a call, on the provider
(`@override ExecutionPolicy get policy`) or globally (`defaultPolicy`); presets `ExecutionPolicy.fast` (priority 10,
the UI waits), `background` (-10, prefetch), `fresh` (never answered by an identical read in flight). There are no
timeouts: a started operation is never abandoned.

```dart
await FluentDb.backup(backupPath, dbKey: AppDb.main);   // pause + checkpoint + VACUUM INTO + resume (also on errors)
await FluentDb.checkpoint(dbKey: AppDb.main);           // merge the WAL into the .db file (true = complete)
```

With WAL a pause alone is not enough for a file copy: the newest rows are in the `-wal` file and a copy of the `.db`
file is empty or stale. Use `backup`. Restore: `FluentDb.close()`, `FluentDb.deleteDatabases()` (also removes
`-wal` / `-shm`), write the backup file to the database path, `FluentDb.init` again.

Known limits: backs up one database file, not all account data; restore is a manual recipe. SQLite before 3.27 (Android 10 and older) has no `VACUUM INTO`: the file is copied there, which assumes no other writer (another isolate, background worker or process) during the copy.

`execute` runs PRAGMAs and `RETURNING` statements as queries and refuses `BEGIN` / `COMMIT` / `SAVEPOINT` (use
`FluentDb.transaction`) and several statements in one call (Android and iOS would run only the first); the same
holds for one string of a migration's `rawSql`.

## Databases of a package: FluentSpace

Writing a **package** (not an app)? Never call `FluentDb.init` there: it shares names, accounts and `close` with the app.

```dart
// lib/src/db.dart, not exported; the name is the package name
final FluentSpace db = FluentSpace('acme_analytics');              // once: a second one fails (spaceTaken)
await db.init([FluentGroup(dbKey: FluentDbKey('main'), providerList: [EventProvider()])]);
await event.save();                    // finds the space by the model class, also FluentDb.find<Event>()
await event.save(space: db);           // needed when the class is stored in several places (ambiguousProvider)
await db.transaction(() async {});     // db has the calls of FluentDb: find, save, watch, signIn, autoSync, close, ...
```

- `private: true`: only `db` and `space: db` reach its models. `previousName: 'old_name'`: takes the files of a renamed
  package over (`''`: of a version that used `FluentDb.init`; a file moves only when all its tables are the group's, else
  `previousFilesKept`).
- `space: FluentSpace.app` names the databases of `FluentDb.init`.
- Background sync of a package: `FluentBackgroundSync.register(setup, space: db)` (the sync skill); no task of its own.
- A relation cannot point into another space (`invalidRelation` at `init`): store the id as a plain column.

## Adding databases while the app runs

```dart
await FluentDb.addGroups([FluentGroup(dbKey: FluentDbKey('chat'), providerList: [MessageProvider()])]);
await FluentDb.addProviders([CouponProvider()], dbKey: FluentDbKey('shop'));   // new tables in an open database
```

Not inside a transaction; give the same groups / providers to the background worker's `setup`. A second `FluentDb.init` with
other databases also opens them, but warns (`secondInit`).

## Lifecycle and maintenance

```dart
FluentDb.isOpen();                              // init completed (or isOpen(dbKey: ...))
await FluentDb.restart(update: (groups) => [...groups, FluentGroup(dbKey: extra, providerList: [notes])]);
await FluentDb.deleteDatabases(dbKey: AppDb.main); // delete this file, reopen empty (reopen: false keeps it closed)
await FluentDb.close();                         // running calls finish; queued ones of a paused queue (or still
                                                // queued after drainTimeout) fail; later calls fail with engineClosed
await FluentDb.clearExpired<Session>();          // delete rows past timeToLive now (reads hide them anyway; done at start)
await FluentDb.cleanOrphans();                   // rarely needed: dangling references with foreign keys off
```

At start the library synchronizes the schema (three reads when nothing changed), removes expired rows and empties
old trash; later it purges the trash every `trashPurgeInterval` and runs `PRAGMA optimize` while idle. A failing
database closes the others opened by the same `init` and reports `initFailed`.
