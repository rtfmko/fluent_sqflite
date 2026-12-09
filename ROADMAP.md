# fluent_sqflite: roadmap (proposal, 2026-11-15)

A review of structure, visibility, usability and architecture, turned into ordered work. Every item says what to
watch for, so the chance of breaking something while doing it is small.

This file is a **proposal**. `TODO.md` stays the list of agreed work: an item moves there once it is accepted.
Items already in `TODO.md` are marked *(TODO)* and only get their "watch out" notes here.

State at review time: `fvm dart analyze` clean; line coverage 99.1 % (`coverage/lcov.info` of 2026-11-05); no
`TODO` / `FIXME` in `lib`; 112 test files. The full test suite was not run for this review (only `test/utils`).

## 1. Assessment

| Area | Verdict | In short |
|---|---|---|
| Structure | good | `lib/src` by component, tests mirror it, barrels per area. Weak spot: a few very large files. |
| Visibility | good, but fragile | Internals are hidden by name in `lib/fluent_sqflite.dart` (opt-out). A new name is public unless someone remembers to hide it. |
| Usability | good for calls, weaker for declarations | Calls are short and consistent. Column names, relation names and ordering are strings; a provider needs three overrides. |
| Architecture | sound rules, weakly enforced | Engine rules, transactions, errors and issues are well thought out. They are kept by convention and tests, not by library boundaries. |

### What is strong (keep it)

- One error hierarchy with code + hint; issues as data (`FluentIssue`) instead of free-text logs.
- The engine's scheduling rule is simple to state (a write is a barrier, only reads are reordered).
- Schema sync never drops data implicitly; planning runs the real sync in a rolled-back transaction.
- Model mixins gate the API at compile time (trash calls only on `FluentSoftDeletable`, relation calls only on
  `FluentRelations`).
- Tests use the same helper package that apps get.

### Findings

**Structure**

- S1. One Dart library holds the whole provider: `fluent_provider.dart` + 22 `part` files, about 10 900 lines and
  about 290 private functions. In Dart, private means library-private, so every `_helper` is visible from all 22
  files. Nothing stops schema code from calling relation-writer internals.
- S2. `FluentEngine` is one class of 1 366 lines with 97 private members (queue, merging, read pool, change events,
  stats flushing, pause / shutdown).
- S3. Largest files: `fluent_schema_sync.dart` 1 575, `fluent_relation_graph.dart` 1 482, `fluent_db.dart` 1 268,
  `fluent_crud_helper.dart` 1 158.
- S4. The engine library is named `fluent_sqlite_internal.dart` (the package is `fluent_sqflite`), and it imports
  `package:flutter/material.dart` only for `TimeOfDay`.

**Visibility**

- V1. The public file exports whole barrels and hides names. Forgetting one `hide` publishes an internal type.
  `docs_test` catches a new *type* that is not documented for agents, but not new public *members*, extensions or
  top-level functions.
- V2. The same API exists three times by hand: `FluentProvider` methods, `FluentDb.*<T>` statics (about 70), model
  extensions in `fluent_extensions.dart`. Nothing checks that a new parameter reached all three.
- V3. `FluentStorable` puts many members on the user's domain class: `key`, `indexes`, `checks`, `migrations`,
  `primaryKey`, `primaryKeys`, `tableConfig`, `enumValues`, `missingColumns`, `withoutRowId`, `expiryColumn`,
  `formatToString`, plus `relations`, `deletedAt`, `createdAt`, `updatedAt` from mixins and `save` / `update` /
  `delete` / `exists` / `refresh` / `restore` / `attach` / `detach` from extensions. A model that needs its own field
  called `key` or `checks` gets a confusing compile error.
- V4. Public names without the `Fluent` prefix: `ExecutionPolicy`, `SQLiteCacheSize`, `SQLiteJournalMode`,
  `SQLiteSynchronous`, `MigrationPlanCallback`.

**Usability**

