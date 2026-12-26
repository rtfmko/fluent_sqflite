# fluent_sqflite: known bugs

Real bugs that are not fixed yet. Planned work lives in `TODO.md`; fixed bugs and finished work in `FIXED_ISSUES.md`.
When a bug here is fixed, add a regression test and move the item to
`FIXED_ISSUES.md`. When auditing again, check these items first instead of reporting them as new.

## Open

None.

## Known limits (decided, not bugs)

- Android before 14: `FluentFilter.jsonPath` needs SQLite's JSON functions, which the platform's SQLite may not have
  (the read fails with a `FluentQueryException` that says so).
- Android: an insert that stored no row and a stored row with the rowid -1 both answer -1. Such a row (only in a table
  without `AUTOINCREMENT` whose rows all have negative ids) is written, but counts as skipped and the model gets no key.
- Upgrade from the 1.x names on Android and SQLite before 3.26: a trigger or view of the app that names a renamed table
  or link column (other than a trigger's own link table) keeps the old name. A database that an earlier 2.0.0 dev build
  already upgraded there keeps the link table's reference to the old table name.
- Android with `fullFileCheck: false`: damage inside the data pages of a file is not found at the start. The first
  statement on the main connection that meets it fails with `databaseCorrupt`, and Android's default
  `DatabaseErrorHandler` deletes the file (sqflite gives no way to set another one for a writable connection). The same
  holds for damage that happens while the database is open. The header, the size and the schema are always checked, and
  the read connections never delete. Test: `db/android_corrupt_file_test.dart`.
- iOS: a one-off background run (`FluentBackgroundSync.syncWhenOnline`) that was skipped or failed is not tried again:
  workmanager runs it once in the app's isolate. The app's auto sync and the periodic task send what is left.
- A device that loses power (not an app that is killed or crashes) can lose the last commits, new saves included: in WAL mode with
  `synchronous = NORMAL` (the default, decided 2026-12-25) SQLite writes the log to the storage only at a checkpoint. The file stays
  intact. `FluentSynchronous.full` per database writes every commit (`doc/models.md`). Changes the server already has are sent again
  with the same idempotency key. Tried on an Android 16 emulator switched off during a sync: 8 of 15 sent changes went out twice, the
  server applied each once.
- Background: workmanager keeps one dispatcher per app. A package or plugin that calls its `initialize` itself takes the task
  away from everybody else; call `FluentBackgroundSync.initialize` after it.
- Background: when the app is killed within about 3 s after a background run ended, a change it wrote in that time does not
  wake the app by itself (`FluentWake.whenPending`); the next start sets the task again.
- `FluentSpace(previousName: '')`: a file of the app whose table names are all names of the package's group cannot be told from
  the package's own (both were made by `FluentDb`) and moves. `doc/spaces.md` says when not to use it.
- Accounts: after a damaged registry, databases an earlier `signIn(fresh: true)` set aside are not found again (their names come
  from a number only the registry knew); files of an account group no longer declared that had a `directory` of its own stay after
  the account is deleted.
- The owner of a database file is read twice at a start that writes the mark or checks it (before the first change, and when the
  file is claimed): two small queries per file. One read would leave a gap in which another process could claim it.
- iOS: `FluentWake.whenPending` uses the app refresh task: the system decides when it runs, and cannot be asked to wait for a network.
- The keys a paged `watchRemote` (`mirror` / `replace`) keeps in a temporary table are in SQLite's memory, not on disk, while
  `FluentDbConfig.tempStoreInMemory` is on (the default).
- `watchRemote`: a row that the app's own `INSERT OR REPLACE` removes through a `UNIQUE` column other than the key, while a fetch
  runs, is not noticed (SQLite fires no delete trigger for it): the answer may bring it back until the next load.
- `watchRemote`: raw SQL on a related table through the plain sqflite `Database`, while a fetch runs, publishes no change event, so an
  answer that carries related models is stored over it. SQL through `FluentDb` / provider calls is seen.
- The read pool has a fixed size (default 2, `readConnections`, set at start); it does not grow or shrink at run time
  (decided 2026-12-17, D2). Measured: 2 → 4 readers adds 1–3% in read-heavy loads, so the races of a resize are not worth
  a few MB. `doc/read_pool_sizing.md`.
- iOS keeps the `-wal` and `-shm` files after `FluentDb.close()`; the desktop and Android remove them. The library
  closes every connection (the read pool first, then the main connection, which checkpoints the WAL into the file),
  and a plain sqflite connection on iOS leaves the same files: they are the platform's (its SQLite keeps the WAL file
  in place), not an open connection. The data is in the `.db` file after the close. Tests:
  `db/lifecycle_audit_fixes_test.dart` DB-10 compares the files left by `FluentDb.close()` with those of a plain
  sqflite connection, and checks that `planMigrations` creates or changes no journal file. To be confirmed by the
  next run on the iOS simulator.

