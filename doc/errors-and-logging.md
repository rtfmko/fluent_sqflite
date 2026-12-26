# Errors and logging

Imports: `package:fluent_sqflite/fluent_sqflite.dart` and `package:fluent_sqflite/diagnostics.dart`.

## Errors

Every error is a `FluentException` with:

* `message` — what happened, and why when it is known;
* `code` — a stable `FluentErrorCode` (use it for UI texts and localization; messages may change);
* `hint` — how to fix it, often with code to copy;
* `cause` — the original error (e.g. the SQLite error), `stackTrace`.

| Class | Typical codes |
|---|---|
| `FluentConfigException` | `notInitialized`, `providerNotFound`, `ambiguousProvider`, `invalidDatabaseName`, `databaseNotFound` (missing read-only file), `databaseNotOpen` (a `dbKey` that is not open), `databaseCorrupt` (a damaged file at `init`) |
| `FluentSchemaException` | `schemaConflict`, `migrationFailed` |
| `FluentArgumentException` | `invalidArgument`, `invalidKey`, `unsupportedValue` |
| `FluentConstraintException` | `uniqueViolation`, `foreignKeyViolation`, `notNullViolation`, `checkViolation` |
| `FluentQueryException` | `sqlError`, `noSuchTable`, `readOnly`, `databaseCorrupt` (a damaged file found after the start), `transactionRolledBack` (SQLite ended the transaction itself, see Transactions in the writing guide), `rowTooBig` (a row over Android's 2 MB `CursorWindow`) |
| `FluentRelationException` | `invalidRelation` |
| `FluentSyncException` | `syncFailed`, `offline` (an online-only table without its server), `apiError` (`statusCode`), `syncNotSupported` |
| `FluentCancelledException` | `engineClosed`, `syncCancelled` |
| `FluentEngineException` | `deadlock` (a call that would close a wait cycle between databases is refused), `databaseBusy` (a sync read waited longer than `committedReadTimeout` for a transaction; transient), `engineError` |

### Database not open, damaged file

A call that names a database (`dbKey:`) that is not open fails with `databaseNotOpen`; the hint lists the open ones. `providerNotFound` is only for a model or table without a provider in an open database.

SQLite reporting the file as damaged ("file is not a database", `SQLITE_NOTADB` / `SQLITE_CORRUPT`) fails `init` with `databaseCorrupt`; the library never deletes the file. Restore a backup, or start empty on purpose:

```dart
try {
  await FluentDb.init([FluentGroup(dbKey: AppDb.main, providerList: [...])]);
} on FluentException catch (e) {
  if (e.code == FluentErrorCode.databaseCorrupt) {
    // restore a backup, or ask the user and start again with resetOnSchemaError: true (all data in the file is lost)
  }
}
```

Android itself deletes a file as soon as a writable connection finds it damaged. The library therefore checks every page of an existing file through a read-only connection before it opens it there, so a damaged file fails `init` and stays on disk. This costs about 1 ms per MB at each open for a file in the system's cache (Galaxy S22 Ultra: 0.1 s for 100 MB, 0.55 s for 600 MB); other runs on the same phone took 5 to 10 ms per MB (0.5 s for 95 MB). `FluentConfig(fullFileCheck: false)`, or `FluentDbConfig` for one database, checks only the header, the size and the schema (about 10 ms for any size): a damaged data page is then found by the first call that reads it, which fails with `databaseCorrupt`, and Android may already have deleted the file. The library warns about that (`fileCheckOff`); `FluentDb.setupLogging(mute: {'fileCheckOff:*'})` mutes it. Keep backups (`FluentDb.backup`) of data that cannot be downloaded again.

```dart
try {
  await users.save(user);
} on FluentConstraintException catch (e) {
  if (e.code == FluentErrorCode.uniqueViolation) showError('This e-mail is already taken');
}
```

On Android a row is read through a 2 MB `CursorWindow`. When a read of the library (`find*`, `findById`, `findMaps` with
or without `columns`, `pluck`, relations, `loadRelations`) hits it, the row is read again in chunks and comes back intact (slower). A raw
query, a ranked `search` or an aggregate that returns the big column cannot do that and fails with `rowTooBig`. A save of a value, or of a row, over
1 MB reports the `largeValue` warning; keep images, files and big JSON in files and store their path.

Measured: on the Android 16 and 17 emulators the window is 2 MB (a row of 2 MB fails); a Samsung S22 Ultra (Android 16)
widens it up to about 3 MB, so a row up to 3 MB reads whole there; from 4 MB the read fails with a typed `DatabaseException` (`Row too big to fit into CursorWindow`, no
crash) and the library's chunk read answers (4 MB: 0.1–0.4 s, 24 MB: 0.5–4 s, 48 MB: 1–21 s, 128 MB blob: 35 s;
before dev.8.3, which reads a text in a quarter of the queries). For a table that holds such values on purpose, skip the failing
first attempt: `FluentTableConfig(bigValueBytes: 1024 * 1024)` (or `FluentDbConfig` / `FluentConfig`, table over database
over global; `FluentDb.configure(FluentConfig(bigValueBytes: …))` changes it while the app runs). A read of whole rows
then goes by key at once and only the values over that size are cut into chunks: a few more queries per row, so keep it
`null` (the default: whole row first, free when it fits) for tables whose rows are small. A projection (`findMaps(columns:)`, `pluck`) always tries the plain read first. Values over `bigValueBytes` are chunked, and so are the largest values of a row whose values together exceed about 1 MB (2 × chunkBytes), however high `bigValueBytes` is set. Relation reads use the same fallback.

