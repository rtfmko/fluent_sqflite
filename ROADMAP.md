# fluent_sqflite: roadmap

State on 2026-12-20, version **2.0.0-dev.8** plus dev.8.1 changes (not yet committed). Plan: dev.8 → Mac checks → dev.8.1 → dev.9 → dev.10 / dev.10.1 → 2.0.0. `TODO.md` holds the agreed work in detail, `KNOWN_BUGS.md` the open
bugs (none open) and known limits, `FIXED_ISSUES.md` the history.

Legend: ✅ done · 🟡 partly done · ⬜ not started.

## 1. Done so far

| Version | What it brought |
|---|---|
| 2.0.0-dev.1 | Rework of the whole library: schema sync v2, relations, typed errors with hints, issues as data, analyzer and tuner. |
| 2.0.0-dev.2 | Fixes from audit 2 and the known bugs of dev.1. |
| 2.0.0-dev.3 | Stress round, guarantees round (G1–G31), performance work. |
| 2.0.0-dev.4 | Sync engine 2 (outbox, `autoSync`, background workers with a lease), the `fluent_sqflite_background` package, mutation audit, checks of raw SQL. |
| 2.0.0-dev.5 | Secrets store (`FluentSecrets`, platform keys), background secrets, iOS checks on a Mac, iOS SQLite fixes, the `example/` app. |
| 2.0.0-dev.5.1 | First run of the library's suite on an Android phone: damaged files are refused before open, rows over 2 MB are reported, big reads go through cursor pages. |
| 2.0.0-dev.5.2 | Fixes from the dev.3 / dev.4 audit (25 items) and the dev.5 review; the device suite with the audit tests; the iOS simulator report. |
| Unreleased (2026-12-09) | From the iOS simulator report: column names checked against the real table on `DQS=3` phones, an empty `EXPLAIN` plan falls back like an error, `-wal` / `-shm` after close is a known iOS limit (no leak). Device suite: desktop-only and repository-file tests skipped on phones, per-platform FTS4 / NUL, 4 order-dependent tests fixed. |
| 2.0.0-dev.6 | Accounts: several signed-in users over the whole library (sign-out drains, move, status, sync and background workers). |
| 2.0.0-dev.7 | Public API phase 1: split public imports, `Fluent` names, mirror parity, typed columns, `FluentOrder`, new filters, `findOne`, `allOf` / `anyOf`, CI. |
| 2.0.0-dev.8 | Limits, audits and speed (uncommitted): sliced writes and reads for the UI, push and reopen costs, `FluentStatementCounter`, `backfill`, composite keys on Android, a mutation audit of the suite, the NUL warning for iOS, device-suite fixes. |

## 2. Next

### Now: confirm on devices

- 🟡 Run the device suite again with the 2026-12-09 fixes: Android (Samsung S22 Ultra) done, every area green except
  the two known 2 MB-row limits of mapping; the iOS simulator is left.
- ⬜ iOS on a real iPhone: a background fetch started from Xcode
  (`_simulateLaunchForTaskWithIdentifier:@"fluent_sqflite.sync.periodic"`).
- ⬜ workmanager_android still applies the Kotlin Gradle Plugin: follow its update.

### dev.6: several users over the whole library

- ✅ Done (accounts, sign-out drains, move, status, accounts in sync and background workers); see `CHANGELOG.md`.

### dev.7: public API, phase 1

- ✅ Split public imports, `Fluent` names, mirror parity, default `dbKey`, `FluentProvider.table`, typed columns,
  `FluentOrder`, new filters, `findOne`, reserved member names, dev.6 tails.
- ✅ CI: the workflow is in `.github/` (it was hidden by `.gitignore` until dev.8); the first runs on GitHub are left.

### dev.8

- ✅ Limits, fixes and audits (`TODO.md`, "dev.8"), the analyzer infos among them; the owner makes one commit.
- ✅ Mac checks done (2026-12-20): macOS suite, iOS simulator device suite and probes, Samsung suite, `dart doc`; D6 fixed (`skipped: appActive`); isolate removed (dev.8.1).
- ⬜ Left for a real iPhone and real workers (see `TODO.md`, "Device checks"): background fetch, locked phone, restore, benchmark in a profile build, D6 with a real workmanager worker.

### dev.8.1

- ⬜ Fixes from the Mac checks, pushed from the Mac.