- Android: a row over ~2 MB can fail with `rowTooBig` on a platform that has the `CursorWindow` limit. `find*`, `findById`,
  `findMaps`, `pluck` and relation reads re-read such a row in chunks; a raw query, a ranked search or an aggregate that
  returns the big column cannot, and keeps the typed error.  Measured: the window is 2 MB on the Android 7.0 to 17 emulators and 3–4 MB on a Samsung S22 Ultra (Android 16);
  the chunk path is also tested with a simulated window. Android 7.0 to 8.1 returns `null`s instead of an error; the library
  finds them (`FluentSilentWindow`), but a query on the app's own sqflite connection is not checked.
  The save reports `largeValue` from 1 MB (a value, or a row of several values).
- Android with a small heap (48 MB on the plain Android 7.0 emulator): saving or reading some 10 MB at once ends the app with an
  `OutOfMemoryError` of the platform channel (`provider/crud/big_reads_test.dart` there; it passes with
  `android:largeHeap="true"`).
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
- Value notes (`-0.0`, the repeated local hour) live in `_fs_metadata` of the row: raw queries, the `groupBy` columns of an
  `aggregate` and several `min` / `max` in one call see the stored form (`doc/reading.md`, "What raw SQL sees"). Rows saved
  before dev.8.3 have no note (what they lost is gone), and a row saved while a column was archived has lost the type tag
  and note of its archived value.
- Changing `dateTimeFormat` to or from `timestampMicros` needs a step of the app (`doc/schema.md`, "Changing the format of
  stored times"). The library does not look into its other tables: times inside keys of the sync outbox (only a `DateTime`
  primary key has them) and rows in quarantine keep the old unit. ISO text stays text (it reads back, filters compare it
  as text), and milliseconds with a fraction, which the step of the hint writes for microseconds in an `iso8601` table, are
  matched by an equality filter only with their microseconds.
- A schema snapshot damaged so far that it does not even tell the units of the times: they are taken as the model stores
  them. That is wrong only when the format changes in the very same start. Versions before dev.8.3 do not know
  `timestampMicros` and read its numbers as milliseconds.
- A text with a NUL is stored escaped on iOS / macOS (`\uE000` + `0`, ended by `\uE000\uE001`): raw queries and the
  full-text index see that form, and it sorts after other texts. A `defaultValue` with a NUL is stored that way on every
  platform (elsewhere a filter with such a text does not match it). A text the app itself writes in exactly that form reads
  back unescaped.
- iOS / macOS: behind a wrapper of sqflite's `databaseFactory` (an app's logging factory, sqflite's own `SqfliteDatabaseFactoryLogger` too) the library cannot see that a text is cut
  at a NUL: the app sets `FluentConfig(escapeNul: true)`.
- Raw SQL that writes `0.0` over a `-0.0` leaves the note: the column reads back as `-0.0` until the library writes it.
- A soft-delete stamp is `max(now, last + 1)`: after the clock goes back, a stamp can be later than now.
- Rows a new constraint rejects go to a quarantine table; their children stay in place and are reported as
  `danglingReferences` until the parent row is moved back (the one exception to "`foreign_key_check` is empty").
- An edited `onMigrate` body cannot be detected (a running app cannot read its code).
- A bootstrapped archive's retention starts at adoption (no older date exists).
- `FluentException.cause` stays the raw error (its `toString` is redacted).
- The timestamp format keeps milliseconds; cut microseconds are reported as `precisionLost` (`timestampMicros` keeps them).
- `countRelated(item, 'unknown')` returns 0 with a warning (fall back and report).
- Defensive branches left uncovered on purpose (engine pause double completion, the tuner's `_giveUp`, bookkeeping
  after a failed write): safety nets against hangs.
- The FTS4 path is not in the desktop suite (its FFI SQLite has no FTS4); the device run (`tool/device_suite.py`)
  covers it: on Android the full-text tests pass on FTS4, without ranking (documented).
- Event routes see the rows the library writes and deletes, also owned children it removes through the foreign-key
  cascade; rows deleted by SQL the library does not run (raw SQL, another app's code) are not entries. Changes made before the very first
  auto sync on a device are recorded only with `FluentTableConfig(queueBeforeSync: true)` (the routes are not known yet).
- A child row of a state route does not wait for a parent sent by an event route. New rows of one table that hang under each
  other (a tree) can be in one `onPush` batch, in key order: the server takes a batch as a whole.
- Delivery of entries is at least once (a call whose answer was lost is made again with the same idempotency key);
  exactly once needs the server to drop repeats by that key.