Android 7.0 to 8.1 gives no error for such a row: sqflite returns it with `null` in every column, also the key. The
library finds these rows and handles them like the error of later versions, so a lost value is never taken for `null`
and saved back. The check runs on these versions only: about 0.2 to 0.3 ms per 1000 rows (Android 8.1 emulator), and one
more statement for a result with a row that holds nothing but `null`s (the query runs once more before it fails). Queries made on your own sqflite connection are
not checked.

Errors always arrive through the returned `Future` / `Stream` (never thrown synchronously). The full list of codes
with fixes is in [doc/ai/error-codes.md](ai/error-codes.md).

## Issues: hints, automatic changes, warnings

Everything else the library has to say is a `FluentIssue` — one structure for all of it:

| Type | Meaning | Reported |
|---|---|---|
| `hint` | it works, but could be faster or safer (with code to copy) | once per run |
| `autoFix` | the library changed something by itself: a fallback it chose, a tuner change or its revert | every time |
| `warning` | something in the code or setup is wrong; the library ignored it or fell back to a safe choice | once per run |
| `error` | something failed that no caller receives (maintenance, listeners, background work) | every time |

Every issue says what happened (`title`, `details`), how to fix it (`fix`, often `code`), has a stable `kind` and a
`key` (`<kind>:<database>:<table>:<subject>`). The library never crashes the app over a mistake in the code or the setup:
it falls back to a safe choice and tells you. All kinds are listed in [doc/ai/issues.md](ai/issues.md).

Route them by type — e.g. only what is wrong to crash reporting, hints to a debug panel:

```dart
FluentDb.onIssue(types: {FluentIssueType.warning, FluentIssueType.error}).listen((FluentIssue i) {
  Sentry.captureMessage('${i.title}\n${i.fix}', params: [i.key]);
});
FluentDb.onIssue(types: {FluentIssueType.hint, FluentIssueType.autoFix}).listen(debugPanel.add);
debugPrint('${FluentDb.report()}'); // hints by impact, automatic changes, warnings, errors
```

Mute what does not apply to your app — the library cannot know everything: `FluentDb.setupLogging(mute:
{'unordered:*', 'missingIndex:app:logs:*'})` drops a key or a prefix everywhere (log, `onIssue`, report). Which hints are
collected, and whether the library may change anything by itself, is set by `FluentDiagnostics`
(see [Performance](performance.md#diagnostics-and-the-tuner)).

`close`, `restart`, `deleteDatabases` and `FluentEngine.shutdown` called from inside `FluentDb.transaction` or a
provider callback would wait for themselves; they are ignored and reported (`ignoredCall`). Call them after the
transaction completes. `clear`, `cleanOrphans` and `purgeArchivedColumns` called from inside another running task of the
same database are skipped the same way.

## Logging

```dart
FluentDb.setupLogging(
  level: FluentLogLevel.info,               // default: info in debug / profile, warning in release
  onRecord: (FluentLogRecord r) {           // e.g. forward to Crashlytics / Sentry
    if (r.level == FluentLogLevel.error) crashlytics.recordError(r.error ?? r.message, r.stackTrace);
  },
  showSqlArguments: false,                  // default: SQL arguments and paths are hidden (user data)
);
FluentDb.setupLogging(removeOnRecord: true); // remove the onRecord sink (onRecord: null keeps it)
FluentDb.setupLogging(enabled: false);      // everything off
```

Levels, from verbose to severe: `sql`, `debug` (every step of the library, like logcat without the noise), `info`
(milestones: databases opened / closed / cleared, schema changes), `hint`, `autoFix`, `warning`, `error`.

* An error your code receives is logged **once**, as a **warning** (you decide what it means); it is not an issue.
* Issues are logged at the level of their type, with `record.issue` set; `onIssue` gets them whatever the level.

Output goes through `debugPrint`, with colors only where the console shows them (desktop terminals).

SQL arguments are hidden from `args [` to the end of an error text. The `error` of a `FluentLogRecord` / `FluentIssue`
that is not a `FluentException` arrives as a redacted stand-in (its `toString()` has the original type and the redacted message) unless
`FluentLog.showSqlArguments` is on; database paths are shown only then as well (`<path hidden>`; `FluentGroup.toString`
never shows the directory). The title, details and fix of issues delivered through `onIssue` / `report()` are redacted the same way.
