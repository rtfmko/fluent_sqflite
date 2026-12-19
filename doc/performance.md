# Performance

Imports: `package:fluent_sqflite/fluent_sqflite.dart`; column types, converters and migrations are in `schema.dart`,
logging, diagnostics and tuner settings in `diagnostics.dart`.

Defaults are tuned for apps; you rarely need to change anything. This page explains what happens and the knobs.

## The engine

Every call goes through a queue per database. Calls keep their order around writes (a read never sees less than the
writes called before it, a write never overtakes an earlier call); reads between two writes are reordered by priority
(`ExecutionPolicy(priority: ...)`). Identical reads in flight are answered once (the callers get their own lists of the same
model objects: copy a model before changing it), adjacent saves of a table are merged (never two saves of one key),
queued `findById` calls become one `IN (...)` query. A read waiting long gains priority, so background reads are not
starved. `FluentDb.engineStats()` shows the queue and these counters.

Lookups queued together (`findById`) run as one `IN (...)` query. The key of each returned row is read from the
stored row (`FluentBatchKeys.fromRows`, default): `buildJson` does not run per model. `batchKeys:
FluentBatchKeys.fromModels` (table, database or global setting) reads the keys from the built models instead, which
costs one `buildJson` per returned model. A row that matches none of the requested keys (a case-insensitive key) is
looked up call by call, and the `batchKeysMismatch` hint is logged once.

```dart
@override
FluentTableConfig get tableConfig => const FluentTableConfig(batchKeys: FluentBatchKeys.fromModels);
```

Each provider can set the default policy of its calls (`ExecutionPolicy get policy`); a call's `policy:` overrides
what it sets, `FluentConfig.defaultPolicy` fills the rest.

## Parallel reads

sqflite runs the statements of one connection one after another. In WAL mode (the default) the library opens
`readConnections` read-only connections (`FluentConfig`, per database `FluentDbConfig`; default 2, up to 4) and runs one read on each at the
same time. Reads inside a transaction use the transaction. In-memory and non-WAL databases have no pool; set
`readConnections: 0` to turn it off.

## Smooth UI with big lists

Turning thousands of rows into models takes time on the UI isolate. Two mechanisms keep frames flowing:

* **Slicing** (always on): lists of `FluentConfig.sliceAfterRows` rows or more (300) are mapped in slices of
  `frameBudget` (4 ms), letting a frame render in between.
* **Background isolate (off by default, not recommended):** with a static factory `isolateMapping: always` maps big lists in a background
  isolate. Measured on a phone and on the emulator it is slower than the slices for light models (see the measurements below).

```dart
@override
Note Function(Map<String, dynamic> json)? get isolateFromJson => Note.fromJson; // static, no provider access
```

`FluentConfig.isolateMapping` (per table `FluentTableConfig.isolateMapping`): `never` (default) maps on the UI isolate in slices; `always`
uses the isolate for providers with an `isolateFromJson` (a hint with this code appears when the factory is missing); `smart` is kept for old
code and is the same as `never` (the library no longer picks the isolate by itself: the measurements below show it never won on the phone).
If a factory cannot be sent to an isolate the library warns once and maps on the UI isolate.

If the isolate itself fails (an unsendable factory, a resource problem), the next 2 batches of that table are mapped
on the UI isolate, then the isolate is tried again; each repeated failure doubles the pause (up to 64 batches). Both
steps are reported as `isolateFallback`.

**Big results on phones:** sqflite on Android and iOS sends a query result to Dart as one platform message (on
Android built in the Java heap, which a result of about 100 MB overflows). There a read that may return many rows is
fetched through a cursor in pages of about 4 MB, sized from the table's own rows; a read that fits one page is still
one message. Nothing to set up; reading huge tables in pages (`findPage`) is still faster.

## Diagnostics and the tuner

The library measures its own calls, suggests fixes and — if you allow it — improves things by itself. One setting
decides all of it, globally (`FluentConfig.diagnostics`) or per database (`FluentDbConfig.diagnostics`, wins):

