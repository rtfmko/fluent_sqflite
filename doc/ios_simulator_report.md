# iOS Simulator report: 2.0.0-dev.5.2

Run by the handoff in `doc/ios_simulator_handoff.md` (steps 1-5 on the simulator). The library and the tests were not
changed: this is a run-and-report pass. Logs are in `/tmp/` (`ios_<area>.log`, `host_*.log`, `ios_stress*.log`,
`ios_bg_*.log`).

## Versions

| Item | Value |
|---|---|
| macOS | 27.2.1 (build 26B131), darwin-arm64 |
| Xcode | 27.2 (27B52) |
| Simulator | iPhone 16e (`7D353258-9B8E-4D62-ADF1-CBFF6663007B`), iOS 27.2 (runtime 24B8117) |
| `fvm flutter --version` | Flutter 3.47.9, channel stable, framework `c197ca5199`, engine `9e025265be` |
| SQLite on the simulator | 3.54.0, compiled with `DQS=3` and `THREADSAFE=2` (`PRAGMA compile_options`) |
| Repo | `beta`, HEAD `0a5aaa5` (2.0.0-dev.5.2). `git merge --ff-only origin/beta` reported "Already up to date" |
| Real iPhone | none connected: the benchmark and the phone-only checks were not run |

Swift Package Manager is on (`fvm flutter config --enable-swift-package-manager`). One run failed to resolve SPM
dependencies inside Xcode (`Xcode failed to resolve Swift Package Manager dependencies`); it passed on the next run.

## Step 2: host tests (macOS, FFI)

| Command | Result |
|---|---|
| `timeout 1200 fvm flutter test` (repo root) | all passed: 3450 (4 skipped) |
| `cd packages/fluent_sqflite_background && timeout 600 fvm flutter test` | all passed: 211 |
| `cd packages/fluent_sqflite_test && timeout 300 fvm flutter test` | all passed: 17 |
| `fvm dart analyze` | 0 errors, 0 warnings, 78 info (same count as before) |

## Step 3: library suite on the simulator

Command per area, from `example/`:

```bash
timeout 1800 fvm flutter test integration_test/core/<area>_test.dart -d 7D353258-9B8E-4D62-ADF1-CBFF6663007B \
  --dart-define=FLUENT_TEST_PLATFORM=true > /tmp/ios_<area>.log 2>&1
```

| Area | Passed | Failed | Skipped |
|---|---:|---:|---:|
| provider_crud | 495 | 6 | 0 |
| db | 371 | 2 | 0 |
| provider_sync | 549 | 0 | 0 |
| provider_schema | 315 | 8 | 0 |
| provider_relations | 365 | 3 | 0 |
| provider_mapping | 233 | 3 | 0 |
| engine | 371 | 1 | 0 |
| regressions | 82 | 0 | 0 |
| analyzer | 78 | 1 | 0 |
| interfaces | 19 | 0 | 0 |
| log | 69 | 8 | 0 |
| models | 168 | 0 | 0 |
| stats | 42 | 0 | 0 |
| tuner | 47 | 0 | 0 |
| utils | 162 | 0 | 0 |
| **Total** | **3366** | **32** | **0** |

No test hung. Every run finished inside its limit.

### The audit tests named in the handoff

| Test | Result |
|---|---|
| `db`: error_detection_dev34 "damaged file (19)": "a real damaged file" (expects `databaseCorrupt`) | passed |
| `db`: error_detection_dev34 "busy database (20)": "a real lock held by another connection is busy" (expects `databaseBusy`) | passed |
| `provider_crud`: `row_flags_other_connection_test.dart` (now a group of `row_flags_test.dart`) | passed (6 lines, no failure) |
| `provider_crud`: `large_values_test.dart` (incl. the 1 MB, UTF-8 and edge cases) | passed |
| `provider_crud`: `big_reads_test.dart` "on the desktop (no platform channel) reads are not paged" | **failed** (see A1) |
| `provider_crud`: `unknown_names_test.dart` "a column the schema drops is refused again after the provider learns the new schema" | **failed** (see A2) |
| `provider_crud`: `platform_error_text_test.dart` "a missing column is named without the closing quote" and "a missing column with a space in its name is named whole" | **failed** (see A3) |
| `provider_sync`: `sync_engine_dev34_audit_fixes_test.dart` (all groups) | passed (24 lines, no failure) |

