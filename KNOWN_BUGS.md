# fluent_sqflite: known bugs

Real bugs that are not fixed yet. Planned work lives in `TODO.md`; fixed bugs and finished work in `FIXED_ISSUES.md`.
When a bug here is fixed, add a regression test and move the item to
`FIXED_ISSUES.md`. When auditing again, check these items first instead of reporting them as new.

## Open

- **A dropped column that the model still has is not refused on DQS=3 (iOS, Android).** Repro:
  `test/provider/crud/unknown_names_dropped_test.dart` (2 tests, skipped with `_openBug`; remove the skip to see them
  fail). With the `DQS=3` emulation of `test/helpers/dqs_factory.dart` on the host, `count(where: isNull('qty'))`
  returns 0 and `find(where: eq('qty', 2))` returns `[]`, no error. The iOS simulator shows the same
  (`SELECT "codee" FROM items` gives 0 rows, while the unquoted `SELECT codee` gives `no such column: codee`).
  Cause: `_checkNames` (`parts/fluent_name_check.dart`) skips every name in `tableColumns`
  (`fluent_provider.dart`), and `tableColumns` is the declared schema of the model, not the table; `refreshSchema`
  does not read the table's columns. The desktop SQLite refuses the name by itself, which is why the desktop suite
  passes. Fix direction: decide whether a name is a column from the table itself (`PRAGMA table_info` / the lookup
  `_lookUpNames` already does), not from the declared columns.
- **`EXPLAIN` with too few arguments gives an empty plan on iOS, no error.** Probe on the simulator (iOS 27.2, SQLite
  3.54.0): `EXPLAIN QUERY PLAN SELECT * FROM users WHERE status = ?` without arguments returns `[]`; the FFI host
  raises `Expected 1 parameters, got 0`. The analyzer therefore sees no plan: no missing-index hint, and no
  "Query plan not available" debug line. Repro: `test/analyzer/analyzer_detectors_test.dart`, "when the plan cannot be
  read ..." (`args: const []`): fails on the simulator, passes on the host. Fix direction: an EXPLAIN that returns no
  rows is "plan not available" (fall back and log, as on an error); optionally check the argument count first.
- **`-wal` and `-shm` stay after `FluentDb.close()` on iOS.** Probe on the simulator: after `FluentDb.init`, a save
  and `FluentDb.close()` the files `-wal,-shm` are still there, and `planMigrations` on a read-only group changes
  nothing. So `planMigrations` is not the cause (the earlier note in "Known limits" was wrong). Repro:
  `db/lifecycle_audit_fixes_test.dart` DB-10 (fails on the simulator). Cause not known: a connection may stay open
  after close (the read pool, or the iOS plugin). To check: list the open connections at close.

## Known limits (decided, not bugs)

- iOS (sqflite_darwin): a string with an embedded NUL is cut at the NUL when it is written (`'a\u0000b'` is stored
  as `'a'`); FFI and Android keep it. `input_guarantees_test.dart` G22 fails on iOS for this.
- Android: a row over ~2 MB cannot be read back (rows are read through a 2 MB `CursorWindow`); the read fails with
  `rowTooBig`, the save reports `largeValue`. `input_guarantees_test.dart` G22 "a 10 MB string" / "a 5 MB blob"
  fail on Android for this.
- Only triggers recreated by a rebuild are checked (`brokenTrigger`); a SQLite build that compiles triggers only when
  they fire reports nothing.
- A row whose `_fs_metadata` is unreadable and no intact row of the table showed its tags reads a `DateTime` as
  local time (same instant); the damage is reported as `mappingValue`, re-saving the row fixes it.
- A relation list is protected by its instance: a model rebuilt from a read (`copyWith`) that keeps the read list
  removes only what the read showed, an empty list without a read behind it removes nothing (`relationListKept`). A
  new list with items (`[...list]`, `where(...).toList()`) is the app's full state and replaces the owned rows of a
  relation without `limit`.
- `purgeArchivedColumns` inside a transaction (or a task) of the database is skipped with `ignoredCall`: the purge
  needs the main connection and switches foreign keys, which a transaction cannot.
- ISO-8601 values of plain columns without a declared `DateTime` kind are not padded at start (only metadata knows
  their type); they get a `mappingValue` warning when read.
- `-0.0` is stored as `0.0` (SQLite normalizes it; not reported).
- A local `DateTime` stored as ISO text (no offset) in the hour repeated when the clocks go back reads back as the
  first instant with that wall-clock time (one hour earlier); reported as `precisionLost`. UTC values and the
  timestamp format keep the instant.
- A soft-delete stamp is `max(now, last + 1)`: after the clock goes back, a stamp can be later than now.
- Rows a new constraint rejects go to a quarantine table; their children stay in place and are reported as
  `danglingReferences` until the parent row is moved back (the one exception to "`foreign_key_check` is empty").
- A paged `watchRemote` holds the answered keys of all pages until the last page.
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
