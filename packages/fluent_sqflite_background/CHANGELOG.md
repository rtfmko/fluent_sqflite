## 2.0.0-dev.8.2

* Version aligned with `fluent_sqflite` 2.0.0-dev.8.2.
* Android: the secrets store opens through the library's own connection path as every other database (the file check
  before a writable open, WAL kept through it). Test: `test/secrets/secret_open_options_test.dart`.

## 2.0.0-dev.6

* Accounts (fluent_sqflite 2.0.0-dev.6): `runTask` / `handleTasks` sync every known account one after another
  (`FluentSyncSetup.accountRoutes`), and deleting an account's data removes its `FluentSecrets.account(id)` (once
  `FluentSecrets.open()` ran in the app; an account deleted before that loses them at the next `open`). An account with
  the id `main` never removes `FluentSecrets.main`. Tests: `test/secrets/account_secrets_test.dart`.

## 2.0.0-dev.5.2

* `runTask` (and so the WorkManager task) fails only for errors a later try may fix
  (`FluentSyncRunReport.retryLater`); 401 / 403 and refused data no longer make Android retry with backoff for
  nothing. Test: `test/fluent_background_sync_test.dart`.

Fixes from the code review of dev.5, each with tests (`test/secrets/secret_review_fixes_test.dart`):

* Secrets: calls made at once while the key provider failed could make more than one store key; key making,
  unwrapping and rotations now run one at a time per connection (one provider call for all waiting calls).
* Secrets: a rotation whose new wrap could not be stored retried on every call; it now tries on the next call, then at
  most every 30 s, and gives up when another connection holds the key lease.
* Secrets: fewer statements. One `PRAGMA data_version` per public call (was one per step), the first read after
  `open` does not read the key again, account keys stay cached while other connections write, a waiting `refresh`
  only reads (it wrote the lease row on every turn), a given-back lease is taken again with one statement, and the
  file uses `synchronous = NORMAL` (WAL).
* Secrets: the value cache holds at most 256 values per account and the account-name hashes at most 64.
* Secrets: `watch` stops polling while the app is in the background and catches up when it is back (also after a
  background run in the app isolate).
* Secrets: the error of a value that cannot be written as JSON no longer contains the secret's name; a damaged file
  is moved aside under the library clock.
* Android: every channel call gets an answer even when the native side fails unexpectedly; the Keystore is loaded
  once per engine.
* Checked on an Android phone (Samsung S22 Ultra, Android 16): `integration_test/secrets_test.dart` 8/8,
  `integration_test/sync_chain_test.dart` 5/5.
* Docs: a store that stays `unavailable` (a key store broken for good) can start over with `FluentSecrets.reset()`.

## 2.0.0-dev.5.1

* Example: `integration_test/sync_chain_test.dart` checks the whole sync chain on a device (a mirrored table, order
  status events with Idempotency-Key, retries, a token change, a real WorkManager run) against
  `tool/sync_server.dart`, a small local server (`adb reverse tcp:8787 tcp:8787`). 5/5 pass on an Android phone.

## 2.0.0-dev.5 (pre-release for testing)

### Fixes (iOS checks on a Mac, 2026-12-08)

* iOS: a periodic background sync (`schedule`) did nothing. workmanager_apple 0.9 hands a BGAppRefresh run to the
  dispatcher under its BGTask identifier (`fluent_sqflite.sync.periodic`), which `handleTasks` passed to
  `otherTasks` instead of syncing. Both names now sync.

### Secrets store

An encrypted store for tokens and keys, shared by the app and its background tasks (same key, same file). Guide:
`doc/secrets.md` (with recipes for dio and http); design: `doc/secrets_design.md`.

* `FluentSecrets`: `open`, `close`, `account(id)` / `main`, `accounts`, `state`, `states`, `rotateKey(to:)`, `reset`,
  `deleteStore`, and the calls of `main`. `FluentSecretStore`: `read` / `readJson` / `readModel` / `readBytes` /
  `readEntry` / `readAll` / `names` / `contains`, `write` / `writeModel` / `writeBytes` / `writeAll` / `delete` (with
  `expiresAt`), `update` in one transaction, `watch`, `refresh` (one fetch over all isolates and processes),
  `session`, `importOnce` (move from flutter_secure_storage / shared_preferences once), `signOut`, `remove`.
  `FluentSecretSession`, `FluentSecretsConfig` (`keepLostFor`, `maxValueBytes`, `watchInterval`), `FluentSecretEntry`,
  `FluentSecretsState` (`ready`, `noKey`, `unavailable`, `keyLost`).
* Keys: `FluentKeyProvider.platform()` (Android Keystore, iOS Keychain), `fromKey()` (your own key store),
  `memory()` (tests), `randomKey()`; custom providers may implement `replaceKey` / `forgetExcept`.
  `FluentKeyException.missing` tells a key that is gone from a passing failure.
* Crypto: AES-256-GCM with AAD, HKDF and HMAC-SHA256 (`pointycastle`, a new dependency); key chain provider key →
  store key → one key per account; names and account ids are never stored in clear. The file (`fluent_secrets.db`,
  on `sqflite`, a new direct dependency) lives outside backups.
* Only the app makes a key (in `open()`); a background task reads with it and never makes, replaces or deletes one.
  A lost key (a reinstall, a cleared key store) is reported (`keyLost`) and the app goes on with a new one; the old
  rows are kept for `keepLostFor` and then purged. A key store that cannot be reached now (a locked phone) is
  `unavailable` and tried again; nothing is ever deleted for it. A damaged file is moved aside.
* A sign-out, `remove`, `reset` or a replaced lost key can never be undone by a refresh, session or import that started
  before it. `reset()` and `deleteStore()` wait for the calls running on the store. `rotateKey()` never leaves the
  store without a key.
* Cost guards: at most 4 statements for a first read, 1 for a cached one, one key-store call per isolate, no timers in
  a background task.

### Background

* `handleTasks` / `runTask(keyProvider:, secretsDirectory:)`: secrets in the task, opened when first read and closed
  after the run; runs that overlap in one isolate keep the app's settings safe.

### Platforms

* The package is a Flutter plugin now. Android: minSdk 24, keys in the Keystore (a new alias per key), the file in
  `noBackupFilesDir`. iOS 15: the key in the Keychain (`AfterFirstUnlockThisDeviceOnly`), the file in Application
  Support excluded from backups; a Swift Package only (no podspec: Swift Package Manager must be on).
* Checked on an Android phone (Android 16): a real WorkManager run reads the app's key, also with the app's process
  killed and the screen locked; an update keeps the store; a reinstall starts a clean one. iOS is checked on a
  simulator only.
* `example/`: an app with a background probe task and integration tests for devices.

## 2.0.0-dev.4 (pre-release for testing)

* First version: `FluentBackgroundSync.initialize`, `schedule`, `syncWhenOnline`, `cancel`, `handleTasks`, `runTask`
  on top of `workmanager` 0.10; `FluentBackgroundBudget` per platform (iOS 25 s, Android 9 min by default).
* `unmeteredOnly` on `schedule` / `syncWhenOnline` (Wi-Fi / unmetered networks, Android).