### dev.9

- ⬜ Offline-first (limits A8, B3, C6, D1).

### dev.10 and dev.10.1

- ⬜ Not written down in this repository yet (the plan file is outside it): fill in from the plan.

### Before 2.0

- ⬜ CI: analyze + tests + coverage; a scheduled fuzz run (`FLUENT_FUZZ=500`). See 0.1 below.
- ⬜ Review the guide (`doc/*.md`) together; API reference (`dart doc`) and architecture notes.
- ⬜ Publishing: packages depend on `fluent_sqflite: 2.0.0` instead of a path; versions `2.0.0-dev.N` → `2.0.0`.

### Device measurements

- 🟡 `FluentBenchmark` on real devices and tuning of the defaults: Android done (2026-12-08), iOS left.
- ⬜ Analyzer thresholds: false positives on a real device.
- ◐ UI-stall benchmark of the sync engine on a queue of 10 000+ entries: desktop done (`test/stress/sync_ui_stall_test.dart`: longest stall 44 ms writing, 9 ms sending, independent of the queue size); Android left.
- ⬜ Tuner levers measured on real devices.
- ✅ Big reads in cursor pages (Android); FTS4 path checked on Android.

## 3. Review of 2026-11-15: findings

A review of structure, visibility, usability and architecture. Its work items are in section 5 with their status.

| Area | Verdict | In short |
|---|---|---|
| Structure | good | `lib/src` by component, tests mirror it, barrels per area. Weak spot: a few very large files. |
| Visibility | good, but fragile | Internals are hidden by name in `lib/fluent_sqflite.dart` (opt-out). A new name is public unless someone remembers to hide it. |
| Usability | good for calls, weaker for declarations | Calls are short and consistent. Column names, relation names and ordering are strings; a provider needs three overrides. |
| Architecture | sound rules, weakly enforced | Engine rules, transactions, errors and issues are well thought out. They are kept by convention and tests, not by library boundaries. |

**What is strong (keep it)**

- One error hierarchy with code + hint; issues as data (`FluentIssue`) instead of free-text logs.
- The engine's scheduling rule is simple to state (a write is a barrier, only reads are reordered).
- Schema sync never drops data implicitly; planning runs the real sync in a rolled-back transaction.
- Model mixins gate the API at compile time (trash calls only on `FluentSoftDeletable`, relation calls only on
  `FluentRelations`).
- Tests use the same helper package that apps get.

**Structure**

- S1. One Dart library holds the whole provider: `fluent_provider.dart` + its `part` files. In Dart, private means
  library-private, so every `_helper` is visible from all of them. Nothing stops schema code from calling
  relation-writer internals.
- S2. `FluentEngine` is one large class (queue, merging, read pool, change events, stats flushing, pause / shutdown).
- S3. The largest files: `fluent_schema_sync.dart`, `fluent_relation_graph.dart`, `fluent_db.dart`,
  `fluent_crud_helper.dart`, `fluent_engine.dart`.
- S4. The engine library is named `fluent_sqlite_internal.dart` (the package is `fluent_sqflite`), and it imports
  `package:flutter/material.dart` only for `TimeOfDay`.

**Visibility**

- V1. The public file exports whole barrels and hides names. Forgetting one `hide` publishes an internal type.
  `docs_test` catches a new *type* that is not documented for agents, but not new public *members*, extensions or
  top-level functions.
- V2. The same API exists three times by hand: `FluentProvider` methods, `FluentDb.*<T>` statics, model extensions in
  `fluent_extensions.dart`. Nothing checks that a new parameter reached all three.
- V3. `FluentStorable` puts many members on the user's domain class (`key`, `indexes`, `checks`, `migrations`,
  `primaryKey`, `tableConfig`, ... plus mixin and extension members). A model that needs its own field called `key`
  or `checks` gets a confusing compile error.
- V4. Public names without the `Fluent` prefix: `ExecutionPolicy`, `MigrationPlanCallback`.

**Usability**

- U1. Columns and relations are strings everywhere (`FluentFilter.eq('done', false)`, `related('comments')`). A typo
  fails at run time (on phones the name check now fails it before SQLite, as on the desktop).
