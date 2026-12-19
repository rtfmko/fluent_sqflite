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

   **Measured (2026-12-17, dev.8, Samsung SM-S908B, Android 16, `example/integration_test/sync_ui_stall_probe_test.dart`
   = `test/stress/sync_ui_stall_test.dart`; 1 ms timer, longest gap between ticks):** a queue of 10 000 / 50 000 event
   entries (batches of 500, send batches with concurrency 8), every entry reached the server exactly once.

   | Step | 10 000: time / longest stall | 50 000: time / longest stall |
   |---|---|---|
   | write rows with their entries | 3154 ms / 71 ms | 13 626 ms / 30 ms |
   | `stats()` on the full queue | 28 ms / 7 ms | 72 ms / 5 ms |
   | `syncNow()` sends the queue | 2592 ms / 36 ms | 11 323 ms / 36 ms |
   | `stats()` after | 18 ms / 4 ms | 68 ms / 3 ms |

   The stall does not grow with the queue (desktop: 40-44 ms writing, 9 ms sending). 71 ms is about four frames, once,
   at warm-up. So the engine itself does not freeze the UI; the thousands of skipped frames of the chaos run came
   from the test's own busy loop.

## UI freeze audit (2026-12-17, dev.8, Samsung SM-S908B, Android 16)

`example/integration_test/ui_freeze_probe_test.dart`: a spinner animates while a scenario runs; a 1 ms timer measures the
gaps of the event loop (worst, p95, count over 16 / 50 ms) and `FrameTiming` the frames (build + raster). Debug-free
(`flutter test` on the device, platform sqflite). Gaps are the time the UI isolate could not run.

| Scenario | Wall | Worst gap | Gaps over 50 ms | Where the time goes |
|---|---|---|---|---|
| init, first open, 6 tables | 468 ms | 82 ms | 1 | schema create + first sync, once per install |
| close / reopen 20k rows | 46 / 92 ms | 10 / 14 ms | 0 | |
| migration: add column + index, 50k rows | 160 ms | 14 ms | 0 | in SQLite, off the UI isolate |
| migration: NOT NULL + backfill (rebuild), 50k rows | 238 ms | 7 ms | 0 | same |
| 200 single saves | 639 ms | 9 ms | 0 | |
| saveAll 1 000 / 10 000 rows | 120 / 738 ms | 21 / 81 ms | 0 / 1 | row preparation (`buildJson`, codecs) |
| **saveAll 100 000 rows in one call** | 7211 ms | **840 ms** | 3 | row preparation + one 100 000-operation batch (fixed, below) |
| updateWhere / deleteWhere over 100 000 rows | 214 / 90 ms | 22 / 9 ms | 0 | in SQLite |
| find 1 000 / 10 000 / 100 000 rows | 45 / 281 / 1702 ms | 12 / 19 / 19 ms | 0 | sliced mapping on the UI isolate |
| find 100 000 rows through `isolateFromJson` | 1877 ms | 94 ms | 1 | handing 100 000 models back from the isolate |
| 500 findById, count over 100 000 | 646 / 30 ms | 24 / 6 ms | 0 | |
| find 200 rows of 200 KB (40 MB) / save 20 of them | 538 / 239 ms | 26 / 52 ms | 0 / 1 | save: checks and encoding of 4 MB of text |
| watch: two watches (10 000 / 200 rows), 30 writes; one saveAll of 2 000 watched rows | 2917 / 324 ms | 26 / 25 ms | 0 | re-emits, mapped in slices |
| relations: save 500 trees (5 500 rows) | 533 ms | 86 ms | 1 | row preparation of the relation writer |
| relations: findAll 5 000 articles + 50 000 comments | 921 ms | 68 ms | 2 | mapping of the children |
| sync pull apply 10 000 rows / push 10 000 rows | 958 / 2443 ms | 96 / 24 ms | 2 / 0 | pull: row preparation |
| accounts: init, switchTo x20, memory pressure, moveAccount 2 000 rows, signOut | 134 / 96 / 40 / 479 / 120 ms | 38 / 17 / 6 / 18 / 13 ms | 0 | |
| accounts: signIn x4 (new files, 2 000 rows each) | 1545 ms | 97 ms | 3 | creating the file + schema + the first save |

Findings:

1. Reads, migrations, deletes and `updateWhere` never block the UI isolate for a frame or two at most: the work is in
   SQLite or sliced.
2. **A big save blocked it.** `saveAll` prepared every row (`buildJson`, value codecs, checks) in one synchronous loop and
   sent one batch of all operations: 840 ms for 100 000 rows, 81-96 ms for 10 000. Fixed in dev.8: the rows are prepared in
   slices of `frameBudget` with a pause for the event loop (`sliceAfterRows` applies, like the mapping of a read), and the
   batch is sent in slices inside the same transaction. On the desktop the worst gap of 100 000 rows went from 346 to 118 ms
   (update: 285 to 70 ms); the wall time grows by a quarter (more round trips). The relation writer prepares its rows in slices
   too (dev.8, test `relation_write_slicing_test.dart`). Measured again on the phone (2026-12-17, same Samsung): saveAll
   100 000 rows worst gap 840 -> 169 ms (4 gaps over 50 ms, was 3; wall 7 211 -> 8 747 ms), 10 000 rows 81 -> 24 ms, 1 000 rows
   21 -> 31 ms (noise level); save of 500 trees worst gap 86 -> 45 ms (wall 533 -> 521 ms); sync pull of 10 000 rows 96 -> 31 ms,
   sync push 24 -> 31 ms. Still over 50 ms: saveAll of 100 000 rows (169 ms: the part that is not sliced), find of 100 000 rows
   (56 ms, with `isolateFromJson` 97 ms), relations findAll of 55 000 rows (74 ms, 2 gaps), moveAccount of 2 000 rows (62 ms), signIn of 4 new
   accounts (77 ms), save of 20 rows of 200 KB (53 ms), first `init` (81 ms).
3. Left (smaller, once per action): a
   100 000-row `isolateFromJson` read hands the models back in one message (94 ms), a first `init` (82 ms).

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
