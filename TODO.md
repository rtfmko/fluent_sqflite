# TODO

Planned work only. Bugs not fixed yet live in `KNOWN_BUGS.md`; fixed bugs and finished work in `FIXED_ISSUES.md` (the full old plan with every finished
item is archived at its end). Mark an item `[x]` only when it is implemented **and** covered by tests, then move it to `FIXED_ISSUES.md`.

Order of work: first fix, complete and optimize what exists; then the bigger features. Principles: simple calls, models and methods instead of raw SQL,
hint and continue, never crash the host app, no destructive self-healing, documentation for AI assistants in step with the API.

## Done in dev.8 / dev.8.1 (summary)

- **Structure and quality:** big files split into `part` files; the 82 analyzer infos cleaned (CI no longer uses `--no-fatal-infos`); test files merged after an audit;
  the mutation audit; CI (`ci.yml`) and the weekly fuzz run (`fuzz.yml`); `dart doc` passes on macOS (run it there; dartdoc 9.0.6 crashes with a `RangeError` on Windows).
- **Limits:** A1 chunked reads of big rows and the early `largeValue` warning, A2 `rawSql` SELECT, A3 "no such table" in the read pool, A6 purge after commit,
  A7 `pageKeysHeld`, B2 closed-account count cache, B8 move drops entries of missing routes, C3 composite relation storage moves, C4 `FluentDbColumn.backfill`,
  D2 read pool stays fixed (decided: `doc/read_pool_sizing.md`), D6 a locked worker open gives `skipped: appActive`.
- **Speed:** sliced writes and reads for the UI (by rows, time and bytes), set-based push bookkeeping, fewer repeated schema reads; `FluentStatementCounter`.
- **dev.8.1:** the background isolate for mapping is removed (it never beat the slices on the Samsung, the iOS simulator or Windows); the iOS drain-key NUL bug is fixed;
  the Mac checks are done (macOS suite, iOS simulator suite and probes, Samsung suite; numbers in `doc/device_performance_ios.md` and `doc/device_performance_android.md`);
  the worker isolate tests now run on devices (`useFfiOnPlatform`); the chaos fuzz no longer waits the real `busy_timeout`.

## Open

### Needs a real iPhone or real workers
- [ ] Background fetch: `_simulateLaunchForTaskWithIdentifier:@"fluent_sqflite.sync.periodic"` from Xcode (the example registers it); a run with the phone locked
      after the first unlock; a restore to another phone. The kit and the steps: `doc/ios_device_day.md`.
- [ ] D6 with a real workmanager worker (another process) on Android and iOS: what `runSync` returns while the app holds the file.
- [ ] `FluentBenchmark` and the probes on a real iPhone in a profile build (the simulator is done); compare with the simulator (`doc/device_performance_ios.md`).
- [ ] Tuner levers (gain of auto indexes, memory give-back, frame-rate budget) and analyzer thresholds (false positives) on real workloads, Android and iOS.
- [ ] `FluentWake.whenPending` on a real iPhone: the refresh task is set before the first unsent change and cancelled by the run that sent the last one
      (the simulator refuses BGTask requests; checked there only with `runNow` and in tests with a fake waker).

