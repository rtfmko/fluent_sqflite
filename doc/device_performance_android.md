# Performance: Android phone vs desktop (stress tests, 2.0.0-dev.5.1)

The stress tests of `test/stress` (the same guarantees as the suite, on a big world; correctness is asserted, times
are only measured) on a phone and on the development machine, at scale 1 and scale 5. Times are wall clock of one
run; read them as orders of magnitude, not as exact numbers.

| | Phone | Desktop (host) |
|---|---|---|
| Device | Samsung Galaxy S22 Ultra (SM-S908B, Exynos 2200, s5e9925), Android 16 | Intel Core i7-13700KF, 32 GB, Windows 11 |
| SQLite | 3.44.5 (platform, through sqflite's platform channel) | sqlite3 through FFI (`sqflite_common_ffi`) |
| Build | profile (`flutter drive --profile`) | `flutter test` (JIT) |
| Conditions | other apps closed; each scale started below 30 °C, no thermal throttling (status 0); 33.6 °C at the end of x5 | idle |
| Date | 2026-12-08 | 2026-12-08 |

How to run (phone): `python tool/device_suite.py`, then in `example/`:
`fvm flutter drive --profile --driver=test_driver/integration_test.dart --target=integration_test/core/stress_test.dart -d <device> --dart-define=FLUENT_TEST_PLATFORM=true --dart-define=FLUENT_STRESS=<n>`
(the report is printed, lines starting with `[stress-md]`). Host: `FLUENT_STRESS=<n> bash tool/mirror_test.sh <name> test/stress`.

## Results

- Correctness: every stress test passes on the phone at scale 1 and 5, except "big table of wide rows" at scale 5,
  which **crashed the app** (below). Two harness fixes were needed for the phone: the huge rows of that test are
  768 KB + 768 KB on Android (2 MB CursorWindow; 4 MB + 4 MB on the host, so its "full read" steps are not the same
  data), and the "worker and app at once" chaos test opens the file through FFI on both sides on a device (two SQLite
  libraries in one process do not see each other's locks).
- The phone is about **1.5–3× slower** than the desktop for writes, relation graphs and sync, and close to the
  desktop for small reads (category trees, the outbox screens: at or below 1×). At scale 5 the gap grows to 3–4× (a
  warm phone, bigger transactions).
- **Large result sets cost the most on Android**: a full read of 5 000 rows holding 64 MB of wide values takes
  2.6 s on the phone vs 0.26 s on the host (×10): sqflite copies the whole result through the platform channel.
  The keyset walk over the same table (pages of 700) is ×3. Prefer pages / keyset reads for big tables on Android.
- "the app starts while the worker sends ..." at scale 5: 18.9 s on the phone vs 0.18 s on the host is a different
  split of the same work, not a slowdown: on the phone the app sent the rest inside that step ("the app sends the
  rest" is 62 ms); both steps together are 19.0 s vs 6.6 s (×2.9).

## Findings

1. **A very large read crashed the app on Android** (fixed: reads in cursor pages, `FIXED_ISSUES.md`). At scale 5 "big table of wide rows"
   reads 25 000 rows with about 100 MB of values in one `findAll`; sqflite builds the whole answer in the Java heap
   (256 MB limit for the app) and fails with `OutOfMemoryError` on its own thread: the process is killed, nothing
   reaches Dart. Insert (10.3 s) and the keyset walk (2.1 s) of that run had passed.
   After the fix (reads in cursor pages of about 4 MB, 2026-12-09) the same test passes on the phone at scale 5: full
   read of 25 000 rows 4.4 s (keyset walk 4.5 s), peak RSS 702 MB.
2. **The main thread is blocked during the chaos sync runs** (to check). Android reports "Skipped N frames" after
   every sync / recovery step of "sync chaos, big queue killed": about 380 frames per step at scale 1, about 11 500
   at scale 5 (each step 100–140 s). Flutter on Android runs Dart on the main thread, so the test (it runs on the
   main isolate) kept the event loop busy for long stretches. Whether a real app's UI freezes while the sync engine
   sends a big queue needs its own measurement (a UI-stall benchmark of `runSync` / `autoSync` like the read
   benchmark's "longest UI stall"): `TODO.md`.

## Summary per test (seconds)

| Test | host x1 s | phone x1 s | host x5 s | phone x5 s | peak RSS host / phone x5 MB |
|---|---:|---:|---:|---:|---|
| category trees | 0.2 | 0.2 | 0.6 | 0.8 | 173 / 290 |
| article graph | 0.9 | 1.7 | 2.1 | 7.7 | 239 / 327 |
| many tables, many clients | 3.5 | 6.1 | 9.3 | 14.6 | 325 / 310 |
| sync engine, big queue | 3.5 | 6.0 | 8.7 | 32.9 | 184 / 329 |
| big table of wide rows | 4.7 | 15.0 | 10.7 | crashed | 747 / — |
| sync chaos, big queue killed | 26.5 | 68.7 | 267.7 | 840.2 | 414 / 495 |
| sync chaos, worker and app at once | 2.3 | 6.0 | 16.0 | 47.9 | 254 / 516 |

### category trees

| Step | host x1 ms | phone x1 ms | phone/host | host x5 ms | phone x5 ms | phone/host | details (phone x5, else x1) |
|---|---:|---:|---:|---:|---:|---:|---|
| save tree N (N nodes) in one call | 166 | 121 | ×0.7 | 156 | 127 | ×0.8 |  |
| load tree N to depth N | 52 | 33 | ×0.6 | 70 | 47 | ×0.7 | 23 reads |
| save tree N (N nodes) in one call #2 | — | — | — | 94 | 115 | ×1.2 |  |
| load tree N to depth N #2 | — | — | — | 29 | 39 | ×1.3 | 23 reads |
| save tree N (N nodes) in one call #3 | — | — | — | 61 | 125 | ×2.0 |  |
| load tree N to depth N #3 | — | — | — | 22 | 25 | ×1.1 | 23 reads |
| save tree N (N nodes) in one call #4 | — | — | — | 55 | 125 | ×2.3 |  |
| load tree N to depth N #4 | — | — | — | 29 | 38 | ×1.3 | 23 reads |
| save tree N (N nodes) in one call #5 | — | — | — | 50 | 119 | ×2.4 |  |
| load tree N to depth N #5 | — | — | — | 16 | 37 | ×2.3 | 23 reads |

### article graph

| Step | host x1 ms | phone x1 ms | phone/host | host x5 ms | phone x5 ms | phone/host | details (phone x5, else x1) |
|---|---:|---:|---:|---:|---:|---:|---|
| save N article graphs in batches of N | 599 | 1 333 | ×2.2 | 1 422 | 6 251 | ×4.4 |  |
| read every article with its relations (after the save) | 154 | 172 | ×1.1 | 399 | 773 | ×1.9 | 10000 rows, 27 reads |
| delete N articles | 19 | 26 | ×1.4 | 43 | 97 | ×2.3 |  |
| read every article with its relations (after deleting half) | 38 | 77 | ×2.0 | 174 | 382 | ×2.2 | 5000 rows, 15 reads |

### many tables, many clients

| Step | host x1 ms | phone x1 ms | phone/host | host x5 ms | phone x5 ms | phone/host | details (phone x5, else x1) |
|---|---:|---:|---:|---:|---:|---:|---|
| first start: N tables created | 1 037 | 1 949 | ×1.9 | 980 | 1 393 | ×1.4 |  |
| N clients x N calls at once | 1 932 | 2 239 | ×1.2 | 7 578 | 9 741 | ×1.3 | 2928 writes, 887 checked reads, 472 rolled-back transactions |
| compare every table | 91 | 393 | ×4.3 | 178 | 1 374 | ×7.7 |  |
| close | 102 | 192 | ×1.9 | 141 | 227 | ×1.6 |  |
| second start (schema up to date) | 148 | 670 | ×4.5 | 141 | 568 | ×4.0 |  |
| compare after the restart | 82 | 468 | ×5.7 | 174 | 1 078 | ×6.2 |  |

### sync engine, big queue

| Step | host x1 ms | phone x1 ms | phone/host | host x5 ms | phone x5 ms | phone/host | details (phone x5, else x1) |
|---|---:|---:|---:|---:|---:|---:|---|
| N changes of N orders (entries written with them) | 271 | 240 | ×0.9 | 653 | 1 937 | ×3.0 | 10000 entries |
| N rows of the mirrored table | 106 | 151 | ×1.4 | 259 | 1 360 | ×5.3 |  |
| stats() on the full outbox | 11 | 4 | ×0.4 | 10 | 31 | ×3.1 | pending 20000 |
| app: half the queue in parallel (N % failures) | 1 085 | 1 873 | ×1.7 | 2 582 | 8 111 | ×3.1 | sent 7119, max in flight 8 |
| worker: runs with a N s budget (at most N) | 1 700 | 3 425 | ×2.0 | 4 844 | 20 884 | ×4.3 | 117 runs, sent 10000 |
| app: what is left (server healed) | 69 | 128 | ×1.9 | 64 | 230 | ×3.6 | sent 10000 |
| entries() on the full outbox (the newest N, as a screen asks) | 5 | 4 | ×0.8 | 4 | 7 | ×1.8 | 200 entries |
| retention purge of the sent entries (N days later) | 10 | 20 | ×2.0 | 22 | 85 | ×3.9 | 0 entries left |

### big table of wide rows

| Step | host x1 ms | phone x1 ms | phone/host | host x5 ms | phone x5 ms | phone/host | details (phone x5, else x1) |
|---|---:|---:|---:|---:|---:|---:|---|
| insert N rows in batches of N | 2 399 | 3 964 | ×1.7 | 4 289 | 10 337 | ×2.4 |  |
| keyset walk, pages of N | 306 | 943 | ×3.1 | 709 | 2 073 | ×2.9 | 25000 rows |
| full read (after the insert) | 259 | 2 639 | ×10.2 | 583 | — | — | 5000 rows |
| burst of N unawaited calls | 568 | 1 248 | ×2.2 | 2 284 | — | — |  |
| rolled-back transaction of N saves | 150 | 273 | ×1.8 | 554 | — | — |  |
| full read (after the rollback) | 256 | 2 588 | ×10.1 | 568 | — | — | 4866 rows |
| committed transaction of N saves | 205 | 371 | ×1.8 | 704 | — | — |  |
| full read (after the commit) | 245 | 2 600 | ×10.6 | 566 | — | — | 4866 rows |

### sync chaos, big queue killed

| Step | host x1 ms | phone x1 ms | phone/host | host x5 ms | phone x5 ms | phone/host | details (phone x5, else x1) |
|---|---:|---:|---:|---:|---:|---:|---|
| N changes written (concurrency N) | 1 028 | 1 593 | ×1.5 | 2 451 | 7 341 | ×3.0 |  |
| the sync, copied at N random kill points | 4 635 | 10 126 | ×2.2 | 19 037 | 60 003 | ×3.2 | 6 copies, 51000 taken before the end |
| recover kill #N | 4 272 | 12 222 | ×2.9 | 45 055 | 126 945 | ×2.8 |  |
| recover kill #N #2 | 3 928 | 10 942 | ×2.8 | 43 821 | 135 833 | ×3.1 |  |
| recover kill #N #3 | 3 758 | 10 404 | ×2.8 | 42 203 | 138 659 | ×3.3 |  |
| recover kill #N #4 | 3 714 | 9 961 | ×2.7 | 41 591 | 137 934 | ×3.3 |  |
| recover kill #N #5 | 3 701 | 9 895 | ×2.7 | 42 404 | 136 142 | ×3.2 |  |
| recover kill #N #6 | 1 446 | 3 519 | ×2.4 | 31 163 | 97 298 | ×3.1 |  |

### sync chaos, worker and app at once

| Step | host x1 ms | phone x1 ms | phone/host | host x5 ms | phone x5 ms | phone/host | details (phone x5, else x1) |
|---|---:|---:|---:|---:|---:|---:|---|
| N changes for the worker | 153 | 461 | ×3.0 | 697 | 2 756 | ×4.0 |  |
| the app starts while the worker sends, writes N changes at once, presses sync now | 49 | 110 | ×2.2 | 180 | 18 886 | ×104.9 |  |
| the worker ends (it handed over) | 10 | 20 | ×2.0 | 1 | 0 | ×0.0 | worker sent 207, errors [] |
| the app sends the rest | 1 491 | 4 200 | ×2.8 | 6 410 | 62 | ×0.0 |  |


Read benchmark of the same phone (reads, UI stalls, queue scenarios): `doc/device_report_android.md`, section 2.
