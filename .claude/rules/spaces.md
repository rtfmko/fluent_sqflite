---
paths:
  - "lib/src/core/fluent_db/**"
  - "lib/src/accounts/**"
  - "test/spaces/**"
---

# Spaces and growing at run time

- `parts/fluent_space.dart`: `FluentSpace` holds the state and the logic that `FluentDb` had; `FluentDb` is a thin wrapper over
  `FluentSpace.app` (name `''`). Every `extension _FluentDbX` is on `FluentSpace`: use `this` (its `_registry`, `_hooks`, `config`), never
  the app's statics (`FluentAccountRegistry.instance`, `FluentEngine().config`). By database name: `FluentSpace._ofDb`,
  `FluentEngine().configFor(dbName)`, `FluentDbInternals.hooksOf / registryOf / syncOf(space)`.
- Names: a database of a space is `<space>/<name>` everywhere inside (registry, engine, events, `provider.dbName`); the app's names stay plain.
  `_nameOf` qualifies (twice is harmless), `group.inSpace` / `outOfSpace` convert groups. What a user passes or reads in `dbKey` is plain.
- Calls by class (`FluentDb.*<T>`, model extensions) go through `_FluentSpaceResolve._for`; without named spaces it returns the app at once.
  The CRUD calls bound to a place (`FluentSpace`, `FluentAccountDb`) live once in `_FluentCalls`: a new `FluentDb` CRUD static gets
  `account:` and `space:` and a line there.
- Owner mark (`parts/fluent_space_files.dart`, `__fluent_owner`): checked first in `onConfigure`, before a statement that changes the file;
  written (and checked again) in one transaction by `_claimFile`. `_alone(path)`: one open per file at a time over all spaces. It is outside the schema snapshot. `_recreateFixes` never deletes a foreign
  file; `_mayDeleteFile` decides when the owner cannot be read. Not written for read-only, in-memory and worker opens.
- `previousName`: only renames, before the first open, app only; each start looks at what is left at the old place. `''`: a file moves only when `_tablesOf` says every table is the group's. A failed move fails
  `init`. The secrets move in `FluentSecrets._takeRenamed` (`SecretStoreCore.moveAccount`: one transaction, never over a value already there).
- Secrets: one store file for all; the stored id of a space's account is `\u0001<space>\u0001<id>` (`SecretStoreCore.spaceOf`). `reset` / `deleteStore`
  clear one space; the row `spaces` of `meta` says without the key that others are in the store. Only `deleteWholeStore` clears all.
- `parts/fluent_space_growth.dart`: a second `init` (`_initAgain`), `addGroups` (`_openDatabase` per group) and `addProviders`
  (`_extendDatabase`, a task of the kind `transaction`, so it is a barrier in the queue; the registry, graph and settings go back on failure).
  After any schema change of an open database call `FluentEngine.forgetStatements`: Android answers once with the old column names.
  `_stopEngine` stops the whole engine only while no named space exists; else the databases leave it one by one.
- Background runs (`packages/fluent_sqflite_background/lib/src/background`): `fluent_background_list.dart` (the stored list, a file of its own),
  `fluent_background_run.dart` (`BackgroundRun`: who is due, places, tries, times; `BackgroundPlan` / `applyPlan`: the clock task and the one for `whenPending`), `fluent_background_waker.dart`,
  façade `fluent_background_sync.dart` (`_AppSide` keeps the task in step). The core's side is `FluentBackgroundLink` / `FluentWorkerWatch`
  (`sync/engine/fluent_background_link.dart`: every isolate that opened its databases as an app registers a port of its own, up to `maxApps`;
  a run sends to all) and `FluentLifecycleHooks.beforeUnsent`: every local write that leaves something unsent
  calls `_announceUnsent()` in its transaction (sync columns or event routes), a new write path too. A space opened by a run before its package made
  the object is a placeholder (`spaceForTask`). Runs take turns in the process (`_Turn`, a port name:
  WorkManager can start two at once; a holder silent for `BackgroundTimes.silence` counts as dead). Times are in `BackgroundTimes.current` (tests shorten them).
- Account files: a check whether a database can take a call goes through `_takesCalls`; deleting files puts the id into `_deletingAccounts`
  first, renaming them runs in `_whileFilesMove`, else a waiting call opens (makes) them again. `_unsentOf` counts open databases only: open
  the account before trusting its 0. A worker's claim is read with `FluentManualClaim.workerHolds`. A split that waits (`_waitingSplits`) is settled by the next sign-in.
- Tests: `test/spaces`; `resetSpaces()` / `restartApp()` of `space_models.dart` free the names (`FluentDbInternals.reset`).
