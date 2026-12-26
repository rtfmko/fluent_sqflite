# Accounts

Imports: `package:fluent_sqflite/fluent_sqflite.dart` and `package:fluent_sqflite/accounts.dart`.

One app, several signed-in users, each with its own database files. A shared zone (a catalog, settings) stays one
database for everyone. Nothing of this is needed for an app with one user: without `FluentGroup.account` nothing
changes.

## Declare once

```dart
final FluentDbKey catalogDb = FluentDbKey('catalog');

Future<void> start() => FluentDb.init(
  [
    // Per account: one file per signed-in user (made at the first sign-in).
    FluentGroup.account(name: 'user', providers: [OrderProvider.new, CartItemProvider.new]),
    // Shared by every account.
    FluentGroup(dbKey: catalogDb, providerList: [ProductProvider()]),
  ],
  accounts: const FluentAccountsConfig(), // all optional, see "Settings"
);
```

An account group lists provider **constructors** (`OrderProvider.new`): every account gets its own provider instances
bound to its file. A model belongs either to an account group or to the shared zone, never both. Files are named
`<group>_<12 hex digits of sha256(id)>.db`: the user id never appears in file names, logs or issues (they show a short
hash; `FluentAccount.toString()` too).

## Sign in, switch, sign out

```dart
await FluentDb.signIn(user.id, meta: {'role': 'admin'}); // opens (creates) its files, makes it active
await Order(total: 99).save();                          // goes to the active account
final List<Order> mine = await FluentDb.find<Order>();

await FluentDb.switchTo('u42');                          // another known account; nothing is closed or deleted
FluentDb.account;                                        // the active id, or null
FluentDb.accountChanges.listen(showAvatar);              // the active id each time it changes

await FluentDb.signOut();                                // the active user leaves: data deleted (see below)
await FluentDb.signOut(account: 'u7', data: FluentAccountData.keep); // just close u7, keep its data, send nothing
await FluentDb.removeAccount('old-user');                // delete now, unsent changes dropped

for (final FluentAccount a in await FluentDb.accounts()) print('${a.id} ${a.state} ${a.lastUsed}');
```

Account operations run one at a time, in call order. Ids are compared exactly (case-sensitive). A call without
`account:` to a table of an account group while nobody is signed in fails with `noActiveAccount`; an id that never
signed in fails with `unknownAccount`.

`FluentStartAccount` decides who is active after `init`: `FluentStartAccount.last` (default: the account active at the
end of the last run), `FluentStartAccount.none`, or `FluentStartAccount.id('kiosk')` (signed in, made if new).

### Sign-out and its data (`FluentAccountData`)

* `delete` (default): without unsent changes the files are deleted at once. With some, the account is **retired**:
  its database stays open so auto sync sends them (push only, no pulls), then it is deleted and
  `FluentSyncSetup.onDrained(account, FluentDrainReport)` is called (revoke the token there). After
  `FluentAccountsConfig.drainFor` (7 days; `null`: forever) it is deleted with what still waits (an
  `unsentChangesDiscarded` warning). Signing the same id in again meanwhile takes the database back;
  `signIn(id, fresh: true)` starts empty instead: the old database is set aside and keeps sending on its own (the same
  deadline, `onDrained` with this id). When that was interrupted (a crash, a busy file), the next sign-in decides:
  without `fresh:` it takes the database back, with it the database is set aside after all. A later `signOut()` leaves it sending; `deleteNow` and `removeAccount(id)` drop it too.
  A route with `afterSignOut: FluentAfterSignOut.drop` drops its changes at the sign-out (analytics). An account
  that `accountRoutes` gives no route has nothing that could send it and is deleted at once. Without `accountRoutes`
  the app can send itself (`syncWithServer(account: ...)`): the sync engine deletes the account at its next run once
  nothing is left.
  While it sends, a retired account can be read with `account:` but not written: writes fail with `accountClosed`
  (sign the id in again first). `FluentDrainReport.sent` counts what the app and background workers sent.
* `sendAndKeep`: unsent changes are sent the same way (retired, push only, `onDrained` with `FluentDrainReport.kept`), then
  the account closes and its data stays for the next sign-in; without unsent changes it closes at once. When `drainFor`
  runs out, sending stops and nothing is deleted: what still waits is sent after the next sign-in. `drop` routes drop
  theirs at the sign-out here too. After `signIn(id, fresh: true)` during the drain the old database is set aside, sent
  and deleted, as with `delete`.
* `keep`: its databases close; the data stays for the next sign-in. Until then nothing of it is sent or pulled, neither by
  the app (also when `account:` opens it) nor by a background worker; `signIn(id)` and `switchTo(id)` start its sync again.
  Your own `syncWithServer(account: id)` still syncs it: only the automatic sync stops.
