# Read pool sizing (dev.8 D2: measurements only, no library change)

Question: would a pool that grows and shrinks at run time beat a fixed 4 (or fixed 2)?

## How the pool works today

- **Created:** `_openReadConnections` (`fluent_db_init.dart`) opens `readConnections` read-only connections (0 or more, more than 4 warns since dev.8.2; global
  `FluentConfig`, per database `FluentDbConfig`, else the tuner: 2, or half the cores with `FluentTuning.readConnections`)
  for a file in WAL mode. `init` opens them; `_warmReaders` (`fluent_db_account_pool.dart`) opens them in the background
  for an account that becomes active or an app that resumes.
- **Closed:** `FluentEngine.detachReaders` (inactive account, app in the background, memory warning keeps the small cache),
  `_closeReaders` at shutdown. A connection a read still borrows closes when that read ends (`_orphanReaders`).
- **Picked:** the scheduler starts at most `max(1, readers)` reads per database (`fluent_engine_scheduling.dart`); a read
  takes the last free connection (`_freeReaders.removeLast()`); with no pool it runs on the main connection. Writes wait
  for running reads and run on the main connection. Concurrency of reads is therefore exactly the pool size.
- **A resize would touch:** `attachReaders` / `detachReaders` (free list and `_readers` list), the `maxReads` in the
  scheduler, `_warmReaders` / `_applyReadersOf` (generation counter), the tuner (`readConnections`), account switches,
  `FluentDbConfig.readConnections` validation (not negative), and the `readConnectionCount` users.
- **Races a resize must survive:** closing a connection a read has borrowed (today: orphan list); a resize during a
  transaction or a pause; a grow that finishes after the account went inactive (today: generation check); two resizes in
  flight; a read that starts between `removeLast` and the close; restart while a job runs (`_stopWarmUps`).

## Measurements

Table of 20–50k rows, `grp` unindexed (a read scans), 16 reads in flight (`findMaps`), mixed = the same reads plus a
writer saving 5 rows every 4 ms, watch-heavy = 20 watches, each write refreshes all of them (latency = write until the
last watch showed it). Probe: `example/integration_test/read_pool_probe_test.dart`. "busy" = readers running, sampled
every 2 ms (`FluentEngine().stats.activeReads`), peak always equals the pool size because 16 reads are queued.

| load | pool | Desktop (Windows, FFI) ops/s · p50 · p95 ms | Samsung S22 Ultra (Android 16) ops/s · p50 · p95 ms |
|---|---|---|---|
| read-heavy | 1 | 174 · 90 · 115 | 113 · 141 · 192 |
| read-heavy | 2 | 861 · 17.6 · 21.9 | 309 · 51.3 · 55.3 |
| read-heavy | 4 | 872 · 18.0 · 24.2 | 318 · 49.9 · 51.4 |
| mixed | 1 | 147 · 112 · 140 | 106 · 151 · 193 |
| mixed | 2 | 622 · 25.4 · 29.2 | 284 · 56.2 · 57.7 |
| mixed | 4 | 538 · 28.2 · 44.5 | 278 · 57.4 · 60.3 |
| watch-heavy (rounds/s · round p50 · p95 ms) | 1 | 6 · 171 · 217 | 5 · 219 · 270 |
| watch-heavy | 2 | 10 · 102 · 115 | 7 · 146 · 167 |
| watch-heavy | 4 | 12 · 83 · 94 | 8 · 118 · 130 |

Average busy readers (read-heavy / mixed / watch-heavy): pool 2: 2.0 / 1.8 / 1.6; pool 4: 4.0 / 3.4–3.5 / 2.9–3.2.

Idle cost (the same file, readers warmed; one run each, so noise is ±10 ms / ±2 MB):

| pool | open time (desktop · Samsung) ms | RSS desktop MB | RSS Samsung MB | file descriptors (Samsung) |
|---|---|---|---|---|
| 0 | 404 · 356 | 370.5 | 375.9 | 170 |
| 1 | 55 · 73 | +1.9 | +16 | +2 |
| 2 | 52 · 145 | +2.6 | +14 | +4 |
| 4 | 53 · 66 | +5.3 | +22 | +8 |

(The open time of pool 0 includes first-run schema creation, so it is not comparable.) Each reader costs 2 descriptors
(file + WAL index) and roughly 1–5 MB of page cache on the desktop; on the phone the RSS delta is noisy (starts with
other work) and about 14–22 MB for the pool.

## Verdict

- **Pool 1 → 2 is the big step** (read-heavy 5× on the desktop, 2.7× on the phone). **2 → 4 adds almost nothing**: +1% (desktop)
  and +3% (phone) in read-heavy, nothing in mixed (slightly worse p95 on the desktop), +20% rounds/s in watch-heavy.
  The phone has big/little cores; the scans there are bound by memory bandwidth, not by the number of connections.
- A dynamic pool would save the 2 extra descriptors and a few MB per idle reader, and open nothing more than 2 under
  normal load. Against that: the race list above, in a part of the engine where every race is a data-visibility bug.
  **Recommendation: no dynamic resize.** Keep the fixed size, default 2 (already the tuner's default); apps with many
  concurrent watches on a big table may set 4 (`FluentDbConfig(readConnections: 4)`), which costs about 2 descriptors and
  a few MB. A fixed 4 for everyone would buy ~nothing for most apps and cost memory on small phones.
- Open question left out of scope: reads were scans; for short indexed reads the main cost is the channel round trip and
  mapping, where the pool size matters even less.