### Planned
- [ ] Device-verify `INSERT ... RETURNING` through `execute` (a query now) on Android, and `FluentDb.backup` on a device (see "dev.11: backup / restore").
- [ ] **Release** (nothing happens without the owner's word), in this order: iPhone day, then the first green `ci.yml` and `fuzz.yml` on GitHub, then RTFM's guide review,
      then the version bump to 2.0.0 (library and both packages; `2.0.0-dev.N` to `2.0.0`, path dependencies to `fluent_sqflite: 2.0.0`, the test package the exact version,
      remove `publish_to: none`), the CHANGELOG heading with a short summary on top; publish the library first, then the packages.
- [ ] `FluentBackgroundSync.isUnmetered` and `sendUnmeteredOnly` on a real iPhone (Wi-Fi, cellular, hotspot, Low Data Mode, also inside a BGTask): the
  Swift side is only compiled so far; Android 8.0 / 16 emulators run `example/integration_test/unmetered_test.dart` of the background package.
- [ ] Files of rows on a real iPhone: a photo kept offline survives a kill and an app update (the container path changes; only names are stored), an upload
  inside a BGTask that iOS ends.
- [ ] The takeover after a kill on a real iPhone (iOS process check; kills checked on the Android 8.0 / 16 emulators; on the iOS simulator only the process check itself): `doc/ios_device_day.md`, M8.
- [ ] **dev.10 / dev.10.1:** not written down in this repository yet (the plan file is outside it): fill in from the plan.
- [ ] Write path: move the match-key / outcome loops of `_writeRows` before `BEGIN` (they run inside the transaction now); many-to-many saves with the same owner share lists repeated per owner (measure first).
- [ ] Big-row fallback: snapshot read (`BEGIN DEFERRED`) on the main connection instead of change marks + retry.
- [ ] Account moves: a merge rule's result that breaks a UNIQUE index fails that group's transaction; merge rules are synchronous and get models without relations.
- [ ] Query audit leftovers: the cheaper re-check inside the schema lock (reading only `__fluent_schema`) was planned and left out; measure the relation writer's slices
      on the Samsung with the freeze probe.

### dev.11: backup / restore
Designed by the owner in dev.11; `FluentDb.backup` / `checkpoint` stay as they are until then. Gaps:
- [ ] Android 10 and older only (no `VACUUM INTO`, the file is copied): the `busy` result of the checkpoint is ignored, a
      writer in another isolate / process is not held off, and closing the copy's descriptor drops SQLite's locks.
- [ ] No busy-wait / cancellation integration (`close` during a backup).
- [ ] A raw `FileSystemException` instead of a typed Fluent exception (a test expects `FileSystemException` today).
- [ ] An existing target is overwritten silently.
- [ ] A symlink to the database file is not caught (only the absolute path is compared).
- [ ] No integrity check of the copy (`quick_check`).
- [ ] No restore API; what sync, the outbox and the account registry do after restoring an older copy is undefined.
- [ ] Only one database file: no other account databases, no account registry, no secrets store.
- [ ] No verified tests on Samsung / iOS; none with a worker, with WAL and an open reader, with `close` during a backup, with a large
      database, or restoring from the copy.

### Parked, low value or decided against
- `PRAGMA optimize=0x10002` at open (dev.8.2 audit L2), measured and left out: the first run on a database that was never
  analyzed took 10 ms (100k rows), 97 ms (40 tables of 20k) and 155 ms (5 tables of 300k) on a desktop, more on a phone;
  0 ms afterwards. `optimize` still runs on the timer and at close.
- `dart doc`: the ambiguous re-export warnings (`internal`, `utils`, `fluent_utils`, `fluent_sqflite_internal`) are accepted; revisit only if pub.dev shows a problem after the first publish.
- Decided (sync engine 2): `keepSent` defaults to 7 days; state routes have `where`, event routes have `when`; the name `FluentSyncJob` is dropped.
- A background worker's progress in `accountStatus`; the Kotlin Gradle Plugin of `workmanager_android` (wait for its update).
- Not doing: `markPushed` per row (needs the per-row result), the second `journal_mode` read, the `__fluent_fts` read, a resizable read pool.
- Tuner settings that only apply to a new file (`auto_vacuum`, page size) or are stored for the next start; a battery / thermal hook (`FluentDb.reportDeviceState`).

### Features (later releases)
- [ ] Search follow-ups: `search(columns:)`, highlight / snippets, per-column weights, read-only groups.
- [ ] Encryption (SQLCipher): an add-on package `fluent_sqflite_cipher` with a pluggable database factory; `FluentGroup(encryption: FluentEncryption(password))`; migrates a plain
      database to an encrypted one.
- [ ] Code generation (optional): a dev package `fluent_sqflite_generator` (`@FluentModel()` + build_runner); manual models stay first-class; build it once the API is stable.
- [ ] Flutter DevTools extension: a "fluent_sqflite" tab (`extension/devtools/`): tables and schema, engine queue, slowest queries, hints with code, read-only queries.
- [ ] Migration check script for Mac and Windows; a pre-launch check script (one command, all warnings with fixes); a query counter for users in `fluent_sqflite_test`
      through an own hook.