- U1. Columns and relations are strings everywhere (`FluentFilter.eq('done', false)`, `related('comments')`,
  `updateById(1, {'done': true})`). A typo fails at run time.
- U2. Ordering has two forms: `find(orderBy: 'created_at DESC')` (direction inside the string) and
  `findPage(orderBy: 'created_at', descending: true)`.
- U3. A provider needs a subclass with `tableName`, `modelSample`, `fromCacheJson`, and for background mapping a
  fourth override, `isolateFactory`, that repeats `fromCacheJson`.
- U4. The one-database case is verbose: `FluentDb.init([FluentGroup(dbKey: FluentDbKey('app'), providerList: [notes])])`.
- U5. `FluentFilter` has no general `not`, no case-insensitive comparison, no column-to-column comparison, no JSON
  path. `contains` / `startsWith` / `endsWith` use `LIKE`, which folds case for ASCII only (Cyrillic and other
  scripts stay case-sensitive) and nothing tells the user.
- U6. Naming drift: `buildJson` on the model, `fromCacheJson` on the provider, `fromJson` by convention on the model;
  `providerList` in `FluentGroup`.

**Architecture**

- A1. State is global: `FluentDb._instance`, `FluentEngine()`, `FluentAnalyzer()`, `FluentTuner()`, the statics of
  `FluentLog`, `FluentStorable._schemaCache` (keyed by `Type`). One runtime per isolate, tests need `reset`, and a
  second isolate (background task, push handler) has no defined behaviour.
- A2. The database factory is fixed: `fluent_db_lifecycle.dart` calls the global `databaseFactory` directly and `lib`
  imports `dart:io`. Encryption, desktop and web all need this to be a setting first.
- A3. `pubspec.yaml` declares no `platforms`; the README names Android and iOS; all tests run on FFI on Windows. All
  four "Device checks" of `TODO.md` are open, so analyzer and tuner thresholds are not measured on devices yet.
- A4. `packages/fluent_sqflite_benchmark` imports `package:sqflite_common/src/...`; a minor sqflite release can
  break it.
- A5. There is no CI, so analyze, tests and coverage depend on manual runs.

## 2. Rules for every change

Read before starting any item. Most mistakes in this code base come from one of these.

1. **Guard first, change second.** If the item touches an area without a test that would fail on the mistake you
   fear, write that test first and see it pass on the old code.
2. **Moves and logic never share a change.** Splitting a file is a pure move (same code, same order, tests green).
   Behaviour changes come in a separate step.
3. **Three mirrors.** A new or changed public call goes into the provider, the `FluentDb` static and the model
   extension, with the same parameter names and defaults.
4. **Public or hidden, decided on purpose.** A new top-level name is either exported from the matching barrel and
   documented (guide, skill, `doc_examples_test`), or added to the `hide` list.
5. **Writes.** Use `_write` / `_runInTransaction`, never `db.transaction`. A syncable table is written only through
   `_setRows` / `_writeRows` / `_hardDeleteWhere`. A write that changes other tables calls `FluentEngine.touch`.
6. **Reads.** Every read goes through `_visibility()`; code in a read task never writes.
7. **SQL.** Identifiers are always quoted; keys go through `keyFilter` / `keysFilter`; arguments go through
   `_sqlArgs`; key lists are chunked.
8. **Schema.** Anything a full sync reads must be part of the fingerprint, or the fast start will skip it.
9. **Errors.** Typed `Fluent*Exception` with a hint, logged once; a wrong call with a safe fallback reports a
   `FluentIssue` and continues. A new issue kind gets a row in `doc/ai/issues.md`.
10. **Renames.** A row in `doc/ai/migrations.md` for every rename or removal, in the same change.
11. **Tests.** `timeout 300` per file, `@Timeout` on files that wait, `db.settle()` and `db.clock` instead of
    delays. A hung `flutter_tester.exe` is killed at once.
12. **Time.** Only `FluentClock`.

### High-risk zones

