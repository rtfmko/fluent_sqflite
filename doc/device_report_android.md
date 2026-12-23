# Device run: Android phone (2026-12-08)

Samsung Galaxy S22 Ultra (SM-S908B), Android 16, SQLite 3.44.5 (the platform's, through sqflite), Flutter 3.47.9.
Raw logs (test output and logcat per suite) were kept outside the repo (`.mirrors/device/`, git-ignored).

## 1. The library's own suite on the phone

`tool/device_suite.py` wraps every test file of `test/` (except docs, stress, golden, fixtures) into
`example/integration_test/core/<area>_test.dart`; built with `--dart-define=FLUENT_TEST_PLATFORM=true` the tests use
the platform's sqflite instead of FFI.

| Area | Pass | Fail | Why the failures |
|---|---:|---:|---|
| interfaces | 19 | 0 | |
| analyzer | 71 | 1 | Android binds missing arguments as NULL, so the "EXPLAIN fails" path cannot be provoked |
| db | 347 | 12 | damaged file deleted by Android (5), files from outside / another SQLite (3), shared state of the combined run (2), missing column (1), read-only open leaves a `-journal` (1) |
| engine | 358 | 2 | missing column (1), test needs a fresh engine (combined run) |
| log | 68 | 9 | 8 read the repo's sources / docs (not on a phone); missing column (1) |
| models | 168 | 0 | |
| provider/crud | 464 | 5 | missing column (3), shared state of the combined run (2; each passes alone) |
| provider/mapping | 229 | 5 | rows over 2 MB (2), missing column (1), golden files (2) |
| provider/relations | 367 | 1 | a probe of SQLite itself (rowid of a subquery) |
| provider/schema | 307 | 15 | no FTS5 on Android (4; FTS4 works), fixtures / golden files (7), missing column in DDL (1), `execute('SELECT')` refused by Android (1), an FTS5-only test command (1), slow crash loop (1) |
| provider/sync | 507 | 7 | two SQLite libraries in one process in the isolate fuzz (3) and lock test (1), crash loops over the 30 s limit (3) |
| regressions | 82 | 0 | |
| stats | 42 | 0 | |
| tuner | 45 | 1 | missing column in DDL |
| utils | 162 | 0 | |
| **All** | **3236** | **58** | |

Rerun after the two Android fixes (2026-12-08, same phone):

| Area | Pass | Fail | Why the failures |
|---|---:|---:|---|
| db | 360 | 3 | another SQLite holds the lock (1), read-only open leaves a `-journal` (1, known limit), shared state of the combined run (1) |
| provider/crud | 477 | 2 | shared state of the combined run (2; each passes alone) |
| provider/mapping | 230 | 4 | rows over 2 MB (2, known limit: now `rowTooBig` with the right hint), golden files (2) |

The damaged-file failures (5) and the missing-column failures are gone.

Full rerun on 2.0.0-dev.5.1 (2026-12-08, same phone, after the stress run; provider/sync rerun after the fix): **3275 pass, 37 fail** (was 3236 / 58).

| Area | Pass | Fail | Why the failures |
|---|---:|---:|---|
| analyzer | 71 | 1 | Android binds missing arguments as NULL (no "EXPLAIN fails" path) |
| db | 360 | 3 | another SQLite holds the lock (1), read-only open leaves a `-journal` (1), shared state of the combined run (1) |
| engine | 360 | 1 | shared state of the combined run (stats "no wait"; passes alone) |
| interfaces | 19 | 0 | |
| log | 69 | 8 | read the repo's sources / docs |
| models | 168 | 0 | |
| provider/crud | 477 | 2 | shared state of the combined run |
| provider/mapping | 230 | 4 | rows over 2 MB (2, known limit, `rowTooBig`), golden files (2) |
| provider/relations | 367 | 1 | a probe of SQLite itself (rowid of a subquery) |
| provider/schema | 309 | 14 | no FTS5 (4), fixtures / golden files (7), an FTS5-only test command (1), slow crash loop (1), an edited one-time step (1, combined run) |
| provider/sync | 512 | 3 | a crash loop over the 30 s limit (1), two SQLite libraries in one process (2); rerun after the fix of `FluentSyncProgress.inFlight` (it failed once: `FIXED_ISSUES.md` "Device run" 5) |
| regressions | 82 | 0 | |
| stats | 42 | 0 | |
| tuner | 47 | 0 | |
| utils | 162 | 0 | |

Rerun on dev.8 (2026-12-17, same phone): all areas pass except 4 tests of provider/sync that fail like in the runs above (two SQLite libraries in one process: the lock test and the worker start race; crash loops over the 30 s limit: 2). Found by this run and fixed: a flat composite-key clause ("parser stack overflow", 5), the statement-counter test (2), the app left paused between files (6).

Rerun of four areas on dev.8.2 (2026-12-23, same phone): engine 393, accounts 222 and background 435 pass; db 512 pass, 1 fails
(the open audit finding M2, `execute_multi_statement_test`). The isolate fuzz passes 100 of 100 repetitions (dev.8.1: 4 of 50
failed). The read pool tests (`read_pool_platform_test`) pass 10 of 10 repetitions here and on the iPhone 17e simulator. Keep the
screen on for runs over about 3 minutes: with it off a run stopped without a crash.
Android 11 emulator (SQLite 3.28): db 510 pass, 3 fail: M2 and two tests of `INSERT ... RETURNING`, which SQLite has since 3.35.
Android 9 emulator (SQLite 3.22, only the ten files of the open path): 7 fail, all because Android 9 opens new files in WAL by
itself, so the statement the tests make fail is never sent. The foreign key and temp table tests pass on both.

Stress tests on the phone and the performance against the desktop: `doc/device_performance_android.md`.

### Real findings

1. **Fixed: `FluentDb.clear` emptied `android_metadata`** (Android's table with the file's locale). Test in
   `test/db/fluent_db_statics_test.dart`; `FIXED_ISSUES.md` "Device run".
2. **Fixed since (on the Mac, `_checkNames`, FIXED_ISSUES "iOS checks" 6): a missing column in a filter was not an error on Android.** Android's SQLite reads `"name"` as text when no
   such column exists (double-quoted strings). `find` returns `[]`, `updateWhere` changes nothing, and a `neq` / `notInList`
   on a typo matches every row, so `deleteWhere` would empty the table. Indexes on missing columns are made on a
   constant. `KNOWN_BUGS.md`.
3. **Fixed: Android deleted a damaged database file** (sqflite opens with the default `DatabaseErrorHandler`): no
   `databaseCorrupt`, the file was gone. `init` / `planMigrations` check the SQLite header first;
   `FIXED_ISSUES.md` "Device run" 3. Since dev.8.2 every page too ("dev.8.2 audit" M4).
4. **Fixed: rows over ~2 MB are saved but cannot be read** (`CursorWindow`): the read error is now `rowTooBig` with a
   right hint, and a save over 1 MB reports `largeValue`; `FIXED_ISSUES.md` "Device run" 4.
5. Fixed in the test tools: the factory wrappers (`query_counter`, `faults`, the benchmark's `FluentStatementCounter`)
   skipped the plugin's error wrapping, so errors arrived as raw `PlatformException` on a device.

Checked and fine: FTS4 full-text (Android has no FTS5), WAL and the read pool, relations, sync bookkeeping, schema sync
and migrations, timestamps, mapping in isolates.

## 2. Benchmark (profile build)

`example/integration_test/benchmark_test.dart` through `flutter drive --profile`; all 4 tests pass, no N+1 suspects.

| Reads (5000 rows) | Time |
|---|---|
| 20 parallel reads, 0 / 2 / 4 read connections | 29 / 22 / 22 ms |
| findAll, UI isolate, not sliced | 63 ms, longest UI stall 18 ms |
| findAll, UI isolate, sliced | 56 ms, longest UI stall 5 ms |
| findAll, background isolate | 51 ms, longest UI stall 3 ms |

| Scenario | Median | Per op | Statements |
|---|---:|---:|---:|
| queue.concurrentReads (200 findById) | 9.2 ms | 46 µs | 3 |
| queue.identicalReads (200 equal counts) | 2.1 ms | 11 µs | 1 |
| queue.distinctReads (200 counts) | 34.5 ms | 173 µs | 200 |
| queue.readsAndWrites (200 calls) | 292 ms | 1.46 ms | 500 |
| queue.sequentialCalls (200 awaited) | 103 ms | 515 µs | 200 |
| save.single (200 awaited saves) | 290 ms | 1.45 ms | 600 |
| save.merged (200 saves together) | 16.5 ms | 82 µs | 204 |
| save.saveAll 1000 / 10000 rows | 28.9 / 287 ms | 29 µs | 1002 / 10002 |
| save.conflictOn (200 upserts) | 19.4 ms | 97 µs | 203 |
| save.graphChildren (200 × 5) | 63.1 ms | 316 µs | 1203 |
| save.graphManyToMany (200 × 3) | 38.8 ms | 194 µs | 843 |
| relations.one 200 / 800 parents | 2.0 / 10.3 ms | | 2 / 2 |
| relations.many 200 / 800 | 12.7 / 41.3 ms | | 2 / 2 |
| relations.manyToMany 200 / 800 | 7.6 / 29.2 ms | | 2 / 2 |
| relations.nested 200 / 800 (depth 2) | 15.0 / 33.3 ms | | 3 / 3 |
| relations.limited 200 / 800 | 12.3 / 40.5 ms | | 2 / 2 |
| deletes.softCascade (200 × 3) | 4.7 ms | | 5 |
| deletes.trashForever (200 × 3) | 5.0 ms | | 3 |
| deletes.hardByFilter (1000 rows) | 1.4 ms | | 3 |

Takeaways: an awaited single save costs ~1.5 ms (its own transaction and sync to disk), saves called together merge
(18× faster); relation loads stay at 2–3 statements for 4× the parents; the background isolate keeps the UI stall at
3 ms for 5000 rows. Two read connections help parallel counts (29 → 22 ms), four add nothing.

## 3. Sync over the whole chain

`packages/fluent_sqflite_background/example/integration_test/sync_chain_test.dart` against a real HTTP server on the
computer (`tool/sync_server.dart`, reached through `adb reverse tcp:8787 tcp:8787`). 5 of 5 pass:

| Step | Result |
|---|---|
| App: notes (state route) and order statuses (event route) reach the server | ok; statuses in order `new, paid` |
| App: server edits and a server delete are pulled | ok |
| App: two 503 answers, then sent | ok (entry: 2 attempts, same idempotency key) |
| App: 401 pauses the route; a new token in FluentSecrets + `syncNow` sends | ok |
| Worker: the app holds its sends and stops; a real WorkManager task (`BackgroundWorker` through `SystemJobService`) reads the token from FluentSecrets in its own isolate and sends | ok: `worker sent=2 pulled=1 errors=[]`; the app's next start reads the worker's report; final status history `new, paid, shipped, done, archived` |

Not covered here: a worker stopped by the system in the middle of a transaction (TODO, sync phase 7).

## How to run it again

```bash
python tool/device_suite.py
cd example && timeout 2400 fvm flutter test integration_test/core/<area>_test.dart -d <device> --dart-define=FLUENT_TEST_PLATFORM=true
cd example && fvm flutter drive --profile -d <device> --driver=test_driver/integration_test.dart --target=integration_test/benchmark_test.dart
cd packages/fluent_sqflite_background/example && fvm dart run tool/sync_server.dart   # then, in another shell:
adb reverse tcp:8787 tcp:8787 && timeout 900 fvm flutter test integration_test/sync_chain_test.dart -d <device>
```
