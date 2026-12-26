---
paths:
  - "test/**"
  - "packages/**"
---

# Test layout and helpers

Layout: tests live by component, like `lib/src`: `test/engine`, `test/db`, `test/log`, `test/analyzer`, `test/tuner`,
`test/stats`, `test/models`, `test/interfaces`, `test/utils`, `test/provider/{crud,mapping,relations,schema,sync}`;
`test/regressions` holds cross-cutting bug reproductions, `test/stress` the scaled stress runs (`FLUENT_STRESS`), `test/docs` the documentation checks, `test/helpers` shared
models. Name a file after what it tests (`<area>_test.dart`); a file from an audit round keeps a suffix
(`_audit_fixes`, `_audit_probes`, `_round3`, `_mutation`). Performance tests assert statement counts or complexity (N+1 guards),
never wall-clock times.

Tests use the same helpers apps use: the `fluent_sqflite_test` package (`packages/fluent_sqflite_test`, a path
dev dependency). Every test file that opens a database calls `setUpFluentTests()`: FFI sqflite, a per-file temp databases directory, logging
off (set `FLUENT_LOG=1` to see library logs). `FluentTestDb(name: ...)` + `open([...providers])` initializes a group
in memory; `persistent: true` for files (`restart(...)` with a newer schema, read pool, stats). Wait for streams with
`db.settle()`, move time with `db.clock`, break the network with `db.network`, never `FluentClock.testNow` or `Future.delayed`. The package uses internals
(`FluentClock`, `FluentDbInternals.reset`, `FluentEngine.whenIdle`, `FluentLog.forgetIssues`): keep them working.
The benchmark lives in `packages/fluent_sqflite_benchmark`. `test/helpers/schema_models.dart` has
`DynamicProvider` for declaring table shapes inline in schema/migration tests. `test/helpers/query_counter.dart`
counts SQL statements (N+1 guards); `FluentGroup(inMemory: true)` opens a database without a file.
Device runs (`tool/device_suite.py`) put all files of an area into one process: a test must not depend on
process-wide state other files leave behind (engine counters, query costs, the soft-delete stamp; reset it).
There a file's `@Timeout` does not apply (30 s per test): a long test sets `timeout:` on the test itself.
Tests with worker isolates in the app's process call `useFfiOnPlatform()` (same file) after `setUpFluentTests()`: on a phone the app and the isolates then share one SQLite build. The iPhone day (`tool/ios_device_day.sh`, `doc/ios_device_day.md`) runs the suite, the background group, the background package's device tests and the probes on a simulator or a phone and compares them (`tool/ios_day_compare.py`).
`test/helpers/platform.dart` (`desktopOnly` / `phoneOnly`) skips tests whose subject exists on one side only (the
desktop read path, files of the repository); never to hide a failure. Statement counts measure from the second read
when the first may pay one-time costs (paged-read size probe, the name check's column read).

## Clean up after every run

After any test, probe or mutation run, clean up everything the run created: mirror copies, temp dirs, build outputs, test databases, worktrees, logs, and on devices/emulators/simulators the installed test apps, pushed files and app data. Do this on every system (Windows, Mac, Android, iOS), also when a run fails. Keep only what the owner needs (reports, results, the commit message). Delete mirrors with a long-path-safe tool (Windows: robocopy from an empty folder, then remove the folder) and run `git worktree prune`.
