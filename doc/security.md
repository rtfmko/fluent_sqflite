# Security

What fluent_sqflite protects by itself, what stays your job, and the checks that tell you when raw SQL is at risk.

## SQL injection

SQL injection happens when a value is written into the text of a statement: a value from a user that holds SQL of its
own (`' OR '1' = '1`, `admin' --`) changes what the statement does. SQLite, like sqflite, is safe only when values
travel as **arguments** (`?`): an argument is never read as SQL, whatever it holds.

### Protected by the library

Everything the library writes as SQL keeps values out of the text:

| What you call | How it reaches SQLite |
|---|---|
| `FluentFilter.eq`, `gt`, `inList`, `ids`, `isNull`, `related`, ... | values as arguments (`?`) |
| `contains` / `startsWith` / `endsWith` / `like` | the pattern as an argument; `%` and `_` escaped where the text is literal |
| long lists (`ids` / `inList` over 900 values) | a temporary table filled with arguments |
| `save`, `saveAll`, `updateWhere`, `deleteWhere`, `updateById`, ... | values as arguments |
| `search` (full-text) | every word quoted, sent as an argument of `MATCH ?`: the user's text is never FTS syntax |
| table and column names | always quoted, embedded quotes doubled: a name cannot break out of its quotes |
| `orderBy`, `groupBy`, `aggregate(orderBy:)` | checked before the call runs: column names (with `ASC` / `DESC`, `COLLATE`, ...) only; anything else fails with `FluentArgumentException` |
| `updateById` | library columns (`deleted_at`, sync columns) refused |

### Your raw SQL

Hand-written SQL runs as you write it, like `rawQuery` of sqflite: `FluentFilter(sql, args)`, `rawQuery`, `execute`,
`aggregate(having:)` with a raw filter, migration `rawSql` steps. Put `?` where a value goes and pass the value:

```dart
// Safe: the value is an argument.
await users.find(where: FluentFilter('"email" = ? AND "age" > ?', [email, 18]));
await users.find(where: FluentFilter.eq('email', email)); // the same, built for you
await users.rawQuery('SELECT COUNT(*) AS n FROM "users" WHERE "email" = ?', arguments: [email]);

// Unsafe: the value is SQL text. `email` = "x' OR '1' = '1" returns every user.
await users.find(where: FluentFilter("\"email\" = '$email'"));
```

Names cannot be arguments. When the user picks a column (a sort menu), map the choice to a name of your own:
`orderBy: const {'newest': 'created_at DESC', 'title': 'title'}[choice]`, never `orderBy: choice`.

The library does not escape values inside a finished SQL text for you: once a value is part of the text, nothing can
tell where it starts and ends (that is exactly what injection abuses). Arguments are the fix.

### The checks

The library watches raw SQL and tells you when values are written into it. Both checks only observe: the call
always runs as written. Both are [issues](ai/issues.md) you can mute.

* **`sqlValues` (hint, high impact).** The same raw SQL ran with different text values written into it: a sign the
  text is built from values. It stays quiet for constant texts (`"status" = 'active'`) and for a few name-like values
  (enum names); it speaks up for free text (spaces, `@`, quotes, ...) or for many different values (ids). The hint
  shows the SQL with `?` and what to pass. The values themselves are never in the hint. Like every hint it is collected
  while `FluentDiagnostics.hints` is on (debug and profile builds; release only with `hintsInRelease`).
* **`sqlInjection` (warning).** Raw SQL that looks like an injection right now: an always-true comparison of texts
  after `OR` (`OR 'a' = 'a'`), a comment right after a text that swallows a quote (`'admin' --'`), or a second
  statement in a filter (`; DROP TABLE ...`). Checked in every build, so crash reporting sees it:

```dart
FluentDb.onIssue(types: {FluentIssueType.warning}).listen((i) {
  if (i.kind == FluentIssueKind.sqlInjection) reportToCrashlytics(i);
});
```

Turn them off where they do not apply (SQL built only from your own constants, a tool that runs typed-in SQL):

```dart
FluentDb.setupLogging(mute: {'sqlValues:*'});                // the hint everywhere
FluentDb.setupLogging(mute: {'sqlValues:app:reports:*'});    // only for table "reports" of database "app"
FluentDb.setupLogging(mute: {'sqlInjection:*'});             // the warning
```

## Data in logs

SQL arguments and database paths can hold user data: they are hidden in log records, issues and exception texts
(`<path hidden>`, arguments left out). `FluentDb.setupLogging(showSqlArguments: true)` shows them while you debug;
keep it off in release builds. See [Errors and logging](errors-and-logging.md).

## What is not covered

* **Encryption.** The database is a plain SQLite file in the app's private storage. fluent_sqflite does not encrypt
  it; keep secrets (tokens, passwords) out of tables: `FluentSecrets` of fluent_sqflite_background keeps them
  encrypted (AES-256-GCM, the key in the Android Keystore / iOS Keychain), outside backups, shared with background
  tasks; or use the platform's secure storage.
* **Access control.** Every part of the app that can open the database can read all of it.
* **The server.** Sync sends what your callbacks send: authenticate your requests and check on the server what a
  client may write.