| Zone | Why it is easy to break | Before touching it |
|---|---|---|
| Engine queue and merging | Order of operations is the contract; a merge that reorders is silent data corruption | Add a randomized order test (item 2.2) first |
| Schema sync and fingerprint | A missed fingerprint input means a change is never applied; a wrong rebuild loses rows | Test with `persistent: true` and `restart(...)`, and with `planMigrations` |
| Relation graph (`_decideAuto`, legacy names) | Decisions depend on all declarations together; 1.x names must still resolve | Run the whole `test/provider/relations` folder, not one file |
| Sync versions and tombstones | One write that skips the row writer makes a row invisible to push | Check `pendingChanges` in the test of every new write path |
| Deferred filter conditions | Markers are renumbered by `and` / `or`; fingerprints drive read collapsing | Test the new condition combined with `related` and `search` on both sides |
| Row plan / isolate mapping | The plan must stay sendable; a captured provider fails only with big lists | Test above `sliceAfterRows` and with `isolateFactory` |
| Transaction scope | Nested calls join with a SAVEPOINT; a direct transaction deadlocks | Test the call inside `FluentDb.transaction` and inside a nested one |

## 3. Work, in order

### Phase 0: safety net

Nothing in later phases should start before 0.1 – 0.3.

- **0.1 CI** *(TODO)*: analyze + tests + coverage for the library and both packages.
  - Watch out: one job per package (parallel `flutter test` runs in one checkout fight over `sqlite3.dll`); a hard
    job timeout; FVM version from `.fvmrc`; fail when coverage drops, not on an absolute number.
  - Done when: a pull request with a failing test or an analyzer issue is red.
- **0.2 Public API snapshot test** (V1): a test that builds the list of exported names and their public member
  signatures and compares it with a checked-in file.
  - Watch out: generate from source the same way `docs_test` reads the `hide` list, so the two cannot disagree;
    the failure message must say "update the snapshot and `doc/ai/migrations.md`".
  - Done when: adding a public method to an exported class without updating the snapshot fails.
- **0.3 Mirror parity test** (V2): for every public method of the provider API, the `FluentDb` static (and the model
  extension where one exists) has the same named parameters and defaults.
  - Watch out: keep an explicit allow-list for intended differences (`dbKey` on statics, the model itself on
    extensions), so the test does not get switched off the first time it is inconvenient.
- **0.4 Repository state**: `example/` is untracked while `llms.txt` and the README link to it, and `TODO.md` still
  says the example is "decided: later". Include `example/` in the 2.0 commit and correct the `TODO.md` line.
- **0.5 Open bugs** (`KNOWN_BUGS.md`): 2 (weight of an unfiltered `find`) and 4 (maintenance timers outside
  `FluentClock`) are small; then 3 (cursor value check) and 1 (UTC flag).
  - Watch out for 2: the weight feeds the aged priority of reads; assert order in an engine test, not the number.
  - Watch out for 4: the timers must still never throw outside a Future (principle 6), and `close` must cancel them.

### Phase 1: API before the 2.0 freeze

2.0 is the breaking window, so naming and call shape come before internal refactoring.

- **1.1 Typed columns** (U1). A `FluentColumn<T>` value that the model declares once and every call accepts:
  `Note.done.eq(false)`, `orderBy: Note.createdAt.desc`. Strings stay valid.
  - Watch out: the column object must carry only the name (and type for the checker); value conversion stays where
    it is (`FluentFilterArgs` per column, `_sqlArgs`). Design it so the planned generator can emit exactly the same
    constants; otherwise it is designed twice. Do not derive the column name from the Dart field name outside
    `FluentUtils.toSnakeCase` (legacy names).
  - Done when: a typo in a column is a compile error in `doc_examples_test`.