* `deleteNow`: files deleted at once, unsent changes dropped, also those of an earlier sign-in that still sends
  (`removeAccount` does this too).

With `keep` and `deleteNow` a background worker that syncs the account stops: it ends the call it is in and sends nothing
more. An account that is only closed (another one became active, it was idle) did not sign out: workers go on syncing it.

Files are deleted only after every connection closed, each with its `-wal` / `-shm` / `-journal`. The account is marked and
its files are noted in the registry first, in one write: a crash after it is finished at the next start, or when the user signs in
again. Files of an account group an update no longer declares go too, when they lie in the databases folder or in the
folder of a declared group. A background worker that
holds the claim to sync a file keeps it until a later start; so does a file that is busy for longer than `busyTimeout`,
because nobody can tell then whether a worker syncs it.

Photos and other files of rows (`keepFile`, see [Sync](sync.md#photos-and-other-files)) lie next to the account's database and share its
fate: an unsent one is sent before a retired account is deleted, `moveAccount` takes them along, and no other account can open them.

`FluentDb.deleteDatabases()` without `dbKey` is "erase everything", not a sign-out: it also deletes every account
(open, closed, retired, unsent changes included), the registry and their secrets (never `FluentSecrets.main`).
With a `dbKey` the accounts stay. To sign one user out use `signOut` / `removeAccount`. `FluentDb.restart` reopens
the shared databases, the active account and the retired ones that still send; other accounts open on their next call.
A shared group cannot be named `fluent_system` (the registry's file).

When the registry itself is damaged, it is set aside as `fluent_system.db.corrupt-<time>` and a new one is made
(`accountsRecreated`): the app starts, nobody is signed in, and signing in with the same id finds the user's databases. Changes
an earlier sign-in (`fresh: true`) had not sent yet are not found again.

## Calls into another account

Every call takes `account:` (provider calls, `FluentDb` statics, model extensions) and runs there without switching:

```dart
await Order(total: 5).save(account: 'u7');
final int n = await FluentDb.count<Order>(account: 'u7');

final FluentAccountDb u7 = FluentDb.of('u7');            // a handle for many calls
await u7.save(Order(total: 5));
final List<Order> orders = await u7.find<Order>();
```

A closed account opens for the call (also `FluentDb.trash<T>(account:)`, `restore`, `deleteForever`). A call takes its database when it is made: a `switchTo` that comes later never
moves it. Inside `FluentDb.transaction(...)` calls by type stay in the transaction's account.

## Watch: following and pinned

```dart
// Follows the active account: on a switch it emits the new user's rows at once (an empty list too), so the old
// user's data never stays on screen. A sign-out of the active account emits an empty list (watchById: null).
FluentDb.watch<Order>().listen(render);

// Pinned: keeps showing u7 while another account is active; silent while u7 is closed, a fresh result when it opens
// again; ends with an accountRemoved error when u7 is deleted.
FluentDb.watch<Order>(account: 'u7').listen(renderBadge);
```

A watch made on a provider object of an account (`FluentDb.providerOf<Order>().watch()`) stays pinned to the account
that provider belongs to, also after that account's database closed and opened again.

`watchById`, `watchValue`, `watchSyncStatus` and `watchRemote` behave the same (the last three have no empty value: they
stay silent while nobody is signed in). A pinned `watchValue` runs
your query closure: pass the same `account:` to the calls inside it.

`watchRemote` stores what `fetch` returns in the account of the stream, so `fetch` must send that account's token.
`FluentDb.watchRemote` follows the active account and starts again after a switch. A stream of a provider object made
without `account:` stops loading after a switch (`failed`, `syncCancelled`), so no rows of the next user land in it. With
`account:` it goes on: take the token of that account there, not of the active one.

## Move a guest's data into an account

```dart
final FluentMoveReport r = await FluentDb.moveAccount(
  from: guestId,
  to: user.id,
  onConflict: FluentMoveConflicts()..on<CartItem>((moved, kept) => kept.copyWith(qty: kept.qty + moved.qty)),
);
print('${r.moved} moved, ${r.merged} merged, ${r.kept} kept, ${r.entries} unsent changes carried over');
```

Rows are the same when their server key matches, else when their primary key matches; a key the database makes
(`AUTOINCREMENT`, the default `id`) is never matched: those rows get the next free key and every reference follows.
Without a rule the target's row is kept. Moved rows count as unsent changes of the target; unsent event entries move
with their idempotency key (those of an event route the target account does not have are dropped and counted in
`droppedEntries`, while the sync engine runs); deletions the source did not push yet are dropped. A row that clashes with a target row on
another UNIQUE column is the same row (settled by the rule, else the target's is kept); a row that matches two
different target rows fails the move with `uniqueViolation`. Every account group is checked before anything is
written, and the source is read in pages (on Android also rows over 2 MB, in chunks). Each group moves in one transaction; the source is deleted only after all of
them committed. A failure before the first commit leaves the source as it was; a failure after it keeps the source
blocked (`accountBusy`) until `moveAccount` with the same accounts is called again, or the next start finishes it (a
move with `onConflict` rules waits for your call: `moveUnfinished` warning).

## Status of every account

```dart
final FluentAccountStatus s = await FluentDb.accountStatus('u7');
if (s.isBusy) showBadge('u7: ${s.unsent} to send, ${s.queued} queued');

FluentDb.accountStatusChanges.listen((Map<String, FluentAccountStatus> all) {
  for (final MapEntry(key: id, value: st) in all.entries) progressOf(id, st.sent, st.pending, st.failed);
});
```

A status has the state (`active` / `open` / `closed` / `retired`), `queued` calls, `pending` / `sending` / `failed` /
`sent` / `dead` entries, `unsent`, `isBusy`, `isDraining` and the last send / pull. It counts the account's open
databases and reads the files of closed ones without opening them (also the changes a `signIn(fresh: true)` set
aside). The stream counts again after writes (once the database is idle), account events and sync runs, and only
while someone listens.

## Sync per account

```dart
final FluentAutoSync sync = await FluentDb.autoSync(() => FluentSyncSetup(
  groups: appGroups(),
  routes: [FluentRoute.state<Product>(onPull: (q) => api.pullProducts(q.since))],      // the shared zone
  accountRoutes: (FluentAccount a) => switch (a.meta['role']) {                       // per account; null: not synced
    'guest' => null,
    _ => [FluentRoute.state<Order>(onPush: (b) => api.pushOrders(b.items, token: tokenOf(b.account)))],
  },
  onDrained: (FluentAccount a, FluentDrainReport r) => api.revokeToken(a.id),
));
```

Account databases join sync when they open and leave before they close; the active account's routes run first.
`batch.account`, `request.account` and `entry.account` tell which account a call is for (pick the token by it; keep it
out of logs). See [Sync](sync.md).

## Background worker

`FluentDb.runSync` (and `FluentBackgroundSync.handleTasks` of fluent_sqflite_background) syncs the shared routes, then
every known account, one after another within the budget: the last active one, then retired ones (push only), then the
others; accounts signed out with their data kept are left out. Each account opens, syncs and closes again; nothing is created (an account the app never synced is skipped).
The worker deletes nothing: a drained account is deleted by the app (and `onDrained` called there). It uses the
`drainFor` the app's last `init` stored. While the app syncs, the worker does nothing; `runSync` called from the
app's own isolate keeps the app's databases open.

## Secrets

Keep each user's token in `FluentSecrets.account(id)` (fluent_sqflite_background) with the same id. Once
`FluentSecrets.open` ran in the app, deleting the account (sign-out with data, `removeAccount`, the end of a drain,
`moveAccount` from it) removes its secrets too; an account deleted before that is remembered and its secrets are
removed by the next `open`. An account with the id `main` is the exception: `FluentSecrets.main` is never removed. A retired account keeps its token until its drain ends, so its routes
and a background task can still send; an earlier sign-in of the same id that still sends keeps it too. When the old secrets
cannot be removed yet (a locked key store), `signIn` of that id fails with `accountBusy` instead of handing them to the new sign-in.

## Settings (`FluentAccountsConfig`)

| Field | Default | Meaning |
|---|---|---|
| `startAccount` | `FluentStartAccount.last` | who is active after `init` |
| `drainFor` | 7 days | how long a retired account sends; `null`: forever |
| `maxOpen` | 4 | accounts open at once (the active one counts), at least 1; above 16 it is used with a `costlySetting` warning and the budget of 32 connections grows with it |
| `closeIdleAfter` | 5 min | an inactive account closes after being idle this long; `null` / zero: as soon as idle; above 10 min with a `costlySetting` warning |

An inactive account closes when idle (nothing queued or running, nothing unsent, no watch), the one used longest ago
first, also at once while more than `maxOpen` are open; never the active or a retired one (over the limit with only
busy ones: an `accountsOverLimit` warning). The system's memory warning closes every idle inactive account. A closed
account opens again on its next call. Only calls of the app count as use, not those of auto sync.

## Errors

| Code | When |
|---|---|
| `noActiveAccount` | a call by type to an account table while nobody is signed in |
| `unknownAccount` | an id that never signed in (or was removed) |
| `accountBusy` | the account is being deleted or moved (also a move that did not finish), `signIn(fresh: true)` of a retired one a background worker syncs now, or a call into one whose `fresh: true` sign-in was interrupted (sign in again) |
| `accountRemoved` | a pinned watch ends: its account was deleted |
| `accountClosed` | a write into a retired account (signed out, still sending) |

All in [error codes](ai/error-codes.md).