- U2. Ordering has two forms: `find(orderBy: 'created_at DESC')` and `findPage(orderBy: 'created_at', descending: true)`.
- U3. A provider needs a subclass with `tableName`, `modelSample`, `fromCacheJson`, and for background mapping
  `isolateFactory`, which repeats `fromCacheJson` (both gone: one `fromJson`, and no isolate since dev.8.1).
- U4. The one-database case is verbose: `FluentDb.init([FluentGroup(dbKey: FluentDbKey('app'), providerList: [notes])])`.
- U5. `FluentFilter` has no general `not`, no case-insensitive comparison, no column-to-column comparison, no JSON
  path. `contains` / `startsWith` / `endsWith` use `LIKE`, which folds case for ASCII only.
- U6. Naming drift: `buildJson` on the model, `fromCacheJson` on the provider, `fromJson` by convention on the model;
  `providerList` in `FluentGroup`.

**Architecture**

- A1. State is global (`FluentDb._instance`, `FluentEngine()`, `FluentAnalyzer()`, `FluentTuner()`, `FluentLog`
  statics, `FluentStorable._schemaCache`). One runtime per isolate; tests need `reset`.
- A2. The database factory is fixed: the lifecycle calls the global `databaseFactory` directly and `lib` imports
  `dart:io`. Encryption, desktop and web all need it to be a setting first.
- A3. `pubspec.yaml` declares no `platforms`. Device runs exist now (Android phone, iOS simulator), but there is no
  automatic one.
- A4. `packages/fluent_sqflite_benchmark` imports `package:sqflite_common/src/...`; a minor sqflite release can
  break it.
- A5. There is no CI, so analyze, tests and coverage depend on manual runs.

## 4. Rules for every change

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
    delays. A hung `flutter_tester.exe` is killed at once. A test must also pass when all files of its area run in
    one process (the device suite).
12. **Time.** Only `FluentClock`.

**High-risk zones**

| Zone | Why it is easy to break | Before touching it |
|---|---|---|
| Engine queue and merging | Order of operations is the contract; a merge that reorders is silent data corruption | Add a randomized order test (item 2.2) first |
| Schema sync and fingerprint | A missed fingerprint input means a change is never applied; a wrong rebuild loses rows | Test with `persistent: true` and `restart(...)`, and with `planMigrations` |
| Relation graph (`_decideAuto`, legacy names) | Decisions depend on all declarations together; 1.x names must still resolve | Run the whole `test/provider/relations` folder, not one file |
| Sync versions and tombstones | One write that skips the row writer makes a row invisible to push | Check `pendingChanges` in the test of every new write path |
| Deferred filter conditions | Markers are renumbered by `and` / `or`; fingerprints drive read collapsing | Test the new condition combined with `related` and `search` on both sides |
| Row plan | A captured provider or a closure over it breaks only with big lists (sliced mapping) | Test above `sliceAfterRows` |
| Transaction scope | Nested calls join with a SAVEPOINT; a direct transaction deadlocks | Test the call inside `FluentDb.transaction` and inside a nested one |
| Phones (`DQS=3`, paged reads) | A quoted name that is no column is a string; reads go through a cursor | Test with `dqs_factory.dart` and `pagedReads = true` on the desktop |

## 5. Work items of the review, in order

### Phase 0: safety net

Nothing in later phases should start before 0.1 – 0.3.

- 🟡 **0.1 CI**: analyze + tests + coverage for the library and both packages.
  - Watch out: one job per package (parallel `flutter test` runs in one checkout fight over `sqlite3.dll`); a hard
    job timeout; FVM version from `.fvmrc`; fail when coverage drops, not on an absolute number.
  - Done when: a pull request with a failing test or an analyzer issue is red.
- ✅ **0.2 Public API snapshot test** (V1): a test that builds the list of exported names and their public member
  signatures and compares it with a checked-in file.
  - Watch out: generate from source the same way `docs_test` reads the `hide` list, so the two cannot disagree;
    the failure message must say "update the snapshot and `doc/ai/migrations.md`".
  - Done when: adding a public method to an exported class without updating the snapshot fails.
- ✅ **0.3 Mirror parity test** (V2): for every public method of the provider API, the `FluentDb` static (and the model
  extension where one exists) has the same named parameters and defaults.
  - Watch out: keep an explicit allow-list for intended differences (`dbKey` on statics, the model itself on
    extensions), so the test does not get switched off the first time it is inconvenient.
