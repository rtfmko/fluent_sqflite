# Performance and checks: iOS simulator and iPhone (dev.8, 2026-12-20)

Numbers of the device suite and the four device probes of `example/integration_test` on the iOS simulator, and the table that will hold the same run on a
real iPhone (`doc/ios_device_day.md`, **pending**: no iPhone is connected). The reads section below decided the removal of the background isolate
(`isolateMapping`, gone in dev.8.1); the numbers stay as history. **A simulator is not a phone:** the code runs on the Mac's CPU (debug / JIT build,
`flutter test`), the SQLite is the platform's (sqflite_darwin) on the Mac's SSD. Read the numbers as the ordering of the options, not as iPhone times.

| | |
|---|---|
| Simulator | iPhone 17, iOS 27.3 (Mac host, Apple silicon, macOS 27.3) |
| Flutter | 3.47.9 (FVM), debug build, `tool/ios_device_day.sh <udid>` (the suite: `flutter test integration_test/core/<area>_test.dart -d <udid> --dart-define=FLUENT_TEST_PLATFORM=true`) |
| Idle baseline | worst gap of a 1 ms timer 4 ms, p95 2 ms; frames about 19 ms |

## Simulator against iPhone: the same steps (`tool/ios_device_day.sh`)

The simulator column is the dry run of 2026-12-20 (`doc/ios_runs/simulator_2026-12-20/`); the iPhone column is filled by
`python3 tool/ios_day_compare.py doc/ios_runs/simulator_2026-12-20 <phone results>` after the iPhone day. Format of a cell: status passed / skipped / failed.
Times are wall seconds of the step including the build and install of the step (an incremental build), not only the tests.

| Step | Simulator | iPhone | Time simulator | Time iPhone |
|---|---|---|---|---|
| suite_accounts | ok 320 / 2 / 0 | pending | 41 s | pending |
| suite_analyzer | ok 80 / 0 / 0 | pending | 15 s | pending |
| suite_db | ok 420 / 0 / 0 | pending | 44 s | pending |
| suite_engine | ok 384 / 0 / 0 | pending | 32 s | pending |
| suite_interfaces | ok 19 / 0 / 0 | pending | 15 s | pending |
| suite_log | ok 69 / 8 / 0 | pending | 13 s | pending |
| suite_models | ok 174 / 0 / 0 | pending | 14 s | pending |
| suite_provider_crud | ok 585 / 1 / 0 | pending | 40 s | pending |
| suite_provider_mapping | ok 235 / 2 / 0 | pending | 21 s | pending |
| suite_provider_relations | ok 378 / 1 / 0 | pending | 35 s | pending |
| suite_provider_schema | ok 349 / 7 / 0 | pending | 31 s | pending |
| suite_provider_sync | ok 578 / 1 / 0 | pending | 74 s | pending |
| suite_regressions | ok 82 / 0 / 0 | pending | 26 s | pending |
| suite_stats | ok 42 / 0 / 0 | pending | 13 s | pending |
| suite_stress | ok 8 / 0 / 0 | pending | 49 s | pending |
| suite_tuner | ok 47 / 0 / 0 | pending | 14 s | pending |
| suite_utils | ok 177 / 0 / 0 | pending | 15 s | pending |
| background_library (18 files that touch background work) | ok 421 / 1 / 0 | pending | 69 s | pending |
| package_secrets (Keychain, store, background isolate) | ok 8 / 0 / 0 | pending | 21 s | pending |
| package_sync_chain (real HTTP server; worker test skipped on the simulator) | ok 4 / 1 / 0 | pending | 14 s | pending |
| probe_serialization_probe | ok | pending | 68 s | pending |
| probe_ui_freeze_probe | ok | pending | 30 s | pending |
| probe_sync_ui_stall_probe | ok | pending | 19 s | pending |
| probe_read_pool_probe | ok | pending | 41 s | pending |
| **Whole run** | **all ok** | pending | **about 13 min** | pending (estimate 2 to 3.5 h) |

Probe numbers (per call, worst UI gap, stall, pool throughput) of the simulator run are in `doc/ios_runs/simulator_2026-12-20/probes.txt` and in the
sections below; the iPhone numbers come from the same lines of its `probes.txt`.

### What the simulator can and cannot be trusted for (hypotheses until the phone is measured)

Simulator-only differences known in advance:

