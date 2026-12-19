# fluent_sqflite: known bugs

Real bugs that are not fixed yet. Planned work lives in `TODO.md`; fixed bugs and finished work in `FIXED_ISSUES.md`.
When a bug here is fixed, add a regression test and move the item to
`FIXED_ISSUES.md`. When auditing again, check these items first instead of reporting them as new.

## Open

- Device suite on Android (Samsung SM-S908B), tests left out of the device suite or skipped ON THE DEVICE ONLY (they run on the desktop), found in dev.8:
  - `sync_isolates_fuzz_test.dart` (seeds 710001..710004; left out of the device suite by `tool/device_suite.py`, runs on the desktop): the test's worker isolates and the app share one process, and the platform sqflite hands
    them the same native connection, so a worker's close closes the app's (`database_closed`); with sqflite FFI in the worker, two SQLite builds
    work on one file and the worker's open fails with `database is locked`. Same on dev.7. A real background worker is another process.
  - `sync_engine_audit_test.dart` "a worker that cannot get the write lock gives way (skipped: appActive)": on Android a file locked by another
    connection fails the worker's OPEN (`database is locked`, `PRAGMA journal_mode`), which `runSync` reports as an error (`invalidConfiguration`),
    not as `skipped: appActive` (the desktop skips at the first write). Open question: should `runSync` map a locked open to `appActive`? It is a
    behaviour change, not made; check on the Mac / a real worker first.
  - `sync_worker_test.dart` "two isolates starting at once on a new schema migrate it once": the same two-SQLite-builds mix (`database is locked` at the
    worker's open, one run in a full device run, green alone); skipped on devices only.
  Fixed in dev.8 (no longer red): `sync_crash_test` (the 30 s default timeout of the device wrapper; `tool/device_suite.py` now sets 5 minutes),
  `sync_worker_test`, the `account_pool` flake (it waited a fixed time).

## Known limits (decided, not bugs)

- The read pool has a fixed size (default 2, `readConnections` 0–4, set at start); it does not grow or shrink at run time
  (decided 2026-12-17, D2). Measured: 2 → 4 readers adds 1–3% in read-heavy loads, so the races of a resize are not worth
  a few MB. `doc/read_pool_sizing.md`.
- iOS keeps the `-wal` and `-shm` files after `FluentDb.close()`; the desktop and Android remove them. The library
  closes every connection (the read pool first, then the main connection, which checkpoints the WAL into the file),
  and a plain sqflite connection on iOS leaves the same files: they are the platform's (its SQLite keeps the WAL file
  in place), not an open connection. The data is in the `.db` file after the close. Tests:
  `db/lifecycle_audit_fixes_test.dart` DB-10 compares the files left by `FluentDb.close()` with those of a plain
  sqflite connection, and checks that `planMigrations` creates or changes no journal file. To be confirmed by the
  next run on the iOS simulator.

- iOS (sqflite_darwin): a string with an embedded NUL is cut at the NUL when it is written (`'a\u0000b'` is stored
  as `'a'`); FFI and Android keep it. `input_guarantees_test.dart` G22 fails on iOS for this. Since dev.8 the save reports it
  (`precisionLost`, subject `<column>:nul`, `nul_warning_test.dart`), so the loss is no longer silent.
- Android: a row over ~2 MB can fail with `rowTooBig` on a platform that has the `CursorWindow` limit. Whole-row reads
  (`find*`, `findById`, `findMaps` without `columns`) re-read such a row in chunks; a raw query, search, aggregate or
  projection that returns the big column cannot, and keeps the typed error. Not seen on a Samsung S22 Ultra (Android
  16) or the Android 17 emulator, which read 10–12 MB rows at once; the chunk path is tested with a simulated window.
  The save reports `largeValue` from 1 MB (a value, or a row of several values).
- Only triggers recreated by a rebuild are checked (`brokenTrigger`); a SQLite build that compiles triggers only when
  they fire reports nothing.
- A row whose `_fs_metadata` is unreadable and no intact row of the table showed its tags reads a `DateTime` as
  local time (same instant); the damage is reported as `mappingValue`, re-saving the row fixes it.
- A relation list is protected by its instance: a model rebuilt from a read (`copyWith`) that keeps the read list
  removes only what the read showed, an empty list without a read behind it removes nothing (`relationListKept`). A
  new list with items (`[...list]`, `where(...).toList()`) is the app's full state and replaces the owned rows of a
  relation without `limit`.
- `purgeArchivedColumns` inside a task of the database (not a transaction) is skipped with `ignoredCall`: the purge
  needs the main connection and switches foreign keys. Inside a transaction it runs after the commit.
- ISO-8601 values of plain columns without a declared `DateTime` kind are not padded at start (only metadata knows
  their type); they get a `mappingValue` warning when read.
- `-0.0` is stored as `0.0` (SQLite normalizes it; not reported).
- A local `DateTime` stored as ISO text (no offset) in the hour repeated when the clocks go back reads back as the
  first instant with that wall-clock time (one hour earlier); reported as `precisionLost`. UTC values and the
  timestamp format keep the instant.
- A soft-delete stamp is `max(now, last + 1)`: after the clock goes back, a stamp can be later than now.
- Rows a new constraint rejects go to a quarantine table; their children stay in place and are reported as
  `danglingReferences` until the parent row is moved back (the one exception to "`foreign_key_check` is empty").
- A paged `watchRemote` with `mirror` / `replace` holds the answered keys of all pages until the last page; past 50 000 keys it reports `pageKeysHeld` (once per watch). `merge` holds none.
- An edited `onMigrate` body cannot be detected (a running app cannot read its code).
- A bootstrapped archive's retention starts at adoption (no older date exists).
- `FluentException.cause` stays the raw error (its `toString` is redacted).
- The timestamp format keeps milliseconds; cut microseconds are reported as `precisionLost`.
- `countRelated(item, 'unknown')` returns 0 with a warning (fall back and report).
- Defensive branches left uncovered on purpose (engine pause double completion, the tuner's `_giveUp`, bookkeeping
  after a failed write): safety nets against hangs.
- The FTS4 path is not in the desktop suite (its FFI SQLite has no FTS4); the device run (`tool/device_suite.py`)
  covers it: on Android the full-text tests pass on FTS4, without ranking (documented).
- Event routes see the rows the library writes and deletes, also owned children it removes through the foreign-key
  cascade; rows deleted by SQL the library does not run (raw SQL, another app's code) are not entries. Writes made before `FluentDb.autoSync` / `runSync` registered the routes
  are not captured: open the databases through `autoSync`.
- Delivery of entries is at least once (a call whose answer was lost is made again with the same idempotency key);
  exactly once needs the server to drop repeats by that key.