## Failures

Expected / Actual lines are copied from the logs. Failures that also appeared in the previous round are marked "same
as before" and are not repeated in full.

### A1. `provider/crud/big_reads_test.dart`: "on the desktop (no platform channel) reads are not paged"

```
[E] Expected: empty
    Actual: [1000]
    big_reads_test.dart 203:5
```

The test sets `FluentProviderInternals.pagedReads = null` and expects no cursor pages. On the simulator the read
still goes through pages: the recorded `cursorPages` holds one page of 1000 rows. Paged reads are on for iOS, so the
desktop case does not happen there. Whether the test or the library is wrong is not decided: the test assumes the
desktop path, which iOS does not take. Not fixed.

### A2. `provider/crud/unknown_names_test.dart`: "a column the schema drops is refused again after the provider learns the new schema"

```
[E] Expected: throws FluentQueryException with message: contains 'no such column "qty"' and hint: contains 'typo'
    Actual: <Instance of 'Future<int>'>
     Which: emitted <0>
    unknown_names_test.dart 115:11
```

The test drops `qty` with `ALTER TABLE ... DROP COLUMN`, refreshes the schema and expects `count(where: isNull('qty'))`
to fail. On the simulator it returns 0 without an error.

Cause, from the code (`lib/src/core/fluent_provider/parts/fluent_name_check.dart`): `_checkNames` removes every name
that is one of the model's columns (`columns.contains(lower)`) from the check. `qty` is still a column of the model,
so the check is skipped and SQL runs with `"qty"` read as a string literal (`DQS=3`).

Confirmed on the simulator with a probe (below): `SELECT codee FROM items` raises an error, but
`SELECT "codee" FROM items` and `SELECT "first name" FROM items` return 0 rows with no error. On the FFI host the
same statement raises `no such column` (the host build does not use `DQS=3`), so the host test passes.

This looks like a real library bug on DQS=3 platforms: a column dropped from the table, but still in the model, gives
silent wrong results. It is not fixed (the rules of this run are report-only). It should go to `KNOWN_BUGS.md` with a
fix in `_checkNames` (look up the table, not only the model).

### A3. `provider/crud/platform_error_text_test.dart`: two tests

```
[E] a missing column is named without the closing quote
    Expected: throws <Instance of 'FluentQueryException'> with `message`: a string ending with 'no such column "codee"'
    Actual: <Instance of 'Future<List<Item>>'>
     Which: emitted []

[E] a missing column with a space in its name is named whole
    Expected: throws <Instance of 'FluentQueryException'> with `message`: a string ending with 'no such column "first name"'
    Actual: <Instance of 'Future<List<Item>>'>
     Which: emitted []
```

Both tests inject the error with `faults.beforeEach` on a call whose SQL contains `"code"`. On the simulator the query
runs and returns `[]`: the injected error never reaches the library. Hypothesis, not verified: on iOS `find` reads
through `queryCursor` (paged reads), which the fault hook (which wraps `query`) does not see. The real iOS error text
for a missing column is shown in the probe below: `no such column: codee`. Whether this is the test harness or a gap in
the library's error path needs a check.

### A4. `provider/crud/reactivity_test.dart`: "query costs are measured per shape and written to the own stats table of the database on close"

```
[E] Expected: not null
    Actual: <null>
    reactivity_test.dart 108:5
```

Passes when run alone (see "Re-runs"). Order-dependent in the combined run, same as the previous round.

### A5. `provider/crud/crud_guarantees_test.dart`: G9 "soft delete is reversible" (trash retention)

```
[E] Expected: <1>
    Actual: <0>
    only row 1 is older than 12 h
    crud_guarantees_test.dart 540:7
```

Passes when run alone (see "Re-runs"). Order-dependent in the combined run, same as the previous round.

