# Writing

## Save

```dart
final FluentSaveResult r = await posts.save(Post(title: 'Hello'));   // insert (id generated) or update by key
await posts.saveAll(list);                                          // one transaction
print('${r.inserted} inserted, ${r.updated} updated, ${r.restored} restored, ${r.skipped} skipped');
```

Strategies (`strategy:`):

| Strategy | Row exists | Row missing |
|---|---|---|
| `upsert` (default) | replaced | inserted |
| `insertOnly` | skipped | inserted |
| `updateOnly` | replaced | skipped |
| `patch` | only non-null fields change | skipped |

`updateOnly` and `patch` also skip rows that are in the trash; `upsert` of a trashed key restores the row
(outcome `restored`). The strategy (and `conflictOn`) applies to the models you pass: related models in the graph are
always upserted, and a reference whose target could not be saved keeps its stored value.

`conflictOn: ['email']` matches existing rows by unique columns instead of the key (rows in the trash too, like a key:
a live row wins; a trashed match is restored by `upsert` / `insertOnly`) — for data from a server whose
ids differ from the local ones:

```dart
await users.saveAll(fromServer, conflictOn: ['email']);
```

Related models are saved with the owner (see [Relations](relations.md)); `relationSync: FluentRelationSyncMode.replace`
removes children missing from the lists.

With `conflictOn` the saved model takes the key of the row it matched: the key it carried is replaced until you change
it yourself.

## One object per table

A signed-in profile, the settings or a session: add `FluentSingle` to the provider and the table holds one row.

```dart
class ProfileProvider extends FluentProvider<Profile> with FluentSingle<Profile> { ... }

await profiles.save(Profile(id: 'local', name: 'Ann'));
await profiles.save(Profile(id: 'srv-9', name: 'Bob')); // replaces Ann: one row, its key is 'srv-9' now
final Profile? me = await profiles.findFirst();
```

* The stored row is updated in place, never deleted and inserted, so no cascade runs. A model without a key takes the
  stored key; with `FluentTimestamps` an object with another key gets a new `created_at`. `saveAll` of several models writes the last one (the others are `skipped`, warning `singleExtraModels`).
* The key stays while other rows reference the object: replacing it then fails with `foreignKeyViolation` (rows in
  the trash count too).
* `update` / `patch` with another key and `insertOnly` over a visible object are skipped; `conflictOn` keeps the
  stored key. A trashed or expired object is replaced by `save`.
* A pull does not replace an object with a change that was not pushed. Replacing a key sends no deletion: an event
  route sees an update of the one object.
* A unique index refuses a second row, raw SQL included. Adding the mixin to a table with several rows fails the start
  with `migrationRefused` and deletes nothing: remove the extra rows in a migration step (`rawSql`).

## Update

```dart
await posts.update(post);                                              // only if it exists
await posts.update(post, withRelations: true);                         // also its relations
await posts.updateById(1, {'status': Status.published, 'rating': 5.0}); // just these fields
await posts.updateWhere(FluentFilter.lt('rating', 1), {'status': Status.draft});
await posts.updateById(1, {'rating': 3.0}, includeExpired: true);        // also a row past its timeToLive
```

`update`, `updateAll` and `patch` skip expired rows (like `findById`); `updateById` / `updateWhere` do too, unless
`includeExpired: true` (the expiry stays as it is).

## Counters and computed values

`updateById` / `updateWhere` take `FluentUpdate` values that SQLite computes from the stored row in the same
statement, so concurrent calls never lose an update (reading the model, changing it and saving it back can):

```dart
await posts.updateById(id, {'views': FluentUpdate.increment(1), 'seen_at': FluentUpdate.now});
await carts.updateWhere(FluentFilter.eq('user_id', u), {'items': FluentUpdate.decrement(1)});
await todos.updateById(id, {'done': FluentUpdate.toggle});
```

`increment` / `decrement` need a number column, `toggle` a bool column; `now` is stored like every `DateTime` of the column.

## Delete and soft delete

Models with `FluentSoftDeletable` go to a **trash**: hidden from reads, kept until purged. The trash calls
(`provider.trash`: `find`, `count`, `watch`, `restore`, `restoreById`, `restoreWhere`, `deleteForever`,
`deleteForeverById`, `deleteForeverWhere`, `empty`; `provider.withTrash`: reads that also see the trash) exist only
for such models.

```dart
await posts.delete(post);            // trash (or permanent for models without soft delete)
await posts.trash.deleteForeverById(1); // permanent
await posts.deleteWhere(FluentFilter.eq('status', Status.draft));
await posts.trash.deleteForeverWhere(FluentFilter.ids([4, 5, 6])); // by keys
await posts.trash.restoreById(1);    // or post.restore(); post.isDeleted tells where it is
await posts.trash.empty(olderThan: const Duration(days: 30)); // empty the trash
await posts.clearTable();                    // synced table: the next pull asks for everything again
```

`deletedAt` is epoch milliseconds (ISO text stamps of an earlier version are converted once at start,
`storedFormatAdopted`). On the models it changes after the commit, for `delete` and `restore` like for `save`;
`FluentDb.deleteAll`, `Iterable.deleteAll()` and deletes through a base type set it as well.

