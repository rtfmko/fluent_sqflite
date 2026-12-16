# fluent_sqflite: known bugs

Real bugs that are not fixed yet. Planned work lives in `TODO.md`; fixed bugs and finished work in `FIXED_ISSUES.md`.
When a bug here is fixed, add a regression test and move the item to
`FIXED_ISSUES.md`. When auditing again, check these items first instead of reporting them as new.

## Open

- `packages/fluent_sqflite_test/test/fluent_test_db_test.dart`: "issues are collected per database" fails (no warning
  is collected right after `FluentDb.syncWithServer<Note>()` of a provider that does not sync), and the next test
  fails with that late warning. Seen 2026-12-16, also without the dev.7 public API split.

## Known limits (decided, not bugs)

- iOS keeps the `-wal` and `-shm` files after `FluentDb.close()`; the desktop and Android remove them. The library
  closes every connection (the read pool first, then the main connection, which checkpoints the WAL into the file),
  and a plain sqflite connection on iOS leaves the same files: they are the platform's (its SQLite keeps the WAL file
  in place), not an open connection. The data is in the `.db` file after the close. Tests:
  `db/lifecycle_audit_fixes_test.dart` DB-10 compares the files left by `FluentDb.close()` with those of a plain
  sqflite connection, and checks that `planMigrations` creates or changes no journal file. To be confirmed by the
  next run on the iOS simulator.

- iOS (sqflite_darwin): a string with an embedded NUL is cut at the NUL when it is written (`'a\u0000b'` is stored
  as `'a'`); FFI and Android keep it. `input_guarantees_test.dart` G22 fails on iOS for this.
- Android: a row over ~2 MB cannot be read back (rows are read through a 2 MB `CursorWindow`); the read fails with
  `rowTooBig`, the save reports `largeValue`. `input_guarantees_test.dart` G22 "a 10 MB string" / "a 5 MB blob"
  fail on Android for this.
- Android: a migration step's `rawSql` must write; a `SELECT` fails the step (`migrationFailed`, Android's `execSQL`
  refuses queries). Put reads into `onMigrate`.
- Android: a connection opened before a table existed answers "no such table" for it (not "busy") while another
  connection holds a write transaction: it cannot reload its schema then. The library opens its read pool after the
  schema sync, so its own tables are not affected; a table created later outside the library (raw SQL from another
  connection) can be. Found by `db/error_detection_dev34_audit_fixes_test.dart` "a real lock …".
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
