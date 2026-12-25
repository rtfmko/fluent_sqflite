# CLAUDE.md

`fluent_sqflite` — a DAO-based ORM on top of `sqflite` for Flutter: automatic schema sync,
migrations, relations, soft delete, streams, and server sync.

## Commands

The Flutter SDK is pinned with FVM (`.fvmrc`, Flutter 3.47.9). The system `dart`
is older than the required SDK (`^3.12.0`, Flutter >= 3.44.0, as sqflite 2.4.5 needs), so always go through FVM:

```bash
fvm flutter pub get
fvm flutter test                                  # all tests (sqflite_common_ffi, no device needed)
fvm flutter test test/provider/crud/write_api_test.dart
fvm dart analyze
(cd packages/fluent_sqflite_test && fvm flutter test)       # the test helpers package
(cd packages/fluent_sqflite_benchmark && fvm flutter test)  # the benchmark package
(cd packages/fluent_sqflite_background && fvm flutter test) # background sync on workmanager
```

## Architecture

- Public API: `lib/fluent_sqflite.dart` re-exports barrel files (`core.dart`, `models.dart`, ...).
  New public types must be exported from the matching barrel.
- `lib/src/core/fluent_db` — database registry/lifecycle, also split into `parts/`.
- Settings: global `FluentConfig` (`init(config:)`, `FluentDb.configure`, read via `FluentEngine().config`) → per database
  `FluentDbConfig` (`FluentGroup.config`, `FluentEngine().dbConfig(db)`) → per table `FluentTableConfig` on the model
  (`FluentStorable.tableConfig`, cached as `_tableConfig` in the provider). Overridable fields are nullable on the
  narrower levels; resolve table ?? database ?? global. Wall-clock time only through `FluentClock` (tests: `testNow`).
- Public surface: `lib/fluent_sqflite.dart` (main path) and `lib/{accounts,sync,schema,diagnostics}.dart` (`show`
  lists over `src/internal.dart`). The main file hides internals and every name another entry file shows; a name is in
  one entry file only (`test/docs/api_snapshot_test.dart`). Code in `lib/`
  imports `src/internal.dart` (or the barrels), never the public file. Internal members go into hidden extensions
  (`FluentProviderInternals`, `FluentStorableInternals`, `FluentDbInternals`) or private names; internal enums into
  `utils/fluent_internal_enum.dart`. A new public top-level name must be wanted by users; otherwise add it to the
  `hide` list (or show it in one other entry file). Tests may import `src/internal.dart`; `test/docs` uses the public
  files only.
- `FluentDb` has only static members; the state and the logic live in `FluentSpace` (`FluentSpace.app` for the app), one per package. Calls depend on the model's mixins: trash calls are extensions on
  `FluentProvider<T extends FluentSoftDeletable>`, relation calls on `FluentProvider<T extends FluentRelations>`
  (relations are declared on the model); the same split applies to the `FluentDb` statics (generic bounds) and the
  model extensions in `utils/fluent_extensions.dart`. Writes take `tag:` (carried on `FluentTask.tag`, never in the policy).
- Models extend `FluentStorable` (`buildJson`, `tableSchema`, `migrations`, `timeToLive`); providers implement
  `tableName`, `modelSample`, `fromJson`. See `test/helpers/relation_models.dart`.
- Errors: one hierarchy in `lib/src/exceptions` — `FluentException` (`message`, `code` = `FluentErrorCode`, `hint`,
  `cause`, `stackTrace`) with `FluentConfigException`, `FluentSchemaException`, `FluentArgumentException`,
  `FluentConstraintException`, `FluentQueryException`, `FluentRelationException`, `FluentSyncException`,
  `FluentCancelledException`, `FluentEngineException`. Never throw raw `ArgumentError` / `StateError` /
  `DatabaseException` to users; keep the original error as `cause`; the hint lives on the exception.

Area rules load automatically from `.claude/rules/` when you read or edit matching files. Read the file first when
your change reaches that area from somewhere else:
- `engine.md`: scheduling, write barriers, merging, write groups, read collapsing, count cache, telemetry.
- `logging.md`: logging, `FluentIssue` kinds, hints, analyzer, tuner, redaction (also for any new log, warning or issue).
- `provider.md`: CRUD parts, deferred filters, visibility, transactions and savepoints, merging saves, `orderBy` and
  name checks, filter values, keys, types, registry, read path.
- `relations.md`: relation declarations and graph, polymorphic links, composite references, 1.x legacy names
  (also for anything that derives a name from a type or relation name).
- `schema.md`: schema sync, archives, quarantine, fingerprint, migration plans.
- `spaces.md`: `FluentSpace`, resolving a call by class, owner mark, `previousName`, `addGroups` / `addProviders`.
- `sync.md`: mixins, sync internals, server keys, sync engine 2, outbox.
- `tests.md`: test layout, `fluent_sqflite_test` helpers, benchmark, schema and query-counter helpers.

## Conventions