Soft deletes cascade to owned soft-deletable children, and `restore` brings back what was deleted together. Unique
columns only apply to live rows, so a deleted row never blocks a value. The trash is purged automatically: per model
with `trashRetention` (`FluentConfig`, per database `FluentDbConfig`, per table the model's `tableConfig`), plus
`FluentConfig.trashPurgeInterval`.

`clearTable` on a synced table also drops the changes the server never received and reports `unsentChangesDiscarded`:
run `syncWithServer` first.

## Timestamps

With `FluentTimestamps`, `createdAt` is set on insert and `updatedAt` on every change — by the library, never by `save`.

## Transactions

```dart
await FluentDb.transaction(() async {
  await orders.save(order);
  await stock.updateById(order.stockId, {'reserved': order.quantity});
});
```

Every call inside runs in one SQLite transaction (nested `transaction` calls join it). If the body throws, everything is
rolled back and change events are not published. Each call inside is atomic on its own (a savepoint): when you catch
its error, none of its rows stay. Timers or listeners created inside run outside the transaction once it ends. Keep transactions short: other calls of the database wait. Do not
await a call created *outside* the transaction from inside it — it waits behind the transaction; after
`FluentConfig.transactionWatchdog` (2 s) the library warns, and once the transaction has made no database call for
that long (it waits for something outside it) lets waiting reads run inside it (they then see its uncommitted
changes; a slow transaction that keeps working never shows them; sync reads never: they wait up to `committedReadTimeout`, see the sync guide). With several databases pass `dbKey`.

A `FluentDb.transaction` inside another one runs in a savepoint: if it throws, only its own writes (and their events)
are rolled back, and the error reaches the outer body, which may catch it and go on. Keys generated inside a transaction
or savepoint that rolls back are taken back from the models. A transaction on database A opened inside a transaction on
database B: writes to B still join B's transaction. `FluentDb.clear` inside a transaction runs in it (a rollback
keeps the rows, the `clear` event comes after the commit); `purgeArchivedColumns` inside one runs after the commit.

Do not use `ROLLBACK` conflict handling (`INSERT OR ROLLBACK`, `ON CONFLICT ROLLBACK`) or `RAISE(ROLLBACK)` in a trigger inside
`FluentDb.transaction`: SQLite ends the whole transaction itself, and the call fails with `transactionRolledBack` even if you
catch the error (nothing is written). Use `ABORT` / `FAIL` / `IGNORE` and `RAISE(ABORT)`.

Two saves of the same model instance in a row are never merged into one write (a double tap stores one row).

Calls made inside one transaction without `await` still run in call order (`save(a)` then `delete(a)` deletes it). A
call into another database that would close a wait cycle (A waits for B while a transaction on B waits for A) fails
with `FluentErrorCode.deadlock` (`FluentEngineException`) instead of hanging: take the databases in one order, or make
the cross-database call after the transaction; the error leaves the body, which rolls back, so run it again.

## Through `FluentDb` and models

`FluentDb.save<Post>(post)`, `FluentDb.deleteById<Post>(1)`, … and on models: `post.save()`, `post.update()`,
`post.delete()`, `post.restore()`, `post.deleteForever()`; on lists: `list.saveAll()`, `list.deleteAll()`.

## Change events and tags

Every write takes `tag:`; listeners can tell where a change came from and filter by its kind:

```dart
await posts.saveAll(fromServer, tag: 'sync');

FluentDb.onEvent<Post>(kinds: {FluentChangeKind.delete}).listen((e) => debugPrint('${e.items.length} posts deleted'));
FluentDb.onEvent<Post>(tag: 'sync').listen((e) => showSnack('${e.kind.name} from the server'));
```

Kinds: `save`, `update`, `delete`, `restore`, `clear`. `watch` streams follow these events by themselves.

## Signing out, resetting

```dart
await FluentDb.clear(dbKey: AppDb.cache);  // empty every table (also behind RESTRICT rules), keep the file
await FluentDb.deleteDatabases();          // erase everything: delete the files (every account too), open empty
await FluentDb.close();                    // close everything (FluentDb.init opens again)
```

`clear`, `cleanOrphans` and `purgeArchivedColumns` called from inside another running task of the same database are
skipped with an `ignoredCall` warning. `cleanOrphans` is ordered with the other writes and publishes `update` events.

Watchers receive empty results first. `clear` is a write like any other: calls made before it finish first, calls
made after it see the empty tables.

`deleteDatabases` keeps read-only (prebuilt) files. When a file cannot be deleted, `reopen: true` fails with a
`FluentConfigException` (the old rows are never served again) and `reopen: false` reports `fileDeleteFailed`.
`FluentDb.clear()` fails with a typed error when the database is closed or a table cannot be emptied.

## Backups

```dart
await FluentDb.backup(join(backupDir, 'app.db'), dbKey: AppDb.main); // without the files of keepFile
```

`backup` pauses the queue, merges the write-ahead log into the database file, lets SQLite write a copy
(`VACUUM INTO`: compact, with every committed row) and resumes. Do not copy the file yourself after `pauseQueue` alone:
with WAL the newest rows are in the `-wal` file.

Restore: `FluentDb.close()`, `FluentDb.deleteDatabases()` (also removes `-wal` / `-shm`), write the backup file to the
database path, `FluentDb.init` again.

Known limits: backs up one database file, not all account data; restore is a manual recipe. SQLite before 3.27 (Android 10 and older) has no `VACUUM INTO`: the file is copied there, which assumes no other writer (another isolate, background worker or process) during the copy.