| Area | On the simulator | Expected difference on an iPhone |
|---|---|---|
| Library logic (schema sync, queries, relations, sync engine, accounts, outbox) | the same code and the same sqflite_darwin / SQLite | none expected: trust the simulator for pass / fail |
| Speed, UI gaps | Mac CPU, SSD, debug JIT | an iPhone is slower (estimate 3 to 6 times in the suite; probes in a profile build are AOT and may be faster than debug): trust only the ordering of options, never the milliseconds; frame gaps need the phone |
| Memory, thermal throttling, battery | the Mac's | not comparable; check on the phone (`read_pool` RSS) |
| BGTaskScheduler | refuses `submit`; `_simulateLaunch` does not work; a background fetch can be triggered with lldb | real runs by the system, with budgets, only on the phone (manual steps M1 to M4) |
| Keychain, file protection | the Mac's keychain; protection classes are set by the code but not enforced | `errSecInteractionNotAllowed` before the first unlock, `completeUntilFirstUserAuthentication` enforced (M2, M4) |
| Restore to another phone | none | `ThisDeviceOnly` keys do not come along (M5) |
| App suspended or killed by the system, low memory kills | not simulated | only on the phone |
| `-wal` / `-shm` after close, NUL in text, file locking | the same platform SQLite behaviour (found on the simulator) | expected the same; the NUL cut and the drain-key fix came from the simulator |

The conclusion ("which results can be taken from the simulator from now on") is written after the phone run: if the suite passes identically and the
probe ordering agrees, the suite and the probes' ordering stay on the simulator, and the phone is needed for BGTask, locked-phone and restore cases and for frame gaps.

Legend: *gap* = the longest time the 1 ms UI timer was late during the run (a freeze the user could see if over 16 ms).

## Reads: `never` (UI isolate) against `always` (a background isolate per call)

`serialization_probe_test`, `fluent_ser:` lines. Per call time; worst gap in brackets. Shapes: S 3 columns, M 14, B 46 (JSON, blob, long text).

| Shape, rows | never | always | smart (= never since dev.8) |
|---|---|---|---|
| S 1 | 0.34 ms (3) | 0.55 ms (3) | 0.40 ms (6) |
| S 100 | 0.48 ms (3) | 0.54 ms (3) | 0.62 ms (3) |
| S 1 000 | 1.83 ms (3) | 3.15 ms (5) | 3.15 ms (3) |
| S 10 000 | 32.8 ms (4) | 42.6 ms (7) | 42.3 ms (5) |
| S 100 000 | 336 ms (8) | 357 ms (**19**) | 318 ms (7) |
| M 1 000 | 8.4 ms (6) | 8.5 ms (3) | 4.9 ms (3) |
| M 10 000 | 77.7 ms (7) | 83.8 ms (5) | 73.8 ms (5) |
| M 100 000 | 717 ms (8) | 764 ms (**40**) | 748 ms (21) |
| B 100 | 3.3 ms (4) | 3.7 ms (4) | 3.2 ms (4) |
| B 1 000 | 31.9 ms (7) | 35.4 ms (9) | 32.1 ms (6) |
| B 10 000 | 310 ms (15) | 314 ms (10) | 306 ms (9) |

Tree reads (customers with 3 orders x 4 lines): 1 000 customers 32.7 ms `never`, 38.2 ms `always`, 31.1 ms `smart`.
Isolate overhead: `Isolate.run(() => 1)` median 0.13 ms; a cold first `always` read of 100 rows 0.93 ms.

Result: on iOS the UI isolate never lost. `always` costs 0.05 to 1.3 ms more per call for small reads and is up to 70% slower (S 1 000) and 1 to 30% slower
for 10 000 rows; the UI isolate's own gap stays 3 to 15 ms up to 10 000 rows (the library slices the mapping), while
the 100 000-row `always` read produced the only gaps over 16 ms (19 and 40 ms: the result is copied between isolates in one piece).
This agrees with the Samsung and the Windows measurements: no case for a background isolate; `never` as the default is right on iOS.

## Writes: where the cost is (`serialization_probe_test`)

`LIBRARY-saveAll` is the library's sliced `saveAll`; `raw` is one raw batch insert of prepared rows; `prototype` prepares the rows in an isolate.