| Preset | Measures (cost model) | Hints | Changes by itself |
|---|---|---|---|
| `FluentDiagnostics.none` | no (reads run in call order, nothing stored) | no | no |
| `FluentDiagnostics.quiet` | yes | no | no |
| `FluentDiagnostics.recommend` (default) | yes | yes (debug / profile; `hintsInRelease` for release) | no |
| `FluentDiagnostics.auto` | yes | yes | everything in `FluentTuning.full` |

Build your own: `FluentDiagnostics(tuning: FluentTuning.full.copyWith(indexes: false, memory: false))`. Every lever of
the tuner has its own switch — turn off what your app does itself or what misbehaves on some devices:

| `FluentTuning` | What it does |
|---|---|
| `indexes` (+ `maxIndexes`, 5) | creates an index for a read that stays slow (from the query plan), while the database is idle, checks after new measurements that it helps (≥ 20 % faster) and drops it otherwise; the report shows the code to declare it in the model |
| `readConnections` | sizes the read pool by the device's cores when you set no `readConnections` |
| `memory` | on memory pressure frees SQLite's memory and uses a small page cache until the app is back (or 2 min) |
| `background` | when the app goes to the background: writes the stats, runs `PRAGMA optimize`; periodic maintenance waits until it is back |
| `checkpoints` | merges the write-ahead log after many writes (when idle) and when the app goes to the background |
| `frameBudget` | fits the slices of big lists turned into models to the display's refresh rate |

Every change is an `autoFix` issue (`tuned`); a change that does not help or fails is taken back (`tuningReverted`) and
the app keeps working. Nothing runs inside a transaction (index changes go through the queue), and nothing is changed
that only works for a new database file.

### Hints

