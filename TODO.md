# Project Roadmap & TODO

Planned work only. Bugs not fixed yet live in `KNOWN_BUGS.md`; fixed bugs and finished work in `FIXED_ISSUES.md`. Mark an item `[x]` only when it is implemented **and** covered by tests, then move it
to `FIXED_ISSUES.md`.

## 🧭 Principles

1. **Simple and clear.** A user who knows nothing about SQL declares a model and calls methods.
2. **Model-driven.** Keys, schema, filters come from the model. Composite keys are convenient, and a fully custom key is possible.
3. **Raw escape hatch.** Experienced users / complex logic → raw SQL API, no models required.
4. **Smart engine, optionally simple.** Weighted queue, stats, aging, batching — but FIFO must stay available.
5. **Hint and continue.** Misconfiguration with a sane fallback → warning + `hint` + keep working.
6. **Never crash the host app.** Errors reach the user only through the returned Future/Stream as typed `Fluent*Exception` with a `hint`. Nothing escapes from timers, streams or background work.
7. **No destructive self-healing.** Dropping columns/tables/files happens only on explicit request.

## Order of work

1. **First: fix, complete, optimize** what exists — known bugs, the analyzer / optimizer, the model-level features that
   replace raw SQL, the API simplification, quality & infrastructure.
2. **Then the rest** — bigger features, code generation, DevTools extension, encryption add-on.

## Guiding direction (from the user)

- **Models and methods instead of raw SQL.** Every common need gets a model-level API; `rawQuery` / `execute` stay as
  the escape hatch, not the normal path. Each new feature is checked against "can a user without SQL do this?".
- **Simple calls.** Existing calls are simplified where possible; new ones start simple (one obvious way, sane
  defaults, options only when needed).
- **Database analyzer / optimizer:** the library watches schema, queries and usage, and wherever something is not
  optimal suggests a fix with copy-paste-ready code.
- **Documentation for AI assistants** (`llms.txt`, `doc/ai/`, skills) stays in step with the API.

## 2.0.0-dev.5 – dev.7: secrets, several users, sending after sign-out (agreed 2026-12-07)

One feature per version, so each is tested alone. Design with the API and every decision:
`packages/fluent_sqflite_background/doc/secrets_design.md` (API agreed 2026-12-07).

### dev.5: secrets + groundwork for users and sending after sign-out

The background task needs the API token, but the app and a task reaching `flutter_secure_storage` at the same time lose
data. Decided: the store lives in `fluent_sqflite_background` (own folder, the package becomes a plugin), own minimal
native key store, pluggable `FluentKeyProvider` (wrap / unwrap), `pointycastle`, envelope encryption with one data key
per account, no recovery of a lost key, accounts and the sign-out epoch from the start, small failures never delete,
one key-store call per isolate and no timers in a task. Plan, each step starting with its tests:

- [x] Final review of the API: names agreed; `deleteDatabases` leaves secrets alone, `FluentSecrets.deleteStore()`
      removes the store, its key and its file; `rotateKey(to:)` moves the store to another provider.
- [x] Dart crypto (2026-12-07; `lib/src/secrets/`, tests in `test/secrets/`): key chain KEK → store key → account DEKs, HKDF subkeys, AES-GCM values with AAD, kind and format
      version, HMAC names, key ids per row; `FluentKeyProvider` (`memory()`, `fromKey()`), `FluentKeyException(missing:)`.
- [x] The store core (2026-12-07; `fluent_secret_store_core.dart`, the public API on it comes in its own step; cost guards
      with the tests step): `fluent_secrets.db` on `sqflite` directly (`user_version`), outside backups and outside `FluentDb`'s
      lifecycle; key making serialized by a lease row; accounts table (epoch,
      `state` with `retired` reserved, `db` empty until dev.6); memory cache checked by `data_version`.
- [x] States `ready` / `noKey` / `unavailable` / `keyLost` (2026-12-08; `test/secrets/secret_store_states_test.dart`):
      passing failures tried 3 more times (50 / 200 / 800 ms) and again on the next call, nothing deleted; the app
      replaces a lost key (old slot `lost_at`, rows kept for `keepLostFor`, then purged with `secretsLostPurged`; null:
      forever); a task waits for the app's key without asking the provider again; a store key replaced by another
      connection is noticed through `data_version`; a dropped table made again, a row that does not open skipped and
      kept (`secretsRepaired`). Issue kinds `secretsNoKey`, `secretsUnavailable`, `secretsKeyLost`, `secretsRepaired`,
      `secretsLostPurged`, `secretsTooLarge` in `FluentIssueKind`. Android finding: sqflite opens read-write files with
      the platform's default `DatabaseErrorHandler`, which deletes a corrupted file → handled in the API / native
      steps (see below).
- [x] A store file lost under us (2026-12-08): `open` checks the SQLite header and moves a damaged file aside
      (`fluent_secrets.db.corrupt-<time>`, `secretsRepaired`), also when SQLite reports it corrupt; on Android a new
      file while the Keystore holds a key of ours is reported (`secretsKeyLost`, "the store file was lost").
- [x] API (2026-12-08; `fluent_secrets.dart` + `fluent_secret_store.dart`, `test/secrets/fluent_secrets_api_test.dart`):
      `FluentSecrets` (open / close / account / main / accounts / state / states / rotateKey(to:) / reset /
      deleteStore + calls on main), `FluentSecretStore` (read*, write*, writeAll, update, delete, watch, refresh with a
      lease row, session, importOnce, signOut, remove), `FluentSecretSession`, `FluentSecretsConfig`,
      `FluentSecretEntry`, `FluentSecretsState`. App-only calls in a task: `ignoredCall`, nothing done.