| Shape, rows | library saveAll | raw prepared insert | isolate prototype |
|---|---|---|---|
| S 1 000 | 20.8 ms (gap 8) | 8.9 ms (4) | 9.3 ms (3) |
| S 10 000 | 162 ms (20) | 60 ms (30) | 59 ms (16) |
| S 100 000 | 1 582 ms (21) | 494 ms (**152**) | 566 ms (65) |
| M 10 000 | 248 ms (19) | 120 ms (39) | 135 ms (44) |
| M 100 000 | 2 440 ms (30) | 1 106 ms (**305**) | 1 381 ms (327) |
| B 1 000 | 73 ms (16) | 58 ms (30) | 130 ms (31) |
| B 10 000 | 666 ms (38) | 629 ms (**224**) | 1 394 ms (234) |

The library is 1.1 to 3.2 times slower than a raw insert in total, and keeps the UI gap at 38 ms or less where the raw insert freezes it for 150 to 305 ms
(the sliced loops paused 110 / 166 / 112 times for 39 / 54 / 35 ms in the 100 000 / 100 000 / 10 000-row runs). The isolate prototype is not
faster (slower for the wide shape B: 2.2 times) and does not remove the freeze (the hand-over to sqflite is the long block).

## UI freeze probe (`ui_freeze_probe_test`, `fluent_freeze:` lines)

All passed. Worst gaps: init (first open, 6 tables) 31 ms; `saveAll` 1 000 rows 5 ms, 10 000 rows 19 ms, 100 000 rows in one call 51 ms (wall 1.7 s);
`updateWhere` / `deleteWhere` over 100 000 rows 4 ms; `find` 100 000 rows 7 ms with `fromJson` on the UI isolate and 8 ms with `isolateFromJson` (same wall time 371 / 372 ms:
the isolate gives nothing here); `findById` x500 3 ms; save of 20 rows of 200 KB 28 ms; watch with 30 writes 16 ms; one `saveAll` of 2 000 watched rows 22 ms;
500 article trees with 10 comments each 30 ms; eager `findAll` of 5 000 articles with 50 000 comments 25 ms (251 ms); sync pull of 10 000 rows 19 ms, push 7 ms;
migrations on 50 000 rows 3 to 5 ms (34 ms wall); account sign-in x4 18 ms. Nothing over 51 ms.

## Sync UI stall (`sync_ui_stall_probe_test`)

| Rows | write with entries (500 per batch) | `stats()` full queue | `syncNow()` sends the queue |
|---|---|---|---|
| 10 000 | 429 ms, stall 14 ms | 3 ms, stall 2 ms | 487 ms, stall 10 ms |
| 50 000 | 1 469 ms, stall 4 ms | 14 ms, stall 3 ms | 2 195 ms, stall 7 ms |

Pending 0, server rows equal to written rows, no duplicates, in both runs.

## Read pool (`read_pool_probe_test`)

Idle cost: `readConnections` 0 / 1 / 2 / 4 = RSS 400 / 412 / 417 / 422 MB (the whole process of the test app), open 54 / 7 / 7 / 8 ms.

| Load | pool 1 | pool 2 | pool 4 |
|---|---|---|---|
| read-heavy, 1 500 ops | 875 ops/s, p95 19.6 ms | 1 765 ops/s, p95 10.0 ms | 3 348 ops/s, p95 6.2 ms |
| mixed (about 5% writes) | 831 ops/s, p95 20.8 ms | 1 357 ops/s, p95 16.0 ms | 1 921 ops/s, p95 13.3 ms |
| 20 watches, a write refreshes all | 22 ops/s, p50 45.9 ms | 27 ops/s, p50 36.5 ms | 29 ops/s, p50 34.1 ms |

Reads scale with the pool (4 connections: 3.8 times the throughput of one for read-heavy, 2.3 times for mixed); the watch-heavy load gains little (the refresh work is mostly serial).

## Other results of the same iOS run

- Device suite on the simulator (`tool/device_suite.py`, `FLUENT_TEST_PLATFORM=true`): every area passes (analyzer 80, db 420, engine 390, provider_crud 585, provider_schema 378, provider_sync 564, regressions 82, stats 42, ...);
  the stress area ran at scale 1. Two findings, both fixed in this change: the drain key of `signIn(fresh: true)` held a NUL that sqflite_darwin cuts (`FIXED_ISSUES.md`), and three NUL tests expected the desktop behaviour.
