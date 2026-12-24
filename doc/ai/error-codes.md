# Error codes

Version: 2.0.0. Every fluent_sqflite error is a `FluentException` with a stable `code` (`FluentErrorCode`), a `message`,
a `hint` (the fix, often with code) and the original error as `cause`. Read the `hint` first: it is specific to the
call. This table is the general meaning of each code. Errors always arrive through the returned `Future` / `Stream`.

| Code | Class | Meaning | Typical cause | Fix |
|---|---|---|---|---|
| `notInitialized` | `FluentConfigException` | the database was used before `FluentDb.init` finished | a call in `main` before `await FluentDb.init(...)`, or a provider missing from every group | `await FluentDb.init([...])` before any call; add the provider to a `FluentGroup` |
| `invalidDatabaseName` | `FluentConfigException` | the database name is not a valid file name | `FluentDbKey('my-db')` | use letters, digits and `_` only |
| `databaseNotFound` | `FluentConfigException` | the file of a read-only group is missing | `readOnly: true` without the prebuilt file | copy the file to `FluentGroup.resolvePath()` before init, or set `readOnly: false` |
| `databaseNotOpen` | `FluentConfigException` | a call names a database (`dbKey`) that is not open | a `dbKey` that was never passed to `init`; a typo; the database was closed (`FluentDb.close`) or deleted with `reopen: false`; `FluentDb.clear` / `transaction` / `deleteDatabases` on it | pass the key of an initialized group (the hint lists the open ones); `await FluentDb.init([...])` or `FluentDb.restart()` first |
| `databaseCorrupt` | `FluentConfigException` (at `init`), `FluentQueryException` (later) | SQLite reports the file as damaged or not a database (`SQLITE_NOTADB` / `SQLITE_CORRUPT`) | a truncated or overwritten file; a bad restore; a failing disk | restore a backup; or `FluentGroup(resetOnSchemaError: true)` starts empty (all data in the file is lost; the library never deletes the file on its own, but Android may when a call meets a damaged page with `fullFileCheck: false`) |
| `providerNotFound` | `FluentConfigException` | no provider is registered for the model / table | `FluentDb.find<Note>()` with no `NoteProvider` in `init` | add the provider to a group |
| `ambiguousProvider` | `FluentConfigException` | the type is registered in several databases or tables | one model in two groups; one model stored by two providers | pass `dbKey:`; call the provider itself (`notesArchive.find()`) |
| `invalidConfiguration` | `FluentConfigException` | any other setup mistake | — | follow the hint |
| `schemaConflict` | `FluentSchemaException` | the model contradicts itself or the stored schema | a field `null` in `modelSample`; a converter that cannot read a stored value; `fromJson` reading a wrong type | give the sample non-null values or declare `missingColumns`; read the types listed in the message |
| `migrationRefused` | `FluentSchemaException` | the start was refused; nothing was changed, and `resetOnSchemaError` keeps the file | `FluentGroup.onMigrationPlan` returned `false`; or the table holds times and its `dateTimeFormat` changed to or from `timestampMicros` without a step that converts them (or that step failed) | read the hint: allow the plan (a release that may drop the data) or change the model; for times, go back to the old format or add the step the hint shows (`FluentDbMigration(dateTimeFormat: ...)`) |
| `migrationFailed` | `FluentSchemaException` | a migration step failed; the whole start was rolled back | invalid `rawSql`; `onMigrate` threw | fix the step (the database is unchanged); never edit an applied step, add a new one |
| `invalidArgument` | `FluentArgumentException` | an argument is not valid | unknown column in `updateById` / `conflictOn` / `orderBy`; `rawQuery` with `INSERT` | use column names of the table; use `execute` for writes |
| `invalidKey` | `FluentArgumentException` | the key does not identify a row | a plain value for a composite key; `null` key | pass `FluentKey({...})` or `model.key` |
| `unsupportedValue` | `FluentArgumentException` | SQLite cannot store the value | an object or a `DateTime` inside a `Map` / `List` field | convert it in `buildJson`, or attach a `FluentConverter` |
| `uniqueViolation` | `FluentConstraintException` | another row has the value of a UNIQUE column / key | saving a duplicate e-mail; a server row with a new id but an existing unique value; `moveAccount`: a moved row matches two different rows of the target (by its key and a UNIQUE column) | update that row, or `save(x, conflictOn: ['email'])`; before a move change or delete one of the clashing rows |
| `foreignKeyViolation` | `FluentConstraintException` | the referenced row does not exist | saving a child before its owner | save the owner first, or save the graph through the relation |
| `notNullViolation` | `FluentConstraintException` | a NOT NULL column got no value | a field missing from `buildJson` | give it a value or a `defaultValue` |
| `checkViolation` | `FluentConstraintException` | a value breaks a CHECK constraint | out-of-range data | fix the value; check the model's `checks` |
| `readOnly` | `FluentQueryException` | a write on a read-only database | `FluentGroup(readOnly: true)`; a `PRAGMA x = y` through `rawQuery` | open a writable group; use `execute` for statements that change data |
| `noSuchTable` | `FluentQueryException` | the table does not exist | a typo in raw SQL; a provider not registered | check the SQL; register the provider |
| `sqlError` | `FluentQueryException` | SQLite rejected the statement | a syntax error or unknown column in a raw filter / `rawQuery` | fix the SQL (the SQLite message is the `cause`) |
| `transactionRolledBack` | `FluentQueryException` | SQLite ended the transaction itself, so everything it wrote is gone (also when the body caught the error and returned normally; later calls of the body fail with this code too) | a statement with `ROLLBACK` conflict handling (`INSERT OR ROLLBACK`, `ON CONFLICT ROLLBACK` in a constraint) or a trigger with `RAISE(ROLLBACK, ...)` ran in the transaction | let the error leave the transaction body, or use `ABORT` / `FAIL` / `IGNORE` handling and `RAISE(ABORT, ...)`, which only undo the failing statement; then run the transaction again |
| `rowTooBig` | `FluentQueryException` | the row does not fit into Android's 2 MB `CursorWindow`, so a read that cannot be repeated per row (raw query, ranked search, aggregate) fails; `find*`, `findMaps`, `pluck` and relation reads re-read it in chunks (values over `bigValueBytes`, and the largest values of a row whose values together exceed about 1 MB, however high `bigValueBytes` is set) | a large text or blob (an image, a file, a big JSON) saved in a column | read the column with `find*`, `findMaps(columns:)` or `pluck`; keep large data in files and store the path; split it over rows; `largeValue` warns at save time |
| `invalidRelation` | `FluentRelationException` | a relation is declared or used incorrectly | wrong generic types; unknown relation name in `attach` | declare `FluentRelation<Owner, Target>`; use a declared name |
| `syncNotSupported` | `FluentSyncException` | the provider does not sync | `syncWithServer` on a provider without `FluentSyncable` | add `with FluentSyncable<T>` |
| `apiError` | `FluentSyncException` | the API answered with an error status (`statusCode`) | 401 / 500 from `fetch` of `watchRemote` | the `failed` event carries it; `clearCacheOn: {401}` also removes the cached rows |
| `syncFailed` | `FluentSyncException` | a sync step failed | a callback threw; network error | nothing local was lost; retry later |
| `syncCancelled` | `FluentCancelledException` | a sync was stopped by its `FluentCancelToken` | `token.cancel()` while it ran | in the result (`isCancelled`), never thrown; what was stored stays, the rest comes with the next sync |
| `engineClosed` | `FluentCancelledException` | the call came while the databases were closed | a call after `FluentDb.close()` | call `init` again; await calls before closing |
| `deadlock` | `FluentEngineException` | the call was refused: it would close a wait cycle between databases (a transaction holding A waits for B while B's transaction waits for A) | a transaction on A calls `FluentDb.transaction(dbKey: B)` / a B call while a transaction on B calls into A (also A → B → C → A) | take the databases in one order everywhere, or make the cross-database call after the transaction; let the error leave the body (it rolls back) and run it again |
| `databaseBusy` | `FluentEngineException`, `FluentQueryException` | a sync read waited longer than `FluentConfig.committedReadTimeout` (30 s) for a transaction on its database and was not run (sync never reads uncommitted data); or another connection (a background worker, another isolate / process) held the database file longer than `FluentDbConfig.busyTimeout` (only with a limit set; the default waits) or refused a `COMMIT` of a rollback-journal file | a long transaction (an import) while `syncWithServer` / `watchRemote` runs; a transaction that awaits a sync started outside it; a transaction of another connection that never ends | transient, nothing lost: sync with `retries`, or call the sync inside the transaction or after it; keep transactions short or raise `committedReadTimeout` / `busyTimeout` |
| `secretsKeyLost` | `FluentKeyException`, `FluentSecretsException` (`fluent_sqflite_background`) | the key of the secrets store is gone or is another key; its values cannot be read | a reinstall, a key store reset by the phone, a custom `FluentKeyProvider` that returned another key | sign in again; the app writes new secrets (a new key is made by the store); the old values are kept for `keepLostFor` in case the key comes back |
| `secretsUnavailable` | `FluentKeyException`, `FluentSecretsException` (`fluent_sqflite_background`) | the key of the secrets store could not be reached for now | a locked phone before its first unlock, a busy Keystore, a failing custom provider, a desktop app with no provider | nothing was lost: a later call tries again; on desktop pass a `keyProvider` to `FluentSecrets.open` |
| `noActiveAccount` | `FluentConfigException` | a call to a table of an account group found no account to run in | nobody is signed in and the call passed no `account:` | `await FluentDb.signIn(userId)` first, or pass `account: 'id'` |
| `unknownAccount` | `FluentConfigException` | the account id is not known | `switchTo` / `account:` / `signOut(account:)` with an id that never signed in or was removed | sign it in with `FluentDb.signIn(id)`; `FluentDb.accounts()` lists the known ids |
| `accountBusy` | `FluentConfigException` | the account cannot do this now | its files are being deleted (a sign-out or removal in progress), it is being moved (`moveAccount`) or a move from it did not finish; a move from a retired account or one a background worker syncs now; `signIn(fresh: true)` of a retired account a background worker syncs now, or whose files another process holds | wait until the deletion or move finished (or the worker run ended); a move that did not finish: call `moveAccount` with the same accounts (and rules) again, or `removeAccount(id)`; a retired account: `signIn(id)` without `fresh:` takes it back, `removeAccount(id)` drops its changes |
| `accountRemoved` | `FluentConfigException` | a watch pinned to an account ended | that account was deleted (`signOut` with its data, `removeAccount`, `moveAccount` from it) | cancel pinned watches before deleting the account, or watch without `account:` to follow the active account |
| `accountClosed` | `FluentConfigException` | a write into a signed-out account that is still sending | `account:` (or a provider held from before the sign-out) points at a retired account: its database only drains | sign the id in again (`signIn(id)`; `fresh: true` to start empty); reads still work |
| `engineError` | `FluentEngineException` | an unexpected internal failure | a bug | report it with the message and `cause` |

```dart
try {
  await users.save(user);
} on FluentException catch (e) {
  switch (e.code) {
    case FluentErrorCode.uniqueViolation:
      showError('Already taken');
    case FluentErrorCode.engineClosed:
      break; // app is shutting down
    default:
      rethrow;
  }
}
```