- [x] Native `FluentKeyProvider.platform()` (2026-12-08): the package is a plugin (`FluentSecretsPlugin`); Android
      Keystore AES-GCM (a new alias per key, off the main thread, `noBackupFilesDir`), iOS Keychain
      (`AfterFirstUnlockThisDeviceOnly`; Application Support excluded from backups, `completeUntilFirstUserAuthentication`).
      Android compiles (`example`, debug APK); iOS not built here (needs a Mac).
- [x] Background (2026-12-08): `handleTasks` / `runTask(keyProvider:, secretsDirectory:)`, the store opened lazily and
      closed after the run; `FluentSendResult.fromStatus` in the main package. Dropped: a `schedule()` check (it cannot
      tell whether the app uses secrets; the task reports `secretsNoKey` itself).
- [x] Tests (2026-12-08): isolates (`secret_isolates_test.dart`: one fetch over four isolates, writes of several,
      sign-out during a refresh), cost guards (`secret_costs_test.dart`: ≤ 4 statements for a first read, 1 for a
      cached one, ≤ 5 for a session, ≤ 7 for a write; one provider call per isolate; no timers of ours in a task).
- [x] Audit round (2026-12-08; two audits + coverage audit, fixes in `secret_audit_fixes_test.dart`, mutation-found
      gaps in `secret_mutation_test.dart`, Kotlin JVM tests `android/src/test`): rotation safety, epochs and import
      marks (schema 2), provider mismatch, only `open()` makes a key, `close()` waits; see `doc/secrets_design.md`.
- [x] Android device checks (2026-12-08, emulator Android 17): `example/integration_test/secrets_test.dart` — a real
      background isolate reads the app's key and makes none, a task before `open`, a wiped key store, a lost file.