- ✅ **0.4 Repository state**: `example/` is in the repository (2.0.0-dev.5). Left: the `TODO.md` line still says
  "decided: later".
- ✅ **0.5 Open bugs**: `KNOWN_BUGS.md` had no open bug on 2026-12-09 (the iOS items were fixed or moved to known limits); none open on 2026-12-20 (the Android open race of dev.8.1 is fixed).

### Phase 1: API before the 2.0 freeze

2.0 is the breaking window, so naming and call shape come before internal refactoring.

- ✅ **1.1 Typed columns** (U1). A `FluentColumn<T>` value that the model declares once and every call accepts:
  `Note.done.eq(false)`, `orderBy: Note.createdAt.desc`. Strings stay valid.
  - Watch out: the column object must carry only the name (and type for the checker); value conversion stays where
    it is (`FluentFilterArgs` per column, `_sqlArgs`). Design it so the planned generator can emit exactly the same
    constants. Do not derive the column name from the Dart field name outside `FluentUtils.toSnakeCase`.
  - Done when: a typo in a column is a compile error in `doc_examples_test`.
- ✅ **1.2 One ordering form** (U2). `FluentOrder` (`FluentOrder.desc('created_at')`, a list for several columns)
  accepted by `find`, `watch`, `findMaps`, `findPage`; the string form stays.
  - Watch out: `_checkedOrderBy` remains the only place that turns ordering into SQL; `findPage` builds its cursor
    from the ordering, and the query shape and read-collapsing fingerprint include it. The same ordering in both forms
    must give the same shape, or the stats split in two.
- ✅ **1.3 Filters** (U5).
  - `FluentFilter.not(filter)`. Watch out: `NOT (a = 1)` does not return rows where `a` is `NULL`. Decide, document
    and test it. Deferred markers inside `not` must be renumbered like in `and` / `or`.
  - Case-insensitive text (`ignoreCase: true`). Watch out: SQLite's `lower()` and `LIKE` are ASCII-only; a correct
    answer for other scripts needs the FTS index or a stored lower-case column. Until then: an analyzer hint when a
    `LIKE` value contains non-ASCII letters ("use `search`").
  - Column-to-column comparison and JSON path (`json_extract`). Watch out: both go through identifier quoting; a
    JSON path is a value, never concatenated into SQL. On phones the name check must know both names.
- ✅ **1.4 Provider without a subclass** (U3): `FluentProvider<Note>.table('notes', sample: ..., fromJson: Note.fromJson)`
  and one mapping function instead of `fromCacheJson` + `isolateFactory`.
  - Watch out: with a shared provider class, lookups by provider type become ambiguous: look up by table. The row plan
    must stay sendable: a closure that captures state falls back to the UI isolate with an issue.
- ✅ **1.5 Short start for one database** (U4): `dbKey` optional with a fixed default.
  - Watch out: the default file name can never change after release. Pin it with a test and a comment.
- ✅ **1.6 Names** (V4, U6, S4): `Fluent` prefix for the five names in V4; one word family for model ↔ row mapping;
  rename `fluent_sqlite_internal.dart`.
  - Watch out: one rename per change; a `doc/ai/migrations.md` row each; the copies of that file in the upgrade skill
    must stay identical (`docs_test`).
- ✅ **1.7 Reserved member names** (V3): a section in `doc/models.md` listing every member the library adds to a
  model, and a test that fails when the list and the code differ.
  - Not proposed now: moving table metadata off the instance. It is a large break and belongs to the generator era.

### Phase 2: architecture hardening

No behaviour change in this phase. Each step is a pure move guarded by the existing tests.

- ⬜ **2.1 Split the provider library** (S1, S3): the relation graph builder, the schema differ (separate from the code
  that applies it), SQL builders, each in its own library with explicit inputs.
  - Watch out: `_FluentRowPlan` and `_plan` stay in the class. Private helpers become unreachable from the other side:
    pass values in instead of making them public. One file per change. Coverage must not drop.
- ⬜ **2.2 Split the engine** (S2): scheduler (queue order, merging), executor (connections, read pool), change
  publishing, stats flushing.
  - Watch out: write a randomized order test first (two databases, writes in call order, nothing overtakes a write,
    a failed merged batch falls back call by call). Hooks stay wrapped (`_observe`); zone keys stay the same objects.
