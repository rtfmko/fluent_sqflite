# Secrets for the app and the background (design, 2.0.0-dev.5)

Status: **built (2026-12-08)**; the user guide is [secrets.md](secrets.md). What the build changed from this draft is
listed in [Built](#built-2026-12-08-what-changed-from-the-draft); device checks are still open (TODO.md).

Versions:

* **dev.5** — the secrets store, with accounts and the sign-out hand-over already in its format and API.
* **dev.6** — several users over the whole library (a database per account, opened and closed at run time).
* **dev.7** — sending after sign-out (a signed-out account's database keeps sending its outbox).

dev.5 builds nothing of dev.6 / dev.7 in the main library, but its format and API must not need a change for them
(see [Groundwork](#groundwork-for-dev6-and-dev7)).

## The problem

A background task runs in its own isolate (Android: a second Flutter engine in the same process; iOS: the same
process) and needs what the app keeps secret: tokens, sometimes the server URL. Apps keep them in
`flutter_secure_storage`, and the app and a task reaching it at the same time lose data: per-instance state, no locks,
`apply()` writes, and `resetOnError` (default `true`) **deletes** the data on a failed decrypt. Plugin updates moved
data between cipher schemes and wiped it in some cases (issues #1166, #1225, #1259).

## Decisions

* The store lives in `fluent_sqflite_background` (`lib/src/secrets/`, `android/`, `ios/`); the package becomes a
  plugin, the main package gets no native code. It can move to its own package later without API changes.
* Own minimal native code (Android Keystore, iOS Keychain), a pluggable key provider, no dependency on
  `flutter_secure_storage`. No encryption of whole databases (SQLCipher dropped).
* Crypto in Dart with **`pointycastle`**: AES-256-GCM, HMAC-SHA256, HKDF; `Random.secure()` for keys and nonces.
* **Secrets are what a server can give again** (tokens, refresh tokens, URLs). Losing them means signing in again;
  the app's data is in its own databases, not encrypted, and never touched by the secrets store.
* **No recovery** of a lost key: no password copy, no cloud copy, no server copy. Each would be a second way to the
  key; for tokens a new sign-in is cheaper than that risk. An app that wants one writes its own key provider.
* **Accounts from the start**: every value belongs to an account; stores are objects (`FluentSecrets.account(id)`),
  the static calls use the main account.
* **Read once per run**: a sync run reads its account's secrets once (`session()`); a sign-out during the run lets it
  finish what it started, the next run finds no token.
* **A sign-out is never undone by a background task** (epoch, below).
* **Small failures never delete anything**: retried, repaired or reported (project rules); a lost key keeps the old
  rows for `keepLostFor` (30 days; `null` keeps them until the app clears them).
* **Fast and cheap in the background**: one key-store call per isolate, no timers in a task, guard tests for it.

## How it works

### Keys (envelope encryption)

```
key provider (KEK, may be non-exportable)
  └─ wraps → store key (32 random bytes, one per store)            the only provider call: once per isolate
                ├─ HKDF → account-id key (HMAC: finds an account's row before its DEK is known)
                └─ wraps (AES-GCM, in Dart) → account data key (DEK, one per account)
                                                └─ HKDF → value key (AES-256-GCM) + name key (HMAC-SHA256)
```

* The provider never hands out its key: it **wraps and unwraps** the store key. That fits keys that cannot leave the
  hardware (Android Keystore, Secure Enclave) and Windows DPAPI; a provider that has a plain key uses
  `FluentKeyProvider.fromKey(...)` (the adapter wraps with AES-GCM).
* **One DEK per account**: removing an account forgets its DEK, so its values are unreadable at once, also copies left
  in the WAL or free pages (crypto-erase).
* A wrong key is seen by the GCM tag of the unwrap; no separate check value is needed.
* `rotateKey()` re-wraps the store key under a new KEK, `rotateKey(to:)` under another provider: one row, the accounts
  and values stay as they are.
* Every value records the id of the DEK that encrypted it, every wrapped key the id of the key that wrapped it. After a
  lost key the app makes a new store key (and new account rows, since account ids are found through it) and writes
  work at once; the old rows read as `null` and come back if the old key does (a provider that failed for a while).
* **Making a key is serialized** across isolates and processes by a lease row in the store (the same mechanism as
  `refresh`): the winner makes the KEK and the store key, the others wait and read them. `unwrap` may run in several
  isolates at once (each does it once). This also protects a `fromKey` provider on `flutter_secure_storage`, whose
  concurrent writes lose data.
* The plaintext of a value starts with its kind (string, JSON, bytes); `read` gives strings and JSON values as text,
  `readJson` decodes, `readBytes` gives bytes. `expiresAt` is compared with `FluentClock` (tests move it); an expired
  value reads as `null`.
* Value format: `version (1 byte) | key id | nonce (12) | ciphertext | tag (16)`. The version lets the algorithm
  change later. AAD = account hash + name hash + key id + version, so a value cannot be moved to another name or
  account unnoticed.
* Names and account ids are stored as HMACs; the list of accounts and of names is kept encrypted.
* Android (`platform()`): the KEK is a Keystore AES-GCM key and the store key is wrapped natively. iOS: the KEK is a
  Keychain item and the wrap is done in Dart (the Keychain item is as protected as a Keystore key there).
* Android: each KEK gets its own Keystore alias (`fluent_secrets_<id>`), never reused: `generateKey` on an existing
  alias replaces it silently, and two processes making a key at once would break each other's wraps. Which key wins
  is decided by the database transaction that stores the slot.

### Where the file lives

`fluent_secrets.db`, outside every backup: Android `noBackupFilesDir`, iOS `isExcludedFromBackup`. A restored phone
then starts with an empty store (`noKey`, a normal first start), never with data whose key stayed on the old phone.
The store uses `sqflite` directly (three tables, versioned with `PRAGMA user_version`), not the `FluentDb` registry:
that is what gives it its own lifecycle and keeps it out of the app's groups, telemetry and `workerMode`. Errors and
issues still go through `FluentLog`; tests open it through the same `databaseFactory` (FFI). The path comes from the
native side (Android `noBackupFilesDir`, iOS Application Support with `isExcludedFromBackup`); with a custom provider
on desktop, `open(directory: ...)`.
Its own lifecycle: `FluentDb.close()` / `restart` / `deleteDatabases`, `workerMode` and the app's `FluentConfig` do not
act on it (only `FluentSecrets.reset()` / `deleteStore()` remove secrets); telemetry, hints and stats are off for it; it is not listed among the app's databases.

On Android a corrupted SQLite file is deleted by the platform's default `DatabaseErrorHandler`. Checked (sqflite_android
2.4.6): sqflite sets a handler that keeps the file only for read-only opens; a read-write open uses the default one,
which deletes the file. So a store must never pass a lost file as a first start: `open` checks the SQLite header
before opening (a broken file is moved aside as `fluent_secrets.db.corrupt-<time>` with an error issue), and the
platform provider remembers that it made a key, so a key without a store is reported as lost.

### States

| State | Meaning | Reads | Writes |
|---|---|---|---|
| `ready` | the key works | values | yes |
| `noKey` | the app never opened the store (seen by a background task) | `null` | refused in a task (it never makes a key) |
| `unavailable` | the provider failed for a while (locked phone before the first unlock, Keystore busy) | `null` | refused, retried on the next call |
| `keyLost` | the provider gave no key or another key while data exists | `null` for old rows | the app makes a new DEK and goes on; a task does not |

Every state but `ready` publishes an issue once (see [Errors](#errors-and-issues)).

### Sign-out and the epoch

Each account has an **epoch**. `signOut()` deletes the account's values and raises the epoch in one transaction. A
session (`session()`), `update` and `refresh` remember the epoch they started with; their writes are dropped when it
changed. A background task that refreshes the token while the user signs out therefore never brings the session back:
the server's new tokens are thrown away (the app revokes the old ones on its server).

### Refresh over all isolates

`refresh(name, stale:, fetch:)`: at most one refresh per account and name at a time.

* The lock is a lease row in the database (works across isolates and processes; an expired lease is taken over, so a
  task the OS killed blocks nobody).
* A waiter in the same isolate waits for the running refresh's future (no polling); another isolate or process looks
  at the lease again after growing pauses (20 ms up to 500 ms).
* A call whose `stale` value was already replaced gets the new value without fetching.
* After a sign-out (epoch changed) `refresh` returns `null`.

### Failures

| Kind | Examples | What happens |
|---|---|---|
| Passing | provider busy, iOS before the first unlock, `database is locked` | tried again inside the call (3 tries, 50 / 200 / 800 ms, within the task budget), then `unavailable` + a warning; the next call tries again. Nothing is deleted. |
| Repairable | an index or table missing, one row that does not decrypt | recreated / skipped, `autoFix` issue; everything else works |
| Final | the provider has no key or another key while data exists | `keyLost`, error issue; the app makes a new DEK; old rows kept for `keepLostFor` |

A provider tells passing from final with `FluentKeyException(missing: true)`; any other error counts as passing (the
safe side: nothing is treated as lost by mistake).

### Cost in the background

| Step | How often | Cost |
|---|---|---|
| open `fluent_secrets.db` | first use of a secret in the isolate | one file + one platform call for its path; `PRAGMA user_version` (one query) |
| provider `unwrap` of the store key (Keystore / Keychain) | **once per isolate** | 5–100 ms, the only expensive step |
| account DEK | once per isolate and account key (kept while other connections write) | one query + AES in memory |
| read | per call | memory cache (at most 256 values per account) checked with one `PRAGMA data_version` per public call; on a miss one `SELECT` + AES-GCM of a few KB |
| write | per call | one transaction (WAL, `synchronous = NORMAL`) |

Rules: nothing is opened, unwrapped or loaded before a secret is needed; no timers, polling or loops in a background
task (`watch` polls `data_version` only while it has listeners and the app is in front); waiting for a refresh is an
event, not a busy wait; a value is at most `maxValueBytes` (64 KB, larger → refused with an issue). Guard tests count
SQL statements per read / write, provider calls per isolate (exactly one) and timers in a task (none); the benchmark
package gets secrets numbers.

## API (draft)

```dart
/// The secrets of the app, shared with its background tasks.
abstract final class FluentSecrets {
  /// Opens the store. The app makes the key on the first start; a background task never makes one.
  /// Calls before `open` open it lazily with the default provider and config.
  static Future<FluentSecretsState> open({FluentKeyProvider? keyProvider, FluentSecretsConfig config = const FluentSecretsConfig()});

  /// The store of one account (any string id: a user id, an email hash, ...). Made on its first write.
  static FluentSecretStore account(String id);

  /// The account the static calls below use (`account('main')`).
  static FluentSecretStore get main;

  /// The accounts that have a store.
  static Future<List<String>> accounts();

  static Future<FluentSecretsState> state();
  static Stream<FluentSecretsState> get states;   // UI: keyLost → sign-in screen

  /// A new provider key; the store key is re-wrapped, the values stay. With [to], the store moves to another
  /// provider (e.g. from `platform()` to your own `fromKey`) without losing anything; later `open` calls pass [to].
  /// The app only.
  static Future<void> rotateKey({FluentKeyProvider? to});

  /// Forgets every key and value: a new key, an empty store that goes on working. The app only.
  static Future<void> reset();

  /// Deletes the whole store: the provider's key, every account, the file (with its WAL / journal). Nothing is
  /// left on the device; the next call opens a new store (the app makes a new key, a task finds `noKey`).
  /// For "delete my data" / uninstall-like flows. The app only. `FluentDb.deleteDatabases()` never deletes the store.
  static Future<void> deleteStore();

  // The calls of FluentSecretStore for `main`: read, write, writeAll, update, delete, watch, refresh, session, signOut, ...
}

/// The secrets of one account.
final class FluentSecretStore {
  String get account;

  Future<String?> read(String name);
  Future<T?> readJson<T>(String name);                       // Map / List / num / bool, as written
  Future<T?> readModel<T>(String name, T Function(Map<String, dynamic> json) fromJson);
  Future<Uint8List?> readBytes(String name);
  Future<FluentSecretEntry?> readEntry(String name);         // value, updatedAt, expiresAt
  Future<Map<String, Object?>> readAll();
  Future<List<String>> names();
  Future<bool> contains(String name);

  Future<void> write(String name, Object value, {DateTime? expiresAt});   // String or JSON value
  Future<void> writeModel(String name, Object model, {DateTime? expiresAt}); // its toJson()
  Future<void> writeBytes(String name, Uint8List value, {DateTime? expiresAt});
  Future<void> writeAll(Map<String, Object?> values);        // one transaction; null deletes
  Future<void> delete(String name);

  /// Read, change and write in one transaction; dropped after a sign-out that happened meanwhile.
  Future<Map<String, Object?>> update(Map<String, Object?> Function(Map<String, Object?> now) change);

  /// The value now and after every change, also from another isolate.
  Stream<String?> watch(String name);

  /// One refresh at a time over all isolates (see above); null after a sign-out.
  Future<String?> refresh(String name, {required String? stale, required Future<String> Function(String? old) fetch});

  /// The values read once for one run, with the epoch they belong to (a sync run uses this).
  Future<FluentSecretSession> session();

  /// Moves values from an old store (flutter_secure_storage, shared_preferences, ...) once: [read] runs only the
  /// first time [id] is seen in this account, its values are written in one transaction with the mark.
  Future<void> importOnce(String id, Future<Map<String, Object?>> Function() read);

  /// Deletes the account's values, raises its epoch; the account and its key stay.
  /// dev.7: `signOut({FluentDrain? drain})` hands them to the sending after sign-out.
  Future<void> signOut();

  /// Signs out and forgets the account's key (its values are unreadable at once).
  Future<void> remove();
}

/// The secrets of one run: read once, refreshed in place, never written after a sign-out.
final class FluentSecretSession {
  String get account;
  String? operator [](String name);
  bool get isCurrent;                                         // false once the account signed out
  Future<String?> refresh(String name, {required Future<String> Function(String? old) fetch});
}

final class FluentSecretsConfig {
  const FluentSecretsConfig({this.keepLostFor = const Duration(days: 30), this.maxValueBytes = 64 * 1024});

  /// How long rows of a lost key are kept (null: until signOut / reset / remove).
  final Duration? keepLostFor;
  final int maxValueBytes;
}

/// Where the key that wraps the account keys comes from. Called under a lock, never by two isolates at once.
abstract class FluentKeyProvider {
  const FluentKeyProvider();

  /// Our native key store (Android Keystore, iOS Keychain).
  const factory FluentKeyProvider.platform();

  /// A fixed key (tests, desktop tools).
  factory FluentKeyProvider.memory(Uint8List key);

  /// A provider that keeps a plain 32-byte key somewhere (flutter_secure_storage, a server, MDM, ...).
  factory FluentKeyProvider.fromKey({
    required Future<Uint8List?> Function() read,
    required Future<void> Function(Uint8List key) store,
    required Future<void> Function() delete,
  });

  /// Stored with each wrapped key, so a different provider is noticed.
  String get id;

  /// Wraps an account key. [create]: the provider may make its own key first (the app only).
  Future<Uint8List> wrap(Uint8List key, {required bool create});

  /// Unwraps; throws FluentKeyException(missing: true) when its key is gone.
  Future<Uint8List> unwrap(Uint8List wrapped);

  /// Forgets the provider's key (reset).
  Future<void> forget();
}
```

### Use

```dart
// main.dart
await FluentSecrets.open();                          // makes the key on the first start
await FluentBackgroundSync.initialize(callbackDispatcher);

// Sign-in, and whenever the server gives new tokens.
final FluentSecretStore me = FluentSecrets.account(user.id);
await me.writeAll({'token': t.access, 'refresh': t.refresh, 'baseUrl': url});

// A sync run (app or background task): read once.
final FluentSecretSession s = await me.session();
final Response r = await call(s['baseUrl']!, s['token']);
if (r.statusCode == 401) {
  final String? fresh = await s.refresh('token', fetch: (_) => Auth.refresh(s['refresh']));
  if (fresh == null) return;                         // signed out meanwhile: stop
}

// Sign-out: the running task finishes what it started, the next one finds no token.
await me.signOut();

// The key in flutter_secure_storage instead (the app's own dependency, not ours).
final FluentKeyProvider fss = FluentKeyProvider.fromKey(
  read: () async { final String? k = await storage.read(key: 'fluent_secrets'); return k == null ? null : base64Decode(k); },
  store: (k) => storage.write(key: 'fluent_secrets', value: base64Encode(k)),
  delete: () => storage.delete(key: 'fluent_secrets'),
);
await FluentSecrets.open(keyProvider: fss);          // in main and in callbackDispatcher
```

### In the background task

* `FluentBackgroundSync.handleTasks(syncSetup, keyProvider: ...)` opens the store for the task with the same provider
  as the app (the default needs nothing). The task never makes a key.
* `noKey`, `unavailable`, `keyLost`: an issue, reads give `null`, the sync runs; `ready` usually stops it, nothing is
  lost.
* `FluentBackgroundSync.schedule()` reports an issue when the app never opened the store.

### Recipe instead of an HTTP helper

No `FluentHttp`: the docs and the skill get a copy-paste recipe for `dio` and for `http` (session, 401 → `refresh` →
one retry, status → result, `Idempotency-Key` from the outbox entry id). The library adds one helper without HTTP
dependencies: `FluentSendResult.fromStatus(int code, {Duration? retryAfter})` (2xx sent, 409 conflict, 429 / 503 retry
later, other 4xx rejected, 5xx retry).

## Groundwork for dev.6 and dev.7

What dev.5 puts in place so that the later versions change neither the format nor the API:

* **Accounts** in the format (`__secrets_accounts`: id hash, encrypted id, DEK slot, epoch, `state`, `retired_at`,
  `db` — the database of the account, empty until dev.6) and in the API (`account(id)`, `accounts()`, `session()`).
* **`state = retired`** reserved: a signed-out account whose values only the sending after sign-out may read. dev.5
  never writes it; reads of a retired account give `null` like a signed-out one.
* **`signOut()`** keeps room for `drain:`; `session()` is what a retired database's sender will use.

What dev.6 needs in the main library (found 2026-12-07; today the same model in two databases works only with
`dbKey:` on every call):

* open and close one database at run time (`init` again is a no-op today; `close` / `restart` close all);
* a current account: calls without `dbKey` go to the active account's database instead of `ambiguousProvider`
  (`model.save()`, `FluentDb.find<T>()`);
* the database / account on `FluentOutboxEntry`, batches, errors and pull requests;
* a running sync engine that adds and removes databases (a second `autoSync` replaces the first today; a `close` stops
  all sync);
* the background package: setups built from `FluentSecrets.accounts()`, all accounts synced.

dev.7: a retired database keeps sending its outbox (push only) from the app and from background tasks; per route
`afterSignOut: send | drop`; a deadline (7 days; `null` waits forever) after which it is deleted with a warning and
the count; `onDrained(account, report)` where the app revokes the old token on its server; the same user signing in
again gets the retired database back as active (default) or starts clean.

## Errors and issues

| Kind | Type | When |
|---|---|---|
| `secretsNoKey` | warning | a background task found no key: the app never opened the store |
| `secretsUnavailable` | warning | the provider failed for a while; retried on the next call |
| `secretsKeyLost` | error | the key is gone or another; fix: sign in again (the app makes a new key itself) |
| `secretsRepaired` | autoFix | a table or index recreated, an unreadable row skipped |
| `secretsLostPurged` | autoFix | rows of a lost key deleted after `keepLostFor` |
| `secretsTooLarge` | warning | a value over `maxValueBytes` refused |

The kinds go into the main package's `FluentIssueKind` (with their rows in `doc/ai/issues.md` and its skill copy);
error codes into `FluentErrorCode` (`doc/ai/error-codes.md` and its copy).

Exceptions: `FluentSecretsException` (a `FluentException`) for writes that cannot happen (`noKey` / `unavailable` in a
task, too large) and `reset()` / `deleteStore()` / `rotateKey()` called by a background task. Values, names and account ids never
appear in logs, issues or exception texts (also with `showSqlArguments`).

## Platforms

* Android: minSdk 24. Works in a WorkManager task (same process). With a custom `android:process` the lease and the
  transactions still hold; the platform provider is safe (own alias per key, the slot decided by the database).
* iOS: from 15, built as a Swift Package only (no podspec). Keychain `AfterFirstUnlockThisDeviceOnly`: a task reads it on a locked phone after the first unlock. A
  file protection of `Complete` would stop the task from opening the store: checked at `open`, issue with a hint.
* macOS, Windows, Linux: no platform provider in dev.5; `open()` without a provider reports `secretsUnavailable` with
  a hint to pass one.
* Web: not supported. Biometric keys are not supported (a background task cannot ask the user).

## Tests

* Dart: `memory()` everywhere; isolates reading / writing / refreshing at once (`Isolate.spawn`); sign-out while a
  task refreshes (no session comes back); a provider that gives another key (`keyLost`, new DEK, old rows kept and
  purged after `keepLostFor`, kept forever with `null`); a passing failure (nothing deleted, retried); an expired
  lease taken over; two accounts at once; values never in logs; guard tests for the costs above.
* Native: `example/integration_test` on an Android device and an iPhone: the key made by the app and read by a
  WorkManager / BGTask run, a locked phone after the first unlock, a reinstall, a restore to another phone (`noKey`).

## Closed questions (2026-12-07)

1. Names: `FluentSecrets`, `FluentSecretStore`, `FluentSecretSession`, `FluentKeyProvider`, `fluent_secrets.db`, the
   main account `main`.
2. `FluentDb.deleteDatabases()` leaves `fluent_secrets.db` alone (since dev.6 it removes the values of the FluentDb
   accounts it deletes, never `main`). Secrets go with
   `FluentSecrets.reset()` (a new empty store) or `FluentSecrets.deleteStore()` (the store, its key and its file
   gone). It lives on `FluentSecrets`, not `FluentDb`: the main package does not know the secrets package. Not
   `delete()`: that name is the main account's `delete(name)`.
3. Changing the provider: `rotateKey(to: newProvider)` re-wraps the store key with the new provider; nothing is lost.

## Built (2026-12-08): what changed from the draft

* No `FluentSecretsException`: a write that cannot happen throws `FluentKeyException` (the key state; `missing` for a
  lost key), a value over `maxValueBytes` a `FluentArgumentException` (with a `secretsTooLarge` warning).
* `reset()` / `rotateKey()` / `deleteStore()` in a background task do nothing and report `ignoredCall` (a safe
  fallback exists, so they do not throw).
* No check in `FluentBackgroundSync.schedule()`: it cannot tell whether the app uses secrets at all; the task reports
  `secretsNoKey` when it reads a secret of a store the app never opened.
* Platforms follow the Flutter 3.47 plugin template: Android minSdk 24, iOS 15.
* A refresh waiting in the same isolate waits on the running refresh's future; one in another isolate or process looks
  at the lease again after growing pauses (20 ms … 500 ms) — no ports.
* `FluentSecretSession[name]` gives text (a JSON value as its JSON text); bytes are read with `readBytes`.
* Added: `FluentSecrets.close()`, `FluentSecrets.fileName`, `FluentSecretsConfig.watchInterval`, `FluentSecretEntry`.
* `FluentSendResult.fromStatus` throws a `FluentSyncException` for 401 / 403, so the engine pauses the route as it does
  for `FluentSend.http` (a result cannot say "auth").
* Android: sqflite opens read-write files with the default `DatabaseErrorHandler`, which deletes a damaged file. The
  store checks the header before opening, moves a damaged file aside, and reports a new file while the Keystore holds a
  key of ours as a lost store.

## Audit round (2026-12-08): what changed after the build

Three audits (crypto and keys, concurrency and states, test coverage with mutations) found these; each has a test in
`test/secrets/secret_audit_fixes_test.dart` or `secret_mutation_test.dart`, checked by mutation.

* **Rotation never leaves the store without a key.** It runs under the key lease (no other connection marks the key
  lost meanwhile). Android makes the new alias first and drops the old one only after the new wrap is stored
  (`FluentKeyProvider.replaceKey` / `forgetExcept`); providers that keep one key forget first and, when the new key
  cannot be made then, the store key stays in the rotating connection and is wrapped again on its next call.
* **A slot is identified by its id and its wrap.** A rotation keeps the slot and changes the wrap: a connection whose
  unwrap of the old wrap failed tries the new one, a task waits for it (`unavailable` while another connection holds
  the key lease), nothing is marked lost.
* **The stored provider id is checked.** Another provider than the stored one is `unavailable` with an issue naming
  both, never `keyLost`.
* **Epochs live in their own table** (`epochs`, schema 2), kept when an account is removed; a sign-out of an account
  that has no row yet still raises it; every new store key (the first, after a lost key, a reset) raises the base all
  epochs start from (`meta.epoch_base`). A refresh, session or import that read an epoch before can never write again.
* **Import marks live in their own table** (`imports`), bound to the store key: kept by a sign-out and `remove`.
* **Names and account ids are bound to their row**: a sealed name or id moved to another row on disk is skipped.
* **A write checks inside its transaction that its store key is still current**; when another connection marked it
  lost meanwhile, it gets the current key and runs once more.
* **Only `open()` makes a key** (a call before it reads with the defaults and never makes one); settings are compared
  by value; `close()` waits for the calls running on the store; a watch started before a close sees other connections
  again after the reopen; `runTask` in the app isolate puts the app's settings back.
* **`reset()` with a provider that fails to forget** still makes a new store key; the error reaches the caller.
* **No directory fallback on Android and iOS**: a directory the platform cannot give is a passing failure. iOS sets the
  directory's protection when it makes it and never fails the lookup over the backup flag.
* **Android**: an `UnrecoverableKeyException` is passing (Keystore2 throws it for passing errors); only a missing alias,
  an invalidated key, a tag that does not match or a blob that is not ours is `missing`; an alias that is not
  `fluent_secrets_*` is never used; every `Throwable` becomes an answer (the Dart call always ends); the executor is
  shut down with the engine. The blob and error mapping live in `SecretKeyWrapper` / `SecretsAnswer` (pure Kotlin,
  JVM tests in `android/src/test`: `cd example/android && ./gradlew :fluent_sqflite_background:testDebugUnitTest`).
* **Errors**: every call of the public API reaches the caller typed and logged once (`FluentLog.raise`); a database
  error becomes a `FluentQueryException`.
* **On a device** (`example/integration_test/secrets_test.dart`, Android emulator): a real background isolate reads
  the app's secret with the Keystore key and makes none; before the app opened the store it reads `null` (`noKey`); a
  sign-out during a refresh; a wiped Keystore; a lost store file; rotation leaves one alias; `deleteStore` leaves none.

Known limits: a provider that keeps one key (iOS, `fromKey`) loses the store if the app is killed between forgetting
the old key and storing the new wrap of a rotation; `deleteStore` while another isolate holds the file open leaves that
connection on the deleted file until it closes; a refresh whose `fetch` takes longer than the 2-minute lease may run
twice.

## Final audit (2026-12-09): performance, resources, logic

Three more audits (native code, the store core, the public API). Each fix has a test in
`test/secrets/secret_final_audit_test.dart`, `platform_keys_test.dart` or the JVM tests, checked by mutation.

* **iOS never replaces a Keychain key that is there**: the store asks for a key only after a read found none, so an
  item that exists means that read missed it; `storeKey` answers `unavailable` instead of overwriting it.
* **Android**: a key whose alias is still listed but cannot be read (before Android 12 `getKey` answers null when a
  keystore daemon call fails) is passing, never lost; a new key is used as made (no read back); only a wrap without
  `create` sorts the aliases by age; the executor is made on attach; the channel's copies of the store key are zeroed.
* **`update` with a table dropped from outside** repairs it (the repair ran inside the transaction and waited for it).
* **A rotation whose new wrap cannot be stored** (a full disk) is stored by the next call, like a failed key making.
* **A key lease left by a killed app** is waited for once (`keyWait`); later calls try once until it runs out.
* **Lease names and import marks** are keyed with a secret of the store key, not with the account hash stored in clear.
* **While the key cannot be reached** each call asks the provider once (the retries were spent getting there); the
  watch timer tells watchers only when the state changed.
* **A task that opens during a rotation** reads the slot again when its unwrap failed and the wrap changed.
* **`reset()` and `deleteStore()` run alone**: running calls end first, new calls wait (a call during `deleteStore`
  opens the new store after the old key was forgotten). Called from a callback of a running call they do nothing and
  report `ignoredCall`; `close()` from there closes when that call ends.
* **`open()` with new settings** sets them before it closes the old store (a call meanwhile opens the new one); a new
  `watchInterval` only restarts the timer; `states` reports the state found by the first open; open errors are typed.
* **Overlapping background runs** in one isolate share the first one's settings; the last one to end puts the app's
  back.
* **A session ends only by a sign-out**, not by a store that is not ready or a deleted value.
* **`importOnce`** is refused before its `read` runs when the store cannot be written; a delete in an account that
  has no store makes no account; a value JSON cannot encode is a `FluentArgumentException`.
* **Costs**: a lease in 2 statements (was 4), a refresh whose stale value was replaced in 2 (was 4), a sign-out's epoch
  in 1, account keys kept between writes, account hashes kept per id, a watch reads once per burst of changes; epochs
  below a new base are dropped.

On an Android phone (Samsung S22 Ultra, Android 16): the device tests pass; the example's probe task (WorkManager, its
own isolate) reads the app's token with the Keystore key, also with the app's process killed and the screen locked
(the system starts a new process for the job); an update install keeps the store; an uninstall + install starts a
clean one with a new key and no issue. iOS: simulator only (see `doc/ios_mac_handoff.md`).

Known limits: `signOut` / `remove` do not check inside their transaction that the store key is still current (two app
processes replacing a lost key at the same moment); `update` writes the values its callback returns without an expiry,
like `write` without `expiresAt`.