- **1.2 One ordering form** (U2). `FluentOrder` (`FluentOrder.desc('created_at')`, a list for several columns)
  accepted by `find`, `watch`, `findMaps`, `findPage`; the string form stays.
  - Watch out: `_checkedOrderBy` remains the only place that turns ordering into SQL; `findPage` builds its cursor
    from the ordering, and the query shape (`TableHelper.shape`) and read-collapsing fingerprint include it. The
    same ordering in both forms must give the same shape, or the stats split in two.
- **1.3 Filters** (U5).
  - `FluentFilter.not(filter)`. Watch out: SQL three-valued logic: `NOT (a = 1)` does not return rows where `a` is
    `NULL`. Decide and document the behaviour, and test it. Deferred markers inside `not` must be renumbered like
    in `and` / `or`.
  - Case-insensitive text (`ignoreCase: true`). Watch out: SQLite's `lower()` and `LIKE` are ASCII-only and sqflite
    cannot register functions, so a correct answer for other scripts needs either the FTS index or a stored
    lower-case column kept by the row writer. Until then: an analyzer hint when a `LIKE` value contains non-ASCII
    letters ("use `search`").
  - Column-to-column comparison and JSON path (`json_extract`). Watch out: both must go through identifier quoting;
    a JSON path is a value, never concatenated into SQL.
- **1.4 Provider without a subclass** (U3): `FluentProvider<Note>.table('notes', sample: ..., fromJson: Note.fromJson)`
  and one mapping function instead of `fromCacheJson` + `isolateFactory`.
  - Watch out: the registry allows one provider class for several tables (`allByProvider`, `ambiguousProvider`):
    with a shared class, lookups by provider type become ambiguous for everyone, so look up by table. The row plan
    must stay sendable: a closure that captures state cannot go to an isolate; detect that and fall back to the UI
    isolate with an issue instead of failing.
- **1.5 Short start for one database** (U4): `dbKey` optional with a fixed default.
  - Watch out: the default file name can never change after release (a changed default opens an empty database).
    Pin it with a test and a comment.
- **1.6 Names** (V4, U6, S4): `Fluent` prefix for the five names in V4; one word family for model ↔ row mapping;
  rename `fluent_sqlite_internal.dart`.
  - Watch out: one rename per change, done with the language server (references in docs, skills and tests are plain
    text: search them too); a `doc/ai/migrations.md` row each; the copies of that file in the upgrade skill must stay
    identical (`docs_test`).
- **1.7 Reserved member names** (V3): a section in `doc/models.md` listing every member the library adds to a model,
  and a test that fails when the list and the code differ.
  - Not proposed now: moving table metadata off the instance. It is a large break and belongs to the generator era.

### Phase 2: architecture hardening

No behaviour change in this phase. Each step is a pure move guarded by the existing tests.

- **2.1 Split the provider library** (S1, S3) by extracting pieces that need no provider state into their own
  libraries with explicit inputs: the relation graph builder (declarations + schemas → links), the schema differ
  (model + snapshot → `FluentSchemaChange` list, separate from the code that applies it), SQL builders.
  - Watch out: `_FluentRowPlan` and `_plan` stay in the class (extensions only know the static `T`). After a split,
    private helpers become unreachable from the other side: resist making them public; pass values in. One file per
    change. Coverage must not drop: a drop means a branch was lost in the move.
- **2.2 Split the engine** (S2): scheduler (queue order, merging), executor (connections, read pool), change
  publishing, stats flushing.
  - Watch out: write a randomized test first: random mixes of reads and writes on two databases, asserting that
    writes run in call order, nothing overtakes a write, and a failed merged batch falls back call by call. Hooks
    stay wrapped (`_observe`). Zone keys (`_runningTaskKey`, read / transaction scopes) must be the same objects
    after the split.
- **2.3 One runtime object** (A1): keep the static facade, move all state into one object it owns, so `reset` is
  "create a new one" and a second isolate can build its own.
  - Watch out: `FluentStorable._schemaCache` is keyed by model `Type`, while one model type may serve several
    tables. Check that different table settings cannot share an entry before moving it. Statics captured in
    closures (timers, stream controllers) must be closed by the old runtime, or tests leak across files.