### A6. `provider/relations`: query-count guards (new this round)

```
query_count_test.dart: "two levels deep stays constant too"        Expected: <8>   Actual: <7>
relation_fixes_test.dart: REL3 "a moderate list loads in one query per relation (no N+1)"  Expected: <8>  Actual: <4>
relation_fixes_test.dart: REL3 "above the chunk size the number of queries grows per chunk, not per row"
                                                                    Expected: a value less than or equal to <13>  Actual: <14>
```

The statement lists show what changed on iOS: the paged read adds a size probe per page,
`SELECT IFNULL(LENGTH(CAST("id" AS BLOB)), 0) + ...`, and the cursor reads count differently. So the counts differ
from the desktop numbers the tests assume. The query count still does not grow with the row count (N+1 guard holds
in the sense the tests check: 14 for a chunked list, one extra per chunk). Not a bug found; the expected counts need a
platform split.

### A7. Same as the previous round (not repeated in full)

- `db/lifecycle_audit_fixes_test.dart` DB-10 "planMigrations leaves read-only files alone": `-wal` exists after the
  plan. Fails alone too. Open.
- `analyzer/analyzer_detectors_test.dart` "when the plan cannot be read, the unindexed columns are suggested": with
  `args: const []` the EXPLAIN on iOS does not fail, so no `missingIndex` hint appears (`Bad state: No element`,
  `Iterable.single`). Fails alone too. Open.
- `provider/mapping/input_guarantees_test.dart` G22 "an embedded NUL in a string": stored and read back as `'a'`
  (`Expected: 'a\x00b'`). Platform: sqflite_darwin text binding. Fails alone.
- `provider/mapping/values_guarantees_test.dart` G17 (2 tests) and `provider/schema/schema_golden_test.dart` G17
  (2 tests): golden file missing on the device (`golden "..." is missing`). Harness: the goldens are repo files.
- `provider/schema/schema_upgrade_guarantees_test.dart` (5 tests): `PathNotFoundException: Cannot copy file to ...
  Documents`. Harness: the fixtures are repo files, not in the app bundle.
- `provider/schema/full_text_mutation_test.dart`: expects no FTS module (`Expected: null`, `Actual: 'fts4:title'`).
  iOS SQLite has FTS4. Platform difference.
- `log/diagnostics_test.dart` and `log/hints_guarantees_test.dart` (8 tests): read `lib/` and `doc/ai/` from the
  device (`PathNotFoundException`). Harness.
- `engine/engine_stats_mutation_test.dart` "report no wait (not NaN)": order-dependent (passes alone).
- `db/settings_test.dart` trash retention table → database → global: order-dependent (passes alone).

### B1. `provider_sync` audit tests

No failures.

### C1. Background package: `secrets_test.dart`

```
00:00 +8: All tests passed!
```

8 of 8, as expected.

### C2. Background package: `sync_chain_test.dart`

4 passed, 1 failed:

```
03:01 +4 -1: worker: a WorkManager task sends what the app left, with the token from FluentSecrets [E]
  not within 0:03:00.000000: the worker sent the note and the status
  sync_chain_test.dart 166:29  until
```

The handoff says the worker test is skipped on the simulator. Its skip depends on `Platform.isIOS &&
Platform.environment.containsKey('SIMULATOR_DEVICE_NAME')`. That condition was false in this run, so the test ran and
waited 3 minutes for a WorkManager task, which the simulator never starts (BGTask is refused there, as the test says).
Harness: the skip check does not match how `flutter test` runs the test. Not fixed.

The server answered the app's scripted 503 and 401 (`chain_sync: error state:Note: FluentSyncException(syncFailed):
HTTP 503`), which the chain test expects. The app-side sync steps passed: `chain_sync: app sent=2 failed=0 ... pulled=2`.

## Probe: exact SQLite error texts on the simulator

Throwaway test in `example/integration_test/core/`, run once, deleted afterwards (`git status` shows no trace):

```
PROBE_OPTIONS [DQS=3, THREADSAFE=2]
PROBE_ERR SELECT codee FROM items -> DatabaseException(Error Domain=SqfliteDarwinDatabase Code=1
          "no such column: codee" ...) | resultCode=1
