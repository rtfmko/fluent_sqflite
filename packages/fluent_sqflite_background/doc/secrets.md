# Secrets for the app and its background tasks

`FluentSecrets` keeps tokens, keys and server addresses encrypted in `fluent_secrets.db`, readable by the app and by
its background tasks (WorkManager, BGTaskScheduler) with the same key. Values belong to accounts, a sign-out drops
what a running task would write back, and a token is refreshed once at a time over all isolates.

* [Open it](#open-it)
* [Values and accounts](#values-and-accounts)
* [A sync run: session and refresh](#a-sync-run-session-and-refresh)
* [Sign-out](#sign-out)
* [In the background task](#in-the-background-task)
* [Recipes: dio and http](#recipes-dio-and-http)
* [States and failures](#states-and-failures)
* [Keys, reset, delete](#keys-reset-delete)
* [Platforms](#platforms)
* [Tests](#tests)

## Open it

```dart
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await FluentSecrets.open();                                  // the first start makes the key
  await FluentBackgroundSync.initialize(callbackDispatcher);
  runApp(const MyApp());
}
```

`open({keyProvider, config, directory})`: the key provider defaults to the platform's (Android Keystore, iOS
Keychain); the file lives outside backups (a restored phone starts with an empty store, never with data whose key
stayed on the old phone). Only `open` makes a key: calls made before it open the store with the defaults but read
`null` until `open` runs (so a widget that reads early never makes a key with a provider `open` then replaces). A
background task never makes a key. Opening again with other settings (compared by value) reopens the store; `close`
waits for the calls still running.

`FluentSecretsConfig(keepLostFor: Duration(days: 30), maxValueBytes: 64 * 1024, watchInterval: Duration(seconds: 1))`.


## Secrets of a package

A package with a `FluentSpace` passes it, so its ids never meet those of the app or of another package:

```dart
await FluentSecrets.account(user.id, space: db).write('token', token);
await FluentSecrets.account('main', space: db).write('api_key', key);   // of no account
await FluentSecrets.accounts(space: db);
```

Deleting an account of the space (`db.signOut()`, `db.removeAccount`) removes its secrets only. A space renamed with
`previousName` keeps them: they move at the first call of the app (a background task moves nothing). There is one store
and one key per app: `open` may be called by the app and by packages, with the same settings.

`FluentSecrets.reset(space: db)` clears the secrets of the space and nothing else; without `space` the calls mean the app's
own. The secrets of a space are reached only with its object, never with its name. This guards against mistakes; it is no
security boundary, since the code of one app can read its own files and keys: `FluentSecrets.account(id)` without `space:` always means the
app's secrets, also when a package calls it.

## Values and accounts

```dart
final FluentSecretStore me = FluentSecrets.account(user.id);     // FluentSecrets.main is account('main')
await me.writeAll({'token': t.access, 'refresh': t.refresh, 'baseUrl': url});   // one transaction; null deletes
await me.write('token', t.access, expiresAt: t.expiresAt);       // after expiresAt it reads as null
await me.write('scopes', ['read', 'write']);                     // JSON values
await me.writeModel('profile', profile);                         // its toJson()
await me.writeBytes('pin', bytes);

final String? token = await me.read('token');                    // text (a JSON value as its JSON text)
final List<dynamic>? scopes = await me.readJson<List<dynamic>>('scopes');
final Profile? p = await me.readModel('profile', Profile.fromJson);
final FluentSecretEntry? e = await me.readEntry('token');        // value, updatedAt, expiresAt
await me.readAll(); await me.names(); await me.contains('token'); await me.delete('token');
await me.update((now) => {'count': (now['count'] as int? ?? 0) + 1});   // read, change, write in one transaction
me.watch('token').listen(...);                                   // now and after every change (other isolates too)
await FluentSecrets.accounts();                                  // the ids that have a store
```

Move values from an old store once (they are written with the mark in one transaction):

```dart
await me.importOnce('secure_storage_v1', () async => {'token': await storage.read(key: 'token')});
```

The mark stays after a sign-out and `remove` (the old store is never read again: delete it there after the import);
a sign-out while the old store is read drops the import; `FluentSecrets.reset()` forgets the marks.

Values, names and account ids are never stored in clear and never appear in logs, issues or exceptions.

## A sync run: session and refresh

Read the secrets once per run, not before every call:

```dart
final FluentSecretSession s = await FluentSecrets.account(id).session();   // every value in one query
final Response r = await call(s['baseUrl']!, s['token']);
if (r.statusCode == 401) {
  final String? fresh = await s.refresh('token', fetch: (old) => auth.refresh(s['refresh']!));
  if (fresh == null) return;       // the user signed out meanwhile: stop
}
```

An expired value counts as stale. A value somebody else stored while the fetch ran wins: `refresh` returns it.
`refresh(name, stale:, fetch:)` runs one fetch at a time per account and name over all isolates and processes (a lease
row in the store): a call whose `stale` value was already replaced gets the new value without fetching; calls during
a refresh wait for it. An error of `fetch` reaches the caller.

## Sign-out

```dart
await FluentSecrets.account(id).signOut();   // values deleted, epoch raised, in one transaction
await FluentSecrets.account(id).remove();    // also forgets the account's key
```

A refresh or session that started before the sign-out never writes again: a background task that refreshes the token
while the user signs out gets `null` and the server's new token is dropped (revoke the old one on your server).
`session.isCurrent` turns false. The same holds for `remove`, `FluentSecrets.reset()` and a lost key replaced by the
app, also in another isolate (the epochs of a new store key start above every old one).

With fluent_sqflite accounts (`FluentGroup.account`) use the same id for `FluentSecrets.account(id)`: once
`FluentSecrets.open()` ran in the app, deleting the account's data (`FluentDb.signOut()` with data, `removeAccount`, the
end of a retired account's drain, `moveAccount` from it) calls `remove()` for it. A retired account keeps its token
until its unsent changes are sent, so its routes and a background task can still use it. `FluentSecrets.main` is the
account `main`: do not use `main` as a user id.

## In the background task

```dart
@pragma('vm:entry-point')
void callbackDispatcher() => FluentBackgroundSync.handleTasks(syncSetup);   // keyProvider: only with your own provider
```

The task opens the store when the first secret is read (one key-store call per run), never makes or replaces a key and
closes it when the run ends. `reset`, `rotateKey` and `deleteStore` do nothing there (an `ignoredCall` warning). With
your own provider pass the same one to `handleTasks(syncSetup, keyProvider: ...)` (and `secretsDirectory:` on
desktop). A task on a store the app never opened reads `null` (`secretsNoKey`); the run goes on.

iOS runs a one-off task (`syncWhenOnline`) inside the app's isolate: there the task uses the store the app has open, with the
app's provider, and leaves it open.

The app and a task can use the store at once: a write waits up to 10 s for the other's transaction, in a task never longer
than the budget of its run, then fails with nothing written.

## Recipes: dio and http

No HTTP client is built in: the send callback uses yours. `FluentSendResult.fromStatus(status, retryAfter:)` turns the
answer into what the engine expects (2xx sent; 408 / 429 / 5xx tried again; 401 / 403 pause the route until
sign-in; other 4xx rejected). Send the outbox entry's key as `Idempotency-Key`, so a repeat after a lost answer is
dropped by the server.

**dio**

```dart
Duration? retryAfter(String? v) => v == null ? null : Duration(seconds: int.tryParse(v) ?? 0);

FluentRoute.event<Order>('order', when: (old, now) => now != null, send: FluentSend.one((e) async {
  final FluentSecretSession s = await FluentSecrets.main.session();
  if (s['token'] == null) return const FluentSendResult.retryLater();      // signed out / no key yet
  final Dio dio = Dio(BaseOptions(baseUrl: s['baseUrl']!, validateStatus: (_) => true));
  Future<Response<void>> post(String token) => dio.post<void>('/orders', data: e.model!.toJson(),
      options: Options(headers: {'Authorization': 'Bearer $token', 'Idempotency-Key': e.key}));
  Response<void> r = await post(s['token']!);
  if (r.statusCode == 401) {
    final String? fresh = await s.refresh('token', fetch: (_) => myRefresh(dio, s['refresh']!));
    if (fresh == null) return const FluentSendResult.retryLater();
    r = await post(fresh);
  }
  return FluentSendResult.fromStatus(r.statusCode ?? 0, retryAfter: retryAfter(r.headers.value('retry-after')));
}));
```

**http**

```dart
FluentRoute.event<Order>('order', when: (old, now) => now != null, send: FluentSend.one((e) async {
  final FluentSecretSession s = await FluentSecrets.main.session();
  if (s['token'] == null) return const FluentSendResult.retryLater();
  Future<http.Response> post(String token) => http.post(Uri.parse('${s['baseUrl']}/orders'),
      headers: {'Authorization': 'Bearer $token', 'Idempotency-Key': e.key, 'Content-Type': 'application/json'},
      body: jsonEncode(e.model!.toJson()));
  http.Response r = await post(s['token']!);
  if (r.statusCode == 401) {
    final String? fresh = await s.refresh('token', fetch: (_) => myRefresh(s['refresh']!));
    if (fresh == null) return const FluentSendResult.retryLater();
    r = await post(fresh);
  }
  return FluentSendResult.fromStatus(r.statusCode, retryAfter: retryAfter(r.headers['retry-after']));
}));
```

A network error (no answer) is simply thrown: the engine counts it as offline and tries again.

## States and failures

`await FluentSecrets.state()` / `FluentSecrets.states` (e.g. `keyLost` → the sign-in screen):

| State | Meaning | Reads | Writes |
|---|---|---|---|
| `ready` | the key works | values | yes |
| `noKey` | the app never opened the store (seen by a task) | `null` | refused in a task |
| `unavailable` | the key store failed for now (iOS before the first unlock, a busy Keystore) | `null` | refused; the next call tries again |
| `keyLost` | the key is gone or another (a reinstall, a reset key store) | `null` | the app makes a new key and goes on; a task waits for it |

A failure that may pass is tried 3 more times inside the call (50 / 200 / 800 ms) and again on the next call; nothing
is ever deleted for it. A store wrapped by another provider than the one passed (`open` and `handleTasks` disagree, or
`rotateKey(to:)` was not followed) is `unavailable` with an issue naming both, never `keyLost`: the right provider
reads it again. A store that stays `unavailable` (a key store broken for good on some devices) has one way out the
app chooses: `FluentSecrets.deleteWholeStore()` makes a new key and an empty store (the user signs in again). On Android and iOS a directory the platform cannot give is a passing failure too (never another
directory, which would split the store and could be backed up). After a lost key a new key is made and the old values do not come back, even if the old key does; their rows stay for `keepLostFor` (30 days; `null`: until `reset`) and are
then deleted by the app. A table deleted from outside is made again, a value that does not open is skipped and kept,
a damaged file is moved aside (`fluent_secrets.db.corrupt-<time>`) and a new store opens. Each of these is an issue
(`secretsNoKey`, `secretsUnavailable`, `secretsKeyLost`, `secretsRepaired`, `secretsLostPurged`, `secretsTooLarge`):
route them with `FluentDb.onIssue`. Writes that cannot happen throw `FluentKeyException` (`missing`: the key is gone)
or `FluentArgumentException` (over `maxValueBytes`).

## Keys, reset, delete

* `FluentSecrets.rotateKey()` — a new key of the provider; the store key is wrapped again, the values stay. On Android
  the new Keystore key is made first and the old one dropped once the new wrap is stored. Providers that keep one key
  (iOS Keychain, `fromKey`, `memory`) forget the old key first: if the new one cannot be made then, the error reaches
  the caller and the next call of this isolate wraps the key again (other connections wait meanwhile; the app killed
  in that window loses the store). Rotate while the app is in the foreground.
* `FluentSecrets.rotateKey(to: provider)` — moves the store to another provider without losing anything; pass the new
  provider to `open` and `handleTasks` from then on.
* `FluentSecrets.reset()` — forgets every value, account and import of the app; the store goes on working, with a new key
  while no package has secrets in it. `reset(space: db)`: those of one space.
* `FluentSecrets.deleteStore()` — for "delete my data": while no package has secrets in the store it deletes the file and the
  key like `deleteWholeStore`, else it does the same as `reset()`. `deleteStore(space: db)`: the secrets of one space.
* `FluentSecrets.deleteWholeStore()` — for the app only: deletes the file (with its WAL and journal, and the damaged ones set aside) and the key, for every space. It
  never opens a store just to delete it. Another isolate that holds the file open (a running task) keeps its old
  connection until it closes: delete while no task runs (`FluentBackgroundSync.cancel()` first).
* `FluentSecrets.close()` — closes the store of this isolate; the next call opens it again.

A `reset` or `deleteStore` that clears the whole store and `deleteWholeStore()` run alone: the calls running on the store end first and new calls wait for them. Called
from inside a callback of another secrets call (a `fetch` of `refresh`, a `read` of `importOnce`) they would wait for
themselves, so there they do nothing and report `ignoredCall`; call them after that call returned.

`FluentDb.close()` and `restart` never touch secrets. Deleting a FluentDb account (also by `deleteDatabases()` without
`dbKey`) removes `FluentSecrets.account(id)`; `FluentSecrets.main` and the store itself stay.

Your own key store (flutter_secure_storage, a server, MDM) instead of the platform's:

```dart
final FluentKeyProvider fss = FluentKeyProvider.fromKey(
  read: () async { final String? k = await storage.read(key: 'fluent_secrets'); return k == null ? null : base64Decode(k); },
  store: (k) => storage.write(key: 'fluent_secrets', value: base64Encode(k)),
  delete: () => storage.delete(key: 'fluent_secrets'),
);
await FluentSecrets.open(keyProvider: fss);   // and handleTasks(syncSetup, keyProvider: fss)
```

A custom `FluentKeyProvider` wraps and unwraps the 32-byte store key; it throws `FluentKeyException(missing: true)`
only when its key is gone for good (any other error counts as passing, so nothing is treated as lost by mistake).
`fromKey`: a `read` that gives `null` means "no key" (the app makes one, a task waits): a storage that may give `null`
for a while must throw instead. A provider that can keep two keys overrides `replaceKey` (make the new key, keep the
old one) and `forgetExcept` (drop every key but the stored one) so a rotation never has a moment without a key.

## Platforms

* **Android** (minSdk 24): the store key is wrapped by an AES-256-GCM Keystore key (a new alias per key, never
  reused); the file is in `noBackupFilesDir`. Works in WorkManager tasks and in other processes of the app.
* **iOS** (15): the key is a Keychain item (`AfterFirstUnlockThisDeviceOnly`: a task reads it on a locked phone after
  the first unlock; it never moves to another device); the file is in Application Support, excluded from backups,
  readable after the first unlock. Keychain items survive a reinstall, the file does not: a reinstall starts empty.
  The plugin is a Swift Package only (no podspec): Swift Package Manager must be on.
* **macOS, Windows, Linux**: no platform provider. Pass `keyProvider:` (`FluentKeyProvider.fromKey`) and `directory:`.
* **Web**: not supported.

## Tests

```dart
await FluentSecrets.open(keyProvider: FluentKeyProvider.memory(FluentKeyProvider.randomKey()), directory: tempDir);
```

`FluentKeyProvider.memory` keeps a fixed key in memory; tests open the store on FFI sqflite like any database
(`setUpFluentTests()`).
