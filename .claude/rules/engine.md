---
paths:
  - "lib/src/core/fluent_engine/**"
  - "test/engine/**"
---

# Engine: scheduling and execution

- `lib/src/core/fluent_engine` — task execution engine. Scheduling rule:
  the queue is in call order; per database a write is a barrier (starts after all earlier tasks, runs alone, nothing
  later overtakes it); only reads between two writes are reordered (priority, aged weight). Merging (adjacent saves,
  `findById` → `IN`) must never change the order of operations; merged batches fall back to call-by-call on error.
  Adjacent writes that do not merge run as a write group (`_writeGroup`, `_executeWriteGroup`): one transaction, each
  call in its own SAVEPOINT via the provider's write path, callers completed after the commit, run alone when the
  transaction fails; only `_groupableWrites` join. The queue is `_FluentDbQueue` (`fluent_engine_queue.dart`):
  segments, reads indexed by (priority, weight) class — the scheduler never scans every waiting read.
  Queues are per database; read collapsing is keyed by fingerprint + write epoch. Expensive counts are cached by the
  same key (`_countCache`, emptied by every queued write, checked against `PRAGMA data_version` when the task runs:
  never decide anything for a call before it is queued — call order). No timeouts: never abandon a
  started operation. Code inside a task runs in a zone marked `_runningTaskKey` (`pauseQueue` / `shutdown` refuse to
  run from it; `FluentDb.close` / `restart` / `deleteDatabases` are ignored there with `ignoredCall`). Observer, stats
  and tuner hooks are wrapped (`_observe`): they can never stop a task from starting or completing.
  A write that changes other tables (relations, cascades) must call `FluentEngine.touch(provider, action)` so those
  tables publish events. Telemetry (`FluentTableStatsTracker`) is a cost model keyed by query shape (`TableHelper.shape`),
  plus rows returned and per-table mapping cost; kept per database in `__fluent_stats` (written when changed and idle,
  at most every 5 min and on close; in-memory / read-only: memory only).