- Before writing a new method or helper, check through Serena whether one already exists; reuse or extend it.
- Strict analyzer (`strict-casts`, `strict-inference`, `strict-raw-types`) and
  `public_member_api_docs`: every public member needs a `///` doc comment.
- Relative imports inside `lib`, trailing commas, `final` locals, no `print` (use `FluentLog`).
- Generated SQL always quotes identifiers (`name.quotedIdentifier`, `FluentFilter` quotes plain columns). sqflite's
  `insert` / `update` / `query` / `delete` quote only keywords: pass `table.quotedIdentifier`, `row.quotedKeys`,
  `columns.quotedAll`; internal filters on stored column names pass `column.quotedIdentifier` (a name with a space is
  otherwise taken as an expression).
- Never build `WHERE pk = ?` by hand: use `keyFilter(id)` / `keysFilter(ids)` (+ `keysPerChunk`) of
  `FluentProviderInternals` (users get `FluentFilter.ids`) — they handle simple and composite keys (`FluentKey`).
- Every public call reports errors through its Future / Stream, also when the provider is not registered (`_run`
  wraps in `Future.sync`; `FluentDb.trash` / `withTrash` resolve the provider per call).
- Errors follow "what → why → how to fix": log with `hint`, throw a typed `Fluent*Exception`; recoverable
  misconfiguration → a warning `FluentIssue` + hint + fallback. Planned work goes into `TODO.md`, bugs not fixed yet into `KNOWN_BUGS.md`; a fixed bug (with its test) moves to `FIXED_ISSUES.md`.
- Documentation is English only. Human guide: `README.md` + `doc/*.md`; agents: `llms.txt`, `doc/ai/`, and package
  skills in `skills/fluent-sqflite-<area>/SKILL.md` (folder = `name`, lowercase + hyphens, description starts with
  "Use when", under 500 lines; big tables in `references/`). `doc/ai/migrations.md` and `doc/ai/error-codes.md` are
  copied into the upgrade / troubleshooting skills — keep the copies identical (`test/docs/docs_test.dart` checks it,
  plus links and that every `FluentErrorCode` is documented). Every public API change updates the guide, the matching
  skill and `test/docs/doc_examples_test.dart`; every rename or removal adds a row to `doc/ai/migrations.md`
  (renames keep the old name `@Deprecated` for at least one minor version).
- Do not run `dart format` on whole files: the code uses a wider line length than the formatter
  default, and it would produce huge unrelated diffs.

## Tests

**Every new or fixed behaviour gets tests, edge cases included.** A fix starts with a test that fails without it; a new
feature (also a cache, a lever, a native method) gets tests of its edges: empty / one / many, limits and their
neighbours, concurrent and repeated calls, invalidation (other connection, other account, schema change), failures
and recovery, and the cost (statement / call counts). Review findings are fixed only together with such tests.

**Hung tests are killed, never waited for.** A hung test blocks everyone: its `flutter_tester.exe` keeps
`build/native_assets/windows/sqlite3.dll` locked, and every later `flutter test` in the checkout fails with "failed to
delete … sqlite3.dll".
- Always run tests with a hard limit: `timeout 600 fvm flutter test ...` (single files: `timeout 300`). Every test file
  that waits on streams, transactions, timers or shutdown gets `@Timeout(Duration(seconds: 20))`, and awaited futures
  that may never complete get `.timeout(...)`.
- If a run hangs or the DLL is locked: find the process (`tasklist //FI "IMAGENAME eq flutter_tester.exe"`) and
  kill it (`taskkill //PID <pid> //F`) at once. If the kill is not allowed, ask the user to kill it right away; do
  not work around it with copies of the repo.
- A hang is a bug: find the test, make it fail fast, and fix the library if it waits for itself.
- Agents that run tests get the same rules in their brief. Several `flutter test` runs at once in one checkout fight
  over that DLL too: parallel agents run their tests in their own synced copy (`bash tool/mirror_test.sh <name> [args]`:
  mirrors the checkout without `build/`, runs `flutter test` there with a 10-minute limit), while editing files in the
  checkout itself.

**Clean up after every run.** After any test, probe or mutation run, delete everything it created (mirror copies, temp dirs, build
outputs, test databases, worktrees, logs; on devices, emulators and simulators the installed test apps, pushed files and app data), on every
system (Windows, Mac, Android, iOS), also when the run fails. Details and script options: `.claude/rules/tests.md`, `doc/testing.md`.

Roadmap: `TODO.md`; open bugs: `KNOWN_BUGS.md`; fixed bugs and finished work: `FIXED_ISSUES.md`.

## Workflow

- The user commits, pushes and publishes. Never commit, push or publish unless the user asks for it.

## Ponytail

The ponytail plugin is on to avoid code written for its own sake and over-engineering. Where it differs from this
file, this file wins:
- Tests: the Tests section above applies in full; ponytail's "one small test" is not enough.
- Comments: every public member keeps its `///` doc comment, and non-obvious code gets comments that say what the
  part does and what it is responsible for, not only the why.
- Deferred work and known limits go into `TODO.md` / `KNOWN_BUGS.md`, not `shortcut:` comments.