Hints are `FluentIssue`s of type `hint` (see [Errors and logging](errors-and-logging.md#issues-hints-automatic-changes-warnings)).
Reads are judged by their average over 3 runs, never by one spike.

| Kind | When | Suggests |
|---|---|---|
| `missingIndex` | a read shape takes ≥ 100 ms on average and its query plan reads every row or sorts in a temp B-tree | the `FluentIndex` that serves the filter: equality columns first, then the range or the order |
| `bigRead` | an unpaged read returned ≥ 1000 rows | `findPage` |
| `deepOffset` | `offset` ≥ 1000 | `findPage` (each page costs the same) |
| `unordered` | `limit` / `offset` without `orderBy` | an `orderBy`, or `findPage` |
| `like` | a slow `LIKE '%…'` (`contains` / `endsWith`), by its average | `startsWith` with an index on a NOCASE column |
| `relations` | reads loading nested relations take ≥ 100 ms on average | `maxDepth: 1`, `relations: FluentLoad.none`, `lazy: true` |
| `isolate` | big lists are mapped on the UI isolate | an `isolateFromJson` |
| `saveLoop` | ≥ 50 awaited single saves of one table within 2 s | `saveAll` |
| `lookupLoop` | ≥ 30 awaited `findById` calls of one table within 2 s (N+1) | `findByIds(ids)` |
| `flood` | ≥ 1000 calls queued at once | `saveAll`, awaiting the calls |
| `polling` | the same read ran 10 times, spread over time, while the data did not change | `watch` |
| `queueWait` | a call waited ≥ 1 s in the queue | shorter transactions, smaller write chunks (names the slow call before it) |
| `slowWrite` | one write took ≥ 500 ms | smaller chunks |
| `refIndex` | a relation load or filter reads reference columns that have no index (`indexReferences` off) | turning it on, or one `FluentIndex` |
| `enumValues` | at `init`: an enum field without `enumValues` (reads return a String) | the `enumValues` entry |
| `redundantIndex` | at `init`: an index whose columns start another index or the key | removing it |
| `syncKey` | at `init`: a synced table with an auto-increment key (devices create the same ids) | a text key, or `FluentTableConfig(serverKey:)` |
| `fullTextOff` | a search ran without a full-text index (`fullText: off`, or no FTS in the device's SQLite) | `fullText: auto` |

The index advice comes from SQLite itself: for a slow query shape the library runs `EXPLAIN QUERY PLAN` once (debug and
profile builds only, outside the queue, so it never delays your calls) and suggests an index only when the plan shows a
full scan with a filter or a temp B-tree for the order. In release (`hintsInRelease`) it uses the filtered columns no
index starts with instead. Small tables never get one: they are not slow.

```dart
debugPrint('${FluentDb.report()}');
// Important — fix first (2)
//   • Add an index on notes(folder_id, updated_at)
//     ...
// Medium (1) / Small wins (1) / Changed automatically / Warnings
```

To learn what is slow on real devices: `FluentConfig(diagnostics: FluentDiagnostics(hintsInRelease: true))` and
`FluentDb.onIssue(types: {FluentIssueType.hint}).listen(...)`. Keep hints out of crash reporting so they do not mix
with crashes. `PRAGMA optimize` runs on close and every 6 h (`optimizeInterval`).

The query plan behind an index hint runs as a background-priority read through the queue (debug and profile only),
so it never waits on or blocks a transaction of the app.

## Query stats

The engine measures every query shape (table, operation, condition without values): average time, rows returned, runs,
failures, and per table the cost of turning a row into a model. It schedules reads with these numbers and the analyzer
builds hints from them. They are kept in each database's own `__fluent_stats` table — written only when they changed,
while the database is idle, at most every 5 minutes and on close — so they are known right after a restart and go away
with the database. In-memory and read-only databases keep them in memory only; shapes unused for 30 days are dropped.

```dart
debugPrint('${FluentDb.queryStats()}');                                  // every measured shape, slowest first
final FluentQueryStats notes = FluentDb.queryStats(dbKey: AppDb.main, table: 'notes');
```

## Serialization: UI isolate or background isolate (measured)

Where rows become models, and models become rows (`example/integration_test/serialization_probe_test.dart`, measured on the
Android emulator (Android 17, software rendering) and on Windows desktop, 2026-12-17; a 1 ms timer measures the gaps, a spinner
runs, nothing else). The emulator's idle baseline is a worst gap of 36 ms and a p95 of 17 ms (its frames take 17 ms), so gaps
under about 35 ms there are noise; the desktop baseline is 4 ms / 2 ms.

**What runs where.**

| Step | Where | Notes |
|---|---|---|
| SQL execution, result rows | sqflite's own thread (Android) / its FFI isolate (desktop) | not the UI isolate; the rows reach it as maps |
| Rows → models (`fromJson`, codecs, JSON / date / enum decoding) | the UI isolate, in slices of `frameBudget` (4 ms) from `sliceAfterRows` (300) rows; or a background isolate | background only with `isolateFromJson` and `isolateMapping` `always`, or `smart` when the table has 100 or more rows in the list and the measured mapping would take 8 ms or more |
| Models → rows (`buildJson`, codecs, `jsonEncode` of JSON columns, checks) | always the UI isolate, in slices from `sliceAfterRows` | no isolate path; relation trees are walked on the UI isolate |
| The isolate of a read | spawned per call (`Isolate.run`), not reused | rows are copied in, models copied back |

**Read, emulator, per call (UI isolate / background isolate / smart), S = 3 columns, M = 14, B = 46 with JSON, list, blob columns.**

| Rows | S never | S always | S smart | M never | M always | B never | B always |
|---|---|---|---|---|---|---|---|
| 1 | 6.2 ms | 8.8 ms | 6.6 ms | 6.5 | 8.9 | 6.4 | 10.2 |
| 10 | 5.3 | 10.3 | 6.6 | 5.7 | 8.7 | 6.4 | 12.9 |
| 100 | 5.7 | 11.9 | 7.2 | 9.2 | 12.4 | 12.0 | 17.5 |
| 1 000 | 41.9 | 15.8 | 31.7 | 51.6 | 29.9 | 154 | 103 |
| 10 000 | 421 | 158 | 165 | 630 | 210 | 1 605 | 1 077 |
| 100 000 | 2 783 | 1 518 | 1 547 | 4 115 | 2 453 | n/a | n/a |

* The crossover on the emulator is between 100 and 1 000 rows for every shape: below it the isolate costs 3 to 6 ms more (spawn about
  1.3 to 5 ms, plus copying), from 1 000 rows it is 1.4 to 2.7 times faster. `smart` follows the better side from 10 000 rows (165 against
  158 ms for S); at 1 000 rows it still maps on the UI isolate.
* The UI gap does not improve with the isolate: worst gaps stay in the 14 to 35 ms noise band up to 10 000 rows in every mode, and at
  100 000 rows the isolate shows the worst single gap (65 and 67 ms against 41 and 33 ms): sending 100 000 row maps in and the
  models back are deep copies that run on the UI isolate in one piece. The sliced UI path trades wall time for smoothness (each pause
  waits for a frame, so the emulator maps 100 000 S rows in 2.8 s with 42 gaps over 16 ms and none over 50).
* Relation trees (customer, 3 orders, 4 lines): never 12 / 12 / 29 / 214 ms for 1 / 10 / 100 / 1 000 customers, always 21 / 22 / 25 / 95 ms.
* Isolate cost: first `Isolate.run(() => 1)` 1.3 ms, median 2.7 ms on the emulator (0.06 ms on desktop); a first always-mode read of 100
  rows 9.0 ms, warm 8 to 12 ms (nothing is cached: every call pays the spawn).
* Desktop: the UI isolate wins or ties at every size (S 10 000 rows: 9.4 ms against 14.6 ms; S 100 000 rows: 143 ms against 220 ms, and the
  isolate run has the one gap over 50 ms: 54 ms; M 100 000 rows 439 against 536 ms, gap 54 ms; B 10 000 rows 264 against 315 ms). `smart` decides
  by "the UI would need 8 ms or more" and does not count the isolate's own copies, so on the desktop it moves S 10 000 rows (14.8 ms against
  9.4 ms) and B 1 000 and 10 000 rows (30 and 325 ms against 26 and 264 ms) to the isolate, where they take longer.

**Write, per call, new rows (buildJson only / buildJson plus manual codecs / raw batch insert / isolate prototype / `saveAll`).**

| Shape, rows | emulator buildJson | + codecs | raw insert | isolate prototype (prepare in isolate, insert here) | `saveAll` | `saveAll` worst gap |
|---|---|---|---|---|---|---|
| S 1 000 | 0.12 ms | 0.19 | 88 | 96 | 172 | 36 ms |
| S 100 000 | 13 | 19 | 6 367 | 6 313 | 14 450 | 52 |
| M 10 000 | 8.0 | 15.9 | 775 | 878 | 1 733 | 28 |
| M 100 000 | 65 | 145 | 8 055 | 9 163 | 16 288 | 80 |
| B 1 000 | 3.7 | 79 | 229 | 374 | 370 | 59 |
| B 10 000 | 29 | 790 | 3 055 | 4 414 | 3 760 | 91 |

* Where the CPU goes: for small and medium rows `buildJson` and the codecs are 1 to 3 percent of a save; SQLite and the batch hand-over
  are the rest. Only a big row with JSON and list columns changes that: B spends 790 ms of 3 760 ms (21 percent) on codecs
  (`jsonEncode` of three JSON columns, dates, enums) for 10 000 rows, and a single unsliced block of that is a 1.6 s gap (the library
  slices it: 91 ms worst).
* An isolate for the prepare step does not pay: the models are copied in (a deep copy made by the UI isolate) and the rows copied back.
  Against the same raw insert, S is equal to 9 percent slower, M 14 percent slower, B 44 to 63 percent slower on the emulator (B 10 000 rows
  on desktop: 1 552 ms against 743 ms), and the worst gaps (571 ms for B 10 000, 407 ms for M 100 000 on the emulator) are in the range of
  the raw batch's own hand-over to sqflite (1 135 and 556 ms), far above the library's sliced `saveAll` (91 and 80 ms).
* `saveAll` of 100 000 small rows takes 14 s on the emulator against 6.4 s for a raw batch of prepared rows: the library's checks, row
  writer (an UPDATE-or-INSERT pass, statement cache) and sliced batches cost the other 8 s, spread over frames (182 gaps over 16 ms, one
  over 50).

**Samsung SM-S908B (physical phone, 2026-12-17; the idle baseline is a worst gap of 16 ms, p95 4 ms, frames 7 ms).**

Read, per call (UI isolate `never` / background isolate `always` / `smart`):

| Rows | S never | S always | S smart | M never | M always | M smart | B never | B always | B smart |
|---|---|---|---|---|---|---|---|---|---|
| 1 | 2.2 ms | 3.4 | 1.9 | 2.1 | 3.9 | 1.6 | 1.3 | 4.9 | 2.3 |
| 10 | 3.1 | 4.7 | 2.3 | 3.3 | 5.2 | 2.7 | 2.3 | 7.6 | 4.0 |
| 100 | 5.8 | 8.7 | 4.8 | 9.1 | 12.1 | 8.4 | 20.0 | 23.3 | 18.7 |
| 1 000 | 21.5 | 21.0 | 15.0 | 41.0 | 45.8 | 45.4 | 132 | 171 | 172 |
| 10 000 | 224 | 214 | 210 | 359 | 455 | 439 | 1 578 | 1 812 | 1 830 |
| 100 000 | 1 664 | 2 059 | 1 936 | 3 745 | 4 254 | 4 455 | n/a | n/a | n/a |

* On this phone the isolate never wins: it ties at 1 000 to 10 000 rows of S and loses everywhere else, by 7 to 30 percent (spawn and copy
  cost, about 1 to 3 ms per call, and the copies of 100 000 rows). The emulator's crossover (1 000 rows) does not exist on real hardware.
* The UI gap is smoothest with `never`: S 100 000 rows worst gap 19 ms against 87 ms (`always`) and 80 ms (`smart`); M 100 000 rows 35 ms
  against 97 and 85 ms. `smart` chose the isolate for 100 000 rows and made them 16 percent slower with a four times bigger gap.
* Relation trees (customer, 3 orders, 4 lines), per call, never / always / smart: 4.9 / 11.1 / 5.5 ms for 1 customer, 26.8 / 36.8 / 25.3 ms for
  100, 154 / 197 / 214 ms for 1 000 (worst gaps 22 / 28 / 29 ms). `Isolate.run(() => 1)`: 0.56 ms first, 0.9 ms median, 3.6 ms worst.

Write, per call, new rows (raw insert / isolate prototype / `saveAll`), with the worst gap of `saveAll`:

| Shape, rows | raw insert | isolate prototype | `saveAll` | `saveAll` worst gap / gaps over 50 ms |
|---|---|---|---|---|
| S 1 000 | 49 ms | 60 | 106 | 16 ms / 0 |
| S 100 000 | 2 506 | 3 002 | 8 128 | 74 ms / 2 |
| M 10 000 | 667 | 788 | 1 439 | 27 ms / 0 |
| M 100 000 | 6 427 | 7 614 | 15 419 | 214 ms / 4 |
| B 1 000 | 435 | 946 | 558 | 80 ms / 4 |
| B 10 000 | 3 678 | 9 098 | 6 325 | 196 ms / 44 |
| tree, 1 000 customers (x3 orders x4 lines) | | | 2 773 | 63 ms |

* `buildJson` and the codecs are 1 to 5 percent of a save (S 100 000 rows: 27 and 82 ms of 8 128 ms); the isolate prototype is 5 to 150 percent
  slower than a raw insert (B 10 000 rows: 9.1 s against 3.7 s). Serializing in an isolate does not pay on the phone either.
* The open spot is the batch of a big row: `saveAll` of B (46 columns, JSON and list columns) 10 000 rows has 44 gaps over 50 ms and a worst gap
  of 196 ms; M 100 000 rows 4 gaps, 214 ms. The slice is counted in rows (`sliceAfterRows`) and the time is in the hand-over of the batch to
  sqflite, which grows with the bytes of a row. Fixed afterwards in dev.8: a slice also closes at 256 KB of arguments; the same probe on the
  phone gives B 10 000 rows 5 109 ms with 5 gaps over 50 ms (worst 91 ms), B 1 000 rows 539 ms with none (worst 30 ms), M 100 000 rows
  15 176 ms with 5 gaps (139 ms, was 4 and 214 ms); S 100 000 rows takes the same time with and without the limit (10.0 and 10.1 s in
  one session: a narrow row never reaches the byte limit). A 64 KB limit was slower (B 10 000 rows 7.8 s) and no smoother.
* Relation tree save (customer, 3 orders, 4 lines, 1 000 customers = 16 000 rows): 2.4 s on the emulator, 298 ms on desktop.

**Reading the numbers.** The isolate is a throughput tool for reads of 1 000 rows and more on a slow phone; it is not a smoothness tool
(its copies are not sliced), and it is a loss on small lists. Writes have no isolate path and none would pay.

## Relation indexes

Reference columns of relations (`author_id`, composite references, many-to-many link targets) get an index, so relation
loads, relation filters and deletes of referenced rows never read whole tables. Turn it off globally with
`FluentConfig(indexReferences: false)`, per database with `FluentDbConfig(indexReferences: ...)`, or per table in the
model's `tableConfig`; the narrower setting wins (off globally, on for one database: that database keeps its indexes). Turned off, the
indexes are dropped on the next start and a `refIndex` hint appears when a relation needs one.

## Measuring on a device

```dart
// dependencies: fluent_sqflite_benchmark (a separate package; add it only for the run)
import 'package:fluent_sqflite_benchmark/fluent_sqflite_benchmark.dart';

debugPrint(await FluentBenchmark.run()); // parallel reads, longest UI stall while mapping 5000 rows
```

Run it in profile or release mode on a real phone (the example app has a button for it).

### Benchmarks and regressions

`fluent_sqflite_benchmark` (add it to an app only for the run, profile mode on a real phone) measures more than reads:

```dart
final report = await FluentBenchmark.runScenarios(); // queue, save, relations, deletes
debugPrint(report.toString());
```

Each scenario runs after a warm-up several times; the result holds the median, the time per call or row, the SQL
statements one run sends and what the engine did (`collapsedReads`, `mergedSaves`, `batchedLookups`).

* queue: many concurrent `findById` (merged into `IN` queries), equal reads (answered once), reads between writes
  (writes are barriers), the overhead of one awaited call.
* save: single saves, saves called together (merged), `saveAll` of 1k / 10k rows (`bulkSizes`), `conflictOn` upserts,
  saves with one-to-many children and many-to-many links.
* relations: eager one / many / manyToMany, nested (`maxDepth: 2`) and limited lists for size and 4× size parents.
  Statements must not grow with the parents; `report.nPlusOneSuspects` lists the groups where they do.
* deletes: soft delete with cascade, permanent delete from the trash, hard delete by filter.

Keep a report as a baseline (`jsonEncode(report.toJson())`) and compare after a change on the same device:
`report.compareTo(FluentBenchmarkReport.fromJson(...))` marks scenarios more than 25 % slower (`tolerance`, `minimum`).
One `saveAll` is far cheaper per row than single saves (adjacent saves are merged when called together), and a
relation load costs one batched query per relation, whatever the number of parents.

## Tips

* Index the columns you filter and sort by (`indexed: true`, `FluentIndex`); follow the index hints.
* Page long lists with `findPage`, not `offset`.
* Save many rows with `saveAll` (one transaction), not a loop of `save`.
* Mark big relations `lazy: true` and load them when needed.
