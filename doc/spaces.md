# Spaces: databases of a package, and databases added at run time

An app opens its databases with `FluentDb.init` and needs nothing of this page. A **package** that keeps data of its own
runs inside an app it does not know: that app may use fluent_sqflite too, with the same database name, the same table
name, accounts of its own and another moment to call `close`. A `FluentSpace` keeps the two apart.

```dart
// lib/src/db.dart of the package acme_analytics: not exported, made once
final FluentSpace db = FluentSpace('acme_analytics');

// where the package starts
await db.init([
  FluentGroup(dbKey: FluentDbKey('main'), providerList: [EventProvider()]),
]);

await event.save();                       // finds the space by the model class
await FluentDb.find<Event>();             // the same
await db.find<Event>(orderBy: 'id');      // through the object: always this space
```

The name is the name of the Dart package. A debug build warns (`spaceName`) when the calling package has another name.

## What is separate

| | |
|---|---|
| Files | a folder per space: `<databases folder>/acme_analytics/main.db` (a `directory` of a group gets the subfolder too) |
| Providers, relations | table and database names never meet; a relation cannot leave its database |
| Queue, `pauseQueue`, `close`, `restart`, `clear`, `deleteDatabases` | of this space only |
| Accounts | `db.signIn(...)`, `db.accounts()`, ... with a `fluent_system.db` of its own; equal ids do not meet |
| Settings | `db.init(config: ...)`, `db.configure(...)` |
| Sync | `db.autoSync(...)`, `db.runSync(...)` |
| Background | `FluentBackgroundSync.register(setup, space: db)`, `addFunction(..., space: db)`, `status(space: db)` |
| Secrets | `FluentSecrets.account(id, space: db)`, `reset(space: db)` (`fluent_sqflite_background`) |

Shared by the whole process: logging (`FluentDb.setupLogging`, `onIssue`, `report`), `engineStats`, and the budget for
open connections and page caches, which counts every space. In events, issues and `provider.dbName` a database of a space
is called `<space>/<name>`.

`FluentSpace` has the calls of `FluentDb`: reads, writes, `transaction`, `watch`, accounts, `planMigrations`,
`backup` and the rest. A transaction covers one database, so `db.transaction(() async { ... })` is the one of a space.

In the background a space joins the one task of the app: `FluentBackgroundSync.register(setup, space: db)`
(`fluent_sqflite_background`, see its README). A package never schedules a task of its own and never calls `initialize`
of workmanager.

On Android sqflite runs the statements of every database of the app on one thread, so a long write of one space delays the
calls of the others, as it does between two databases of one app.

## Finding the space by the class

`event.save()`, `FluentDb.save`, `FluentDb.find<Event>()` and every other call by class look for the place that stores the
class. When there are several (the app and a package, two packages), the call fails with `ambiguousProvider`, and the
hint holds the code to use:

```dart
await FluentDb.find<Event>(space: db);
await event.save(space: db);
await FluentDb.find<Event>(space: FluentSpace.app);   // the databases of FluentDb.init
```

Inside a transaction its own space is meant.

### Private models

`FluentSpace('acme_analytics', private: true)` closes that way in: `event.save()` and `FluentDb.find<Event>()` then fail for
the models of the space, and only the object (`db.save(event)`, `event.save(space: db)`) works. Use it when the app can see
the model classes and should not write to them. It is a guard against mistakes, not a security boundary: the code of one
app can always read its own files.

## One name, one space

A name can be taken once until the app starts again; `close` does not free it. A second `FluentSpace('acme_analytics')`
fails with `spaceTaken`, so nobody opens the databases of a package behind its back. Keep the object in a top-level
`final`.

Every database file carries the name of its space (for the app: an empty name). A file of another space is refused with
`foreignDatabase` before anything in it changes: it is not migrated, and `resetOnSchemaError` does not delete it. Files made
before 2.0.0-dev.8.4 have no such mark; they open as always and get it, without a migration. Read-only files are not
marked, and on a full disk the mark waits for the next start.

When a file is so damaged that its owner cannot be read, `resetOnSchemaError` deletes it only where no other space can own it:
not in a folder named after another space of this run, nor next to a file of one.

## `init` called twice

| Second call | What happens |
|---|---|
| the same databases | nothing |
| `FluentDb.init` with other databases | they open next to the first ones, with a `secondInit` warning: usually a package that needs a space |
| `FluentDb.init` with a database that is open with other providers | the first one stays; a `secondInitRefused` error is logged, and calls of the refused models fail and say why |
| `db.init` of a space with other databases | refused with a `secondInitRefused` error; use `addGroups` |

## Renaming a package

```dart
final FluentSpace db = FluentSpace('acme_insights', previousName: 'acme_analytics');
```

The first `init` moves the files to the new name: databases with their `-wal`, accounts, and the secrets of the space. It
moves by renaming, before anything opens, and a start that was cut goes on with the next one. When a file cannot be moved,
`init` fails instead of starting empty. A file that exists under both names stays where it is (`previousFilesKept`).
Leave `previousName` in for as long as users may update from the old version.

* `previousName: ''` is for a package that called `FluentDb.init` itself before. Its files lie in the folder of the app, so
  only those of the given groups move, and only when **every** table in the file is one of the group (its link tables
  included) and the app has not opened it. When in doubt the file stays where it is and `previousFilesKept` is logged: the
  file also has tables the group does not declare (the app's, or old ones of the package), or it is damaged. Declare the old
  tables for the version that moves, or copy the data yourself. A file of the app whose table names are all in the group
  cannot be told apart: do not use `previousName: ''` when the app may have such a file. The list of accounts is copied. Secrets are not moved, since the app may use the same ids; take them over once with
  `FluentSecrets.account(id, space: db).importOnce('move', () => FluentSecrets.account(id).readAll())`.
* A background worker never moves files. Until the app has started once, its run is skipped (`schemaOutdated`).

## Relations to models of others

A relation cannot point into another space: `init` fails with `invalidRelation`. Store the id as a plain column and read the
model with its own call:

```dart
Map<String, dynamic> buildJson() => {'id': id, 'user_id': userId};   // no FluentRelation

final User? user = await FluentDb.findById<User>(event.userId);
```

## Adding databases and providers while the app runs

For a feature that loads later, in the app (`FluentDb`) and in a space alike:

```dart
await FluentDb.addGroups([FluentGroup(dbKey: FluentDbKey('chat'), providerList: [MessageProvider()])]);
await FluentDb.addProviders([CouponProvider()], dbKey: FluentDbKey('shop'));
```

* `addGroups` opens whole databases, like `init`; the others are not touched. An account group opens the database of the
  active account.
* `addProviders` adds tables to an open database: they are created or migrated, and the relations of the database are built
  again, so new and old models may relate to each other. Calls made before finish first; later calls into this database wait
  a moment. Watches go on. When it fails nothing has changed.
* Both do nothing for what is there already, fail before `init` has completed, and cannot be called inside a transaction.
  The databases of accounts get providers through their group only.
* Give the same groups and providers to the `setup` of a background worker. What a worker (or a start) without a provider
  finds unsent in its table waits and is no error.