- ⬜ **2.3 One runtime object** (A1): keep the static facade, move all state into one object it owns, so `reset` is
  "create a new one".
  - Watch out: `FluentStorable._schemaCache` is keyed by model `Type`, while one model type may serve several
    tables. Statics captured in closures must be closed by the old runtime. Process-wide state found on 2026-12-09
    (engine counters, query costs, the soft-delete stamp) belongs in the runtime too.
- ⬜ **2.4 Pluggable database factory** (A2): a factory setting on `FluentConfig` / `FluentGroup`; no direct use of the
  global `databaseFactory`; `dart:io` behind a conditional import.
  - Watch out: the read pool opens extra read-only connections and closes them before the main one (WAL clean-up).
    In-memory, encrypted (every connection needs the key) and web (one connection) databases each need their own
    rule. `deleteDatabases`, `resolvePath` and the "is this a new database" check use the same factory.
- ✅ **2.5 Own statement hook** (A4, dev.8): `FluentStatementCounter` (public, `diagnostics.dart`) wraps the connections the
  library opens with public sqflite types; the benchmark and `fluent_sqflite_test` use it, no `sqflite_common/src` import left
  there. The tests' own `QueryCounter` stays for fault injection (arguments, ending statements).

### Phase 3: platforms and devices

- ⬜ **3.1 Declare `platforms`** in `pubspec.yaml` and add a desktop test job (FFI) to CI (A3).
- 🟡 **3.2 Device checks**: the library's suite runs on an Android phone and the iOS simulator
  (`tool/device_suite.py`); FTS4 checked on Android and iOS; benchmark on Android. Left: benchmark on iOS, analyzer
  thresholds, tuner levers (section 2, "Device measurements").
  - Watch out: change a default only with numbers from at least two device classes; record the numbers next to the
    constant. A tuner lever that does not help on devices is switched off by default, not removed.

### Phase 4: new features

Ordered by value for effort. Each one is checked against "can a user without SQL do this?".

| # | Status | Feature | Watch out |
|---|---|---|---|
| 4.1 | ⬜ | Backup / restore | `VACUUM INTO` cannot run inside a transaction: run it as a write barrier through the queue. Restore must close the read pool first, then take the full schema sync, and reset or keep sync state on purpose. |
| 4.2 | ⬜ | Database from an asset; JSON import / export per table | Never overwrite an existing file. Import goes through `_writeRows`; export respects visibility unless asked otherwise. |
| 4.3 | ✅ | Sync triggers: `autoSync` (sync engine 2, dev.4) | Done with the outbox and auto sync; background runs through `fluent_sqflite_background`. |
| 4.4 | ✅ | Second isolate (background workers) | Done in dev.4 / dev.5: an executor lease, `databaseBusy` typed and retried, secrets readable in the worker. Change events do not cross isolates. |
| 4.5 | ⬜ | Encryption add-on (`fluent_sqflite_cipher`) | Needs 2.4. Keys never in logs, stats or issue texts. Migrating a plain file is a copy, the original kept until the copy is verified. |
| 4.6 | ⬜ | Search follow-ups | Per-column weights and snippets change the FTS table: they are schema, so part of the fingerprint. |
| 4.7 | ⬜ | Code generation (optional dev package) | After 1.1 and 1.4, emitting the same typed columns. Run the shared tests against generated and manual models. |
| 4.8 | ⬜ | DevTools extension | Service extensions only in debug / profile. Read-only queries through the existing read-only check. Never show SQL arguments unless `showSqlArguments`. |
| 4.9 | ⬜ | Migration check and pre-launch check scripts | Reuse `planMigrations` and `FluentLog.captureIssues`; no second implementation of the checks. |

## 6. Definition of done (every item)

- [ ] A test fails without the change and passes with it; the file has a timeout.
- [ ] `fvm dart analyze` clean; coverage not lower than before.
- [ ] Provider, `FluentDb` static and model extension agree (0.3).
- [ ] Public names exported or hidden on purpose; API snapshot updated (0.2).
- [ ] Guide (`doc/*.md`), the matching skill and `test/docs/doc_examples_test.dart` updated.
- [ ] Renames / removals have a row in `doc/ai/migrations.md`; new issue kinds a row in `doc/ai/issues.md`; new
      error codes in `doc/ai/error-codes.md`.
- [ ] The item moved from `TODO.md` to `FIXED_ISSUES.md`.
