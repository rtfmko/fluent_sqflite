---
name: fluent-sqflite-accounts
description: >-
  Use when an app built on fluent_sqflite has more than one user or a sign-in: account groups (FluentGroup.account,
  FluentAccountGroup, FluentProviderFactory), FluentDb.signIn / switchTo / signOut / removeAccount, the active account
  and accountChanges, calls into another account (account:, FluentDb.of, FluentAccountDb), following and pinned watches,
  FluentAccountsConfig (FluentStartAccount, drainFor, maxOpen, closeIdleAfter), sign-out data (FluentAccountData,
  retired accounts, FluentAfterSignOut, onDrained, FluentDrainReport), moveAccount (FluentMoveConflicts,
  FluentMoveReport), FluentAccountStatus, per-account sync (accountRoutes), background workers and secrets per account.
license: Apache-2.0
metadata:
  package: fluent_sqflite
  version: "2.0.0"
---

# fluent_sqflite: accounts

Imports: `package:fluent_sqflite/fluent_sqflite.dart` and `package:fluent_sqflite/accounts.dart`.

Human guide: [doc/accounts.md](../../doc/accounts.md).

## Rules

- Per-user data goes into `FluentGroup.account(name:, providers: [OrderProvider.new])` (provider **constructors**,
  `FluentProviderFactory`; the group is a `FluentAccountGroup`). Shared data (catalog, settings) stays in a plain
  `FluentGroup`. A model is in one of them, never both. Never build per-user database names yourself.
- Sign in with `FluentDb.signIn(user.id, meta: {...})`; switch with `FluentDb.switchTo(id)`; leave with
  `FluentDb.signOut()`. Never call `FluentDb.close` / `deleteDatabases` to change user. Account operations queue in
  call order; ids are case-sensitive and never logged (logs show a short hash). `FluentDb.deleteDatabases()` without
  `dbKey` erases everything: every account, the registry and their secrets (except `FluentSecrets.main`).
- Calls by type (`FluentDb.find<Order>()`, `order.save()`, provider calls) go to the active account. With nobody
  signed in they fail with `noActiveAccount`. To use another account without switching pass `account: id` or keep a
  handle: `final FluentAccountDb u7 = FluentDb.of('u7');`. A call takes its account when made; a later `switchTo`
  never moves it.
- `FluentDb.watch<T>()` follows the active account (on a switch the new user's rows at once; on sign-out an empty
  list, `watchById` emits `null`): the old user's data never stays on screen. `watch(account: id)` is pinned: silent
  while that account is closed, ends with `accountRemoved` when it is deleted.
- `FluentDb.account` is the active id (`null`: nobody); `FluentDb.accountChanges` streams it; `FluentDb.accounts()`
  lists `FluentAccount`s (`id`, `state`: `FluentAccountState.active` / `open` / `closed` / `retired` / `deleting`,
  `meta`, `lastUsed`).
- Sign-out data (`FluentAccountData`): `delete` (default) deletes at once when nothing is unsent, else the account is
  retired: it keeps sending (push only) and is deleted when done (`FluentSyncSetup.onDrained(account,
  FluentDrainReport)`; revoke the token there) or after `FluentAccountsConfig.drainFor` (7 days). `sendAndKeep`
  sends the same way, then closes and keeps the data (also when `drainFor` runs out; `FluentDrainReport.kept`). `keep`
  only closes: nothing is sent, by auto sync or a worker, until `signIn` / `switchTo` of that id
  (your own `syncWithServer(account: id)` still works).
  `deleteNow` / `removeAccount(id)` drop unsent changes (`delete` never those of an earlier `fresh: true` sign-in). `signIn(id)` takes a retired account back; `signIn(id, fresh:
  true)` starts it empty while the old database keeps sending on its own. A retired account is read-only (writes
  fail with `accountClosed`); one with no route from `accountRoutes` is deleted at once (without
  `accountRoutes`: once nothing is left unsent). Routes with `afterSignOut: FluentAfterSignOut.drop` drop their
  changes at sign-out (analytics).
- Guest → user: `FluentDb.moveAccount(from: guest, to: user, onConflict: FluentMoveConflicts()..on<CartItem>((moved,
  kept) => ...))` returns a `FluentMoveReport` (`moved`, `merged`, `kept`, `entries`, `droppedEntries`). Rows match by
  server key, else primary key (generated keys are never matched; they get new ones and references follow), or a
  clashing UNIQUE column. Every group is checked before the first write; a row matching two target rows fails with
  `uniqueViolation`. The source is deleted after the move; one interrupted between groups stays blocked until the
  next `moveAccount` of the same accounts or the next start (`moveUnfinished` when it had rules).
- Settings: `FluentDb.init(groups, accounts: FluentAccountsConfig(startAccount: FluentStartAccount.last /
  FluentStartAccount.none / FluentStartAccount.id('kiosk') (a `FluentStartAccountId`), drainFor:, maxOpen: 4,
  closeIdleAfter: 5 min))`. Inactive accounts close when idle; more than `maxOpen` busy ones give an
  `accountsOverLimit` warning.
- Badges and progress per user: `FluentDb.accountStatus(id)` / `FluentDb.accountStatusChanges` give a
  `FluentAccountStatus` (`state`, `queued`, `pending`, `sending`, `failed`, `sent`, `dead`, `unsent`, `isBusy`,
  `isDraining`, `lastSyncAt`). A closed account is not opened for it (its file is read).

## Sync and background

```dart
FluentSyncSetup syncSetup() => FluentSyncSetup(
  groups: appGroups(),
  routes: [FluentRoute.state<Product>(onPull: (q) => api.pullProducts(q.since))],          // shared zone
  accountRoutes: (FluentAccount a) => a.meta['role'] == 'guest' ? null : [                // null: not synced
    FluentRoute.state<Order>(onPush: (b) => api.pushOrders(b.changed, token: tokenOf(b.account))),
  ],
  onDrained: (FluentAccount a, FluentDrainReport r) => api.revoke(a.id),
);
```

- Pick the token by `batch.account` / `request.account` / `entry.account`; never log them.
- `FluentDb.runSync` / `FluentBackgroundSync.handleTasks` sync the shared routes, then every known account in turn
  (last active, retired, others; not the ones signed out with their data kept) within the budget; the worker deletes nothing.
- Tokens: `FluentSecrets.account(id)` (fluent_sqflite_background) with the same id. After `FluentSecrets.open()` in the
  app, deleting an account removes its secrets. Do not use `main` as a user id (`FluentSecrets.main` is `account('main')`).

## Errors

`noActiveAccount` (call by type, nobody signed in: sign in first or pass `account:`), `unknownAccount` (id never signed
in or removed), `accountBusy` (being deleted / moved or partly moved, `fresh: true` while a worker syncs it), `accountClosed`
(write into a retired account), `accountRemoved` (pinned watch: its
account was deleted). Details: [error codes](../fluent-sqflite-troubleshooting/references/error-codes.md).