- [x] Android phone (2026-12-08, Samsung S22 Ultra, Android 16): the device tests (8/8); a real WorkManager run (the
      example's probe task) reads the app's token with the Keystore key in its own isolate; the same with the app's
      process killed and the screen locked (the system starts a new process for the job): `ready`, no key made; an
      update install keeps the token; an uninstall + install starts a clean store with a new key, no issue, no crash.
- [x] iOS: simulator (2026-12-08, iPhone 16e, iOS 27.2; report `packages/fluent_sqflite_background/doc/ios_mac_report.md`):
      the device tests (8/8), backup exclusion of the store directory, the Keychain item attributes (XCTest in the
      example's `RunnerTests`), uninstall + install (clean store, Keychain key kept, no crash), a background run in a
      headless engine (background fetch) reads the app's token and makes no key. The simulator refuses BGTask requests,
      so a BGTaskScheduler launch was not run. Not checkable without an iPhone, kept as known limits: a locked Keychain
      before the first unlock, file protection classes, a real BGTaskScheduler schedule / `_simulateLaunch`, a restore
      to another phone.
- [x] iOS build of the plugin (2026-12-08): Swift Package only, no podspec, no CocoaPods in the example; no warnings
      from `FluentSecretsPlugin.swift`; the privacy manifest is bundled.
- [ ] iOS on an iPhone: `_simulateLaunchForTaskWithIdentifier:@"fluent_sqflite.sync.periodic"` from Xcode (the
      example registers it), a run with the phone locked after the first unlock, a restore to another phone.
- [x] Docs (2026-12-08): `packages/fluent_sqflite_background/doc/secrets.md` (guide + dio / http recipes), package
      README, `doc/sync.md`, `doc/security.md`, sync skill, issue kinds and error codes, CHANGELOGs.
- [ ] workmanager_android still applies the Kotlin Gradle Plugin (Flutter warns it will stop building): follow its
      update.

### dev.6: several users over the whole library

Today the same model in two databases works only with `dbKey:` on every call (checked 2026-12-07):

- [x] Open and close one database at run time (A1, 2026-12-13): `FluentDbInternals.openDatabase(group)` /
      `closeDatabase(dbKey, drainTimeout:)` (internal until the accounts API), engine `attachDatabase` /
      `detachDatabase` (drain like `shutdown`, for one database), hooks `FluentLifecycleHooks.afterOpenDatabase` /
      `beforeCloseDatabase`; tests in `test/db/open_close_database_test.dart`. Left for later steps:
  - [x] Opening needs a completed `init`: init with only account groups starts with no database (A3).
  - [x] `openDatabase` from inside a task still fails with `deadlock`; `openAccount` opens from inside a task while no
        lifecycle call is queued (A3).
  - [x] The sync engine lets a closed database go (A9, `beforeCloseDatabase`).
        `FluentOutboxCore.accountsByDb` is set / removed by account databases on open / close (A3).
  - [x] Watches of account tables made by type or with `account:` are silent while their database is closed (A5).
        A watch on a provider object you hold (no `account:`) stays bound to that object: after its database closed
        it fails at its next refresh (only a row expiry triggers one), and a reopen has new provider objects.
- [x] Engine priority for the active account (A7, 2026-12-13): `FluentEngine.setBackground(db, background:)` /
      `isBackground`; tests in `test/engine/background_databases_test.dart`. The accounts step (A4) marks every
      account database except the active one on `signIn` / `switchTo` and again after a reopen (a close drops the mark).
- [x] Account groups (A3, 2026-12-13): `FluentGroup.account(name:, providers: [X.new])` (`FluentAccountGroup`, public;
      `FluentProviderFactory`), no file at init; `FluentDbInternals.openAccount(id, group:)` opens
      `<name>_<short hash>.db` on first use (created / migrated; fingerprint fast start when unchanged), fast path
      without the lifecycle queue when open; `closeAccount(id)`, `accountGroups`, `accountGroupOf(modelType: /
      providerType: / tableName:)` (O(1), template index), `accountOf(dbName)`. The id is stored in the file
      (`__fluent_account`); another account's file is refused and never recreated. A model type in a shared group and
      an account group (or two account groups) fails init; a shared group named `<accountGroup>_<12 hex>` is refused.
      restart reopens open accounts, close forgets the groups, deleteDatabases keeps them, planMigrations skips them.
      Tests: `test/accounts/account_groups_test.dart`. Left for later steps:
  - [x] Each open builds its providers, schema and relation graph again (P1/P4): measured in A6 on a Samsung S22
        (2026-12-14): a switch to a closed account takes 12 ms median (18 ms p90), under the 30 ms target. No cache.
  - [x] Docs for `FluentGroup.account` (guide, skill, doc examples): A14.
- [x] A current account: calls without `dbKey` (`model.save()`, `FluentDb.find<T>()`) go to the active account's
      database instead of `ambiguousProvider`.
- [x] The account on `FluentOutboxEntry`, batches, errors and pull requests (`account`, `null` until a database is an
      account database: `FluentOutboxCore.accountsByDb`, filled by the accounts step).
- [x] Sync per account (A9, 2026-12-13): `FluentSyncSetup.accountRoutes: (FluentAccount) => routes | null` (shared
      routes stay in `routes`; an account model there fails `autoSync`). Account databases join a running auto sync when
      they open and leave before they close (a close from inside a route callback does not wait for the run); the
      active account's routes run first; event groups never span two databases; `retry` / `discard` / `attempts` use
      the entry's own database; `FluentRouteStats.account`. Tests: `test/accounts/account_sync_test.dart`.
- [x] Sign-out drain (A10, 2026-12-13): `signOut()` (delete) deletes at once without unsent changes, else retires the
      account (push only; `FluentRoute(afterSignOut: FluentAfterSignOut.drop)` drops a route's changes), deletes it
      once drained (`FluentSyncSetup.onDrained(account, FluentDrainReport)`) or after
      `FluentAccountsConfig.drainFor` (7 days, `null` forever; `unsentChangesDiscarded` warning); signing in again
      takes it back; `FluentDb.removeAccount`; a worker's live claim keeps the files, deletions left by a crash or a
      worker finish at the next start; retired accounts reopen at start. Tests: `test/accounts/sign_out_drain_test.dart`.
  - [x] `signIn(id, fresh: true)` on a retired account (2026-12-15): the retired database is set aside under a drain
        key of its own (`FluentAccountIds.drainKey`, its own files, record and drain with the same deadline; the app's
        callbacks see the user id) and the account starts empty. Crash-safe (`splitting` record, finished at start);
        a worker's claim or a file that cannot move: `accountBusy`, nothing changes; `removeAccount` drops the copies.
        Tests: `test/accounts/sign_out_drain_test.dart` "fresh sign-in while retired", `account_worker_test.dart`.
  - [ ] `accountStatus(id)` counts only the current database of an id, not the copies of earlier sign-ins that still
        drain.
  - [ ] Calls with `account:` into a retired account still run (P10 `accountClosed` not used yet).
  - [x] Secrets of a deleted account are removed (A12: `FluentLifecycleHooks.accountDeleted`, hooked by `FluentSecrets.open`).
  - [x] A background worker syncs accounts and drains retired ones (A12); the start-up deletion of marked files checks
        a worker's claim (A12).
  - [ ] Only the app's sync engine ends a drain; an account with no routes in it drains until `drainFor`.
- [x] Open account databases (A6, 2026-12-14): `FluentAccountsConfig(maxOpen: 4, closeIdleAfter: 5 min)` (clamped to
      1..16 / at most 10 min with a `configFallback` warning; `null` or zero closes as soon as idle). An inactive account
      closes when idle for `closeIdleAfter`, or at once while more accounts are open than `maxOpen` or than the
      connection budget (32 with the reserve); the one used longest ago first. Never closed: the active account,
      retired or moving ones, and busy ones (calls queued or running, unsent outbox entries: looked at again a minute
      later, watches); over the limit with only busy ones an `accountsOverLimit` warning. Memory warnings close every
      idle inactive account. Read pools only for the active account and the shared zone, and only in the foreground:
      closed on a switch away and when the app goes to the background, opened in the background after a switch or a
      resume (reads use the main connection meanwhile). Inactive accounts run with a 256 KiB page cache. A call into a
      closing account waits and opens it again. `switchTo` of a known account stores the active id behind the switch
      (registry writes stay in call order). Samsung S22 (profile, 5 accounts, 400 KB each): switch to an open account
      0.13 ms median (target < 5), to a closed one 12 ms (target < 30), first read after it 2.9 ms, reader warm-up after
      a resume 4.7 ms, no file descriptor growth over 50 switches with idle closes, memory warnings and pause / resume
      (`example/integration_test/account_switch_probe_test.dart`). Tests: `test/accounts/account_pool_test.dart`. Left:
  - [ ] The tuner's memory lever restores the configured page cache on all databases it shrank, inactive accounts
        too (until their next switch).
  - [ ] `restart` still reopens every open account (P19); the pool closes the extra ones once idle.
  - [ ] `init` / `restart` open read pools without looking at the app state (a start in the background, e.g. a
        background fetch in the app's isolate); they close at the next lifecycle change.
  - [x] Android "could not change the database journal mode ... from 'wal' to 'TRUNCATE'" (2026-12-15, Samsung S22): seen once, only for `no_backup/fluent_secrets.db` (the platform's own secrets store, not a sqflite database of the library) when the worker ran in the app's still-living process and both opened it at once; never for the databases or read pools, and not after a killed process. Harmless: the store stays in WAL, no error, no data touched.
  - [x] Docs (guide, accounts page, skill, doc examples): A14 (`doc/accounts.md`, `fluent-sqflite-accounts`).
- [x] Account scenarios (A13, 2026-12-14): `test/accounts/account_scenarios_test.dart`: two accounts through a session
      (watch follows, keep and back, sign-out with data), five accounts with `maxOpen: 2` (own rows on every switch, at
      most two open once idle, files free after close), 60 switches overlapping calls (each call lands in the account
      active when it was made), an app isolate killed after the first of two files was deleted (the next start finishes
      it), app and worker isolates at once (the worker waits while the app syncs, sends once it stopped, the app sends
      nothing again and sees the worker's runs). The worker's runs are now read from every database (`backgroundRuns`,
      also when an account joins later). Device suite: `example/integration_test/core/accounts_test.dart` (generated);
      Samsung S22, Android 16: 253 passed, the 2 isolate tests skipped (FFI SQLite next to the platform's breaks POSIX
      locks in one process). Left:
  - [x] App + worker on a phone with the platform's sqflite (2026-12-15, Samsung S22 Ultra, Android 16; probe `packages/fluent_sqflite_background/example/lib/accounts_probe.dart`, see its header): two accounts + one retired with unsent rows, a real WorkManager job (a one-off task scheduled 45 s ahead, app put away), once in the app's still-living process and once after the app process was killed (`run-as kill -9`; the system starts a new process). The worker sent b (last active), c (retired), a, in that order, read every token, deleted no file; the app then saw the 3 worker runs, ended c's drain, deleted c's files and secrets, kept a and b (16 checks, 0 failures, both runs). `fvm flutter build apk --debug -t lib/accounts_probe.dart`.
- [x] Background worker and accounts (A12, 2026-12-14): `FluentDb.runSync` (and `FluentBackgroundSync.runTask`) with
      `accountRoutes` syncs the shared routes, then every known account from the registry, one at a time within the
      budget: the last active one, then retired ones (push only), then the others (most recently used first). Each
      account's existing files are opened (nothing created; in-memory groups left out), its routes join, one run, then
      it closes. Skipped: deleting accounts, retired ones whose drain ran out (the app deletes them), files without sync
      tables (the app never synced them; a debug log). The app's claim, no network or `ready` saying no ends the run.
      The worker deletes nothing: a drained account is deleted by the app (`onDrained` there). Reports are added up.
      Deleting an account runs `FluentLifecycleHooks.accountDeleted` (marked for deletion, and again when a crash left
      it); `FluentSecrets.open` hooks `FluentSecrets.account(id).remove()` there. The start-up finish of a marked deletion
      first reads the file's `__fluent_sync_owner`: a live worker claim keeps it for a later start. Tests:
      `test/accounts/account_worker_test.dart`, `packages/fluent_sqflite_background/test/secrets/account_secrets_test.dart`. Left:
  - [ ] The worker uses the default `drainFor` (7 days): `FluentSyncSetup` does not carry the app's `FluentAccountsConfig`.
  - [ ] `FluentDrainReport.sent` counts only what the app sent (a worker's sends of a retired account are not added).
  - [ ] Secrets of an account deleted at a start before `FluentSecrets.open` ran are removed only at a later deletion
        call (the hook is not there yet); a `FluentDb` account called `main` removes `FluentSecrets.main`.
  - [ ] A worker run in the app's own isolate (`runTask` from the app) closes the app's databases at its end (as before).
- [x] Account status (A11, 2026-12-14): `FluentDb.accountStatus(id)` → `FluentAccountStatus` (state, queued calls,
      pending / sending / failed / sent / dead, `unsent`, `isBusy`, `isDraining`, last send / pull / sync) counted in the
      account's open databases (a closed account is not opened: counts 0; 2 reads per synced table + 2 for the outbox);
      `FluentDb.accountStatusChanges` → `Map<String, FluentAccountStatus>` of every known account, made only while
      listened: counted again when a write ended on an account database (once it is idle: the engine's `onDatabaseIdle`
      now says whether a write ended since its last call, so the counts' own reads never trigger a count), on every
      account signal, after a database closed and after every app sync run; only dirty accounts are counted, one count
      at a time, emitted when a status changed. Tests: `test/accounts/account_status_test.dart`. Left:
  - [ ] A closed account with unsent changes (signed out with `keep`, or not opened since the start) shows 0: counting
        it needs an open (read-only) of its file.
  - [ ] `queued` includes the library's own bookkeeping (a sync run's report and purge), so `isBusy` can be true for a
        moment after a run.
  - [ ] A background worker's progress is not in the status (A12).
  - [x] Docs (guide, accounts page, skill, doc examples): A14 (`doc/accounts.md`, `fluent-sqflite-accounts`).
- [x] Watch and accounts (A5, 2026-12-14): a stream of a call by type (`watch`, `watchById`, `watchValue`,
      `watchSyncStatus`, `watchRemote`, the model and `FluentDb.of` mirrors) follows the active account: on a switch the
      old account's stream stops and the new account's result is emitted at once (an empty one too); a sign-out of the
      active account emits an empty list (`watchById`: `null`; decided 2026-12-14), then silent while nobody is signed
      in (`watchValue` / `watchSyncStatus` / `watchRemote` have no empty value: silent). With `account:` (also on provider calls) it is pinned: silent while that account's database is
      closed, a fresh result when it opens again, `accountRemoved` error + end when the account is deleted (sign-out with
      data, `removeAccount`, `moveAccount` from it). Internal signals `_accountSignals` (sync): active change, run-time
      open / close of an account database, `close`, `init`, deletion. Tests: `test/accounts/account_watch_test.dart`. Left:
  - [x] `watchValue`'s query closure resolves calls by type itself: pinned, it must pass `account:` too (documented in A14).
  - [x] Docs (guide, accounts page, skill, doc examples): A14 (`doc/accounts.md`, `fluent-sqflite-accounts`).
- [x] Moving a guest's data into an account (A15, 2026-12-14): `FluentDb.moveAccount(from:, to:, onConflict:)` →
      `FluentMoveReport`; `FluentMoveConflicts..on<T>((moved, kept) => row)`. Same row = same server key, else same
      primary key unless the key is `AUTOINCREMENT` (then a new key, references / link tables / event payloads follow);
      default keeps the target's row. Moved rows are unsent in the target, unsent event entries carried over (same
      `entry_key`), waiting deletions dropped. One transaction per account group in the target with a marker in
      `__fluent_sync_meta` (a retry after a crash changes nothing); the source is deleted after all groups committed;
      calls into the source fail with `accountBusy` while it moves; a failure lets it sync and take calls again.
      Tests: `test/accounts/move_account_test.dart`. Left:
  - [x] Several account groups (2026-12-15): every group is checked before the first write; a move interrupted after a
        group committed is stored in the registry (`__fluent_account_moves`), the source stays blocked (`accountBusy`,
        left out by workers) until the next `moveAccount` call of the same accounts or the next start finishes it (a
        move with `onConflict` rules waits for the app's call: `moveUnfinished` warning). Two SQLite files cannot
        commit together: this is the closest to atomic. Tests: `test/accounts/move_account_safety_test.dart`.
  - [x] The source is read in pages of 500 rows (keys of the whole table stay in memory for the references).
  - [x] A UNIQUE column other than the key / server key that clashes is settled like a conflict (`onConflict`, else the
        target's row is kept); a row matching two different target rows fails the move before anything is written
        (`uniqueViolation`).
  - [ ] A merge rule's result that breaks a UNIQUE index fails that group's transaction (the check cannot run the
        app's rules ahead).
  - [ ] Event entries of routes the target account does not have wait in its outbox (and count as unsent for its
        sign-out drain).
  - [ ] Merge rules are synchronous and get models without relations; references in a merged model that still hold
        the moved row's values follow the new keys, the others stay.
  - [ ] Composite keys and `oneOf` references are handled by the same code but have no dedicated test yet.
  - [x] Docs (guide, accounts page, skill, doc examples): A14 (`doc/accounts.md`, `fluent-sqflite-accounts`).
- [x] Background: setups built from `FluentSecrets.accounts()`, all accounts synced; the account's `db` in the store.
- [x] Tests with two account databases syncing at once; docs.

#### dev.6 follow-ups

- [ ] A test for `attach` / `detach` refused into a retired account (`accountClosed`).
- [ ] `accountRoutes == null`: retired accounts wait for `drainFor` (the app may send them itself); decide if this stays.
- [ ] A background worker's progress is not in `accountStatus`.

### dev.7: leftovers (sending after sign-out was done in dev.6, A10)

- 1.5 default dbKey: pick a fixed default file name (moved from dev.6 by the user, 2026-12-14).
- [ ] Mirror parity gaps (found 2026-12-13, listed in `test/docs/mirror_parity_test.dart`): `FluentDb.syncWithServer`
      lacks `cancel:`; `FluentDb.watch` / `watchById` / `watchSyncStatus` / `watchValue` lack `coalesce:`;
      `FluentDb.watchRemote` requires `fetch:` and has no `fetchPage:`; `item.findParents` / `item.refresh` lack
      `includeExpired:` / `policy:`, and so does `item.findRelated`.

## Next feature: sync engine 2 — outbox, auto sync, background workers

Agreed 2026-11-21. One engine for every server exchange; `syncWithServer` stays as its one-shot call. Plan only: each
phase starts with its regression tests, ends with the "Definition of done" of `ROADMAP.md` §4 and a fuzz / chaos run.

### Decisions

- **One mechanism, two kinds of route.** Every local change that must reach a server becomes an entry of the outbox
  (`__fluent_outbox`), written **in the same transaction** as the change. A route says how entries are sent:
  - `state` route (today's mirror): one pending entry per row (coalesced), payload = the row at send time, deletions
    as tombstone entries. `syncWithServer` / `FluentSyncJob` are this route plus the pull.
  - `event` route: one entry per matching change (`when: (old, now) => ...`), payload = snapshot at write time
    (order status changes, "completed" calls to another API).
  - "A local change not sent yet" (conflict rule of the pull) = a pending entry of a state route for that row: one
    definition instead of `sync_version` / `synced_version` arithmetic.
- **Why one engine:** the safety for two executors (app + worker: lease, idempotency key, per-row order, persisted
  retry schedule) and the observability (entries, stats, retention) are needed by both kinds; written twice they
  would drift. Pull, `since` / cursor, `serverKey`, conflict policies, `remoteDeletes`, `watchRemote` stay as they are.
- **`syncWithServer` stays** (same signature, same results) on top of the engine: a manual one-shot sync without
  `autoSync`. No rename, so no migration row for the call; behaviour changes get rows in `doc/ai/migrations.md`.
- **Delivery guarantee: at least once.** Every entry has an idempotency key (`entry.key`, stable across retries and
  isolates); exactly once needs the server to drop duplicates by that key (documented, shown in examples).
- **No plugin in the core.** Background workers: the core is safe to run in any isolate and has one entry point;
  `workmanager` integration is a separate package `fluent_sqflite_background` (Android WorkManager, iOS
  BGTaskScheduler), built after the core.
- **One declaration for app and worker.** A worker isolate has none of the app's objects, so sync is declared by a
  top-level function both call:

```dart
// sync_setup.dart — top-level, used by main() and by the worker
FluentSyncSetup syncSetup() => FluentSyncSetup(
  groups: [FluentGroup(dbKey: appDb, providerList: [ProjectProvider(), OrderProvider()])],
  routes: [
    FluentRoute.state<Project>(push: api.pushProjects, pull: api.pullProjects),            // mirror + pull
    FluentRoute.event<Order>('status', when: (old, now) => old?.status != now.status,
        send: FluentSend.one((e) => api.setStatus(e.model, key: e.key))),                  // one at a time
    FluentRoute.event<Order>('complete', when: (old, now) => now.isDone && !(old?.isDone ?? false),
        send: FluentSend.batch((b) => api.complete(b.models), max: 10), after: ['status']),
  ],
  reachability: FluentReachability.check(() => api.ping()),   // or .host('api.example.com') / .stream(...)
  ready: () => auth.isSignedIn,                               // nothing is sent while false
  keepSent: const Duration(days: 2),
);

await FluentDb.autoSync(syncSetup);                               // app: init + triggers
await FluentDb.runSync(syncSetup, budget: const Duration(seconds: 25)); // worker / CLI: init → sync → close
```

### Outbox entry (`__fluent_outbox`)

`id`, `key` (idempotency, UUID v4), `db`, `table`, `row_key` (stored key text), `route`, `kind` (`state` / `event` /
`delete`), `payload` (snapshot JSON for event routes, null for state), `status` (`pending` / `sending` / `sent` /
`failed` / `dead` / `discarded`), `attempts`, `created_at`, `first_attempt_at`, `last_attempt_at`, `next_attempt_at`,
`sent_at`, `last_error` (redacted text + code), `lease_owner`, `lease_until`. Indexes: (status, next_attempt_at),
(table, row_key, route, id). Waited time = `sent_at - created_at` (item 11). Payload never in logs.

### Sending rules

1. Entries of one row and route are sent in `id` order; a failed one holds the later ones of that row (other rows go
   on). `after: [...]` holds a route until the named routes have nothing pending for the same row.
2. Window per route (item 4): send when `maxItems` are waiting, or nothing new came for `quiet` (default 10 s), or
   the oldest waits `maxWait` (default 30 s); `syncNow()` and going to the background flush at once.
3. `FluentSend.one` (item 5): one call per entry, each result stored on its own. `FluentSend.batch(max:)`: the
   callback answers per entry (`sent`, `retryLater(after:)`, `rejected(reason)`); a thrown error retries the batch.
4. Errors: network / 5xx / 408 / 429 → `failed`, `next_attempt_at` = backoff (`fluentRetryDelay`, `Retry-After`
   wins); 401 / 403 → the route pauses (`needsAttention`, issue with hint) until `syncNow()` or `ready` changes; other
   4xx / `rejected` → `dead` after `maxAttempts` (default 1 for rejections, 10 for failures). Never an endless loop.
5. Lease: an entry is taken (`sending`, owner, `lease_until` = now + lease) in a write transaction before its call;
   another isolate skips leased entries; an expired lease (process killed) returns it to `pending` with the same key.
6. Retry schedule, window and leases live in the table, not in timers: a restart or a worker continues where the
   last run stopped.

### Auto sync (app)

- Push triggers: committed local write (window above), back online, `resumed`, `syncNow()`.
- Pull triggers (`pullEvery: null` by default): start, `resumed` (not more often than `pullMinInterval`, 1 min), back
  online, `syncNow()`; `pullEvery` adds a timer.
- Reachability: `host(name, port: 443)` (TCP connect, no data), `check(fn)`, `stream(Stream<bool>)`; none given →
  sync on triggers and treat network errors as offline. Probe only with work waiting and in the foreground; offline
  waits 5 s → 5 min with jitter; `stableFor` 2 s against flapping. One run at a time; a trigger during a run = one
  more run after it.
- Lifecycle: `close` / `restart` / `deleteDatabases` stop it (a started call is awaited, its lease released);
  `clear` of a table drops its entries; a second `autoSync` replaces the first (`configFallback`).

### Background workers (core, item 2 of the questions)

- `runSync(setup, budget:)`: init with `FluentConfig.background()` (no tuner, no analyzer hints, stats in memory,
  no maintenance timers), push + pull in route order, stops starting calls when the budget ends, closes.
- Two isolates on one file: WAL, `busy_timeout`, `SQLITE_BUSY` → transient `databaseBusy` with retry; schema sync
  under `BEGIN IMMEDIATE`, fingerprint checked again after the lock (two starts never migrate twice).
- Change events do not cross isolates: on `resumed` the app compares `PRAGMA data_version` and publishes change
  events for synced tables, so screens show what the worker sent / pulled.
- Tests: two real isolates on one FFI file (app writes while a worker syncs; kill the worker mid-call; both start at
  once on an old schema).

### Who syncs: app or worker (agreed 2026-11-21)

- **Executor lease, not a flag.** One row in `__fluent_sync_owner`: `owner` (isolate id), `kind` (app / worker),
  `alive_until`. Taken in a `BEGIN IMMEDIATE` transaction, renewed by one single-row `UPDATE` (no other work in that
  statement). Defaults: renewed every 2 min, lease 5 min (`FluentSyncSetup.leaseRenewEvery` / `leaseFor`, any value
  the app wants; `leaseFor` at least 2 x `leaseRenewEvery`, else `configFallback`). Written **only while `autoSync`
  runs in the foreground**: without `autoSync` nothing of this is written. A killed app never has to clear it: the
  lease simply expires (a worker waits at most `leaseFor` after a kill: fine, Android's minimum period is 15 min).
  A worker that finds a live app lease does nothing (and writes nothing, see the report below).
- **Handover:** an app starting while a worker holds the lease writes `wanted`; the worker starts no new call,
  finishes the running one, releases; the app takes over (and waits at most the worker's budget). The per-entry
  leases stay as the second line of defense.
- Clock jumps: a lease is never longer than its length from now (a lease set in the future after the clock went back
  is shortened); tests move `db.clock` both ways.
- **Concurrent writes from both isolates:** WAL (readers never block writers or each other), `busy_timeout` (a write
  waits for the other's short transaction instead of failing), worker transactions kept short (one batch each), no
  long transaction in worker code. SQLite allows one writer at a time: writes queue for milliseconds, never fail.
- **Worker never deletes:** in `runSync` hard deletes, trash purge, retention, orphan clean-up, `cleanupOrphans` and
  archive purges are off; remote deletions received by a worker's pull are stored as pending and applied by the app
  on its next run. Test: a worker run leaves every row count >= before.
- **Report of background work:** only runs that did something (sent, failed, dead or pulled > 0, or an error) are
  rows of `__fluent_sync_runs`; an empty or skipped run writes nothing. One row per run (counters, not one row per
  entry). `FluentDb.backgroundRuns()` returns them at app start, `autoSync` publishes them once on its status stream.
  Retention `keepRuns`: `FluentRunRetention.untilSeen` (default: read by one app start, deleted at the next start),
  or `FluentRunRetention.duration(d)`; always capped at 100 rows (oldest first); removed by the existing maintenance
  purge, never by a worker.

### `fluent_sqflite_background` (separate package, after the core)

`FluentBackgroundSync.register(syncSetup, every: 15 min, requiresNetwork: true)` + the `callbackDispatcher`
boilerplate; Android periodic minimum 15 min, iOS `BGAppRefreshTask` (~30 s, the system decides when): budgets per
platform, setup steps (manifest, `Info.plist`, `AppDelegate`) in its README; example app.

### Observability (items 7–11)

- `syncNow({routes})` → `FluentSyncRun` (per route: sent, failed, dead, pulled); `retry(entry)`, `retryFailed()`,
  `discard(entry)`.
- `entries({route, table, status, since, limit})` / `watchEntries(...)` → `FluentOutboxEntry` (all columns above,
  `waited`, `model` for event routes).
- `stats({route})` → `FluentSyncStats`: created, sent, pending, failed, dead, attempts, last sent, next attempt,
  average / max waited, last pull; per route.
- `status` stream → `FluentAutoSyncStatus` (online, running, pending, needsAttention, last error); `FluentSyncState`
  gets no new value (exhaustive switches in apps).
- Retention (item 9): `keepSent` (default 7 days), `keepDead` (default 30 days), purged by the maintenance timer.

### Migration of existing data

At start, rows with `sync_version > synced_version` become pending state entries and `__fluent_tombstones` become
delete entries, once (`storedFormatAdopted`); 1.x tables (`pushOnlyUnsynced` era) included. `sync_version` columns
are kept until a later major version (the pull of older apps still reads them). Upgrade fixtures: dev.3 database with
pending changes and tombstones → nothing lost, nothing sent twice.

### Phases

1. [x] **Bookkeeping foundation** (refined 2026-11-21: state routes keep the proven `sync_version` tracking; no
       outbox row per local write): `sync_changed_at` set in the statement that raises `sync_version`,
       `__fluent_outbox` records written by the push (attempt / sent / failed / pending after cancel, waited time),
       dropped by `clearTable` / `FluentDb.clear`; every sync test unchanged and green
       (`test/provider/sync/sync_bookkeeping_test.dart`). Event routes write real entries in phase 3.
2. [x] **Executors:** claim to sync (`__fluent_sync_owner`), entry leases, idempotency keys (entries; deterministic for
       state rows), per-row order, `after`, backoff in the table, error classes (network / auth / client).
3. [x] **Routes:** `event` routes (`when`, snapshot payload, `coalesce`, captured in the write transaction by
       `_writeRows` / `_setRows` / soft delete / restore / hard delete), `FluentSend.one` / `batch`, windows, `ready`.
4. [x] **Auto sync:** `FluentSyncSetup`, `FluentDb.autoSync`, triggers (writes, lifecycle, reachability, `pullEvery`,
       `syncNow`), stop on close / restart / deleteDatabases (`FluentLifecycleHooks.beforeClose`).
5. [x] **Observability:** `entries`, `watchEntries`, `stats`, `status`, run reports, retention, `retry` / `discard`.
6. [x] **Workers:** `FluentDb.runSync` (`FluentLifecycleHooks.noDeletes`: no start-up clean-up / purges / timers;
       deferred server deletions), exclusive schema transaction re-checked under the lock, journal mode retried when
       another connection opens the file, cross-isolate refresh on resume (`data_version`); real two-isolate tests
       (`test/provider/sync/sync_worker_test.dart`). Instead of a `FluentConfig.background()` preset the worker flag
       turns everything that deletes off.
7. [ ] **`fluent_sqflite_background`** package: done (`packages/fluent_sqflite_background`, workmanager 0.10,
       `FluentBackgroundBudget`, `handleTasks` / `runTask`, tests). Left: example app and the device check on Android and
       iOS (real WorkManager / BGTaskScheduler runs, the iOS setup steps). Also check on Android that a background engine
       stopped in the middle of a transaction (WorkManager timeout) releases the SQLite lock: an isolate killed inside
       a transaction keeps a sqflite_ffi lock for good (tests); the app would then get `databaseBusy` until it restarts.
8. [ ] **Docs and tools:** `doc/sync.md` rewritten (mirror, events, auto, background), sync skill, `llms.txt`,
       `doc_examples_test`, issue kinds / error codes, `fluent_sqflite_test` helpers (`FakeServer`,
       `FakeReachability`, `runWorker`), migration rows; outbox fuzz (random writes / routes / server answers /
       crashes against a reference model) and chaos with two isolates.

**Open:** default `keepSent` (7 days proposed); whether `FluentRoute.state` may also have `when` (partial mirror);
how much of `FluentSyncJob` survives as a name (it may become `FluentRoute.state`).

## Before 2.0

- [ ] CI: analyze + tests + coverage.
- [ ] CI: the normal suite + a scheduled `FLUENT_FUZZ=500` run of the `*_fuzz_test.dart` files and `chaos_test.dart`.
- [ ] Guide (`doc/*.md`, written 2026-10-26): review it together and extend with screenshots / diagrams if needed.
- [ ] API reference (`dart doc`) and architecture notes.
- [ ] Before publishing: both packages depend on `fluent_sqflite` by path and say `publish_to: none`; switch to
      `fluent_sqflite: 2.0.0` (test package: the exact version, it uses internals) and publish after the library.
- [ ] Release: versions `2.0.0-dev.N` → `2.0.0` (library + both packages), the CHANGELOG heading "2.0.0-dev.N" (merged) →
      "2.0.0" with a short summary on top.
- [x] `example/` app to exercise the library on devices (in the repository since 2.0.0-dev.5; device suite via
      `tool/device_suite.py`).

## Device checks

- [ ] Run `FluentBenchmark.run()` / `runScenarios` on a real Android and iOS device; tune the defaults
      (`readConnections`, slicing and isolate thresholds). Android done (2026-12-08, S22 Ultra, profile:
      `example/integration_test/benchmark_test.dart`, results in `doc/device_report_android.md`); iOS left.
- [ ] Measure on a real device whether the analyzer thresholds give false positives.
- [ ] Android: a UI-stall benchmark of the sync engine on a big queue (`runSync` / `autoSync`, 10 000+ entries): the
      chaos stress run reported thousands of skipped frames per step (`doc/device_performance_android.md`, finding 2).
- [ ] `sync_engine_mutation_test.dart` "a failed call that asked to wait is tried again ... when the time has come" failed once
      under the full host suite's load (3 s `eventually`), passes alone: make it independent of wall-clock load.
- [x] Android: read large results without one huge platform message: cursor pages (`fluent_paged_reads.dart`).
- [ ] Measure the tuner levers on real devices (gain of auto indexes, memory restore, refresh-rate budget).
- [x] FTS4 path (2026-12-08): the library's suite on an Android phone (`tool/device_suite.py`); full-text works on
      FTS4 (no FTS5 on Android).
- [ ] The library's suite on a device: the Android findings are fixed (damaged files: header check before open; rows
      over 2 MB: `rowTooBig` / `largeValue`; missing columns read as text: `_checkNames`, on the Mac); run it again on
      Android and iOS.

## Features (later releases)

- [ ] Search follow-ups: `search(columns:)`, highlight / snippets, per-column weights, read-only groups (FTS state is
      only set by schema sync; they search with `LIKE`).
- [ ] Backup / restore (`VACUUM INTO`).
- [ ] Encryption (SQLCipher) — decided: an add-on package `fluent_sqflite_cipher` (sqflite cannot encrypt, SQLCipher is
      another native plugin adding a few MB, so it must not be forced on everyone). The core gets a pluggable database
      factory; usage is one parameter `FluentGroup(encryption: FluentEncryption(password))`; without the add-on →
      warning + hint "add fluent_sqflite_cipher". The add-on also migrates an existing plain database to encrypted.
- [ ] Code generation — decided: optional only. A separate dev package `fluent_sqflite_generator` (`@FluentModel()` +
      build_runner → buildJson / fromCacheJson / provider boilerplate, also the boilerplate of found relations). The
      core stays plain Dart, manual models stay the first-class way. Build it once the API is stable.
- [ ] Flutter DevTools extension — decided: a "fluent_sqflite" tab shipped in the package (`extension/devtools/`,
      `devtools_extensions`). The app registers service extensions in debug / profile only (nothing in release); the tab
      shows tables + schema, engine queue / `engineStats()`, cost model (slowest queries), all current hints with
      copy-paste code, and read-only queries. No setup for users (DevTools asks once to enable it).
- [ ] Tuner: read pool resizing at run time (today: decided at start from the cores).
- [ ] Tuner, not done on purpose: settings that only apply to a new database file (`auto_vacuum`, page size) or are
      stored for the next start — risky; revisit with device data. Battery / thermal hook (`FluentDb.reportDeviceState`).
- [ ] Migration check script for Mac and Windows: run by hand or in CI, it checks the migrations when a project moves to a
      new version of the library (schema changes, `FluentDbMigration` hashes and bodies) and reports what needs attention.
- [ ] `findOne(where)`: returns the first row matching a filter as `T?` (no `limit: 1` + `.first` by hand). Not `where` on
      `findById`, which stays a key lookup. Decide what it does with several matches (first by `orderBy`, or an error).
- [ ] Composite filters `FluentFilter.allOf([...])` (AND) and `FluentFilter.anyOf([...])` (OR), next to the existing
      `and` / `or`. Empty list: `allOf([])` always true, `anyOf([])` always false.
- [ ] Pre-launch check script: one command that checks that everything is right before the app starts. It runs all
      checks at once, prints every warning together, and for each one says how to fix it (idea only, not built yet).
- [ ] A query counter for users (N+1 guards) in `fluent_sqflite_test`, through an own hook instead of
      `sqflite_common/src`
