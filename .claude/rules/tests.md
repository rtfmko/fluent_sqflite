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
`db.settle()`, move time with `db.clock`, never `FluentClock.testNow` or `Future.delayed`. The package uses internals
(`FluentClock`, `FluentDbInternals.reset`, `FluentEngine.whenIdle`, `FluentLog.forgetIssues`): keep them working.
The benchmark lives in `packages/fluent_sqflite_benchmark`. `test/helpers/schema_models.dart` has
`DynamicProvider` for declaring table shapes inline in schema/migration tests. `test/helpers/query_counter.dart`
counts SQL statements (N+1 guards); `FluentGroup(inMemory: true)` opens a database without a file.