- **2.4 Pluggable database factory** (A2): a factory setting on `FluentConfig` / `FluentGroup`; no direct use of the
  global `databaseFactory`; `dart:io` behind a conditional import.
  - Watch out: the read pool opens extra read-only connections to the same file. In-memory databases, encrypted
    databases (every connection needs the key) and web (one connection) each need their own rule. `deleteDatabases`,
    `resolvePath` and the "is this a new database" check go through the same factory. WAL pragmas do not exist on web.
- **2.5 Own statement hook** *(TODO)* (A4): replace the `sqflite_common/src` import in the benchmark and give
  `fluent_sqflite_test` a query counter.

### Phase 3: platforms and devices

- **3.1 Declare `platforms`** in `pubspec.yaml` and add a desktop test job (FFI) to CI (A3).
- **3.2 Device checks** *(TODO)*: benchmark on Android and iOS, analyzer thresholds, tuner levers, FTS4.
  - Watch out: change a default only with numbers from at least two device classes; record the numbers next to the
    constant. A tuner lever that does not help on devices is switched off by default, not removed.

### Phase 4: new features

Ordered by value for effort. Each one is checked against "can a user without SQL do this?".

| # | Feature | Watch out |
|---|---|---|
| 4.1 | Backup / restore *(TODO)* | `VACUUM INTO` cannot run inside a transaction: run it as a write barrier through the queue. Restore must close the read pool first, then take the full schema sync (the file is "DDL from outside"), and reset or keep sync state on purpose. |
| 4.2 | Database from an asset; JSON import / export per table | Never overwrite an existing file. Import goes through `_writeRows` (sync versions, timestamps, relations); export respects visibility unless asked otherwise. |
| 4.3 | Sync triggers: `autoSync` driven by a stream the app supplies (connectivity, app resume, interval) | No plugin dependency in the core. One sync per provider at a time already holds: reuse it. Errors from a trigger have no caller: `FluentLog.report`, never an uncaught error. Cancel on `close`. |
| 4.4 | Second isolate (background tasks, push handlers) | Needs 2.3. The write barrier is per isolate, so `SQLITE_BUSY` becomes possible: map it to a typed error and retry with `fluent_retry`. Change events do not cross isolates: say so, or bridge them through a port. |
| 4.5 | Encryption add-on *(TODO)* | Needs 2.4. Keys never in logs (`FluentLog.redact`), stats or issue texts. Migrating a plain file to an encrypted one is a copy, with the original kept until the copy is verified. |
| 4.6 | Search follow-ups *(TODO)* | Per-column weights and snippets change the FTS table: they are schema, so part of the fingerprint. |
| 4.7 | Code generation *(TODO)* | After 1.1 and 1.4, emitting the same typed columns. Generated and manual models must behave the same: run the shared tests against both. |
| 4.8 | DevTools extension *(TODO)* | Service extensions only in debug / profile. Read-only queries go through the existing read-only check. Never show SQL arguments unless `showSqlArguments`. |
| 4.9 | Migration check and pre-launch check scripts *(TODO)* | Reuse `planMigrations` and `FluentLog.captureIssues`; no second implementation of the checks. |

## 4. Definition of done (every item)

- [ ] A test fails without the change and passes with it; the file has a timeout.
- [ ] `fvm dart analyze` clean; coverage not lower than before.
- [ ] Provider, `FluentDb` static and model extension agree (0.3).
- [ ] Public names exported or hidden on purpose; API snapshot updated (0.2).
- [ ] Guide (`doc/*.md`), the matching skill and `test/docs/doc_examples_test.dart` updated.
- [ ] Renames / removals have a row in `doc/ai/migrations.md`; new issue kinds a row in `doc/ai/issues.md`; new
      error codes in `doc/ai/error-codes.md`.
- [ ] The item moved from `TODO.md` to `FIXED_ISSUES.md`.