PROBE_OK  SELECT "codee" FROM items -> 0 rows
PROBE_OK  SELECT "first name" FROM items -> 0 rows
PROBE_OK  SELECT * FROM items WHERE "codee" = ? -> 0 rows
```

So on this simulator an unquoted unknown column is an error (`no such column: codee`, resultCode 1), while a
double-quoted unknown name is silently a string literal. Message wrapping by the iOS plugin is visible in the
`DatabaseException` text (`SqfliteDarwinDatabase Code=1 ...`). `FluentDb` maps the first case correctly; the second is
A2.

## Stress run

Command: `timeout 2400 fvm flutter test integration_test/core/stress_test.dart -d <sim> --dart-define=FLUENT_TEST_PLATFORM=true`
(scale 1, then `--dart-define=FLUENT_STRESS=5`, which ran because scale 1 passed).

Scale 1: all passed (`00:34 +7`), total 4.2 s for the first section, peak RSS 864 MB.

Scale 5: all passed (`04:53 +7`). `[stress-md]` lines, first section:

```
[stress-md] Scale 5, total 10.3 s, peak rss 1307 MB, 2026-12-09T03:36:48.689874
[stress-md] | step | ms | rss MB | details |
[stress-md] | insert 25000 rows in batches of 500 | 3745 | 585 | |
[stress-md] | keyset walk, pages of 700 | 944 | 846 | 25000 rows |
[stress-md] | full read (after the insert) | 719 | 1121 | 25000 rows |
[stress-md] | burst of 5000 unawaited calls | 1313 | 1233 | |
[stress-md] | rolled-back transaction of 5000 saves | 553 | 1194 | |
[stress-md] | full read (after the rollback) | 1010 | 1300 | 24182 rows |
[stress-md] | committed transaction of 5000 saves | 741 | 1257 | |
[stress-md] | full read (after the commit) | 982 | 1307 | 24182 rows |
[stress-md] Scale 5, total 4.5 s (second section "many tables, many clients"), peak rss 1295 MB
```

The simulator runs on the Mac's CPU and memory: times and memory say nothing about a phone.

## Re-runs (one test alone, to tell order from failure)

| Test | Alone |
|---|---|
| db settings "trash retention: table → database → global" | passed |
| engine "statistics of an engine that started nothing" | passed |
| crud reactivity "query costs ... on close" | passed |
| crud G9 "soft delete is reversible" | passed on retry (the first attempt failed at the SPM dependency resolution, not in the test) |

## Not checked on a simulator

- Locked Keychain (`errSecInteractionNotAllowed`), file protection classes, a real BGTask launch of the worker, phone
  memory limits (jetsam), restore to another phone. The worker test is skipped by design (see C2 for the skip check
  not firing).
- Step 5 of the handoff (watch and app lifecycle, by hand): not done. It needs a manual run in the example app.
- Real-iPhone benchmark: not run (no device).

## Other observations

- **`PosterBoard quit unexpectedly`**: the simulator's `PosterBoard` process (lock screen / wallpaper) showed a crash
  dialog during the test runs. Crash reports: `~/Library/Logs/DiagnosticReports/PosterBoard-2026-12-09-033839.ips` and
  `...-034055.ips` (`bundleID com.apple.PosterBoard`). It is a system process of the simulator, not the library or the
  test app, and the runs were not affected. Not investigated further.
- A macOS dialog from the simulator setup appeared once during the run; it was not answered by this run.

## Files

- Added: this report (`doc/ios_simulator_report.md`).
- Temporary, removed: two throwaway probes in `example/integration_test/core/` (`zz_probe_sqlite_errors_test.dart`,
  an earlier `zz_probe_large_rows_test.dart` in the previous round). No `debugPrint` was added to any test.
- Not changed: `lib/`, `test/`, `TODO.md`, `KNOWN_BUGS.md`, `FIXED_ISSUES.md` (the run was report-only; add the
  findings above to `KNOWN_BUGS.md` if the owner agrees: A2 first).
