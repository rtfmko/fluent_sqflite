// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

// The core of the secrets store (internal): one connection to `fluent_secrets.db`, the store key unwrapped once, the
// accounts and their values. The public `FluentSecrets` builds on it. Every connection (the app, each background
// isolate, another process) has its own core; they meet only in the file: transactions, the lease rows and
// `PRAGMA data_version`.
//
// States: a passing failure of the provider is tried again inside the call ([SecretStoreCore.retryPauses]) and again
// on the next call; nothing is ever deleted for it. A lost key is replaced by the app (the old slot is marked lost, its
// rows kept for `keepLostFor`); a task waits for the app's new key. A slot wrapped by another provider than this
// connection's is a configuration mistake (unavailable), never a lost key. Making, replacing and rotating the store
// key run under the lease "store key", so no connection marks a key lost while another one rewraps it. Every change of
// state publishes its issue once.
//
// Epochs (sign-outs) live apart from the accounts, so removing an account keeps them; every new store key (the first,
// one after a lost key, a reset) raises the base all epochs start from, so nothing a refresh read before can match
// again.

import 'dart:async';
import 'dart:convert';
import 'dart:io' show File;
import 'dart:math';
import 'dart:typed_data';

// The package lives in the same repository and version as fluent_sqflite: it may use its internals.
// ignore: implementation_imports
import 'package:fluent_sqflite/src/internal.dart' show FluentClock, FluentException, FluentIssueKind, FluentLifecycleHooks, FluentLog;
import 'package:sqflite/sqflite.dart';

import 'fluent_key_provider.dart';
import 'fluent_secret_crypto.dart';
import 'fluent_secrets_state.dart';

/// A value as read: what it holds, when it was written, when it expires.
final class SecretRecord {
  /// A read value.
  const SecretRecord(this.plain, {required this.updatedAt, this.expiresAt});

  /// Its kind and bytes.
  final SecretPlain plain;

  /// When it was written.
  final DateTime updatedAt;

  /// When it stops being read, if it was written with an expiry.
  final DateTime? expiresAt;
}

/// An account as stored now (its hash, key and epoch).
final class _Account {
  _Account(this.hash, this.keyId, this.keys, this.epoch);

  final Uint8List hash, keyId;
  final SecretAccountKeys keys;
  final int epoch;
}

/// The store key a write was about to use was marked lost by another connection: get the current one, try again.
final class _SlotChanged implements Exception {
  const _SlotChanged();
}

/// One connection's view of the store.
final class SecretStoreCore {
  SecretStoreCore._(this.db, this.provider, {required this.app});

  /// The schema version kept in `PRAGMA user_version` (2: epochs, imports and the meta table).
  static const int schemaVersion = 2;

  /// The database name in the store's issues.
  static const String storeName = 'fluent_secrets';

  /// How long the rows of a lost key are kept by default (`FluentSecretsConfig.keepLostFor`).
  static const Duration defaultKeepLostFor = Duration(days: 30);

  /// The pauses before the provider is tried again after a passing failure (one try and one more per pause).
  static const List<Duration> defaultRetryPauses = [Duration(milliseconds: 50), Duration(milliseconds: 200), Duration(milliseconds: 800)];

  /// The pauses in use ([defaultRetryPauses]; tests shorten them).
  static List<Duration> retryPauses = defaultRetryPauses;

  /// How long a connection waits for another one that makes or rotates the store key before it gives up for this call.
  static const Duration defaultKeyWait = Duration(seconds: 40);

  /// The wait in use ([defaultKeyWait]; tests shorten it).
  static Duration keyWait = defaultKeyWait;

  /// The lease of making, replacing and rotating the store key.
  static const String keyLease = 'store key';

  /// How long the key lease holds (a dead holder's runs out).
  static const Duration keyLeaseTime = Duration(minutes: 2);

  /// The connection to `fluent_secrets.db`.
  final Database db;

  /// Where the store key comes from ([rewrap] moves the store to another provider).
  FluentKeyProvider provider;

  /// Called when [state] changes (`FluentSecrets.states`).
  void Function(FluentSecretsState state)? onState;

  /// Names that start with it are the store's own (marks of `importOnce` in files of schema 1): never listed nor read.
  static const String reservedPrefix = '\u0000';

  /// Whether this connection may make keys (the app); a background task never does.
  bool app;

  /// The owner name of this connection's leases.
  final String owner = base64Url.encode(SecretCrypto.randomBytes(9));

  /// The state now; every call that needs the key tries again to get out of a state that is not [FluentSecretsState.ready].
  FluentSecretsState state = FluentSecretsState.noKey;

  FluentSecretsState? _published;
  Uint8List? _storeKeyId, _lostWrapped;
  Object? _lastError;
  String? _mismatch; // the stored provider id, when it is not this connection's
  SecretStoreKeys? _storeKeys;
  Uint8List? _storeKey;
  int? _dataVersion;
  int _lastTry = 0;

  /// A wait for another connection's key lease ran out: later calls try once and do not wait again (a killed app's
  /// lease would make every call wait), until the lease is taken or the key read.
  bool _keyWaitOver = false;
  final Map<String, _Account?> _accounts = {};
  final Map<String, int> _epochs = {};
  final Map<String, Map<String, SecretRecord?>> _values = {};

  /// The derived keys of account keys by key id: kept across other connections' changes (an account key never
  /// changes under its id), dropped with the store key.
  final Map<String, SecretAccountKeys> _accountKeys = {};

  /// Values (and names known to have none) kept per account at most; the account's cache is emptied when full.
  static const int maxCachedValues = 256;

  /// A rotation whose new wrap is not stored yet (the provider's old key is already forgotten): wrapped again by the
  /// next call of this connection, then at most every [rewrapRetryEvery], under the key lease.
  FluentKeyProvider? _pendingRewrap;

  /// How often a pending rotation is tried again.
  static const Duration rewrapRetryEvery = Duration(seconds: 30);
  int _rewrapTriedAt = 0;

  /// The running [_unlock] and [_finishRewrap] (one at a time per connection: two calls never make two keys).
  Future<void>? _unlocking, _finishing;

  /// The end of the last key operation ([rewrap], [_finishRewrap]): they run one after another.
  Future<void> _keyOps = Future<void>.value();

  /// How long one call waits for the store file while another connection (the app, a background task) holds it.
  static const Duration busyTimeout = Duration(seconds: 10);

  /// Opens a connection to the store file at [path] that waits for a busy file like every connection of the library
  /// (`FluentBusyWait`: [busyTimeout] in all, in a background task never past its budget). `FluentDb.close` does not stop
  /// these waits: the store is no database of `FluentDb`.
  static Future<Database> openFile(String path) => FluentLifecycleHooks.openConnection(path, busyKey: storeName, busyTimeout: busyTimeout, apart: true);

  /// Opens the core on [db]: the schema, then the store key (made by the app on a new store, under a lease so two
  /// connections never make two keys).
  ///
  /// The app also deletes the rows of keys lost more than [keepLostFor] ago (null: never); a task never deletes.
  static Future<SecretStoreCore> open(
    Database db,
    FluentKeyProvider provider, {
    required bool app,
    Duration? keepLostFor = defaultKeepLostFor,
    void Function(FluentSecretsState state)? onState,
  }) async {
    final SecretStoreCore c = SecretStoreCore._(db, provider, app: app)..onState = onState;
    await c._prepare();
    await c._unlock();
    if (app && keepLostFor != null && c.state == FluentSecretsState.ready) await c._purgeLost(keepLostFor);
    // What the first call compares against: the slot was just read, so it does not read it again.
    c._dataVersion = await c._readDataVersion();
    return c;
  }

  // ---------------------------------------------------------------------------------------------------- schema --

  Future<void> _prepare() async {
    await db.rawQuery('PRAGMA journal_mode = WAL');
    // WAL with NORMAL: a commit is not synced to disk on its own (a power loss may lose the last commits, never the file).
    await db.execute('PRAGMA synchronous = NORMAL');
    // What is deleted is overwritten, so a removed key and its values do not stay in free pages.
    await db.rawQuery('PRAGMA secure_delete = ON');
    if ((Sqflite.firstIntValue(await db.rawQuery('PRAGMA user_version')) ?? 0) >= schemaVersion) return;
    await _createSchema();
  }

  /// Makes what is missing of the schema (also a table dropped from outside: see [_repairing]).
  Future<void> _createSchema() async {
    await _repairing(
      () => db.transaction((Transaction t) async {
        await t.execute(
          'CREATE TABLE IF NOT EXISTS "keys" ("key_id" BLOB PRIMARY KEY NOT NULL, "wrapped" BLOB NOT NULL, "provider" TEXT NOT NULL, '
          '"created_at" INTEGER NOT NULL, "lost_at" INTEGER)',
        );
        await t.execute(
          'CREATE TABLE IF NOT EXISTS "accounts" ("account" BLOB PRIMARY KEY NOT NULL, "store_key_id" BLOB NOT NULL, "key_id" BLOB NOT NULL, '
          '"wrapped_key" BLOB NOT NULL, "id_sealed" BLOB NOT NULL, "epoch" INTEGER NOT NULL DEFAULT 0, "state" INTEGER NOT NULL DEFAULT 0, '
          '"retired_at" INTEGER, "db" TEXT, "created_at" INTEGER NOT NULL)',
        );
        await t.execute(
          'CREATE TABLE IF NOT EXISTS "secret_values" ("account" BLOB NOT NULL, "name" BLOB NOT NULL, "name_sealed" BLOB NOT NULL, '
          '"value" BLOB NOT NULL, "updated_at" INTEGER NOT NULL, "expires_at" INTEGER, PRIMARY KEY ("account", "name")) WITHOUT ROWID',
        );
        await t.execute('CREATE TABLE IF NOT EXISTS "leases" ("name" TEXT PRIMARY KEY NOT NULL, "owner" TEXT NOT NULL, "until" INTEGER NOT NULL)');
        // Epochs per account hash: kept when an account is removed (a refresh that started before stays refused).
        await t.execute('CREATE TABLE IF NOT EXISTS "epochs" ("account" BLOB PRIMARY KEY NOT NULL, "epoch" INTEGER NOT NULL) WITHOUT ROWID');
        // Marks of importOnce: kept by sign-outs and removals (the old store is never read again).
        await t.execute('CREATE TABLE IF NOT EXISTS "imports" ("mark" BLOB PRIMARY KEY NOT NULL) WITHOUT ROWID');
        // "epoch_base": where the epochs of accounts start (raised by every new store key).
        await t.execute('CREATE TABLE IF NOT EXISTS "meta" ("name" TEXT PRIMARY KEY NOT NULL, "value" INTEGER NOT NULL)');
        await t.execute('PRAGMA user_version = $schemaVersion');
      }, exclusive: true),
    );
  }

  static const String _base = '''COALESCE((SELECT "value" FROM "meta" WHERE "name" = 'epoch_base'), 0)''';

  /// Raises the epoch base above every epoch so far (a new store key: nothing read before matches again); the epochs
  /// below it are dropped (an account without a row is at the base, above all of them).
  static Future<void> _raiseBase(DatabaseExecutor t) async {
    await t.rawInsert(
      '''INSERT OR REPLACE INTO "meta" ("name", "value") VALUES ('epoch_base', MAX($_base, COALESCE((SELECT MAX("epoch") FROM "epochs"), 0)) + 1)''',
    );
    await t.rawDelete('DELETE FROM "epochs"');
  }

  // -------------------------------------------------------------------------------------------------- the key --

  Future<Map<String, Object?>?> _currentSlot() async {
    final List<Map<String, Object?>> r = await _repairing(
      () => db.rawQuery('SELECT "key_id", "wrapped", "provider" FROM "keys" WHERE "lost_at" IS NULL ORDER BY "created_at" DESC LIMIT 1'),
    );
    return r.isEmpty ? null : r.single;
  }

  static bool _same(Uint8List? a, Object? b) => a != null && b is Uint8List && SecretCrypto.same(a, b);

  /// The same slot with the same wrap (a rotation keeps the slot and changes its wrap).
  static bool _sameSlot(Map<String, Object?>? a, Map<String, Object?>? b) =>
      a != null && b != null && _same(a['key_id'] as Uint8List?, b['key_id']) && _same(a['wrapped'] as Uint8List?, b['wrapped']);

  /// Gets the store key: unwraps the current slot; on a new store the app makes one; on a lost key the app marks the
  /// slot lost and makes a new one. Making a key runs under the key lease, so two connections never make two keys and
  /// none marks a key lost while another one rotates it.
  ///
  /// One at a time per connection: a call that comes while another unlocks waits for it.
  Future<void> _unlock() => _unlocking ??= _unlockOnce().whenComplete(() => _unlocking = null);

  Future<void> _unlockOnce() async {
    final Stopwatch waited = Stopwatch()..start();
    Map<String, Object?>? lostSlot; // a slot found lost: not unwrapped again while it stays the same
    for (int attempt = 0; ; attempt++) {
      final Map<String, Object?>? slot = await _currentSlot();
      if (slot != null) {
        final FluentSecretsState s = _sameSlot(slot, lostSlot) ? FluentSecretsState.keyLost : await _unwrap(slot);
        if (s == FluentSecretsState.keyLost) lostSlot = slot;
        if (s != FluentSecretsState.keyLost) return _setState(s);
        if (!app) {
          // A key missing while another connection holds the key lease is being rotated or replaced: wait for it.
          if (await _leaseHeldElsewhere(keyLease)) return _setState(FluentSecretsState.unavailable);
          // A rotation that ended between the read of the slot and the unwrap: the slot has a new wrap.
          if (attempt == 0 && !_sameSlot(slot, await _currentSlot())) continue;
          return _setState(s);
        }
      } else if (!app) {
        return _setState(FluentSecretsState.noKey);
      }
      if (await tryLease(keyLease, keyLeaseTime)) {
        _keyWaitOver = false;
        try {
          final Map<String, Object?>? again = await _currentSlot();
          if (again != null) {
            final FluentSecretsState s = _sameSlot(slot, again) ? FluentSecretsState.keyLost : await _unwrap(again);
            if (s != FluentSecretsState.keyLost) return _setState(s);
            await _repairing(() => db.rawUpdate('UPDATE "keys" SET "lost_at" = ? WHERE "key_id" = ? AND "lost_at" IS NULL', [FluentClock.millis, again['key_id']]));
            _setState(FluentSecretsState.keyLost); // reported before the new key is made: the old secrets are gone either way
          }
          return _setState(await _makeStoreKey());
        } finally {
          await endLease(keyLease);
        }
      }
      // Another connection makes or rotates the key: wait for it (a dead one's lease runs out).
      if (_keyWaitOver || waited.elapsed >= keyWait) {
        _keyWaitOver = true;
        return _setState(FluentSecretsState.unavailable);
      }
      await _pause(attempt);
    }
  }

  /// Runs a provider call; a passing failure is tried again after each of [retryPauses] (with [retry]).
  Future<R> _withRetries<R>(String what, Future<R> Function() call, {bool retry = true}) async {
    for (int i = 0; ; i++) {
      FluentKeyException failure;
      try {
        return await call();
      } on FluentKeyException catch (e) {
        if (e.missing) rethrow;
        failure = e;
      } catch (e, st) {
        failure = FluentKeyException(
          'The key provider failed to $what the key of the secrets store.',
          cause: e,
          stackTrace: st,
          hint: 'Nothing was lost: the next call tries again. A custom FluentKeyProvider throws FluentKeyException(missing: true) only when its key is gone.',
        );
      }
      if (!retry || i >= retryPauses.length) throw failure;
      await Future<void>.delayed(retryPauses[i]);
    }
  }

  /// Makes a store key (the app, under the key lease) and raises the epoch base.
  Future<FluentSecretsState> _makeStoreKey() async {
    final Uint8List storeKey = FluentKeyProvider.randomKey(), id = SecretCrypto.newKeyId();
    final Uint8List wrapped;
    try {
      wrapped = await _withRetries('make', () => provider.wrap(storeKey, create: true));
    } on FluentKeyException catch (e) {
      _lastError = e;
      return e.missing ? FluentSecretsState.keyLost : FluentSecretsState.unavailable;
    }
    await _repairing(
      () => db.transaction((Transaction t) async {
        await t.insert('"keys"', {'"key_id"': id, '"wrapped"': wrapped, '"provider"': provider.id, '"created_at"': FluentClock.millis});
        await _raiseBase(t);
      }, exclusive: true),
    );
    await _forgetOthers(provider, wrapped);
    _useStoreKey(id, storeKey);
    return FluentSecretsState.ready;
  }

  /// Lets the provider drop keys other than the one of [wrapped] (Android: aliases left by failed tries); never fails.
  static Future<void> _forgetOthers(FluentKeyProvider p, Uint8List wrapped) async {
    try {
      await p.forgetExcept(wrapped);
    } catch (e, st) {
      FluentLog.debug('The key provider could not drop its unused keys: $e\n$st', tag: 'FluentSecrets');
    }
  }

  Future<FluentSecretsState> _unwrap(Map<String, Object?> slot) async {
    final Uint8List id = slot['key_id']! as Uint8List;
    final String stored = slot['provider']! as String;
    if (stored != provider.id) {
      // Another provider wrapped it: a configuration mistake (or a move to another provider not passed here), never a
      // lost key — the right provider reads it again.
      _mismatch = stored;
      return FluentSecretsState.unavailable;
    }
    _mismatch = null;
    final Uint8List storeKey;
    try {
      // Once unavailable, the retries were spent getting there: each later call asks once.
      storeKey = await _withRetries('unwrap', () => provider.unwrap(slot['wrapped']! as Uint8List), retry: state != FluentSecretsState.unavailable);
    } on FluentKeyException catch (e) {
      _lastError = e;
      if (!e.missing) return FluentSecretsState.unavailable; // the safe side: never treated as lost
      _lostWrapped = slot['wrapped']! as Uint8List;
      return FluentSecretsState.keyLost;
    }
    if (storeKey.length != SecretCrypto.keyLength) {
      _lastError = FluentKeyException('The key provider returned a store key of ${storeKey.length} bytes.', hint: 'A custom FluentKeyProvider must unwrap exactly what it wrapped.');
      return FluentSecretsState.unavailable;
    }
    _useStoreKey(id, storeKey);
    return FluentSecretsState.ready;
  }

  /// Forgets the store key and everything read with it (no issue, no state change).
  void _dropKey() {
    _storeKeys = null;
    _storeKey = null;
    _storeKeyId = null;
    _accountKeys.clear();
    _forgetReads();
  }

  /// Forgets the accounts, epochs and values read (another connection may have changed them).
  void _forgetReads() {
    _accounts.clear();
    _epochs.clear();
    _values.clear();
  }

  /// Sets [next] and publishes its issue when the state changed.
  void _setState(FluentSecretsState next) {
    if (next != FluentSecretsState.ready) _dropKey();
    final bool changed = next != state;
    state = next;
    if (changed) onState?.call(next);
    if (next == _published) return;
    _published = next;
    final Object? error = _lastError;
    _lastError = null;
    switch (next) {
      case FluentSecretsState.ready:
        return;
      case FluentSecretsState.noKey:
        _issue(
          FluentIssueKind.secretsNoKey,
          'The secrets store has no key yet: the app has not opened it.',
          hint: 'Call FluentSecrets.open() in main (the app makes the key there); until then reads give null and writes are refused.',
        );
      case FluentSecretsState.unavailable:
        final String? other = _mismatch;
        if (other != null) {
          _issue(
            FluentIssueKind.secretsUnavailable,
            'The secrets store was protected by the key provider "$other", but this connection uses "${provider.id}".',
            details: 'Nothing was lost and no key was replaced: the store waits for the right provider.',
            hint: 'Pass the same keyProvider to FluentSecrets.open and FluentBackgroundSync.handleTasks (after rotateKey(to:), the new one); open the store in main before any other call.',
          );
          return;
        }
        _issue(
          FluentIssueKind.secretsUnavailable,
          'The key provider of the secrets store could not be reached for now.',
          hint: 'Nothing was lost; the next call tries again. On iOS a task before the first unlock after a restart cannot read the Keychain. If it never passes on a device (a broken key store), FluentSecrets.deleteWholeStore() starts over with a new key and an empty store.',
          error: error,
        );
      case FluentSecretsState.keyLost:
        _issue(
          FluentIssueKind.secretsKeyLost,
          'The key of the secrets store is gone or is another key: the secrets stored before cannot be read.',
          details: 'Key provider: ${provider.id}.',
          hint: app
              ? 'A new key was made and the store works again. Sign the user in again; the old rows are deleted after keepLostFor.'
              : 'The app makes a new key on its next start; until then the task reads null and cannot write secrets.',
          error: error,
        );
    }
  }

  void _issue(FluentIssueKind kind, String title, {required String hint, String? details, Object? error}) =>
      FluentLog.issue(kind, title, hint: hint, details: details, database: storeName, tag: 'FluentSecrets', error: error);

  /// Whether the key can be used now: when it could not, tries again (a task that found a lost key only when the
  /// slot changed, so the provider is not asked again for nothing); when it could, checks other connections' changes.
  ///
  /// Inside one public call ([inCall]) other connections' changes are looked for once: a call that runs several steps
  /// sends one `PRAGMA data_version`, not one per step ([recheck] asks again, e.g. while a refresh waits).
  Future<bool> _ready() async {
    if (state == FluentSecretsState.ready) {
      if (_pendingRewrap != null) await _finishRewrap();
      final _CallMark? call = Zone.current[_callKey] as _CallMark?;
      if (call == null || !call.checked) {
        call?.checked = true;
        await _checkChanges();
      }
      if (state == FluentSecretsState.ready) return true;
    }
    if (state == FluentSecretsState.keyLost && !app) {
      final Map<String, Object?>? slot = await _currentSlot();
      if (slot == null || _same(_lostWrapped, slot['wrapped'])) return false;
    }
    await _unlock();
    return state == FluentSecretsState.ready;
  }

  /// Deletes the accounts and values of keys lost more than [keep] ago (the app only).
  Future<void> _purgeLost(Duration keep) async {
    final int before = FluentClock.millis - keep.inMilliseconds;
    final List<Map<String, Object?>> lost = await _repairing(() => db.rawQuery('SELECT "key_id" FROM "keys" WHERE "lost_at" IS NOT NULL AND "lost_at" <= ?', [before]));
    if (lost.isEmpty) return;
    int values = 0;
    await _repairing(
      () => db.transaction((Transaction t) async {
        values = 0;
        for (final Map<String, Object?> k in lost) {
          values += await t.rawDelete('DELETE FROM "secret_values" WHERE "account" IN (SELECT "account" FROM "accounts" WHERE "store_key_id" = ?)', [k['key_id']]);
          await t.rawDelete('DELETE FROM "accounts" WHERE "store_key_id" = ?', [k['key_id']]);
          await t.rawDelete('DELETE FROM "keys" WHERE "key_id" = ?', [k['key_id']]);
        }
      }, exclusive: true),
    );
    _issue(
      FluentIssueKind.secretsLostPurged,
      'Deleted $values secrets of ${lost.length} lost keys of the secrets store.',
      details: 'They could not be read since their key was lost, more than ${keep.inDays} days ago.',
      hint: 'Nothing to do. Keep them longer with FluentSecretsConfig.keepLostFor (null keeps them forever).',
    );
  }

  /// Uses the store key [storeKey]: its keys are derived and the raw key is not kept (a rotation unwraps it again;
  /// only a rotation still to be stored, [_pendingRewrap], keeps it). The buffer is the provider's: never cleared here.
  void _useStoreKey(Uint8List id, Uint8List storeKey) {
    _dropKey();
    _storeKeyId = id;
    _storeKeys = SecretStoreKeys(storeKey);
  }

  /// Runs [f] as one public call: other connections' changes are looked for once in it (see [_ready]).
  Future<R> inCall<R>(Future<R> Function() f) => runZoned(f, zoneValues: {_callKey: _CallMark()});

  /// Looks for other connections' changes again at the next step of the current call (a call that waits for one).
  void recheck() {
    final _CallMark? call = Zone.current[_callKey] as _CallMark?;
    call?.checked = false;
  }

  static final Object _callKey = Object();

  Future<int?> _readDataVersion() async => Sqflite.firstIntValue(await _repairing(() => db.rawQuery('PRAGMA data_version')));

  // ------------------------------------------------------------------------------------------------- accounts --

  /// Forgets what this connection remembers when another connection changed the file; when that connection replaced
  /// the store key or its wrap, gets it again (so nothing is written under a key that was marked lost).
  Future<bool> _checkChanges() async {
    final int? v = await _readDataVersion();
    if (v == _dataVersion) return false;
    _dataVersion = v;
    _forgetReads();
    final Map<String, Object?>? slot = await _currentSlot();
    if (!_same(_storeKeyId, slot?['key_id']) || slot?['provider'] != provider.id) await _unlock();
    return true;
  }

  /// Whether the key can be used now (tries again to get out of a state that is not ready).
  Future<bool> check() => _ready();

  /// Throws the typed error of the state when the key cannot be used now.
  Future<void> requireReady() => _requireReady();

  /// Whether another connection changed the file since the last call of this connection (one `PRAGMA`; `watch`).
  /// While the store is not ready it tries the key again only when the file changed, or every 30 s.
  Future<bool> changedElsewhere() async {
    if (state != FluentSecretsState.ready) {
      final int? v = await _readDataVersion();
      final int now = FluentClock.millis;
      if (v == _dataVersion && now - _lastTry < 30000) return false;
      _dataVersion = v;
      _lastTry = now;
      final FluentSecretsState before = state;
      await _ready();
      return state != before;
    }
    return _checkChanges();
  }

  /// The lease name of a refresh of [name] in the account [id]; neither shows in it.
  String leaseOf(String id, String name) => 'refresh:${base64Url.encode(_keys.mark(_keys.accountHash(id), 'lease:$name').sublist(0, 16))}';

  /// The keys of the store key; a passing [FluentKeyException] when another call dropped it meanwhile (a reset).
  SecretStoreKeys get _keys => _storeKeys ?? (throw FluentKeyException('The key of the secrets store changed during the call.', hint: 'Try again.'));

  int _calls = 0;
  bool _closing = false;
  Completer<void>? _idle;

  /// Whether [close] was called: new calls go to a new core.
  bool get closing => _closing;

  /// A call of the public API starts on this core ([close] waits for it).
  void enter() => _calls++;

  /// A call of the public API ended.
  void leave() {
    _calls--;
    final Completer<void>? idle = _idle;
    _idle = null;
    idle?.complete();
  }

  /// Waits until no call of the public API runs on this core but the [own] ones of the caller.
  Future<void> idle({int own = 0}) async {
    while (_calls > own) {
      await (_idle ??= Completer<void>()).future;
    }
  }

  /// Closes the connection once the calls running on it ended.
  Future<void> close() async {
    _closing = true;
    await idle();
    await db.close();
  }

  _Account? _accountOf(Map<String, Object?> row, Uint8List hash, {bool report = true}) {
    final Uint8List keyId = row['key_id']! as Uint8List;
    final String keyName = base64Url.encode(keyId);
    final SecretAccountKeys? known = _accountKeys[keyName];
    if (known != null) return _Account(hash, keyId, known, row['epoch']! as int);
    final Uint8List? dek = _keys.unwrapAccountKey(row['wrapped_key']! as Uint8List, keyId: keyId);
    if (dek == null) {
      if (report) _skipped('the key of an account');
      return null;
    }
    final SecretAccountKeys keys = _accountKeys[keyName] = SecretAccountKeys(dek);
    dek.fillRange(0, dek.length, 0);
    return _Account(hash, keyId, keys, row['epoch']! as int);
  }

  /// Reports a stored row that does not open (changed on disk, a broken write): it is skipped and kept.
  void _skipped(String what) => _issue(
    FluentIssueKind.secretsRepaired,
    'A stored value of the secrets store could not be opened ($what) and was skipped.',
    details: 'The row was changed outside the store or damaged on disk; it is kept as it is.',
    hint: 'Nothing to do: the next write of that secret replaces it. If it happens often, check the storage of the device.',
  );

  /// The account row of [hash] (key columns null when there is none), its epoch, and whether this connection's store
  /// key is still the current one (`live`): one statement.
  Future<Map<String, Object?>> _accountRow(DatabaseExecutor ex, Uint8List hash) async => (await ex.rawQuery(
    'SELECT a."key_id", a."wrapped_key", COALESCE(e."epoch", $_base) AS "epoch", '
    '(SELECT "lost_at" IS NULL FROM "keys" WHERE "key_id" = ?) AS "live" '
    'FROM (SELECT ? AS "h") x LEFT JOIN "accounts" a ON a."account" = x."h" AND a."store_key_id" = ? LEFT JOIN "epochs" e ON e."account" = x."h"',
    [_storeKeyId, hash, _storeKeyId],
  )).single;

  Future<_Account?> _account(String id) async {
    if (_accounts.containsKey(id)) return _accounts[id];
    final Uint8List hash = _keys.accountHash(id);
    final Map<String, Object?> row = await _repairing(() => _accountRow(db, hash));
    _epochs[id] = row['epoch']! as int;
    return _accounts[id] = row['key_id'] == null ? null : _accountOf(row, hash);
  }

  /// The account [id] inside a write: read again (its epoch and key may have changed), made when missing (null when
  /// missing and not [create]). Throws [_SlotChanged] when this connection's store key was marked lost meanwhile.
  Future<_Account?> _accountForWrite(Transaction t, String id, {bool create = true}) async {
    final Uint8List hash = _keys.accountHash(id);
    final Map<String, Object?> row = await _accountRow(t, hash);
    if (row['live'] != 1) throw const _SlotChanged();
    final int epoch = row['epoch']! as int;
    final Object? stored = row['key_id'];
    if (stored != null) {
      // The keys of the same account key are kept: no unwrap and no derivation per write.
      final _Account? cached = _accounts[id];
      if (cached != null && _same(cached.keyId, stored)) return _Account(hash, cached.keyId, cached.keys, epoch);
      final _Account? a = _accountOf(row, hash, report: false);
      if (a != null) return a;
    }
    if (!create) return null;
    final Uint8List dek = FluentKeyProvider.randomKey(), keyId = SecretCrypto.newKeyId();
    await t.rawInsert(
      'INSERT OR REPLACE INTO "accounts" ("account", "store_key_id", "key_id", "wrapped_key", "id_sealed", "epoch", "state", "created_at") '
      'VALUES (?, ?, ?, ?, ?, 0, 0, ?)',
      [hash, _storeKeyId, keyId, _keys.wrapAccountKey(dek, keyId: keyId), _keys.seal(Uint8List.fromList(utf8.encode(id)), 'account id'), FluentClock.millis],
    );
    // Readable without the key: `FluentSecrets.reset` / `deleteStore` ask before they clear the whole store ([holdsSpaces]).
    if (spaceOf(id).isNotEmpty) await t.rawInsert('INSERT OR IGNORE INTO "meta" ("name", "value") VALUES (?, 1)', [_spacesFlag]);
    final SecretAccountKeys keys = _accountKeys[base64Url.encode(keyId)] = SecretAccountKeys(dek);
    dek.fillRange(0, dek.length, 0);
    return _Account(hash, keyId, keys, epoch);
  }

  /// The ids of the accounts that have a store (rows whose sealed id does not belong to them are skipped).
  Future<List<String>> accounts() async => await _ready() ? await _repairing(() => _accountsIn(db)) : const [];

  Future<List<String>> _accountsIn(DatabaseExecutor ex) async {
    final List<Map<String, Object?>> r = await ex.rawQuery('SELECT "account", "id_sealed" FROM "accounts" WHERE "store_key_id" = ?', [_storeKeyId]);
    final List<String> ids = [];
    for (final Map<String, Object?> row in r) {
      final Uint8List? sealed = _keys.open(row['id_sealed']! as Uint8List, 'account id');
      final String? id = sealed == null ? null : utf8.decode(sealed, allowMalformed: true);
      if (id == null || !_same(_keys.accountHash(id), row['account'])) {
        _skipped('an account id');
      } else {
        ids.add(id);
      }
    }
    return ids;
  }

  /// The epoch of the account [id] (raised by every sign-out, above every earlier one by a new store key).
  Future<int> epoch(String id) async {
    if (!await _ready()) return -1;
    if (!_epochs.containsKey(id)) await _account(id);
    return _epochs[id]!;
  }

  /// The epoch and every value of the account [id] at once (a session): null when the store is not ready.
  Future<({int epoch, Map<String, SecretRecord> values})?> snapshot(String id) async {
    if (!await _ready()) return null;
    final _Account? a = await _account(id);
    if (a == null) return (epoch: _epochs[id]!, values: const <String, SecretRecord>{});
    return (epoch: a.epoch, values: _remember(id, await _rowsOf(db, a)));
  }

  /// Keeps [values] read at once as the cached values of [id] (a later read of one of them sends no query).
  Map<String, SecretRecord> _remember(String id, Map<String, SecretRecord> values) {
    if (values.length <= maxCachedValues) _cacheOf(id).addAll(values);
    return values;
  }

  /// The cached values of [id]; emptied when full.
  Map<String, SecretRecord?> _cacheOf(String id) {
    final Map<String, SecretRecord?> cached = _values.putIfAbsent(id, () => {});
    if (cached.length >= maxCachedValues) cached.clear();
    return cached;
  }

  /// Values cached for [id] now (tests).
  int cachedValues(String id) => _values[id]?.length ?? 0;

  // --------------------------------------------------------------------------------------------------- values --

  static Uint8List _nameAad(Uint8List account) => Uint8List.fromList([...utf8.encode('fluent_secrets name '), ...account]);

  /// The value [name] of the account [id]; null when there is none, it expired (not with [expired]), or the store is not
  /// ready.
  Future<SecretRecord?> read(String id, String name, {bool expired = false}) async {
    if (!await _ready()) return null;
    final Map<String, SecretRecord?>? known = _values[id];
    final SecretRecord? r;
    if (known != null && known.containsKey(name)) {
      r = known[name];
    } else {
      final SecretRecord? loaded = await _load(id, name);
      r = _cacheOf(id)[name] = loaded;
    }
    return r == null || (!expired && hasExpired(r)) ? null : r;
  }

  /// Whether the time of [r] is over.
  static bool hasExpired(SecretRecord r) {
    final DateTime? until = r.expiresAt;
    return until != null && !FluentClock.now().isBefore(until);
  }

  Future<SecretRecord?> _load(String id, String name) async {
    final _Account? a = await _account(id);
    return a == null ? null : await _repairing(() => _rowOf(db, a, name));
  }

  Future<SecretRecord?> _rowOf(DatabaseExecutor ex, _Account a, String name) async {
    final Uint8List nameHash = a.keys.nameHash(name);
    final List<Map<String, Object?>> rows = await ex.rawQuery(
      'SELECT "value", "updated_at", "expires_at" FROM "secret_values" WHERE "account" = ? AND "name" = ?',
      [a.hash, nameHash],
    );
    if (rows.isEmpty) return null;
    final SecretRecord? r = _recordOf(a, rows.single, nameHash);
    if (r == null) _skipped('a value');
    return r;
  }

  /// The value of [row] (its `value`, `updated_at`, `expires_at`); null when it does not open.
  static SecretRecord? _recordOf(_Account a, Map<String, Object?> row, Uint8List nameHash) {
    final SecretPlain? plain = SecretValueCodec.open(a.keys, row['value']! as Uint8List, account: a.hash, name: nameHash);
    if (plain == null) return null;
    final int? exp = row['expires_at'] as int?;
    return SecretRecord(plain, updatedAt: DateTime.fromMillisecondsSinceEpoch(row['updated_at']! as int), expiresAt: exp == null ? null : DateTime.fromMillisecondsSinceEpoch(exp));
  }

  /// The name of a row: null when its sealed name does not open or belongs to another row (moved on disk).
  String? _nameOf(_Account a, Map<String, Object?> row) {
    final Uint8List? n = SecretCrypto.open(a.keys.valueKey, row['name_sealed']! as Uint8List, aad: _nameAad(a.hash));
    if (n == null) return null;
    final String name = utf8.decode(n, allowMalformed: true);
    return _same(a.keys.nameHash(name), row['name']) ? name : null;
  }

  /// The names of the account [id] (expired values left out).
  Future<List<String>> names(String id) async {
    if (!await _ready()) return const [];
    final _Account? a = await _account(id);
    if (a == null) return const [];
    final List<Map<String, Object?>> rows = await _repairing(() => db.rawQuery('SELECT "name", "name_sealed", "expires_at" FROM "secret_values" WHERE "account" = ?', [a.hash]));
    final int now = FluentClock.millis;
    final List<String> names = [];
    for (final Map<String, Object?> row in rows) {
      if ((row['expires_at'] as int?) != null && (row['expires_at']! as int) <= now) continue;
      final String? name = _nameOf(a, row);
      if (name == null) {
        _skipped('a name');
      } else if (!name.startsWith(reservedPrefix)) {
        names.add(name);
      }
    }
    return names;
  }

  /// Every value of the account [id] (expired and unreadable ones left out, the store's own names too): one query.
  Future<Map<String, SecretRecord>> readAll(String id) async {
    if (!await _ready()) return const {};
    final _Account? a = await _account(id);
    if (a == null) return const {};
    return _remember(id, await _rowsOf(db, a));
  }

  Future<Map<String, SecretRecord>> _rowsOf(DatabaseExecutor ex, _Account a) async {
    const String sql = 'SELECT "name", "name_sealed", "value", "updated_at", "expires_at" FROM "secret_values" WHERE "account" = ?';
    // Inside a transaction the caller's _repairing repairs a missing table (a repair here would wait for the transaction).
    final List<Map<String, Object?>> rows = ex is Transaction ? await ex.rawQuery(sql, [a.hash]) : await _repairing(() => ex.rawQuery(sql, [a.hash]));
    final int now = FluentClock.millis;
    final Map<String, SecretRecord> out = {};
    for (final Map<String, Object?> row in rows) {
      final int? exp = row['expires_at'] as int?;
      if (exp != null && exp <= now) continue;
      final String? name = _nameOf(a, row);
      final SecretRecord? r = name == null ? null : _recordOf(a, row, row['name']! as Uint8List);
      if (name == null || r == null) {
        _skipped('a value');
        continue;
      }
      if (name.startsWith(reservedPrefix)) continue;
      out[name] = r;
    }
    return out;
  }

  /// The mark of the import [mark] into the account [id] (bound to the store key, not to the account's key: kept when
  /// the account is removed).
  /// A [resetSpace] of its space makes new marks of all, so its imports run again.
  Future<Uint8List> _markOf(DatabaseExecutor ex, String id, String mark) async {
    final int resets = Sqflite.firstIntValue(await ex.rawQuery('SELECT "value" FROM "meta" WHERE "name" = ?', [_resetsKey(spaceOf(id))])) ?? 0;
    return _keys.mark(_keys.accountHash(id), 'import:$mark${resets == 0 ? '' : '\u0000$resets'}');
  }

  /// The part of the stored id [id] that names its space (`''`: an id of the app).
  static String spaceOf(String id) => id.startsWith('\u0001') ? id.substring(0, id.indexOf('\u0001', 1) + 1) : '';

  /// The row of `meta` that says that a space has (or had) secrets here.
  static const String _spacesFlag = 'spaces';

  /// The row of `meta` with the number of resets of [space].
  String _resetsKey(String space) => 'resets:${base64Url.encode(_keys.accountHash('$space\u0000'))}';

  /// Whether secrets of a space are in the store file at [path], asked without its key and without opening the store;
  /// `null` when the file cannot be read.
  static Future<bool?> holdsSpaces(String path) async {
    if (!File(path).existsSync()) return false;
    try {
      final Database db = await openFile(path);
      try {
        return (await db.rawQuery('SELECT 1 FROM "meta" WHERE "name" = ?', [_spacesFlag])).isNotEmpty;
      } finally {
        await db.close();
      }
    } on DatabaseException catch (e) {
      return e.isNoSuchTableError() ? false : null;
    } on FluentException {
      return null;
    }
  }

  /// Whether the import [mark] was done for the account [id] (false when the store is not ready).
  Future<bool> imported(String id, String mark) async {
    if (!await _ready()) return false;
    return (await _repairing(() async => db.rawQuery('SELECT 1 FROM "imports" WHERE "mark" = ?', [await _markOf(db, id, mark)]))).isNotEmpty;
  }

  /// Runs [body] in a write transaction under this connection's current store key; when another connection marked
  /// that key lost meanwhile, gets the current key and runs it once more.
  Future<R> _writing<R>(Future<R> Function(Transaction t) body) async {
    for (int attempt = 0; ; attempt++) {
      await _requireReady();
      try {
        return await _repairing(() => db.transaction(body, exclusive: true));
      } on _SlotChanged {
        if (attempt > 0) {
          throw FluentLog.raise(FluentKeyException('The key of the secrets store was replaced during the write.', hint: 'Try again; another connection replaced a lost key.'), tag: 'FluentSecrets');
        }
        _dataVersion = null; // the next check reads the current slot
        await _checkChanges();
      }
    }
  }

  /// Writes [values] of the account [id] in one transaction (null deletes a value). With [ifEpoch], nothing is
  /// written and false is returned when the account signed out since that epoch; with [importMark], when that import
  /// was done already (the mark is written with the values); with [ifStill], when a value of it is not the stored one any
  /// more (null: there was none).
  Future<bool> write(String id, Map<String, SecretPlain?> values, {DateTime? expiresAt, int? ifEpoch, String? importMark, Map<String, SecretRecord?>? ifStill}) async {
    final Map<String, SecretRecord?> written = {};
    final bool done = await _writing((Transaction t) async {
      written.clear();
      // Deletes only, in an account that has no store: nothing to delete, no account made.
      final _Account? a = await _accountForWrite(t, id, create: importMark != null || values.values.any((SecretPlain? v) => v != null));
      if (a == null) return true;
      if (ifEpoch != null && a.epoch != ifEpoch) return false;
      for (final MapEntry<String, SecretRecord?> e in (ifStill ?? const <String, SecretRecord?>{}).entries) {
        if (!_sameValue(await _rowOf(t, a, e.key), e.value)) return false;
      }
      if (importMark != null) {
        final Uint8List mark = await _markOf(t, id, importMark);
        if ((await t.rawQuery('SELECT 1 FROM "imports" WHERE "mark" = ?', [mark])).isNotEmpty) return false;
        await t.rawInsert('INSERT INTO "imports" ("mark") VALUES (?)', [mark]);
      }
      await _putAll(t, a, values, expiresAt, written);
      _accounts[id] = a;
      _epochs[id] = a.epoch;
      return true;
    });
    if (done) _cacheOf(id).addAll(written);
    return done;
  }

  static bool _sameValue(SecretRecord? a, SecretRecord? b) =>
      a == null || b == null ? a == b : a.updatedAt == b.updatedAt && a.plain.kind == b.plain.kind && SecretCrypto.same(a.plain.payload, b.plain.payload);

  /// Moves the account [from] to the id [to] in one transaction: its values keep their expiry, and a name [to] has already
  /// keeps its value (it is newer). False when the store is not ready.
  Future<bool> moveAccount(String from, String to) async {
    if (!await _ready()) return false;
    await _writing((Transaction t) async {
      final _Account? source = await _accountForWrite(t, from, create: false);
      if (source != null) {
        final Map<String, SecretRecord> values = await _rowsOf(t, source);
        if (values.isNotEmpty) {
          final _Account target = (await _accountForWrite(t, to))!;
          for (final MapEntry<String, SecretRecord> e in values.entries) {
            if ((await t.rawQuery('SELECT 1 FROM "secret_values" WHERE "account" = ? AND "name" = ?', [target.hash, target.keys.nameHash(e.key)])).isNotEmpty) continue;
            await _putAll(t, target, {e.key: e.value.plain}, e.value.expiresAt, {});
          }
        }
      }
      await _endAccountIn(t, _keys.accountHash(from), remove: true);
    });
    _forgetAccount(from);
    _forgetAccount(to);
    return true;
  }

  Future<void> _putAll(Transaction t, _Account a, Map<String, SecretPlain?> values, DateTime? expiresAt, Map<String, SecretRecord?> written) async {
    final int now = FluentClock.millis;
    for (final MapEntry<String, SecretPlain?> e in values.entries) {
      final Uint8List nameHash = a.keys.nameHash(e.key);
      final SecretPlain? v = e.value;
      if (v == null) {
        await t.rawDelete('DELETE FROM "secret_values" WHERE "account" = ? AND "name" = ?', [a.hash, nameHash]);
        written[e.key] = null;
        continue;
      }
      await t.rawInsert(
        'INSERT OR REPLACE INTO "secret_values" ("account", "name", "name_sealed", "value", "updated_at", "expires_at") VALUES (?, ?, ?, ?, ?, ?)',
        [
          a.hash,
          nameHash,
          SecretCrypto.seal(a.keys.valueKey, Uint8List.fromList(utf8.encode(e.key)), aad: _nameAad(a.hash)),
          SecretValueCodec.seal(a.keys, keyId: a.keyId, account: a.hash, name: nameHash, kind: v.kind, payload: v.payload),
          now,
          expiresAt?.millisecondsSinceEpoch,
        ],
      );
      written[e.key] = SecretRecord(v, updatedAt: DateTime.fromMillisecondsSinceEpoch(now), expiresAt: expiresAt);
    }
  }

  /// Reads every value of the account [id], gives them to [change] and writes what it returns (null deletes; names
  /// it leaves out stay), all in one transaction. Returns the values after the change.
  Future<Map<String, SecretRecord>> update(String id, Map<String, SecretPlain?> Function(Map<String, SecretRecord> now) change) async {
    final Map<String, SecretRecord?> written = {};
    final Map<String, SecretRecord> after = await _writing((Transaction t) async {
      written.clear();
      final _Account a = (await _accountForWrite(t, id))!;
      final Map<String, SecretRecord> now = await _rowsOf(t, a);
      await _putAll(t, a, change(Map.unmodifiable(now)), null, written);
      _accounts[id] = a;
      _epochs[id] = a.epoch;
      return {...now, for (final MapEntry<String, SecretRecord?> e in written.entries) e.key: ?e.value}..removeWhere((String k, _) => written.containsKey(k) && written[k] == null);
    });
    _cacheOf(id).addAll(written);
    return after;
  }

  // ---------------------------------------------------------------------------------------------- the store --

  /// Takes the key lease, waiting for another holder up to [keyWait]; throws a passing [FluentKeyException] after it.
  Future<void> _keyLease() async {
    final Stopwatch waited = Stopwatch()..start();
    for (int attempt = 0; !await tryLease(keyLease, keyLeaseTime); attempt++) {
      if (waited.elapsed >= keyWait) {
        throw FluentKeyException('Another connection makes or rotates the key of the secrets store.', hint: 'Try again later; nothing was changed.');
      }
      await _pause(attempt);
    }
  }

  /// Wraps the store key again under [to] (`rotateKey`), under the key lease. With [forgetOld] the same provider makes
  /// a new key ([FluentKeyProvider.replaceKey]: new first where the provider can keep two, else the old one forgotten
  /// first). When the new wrap cannot be made after the old key was forgotten, the store key stays in this connection
  /// and is wrapped again on its next call ([_finishRewrap]); the error reaches the caller. The store key, the
  /// accounts and the values stay.
  ///
  /// Rotations of one connection run one after another (two at once would forget each other's new key).
  Future<void> rewrap(FluentKeyProvider to, {required bool forgetOld}) => _keyOp(() => _rewrapNow(to, forgetOld: forgetOld));

  Future<R> _keyOp<R>(Future<R> Function() f) {
    final Future<R> run = _keyOps.then((_) => f());
    _keyOps = run.then<void>((_) {}, onError: (Object _) {});
    return run;
  }

  Future<void> _rewrapNow(FluentKeyProvider to, {required bool forgetOld}) async {
    await _requireReady();
    await _keyLease();
    try {
      final Uint8List id = _storeKeyId!;
      // The raw store key is not kept: read it again from the slot (a pending rotation still holds it).
      final Uint8List key = _storeKey ?? await _rawStoreKey();
      final Uint8List wrapped;
      if (forgetOld) {
        bool forgotten = false;
        try {
          wrapped = await _withRetries('make', () {
            if (forgotten) return to.wrap(key, create: true);
            forgotten = true; // replaceKey may forget before it fails: a retry must not forget again
            return to.replaceKey(key);
          });
        } on FluentKeyException {
          _pend(to, key);
          rethrow;
        }
      } else {
        wrapped = await _withRetries('make', () => to.wrap(key, create: true));
      }
      // The old key may be forgotten already: a wrap that cannot be stored is stored by the next call.
      if (forgetOld) _pend(to, key);
      await _storeWrap(id, wrapped, to);
      if (forgetOld) await _forgetOthers(to, wrapped);
    } finally {
      if (_pendingRewrap == null) await endLease(keyLease);
    }
  }

  /// The raw store key, unwrapped again from the current slot (a rotation; the key is not kept between calls).
  Future<Uint8List> _rawStoreKey() async {
    final Map<String, Object?>? slot = await _currentSlot();
    if (slot == null || !_same(_storeKeyId, slot['key_id'])) {
      throw FluentKeyException('The key of the secrets store changed during the rotation.', hint: 'Try again; nothing was changed.');
    }
    final Uint8List key = await _withRetries('unwrap', () => provider.unwrap(slot['wrapped']! as Uint8List));
    if (key.length != SecretCrypto.keyLength) throw FluentKeyException('The key provider returned a store key of ${key.length} bytes.', hint: 'A custom FluentKeyProvider must unwrap exactly what it wrapped.');
    return key;
  }

  /// Keeps [key] for a rotation to [to] that is not stored yet.
  void _pend(FluentKeyProvider to, Uint8List key) {
    _pendingRewrap = to;
    _storeKey = key;
    _rewrapTriedAt = 0; // the next call tries once at once; after that every rewrapRetryEvery
  }

  Future<void> _storeWrap(Uint8List id, Uint8List wrapped, FluentKeyProvider to) async {
    await _repairing(() => db.rawUpdate('UPDATE "keys" SET "wrapped" = ?, "provider" = ? WHERE "key_id" = ?', [wrapped, to.id, id]));
    provider = to;
    _pendingRewrap = null;
    _storeKey = null;
  }

  /// A rotation that failed after the old key was forgotten: the store key is wrapped again (the key lease is still
  /// this connection's, renewed here), at most every [rewrapRetryEvery]; one try at a time. When another connection
  /// took the key lease meanwhile (this one's ran out), the rotation is given up: that connection found the key lost
  /// and replaced it, and the next check reads the new slot.
  Future<void> _finishRewrap() {
    if (FluentClock.millis - _rewrapTriedAt < rewrapRetryEvery.inMilliseconds) return Future<void>.value();
    return _finishing ??= _keyOp(_finishRewrapNow).whenComplete(() => _finishing = null);
  }

  Future<void> _finishRewrapNow() async {
    final FluentKeyProvider? to = _pendingRewrap;
    final Uint8List? key = _storeKey;
    if (to == null || key == null) return;
    _rewrapTriedAt = FluentClock.millis;
    if (!await tryLease(keyLease, keyLeaseTime)) {
      _pendingRewrap = null;
      _storeKey = null;
      _dataVersion = null; // the next check reads the slot the other connection left
      return;
    }
    try {
      final Uint8List wrapped = await _withRetries('make', () => to.wrap(key, create: true), retry: false);
      await _storeWrap(_storeKeyId!, wrapped, to);
      await _forgetOthers(to, wrapped); // tries before this one may have left keys at the provider
    } on FluentKeyException catch (e) {
      FluentLog.debug('The rotated store key could not be wrapped yet: $e', tag: 'FluentSecrets');
    } finally {
      if (_pendingRewrap == null) await endLease(keyLease);
    }
  }

  /// Deletes every key, account and value and makes a new store key (`reset`, the app only). A provider that fails to
  /// forget its key does not stop it: the store works on a new store key, the error reaches the caller.
  Future<void> resetAll() async {
    await _repairing(
      () => db.transaction((Transaction t) async {
        await _raiseBase(t);
        for (final String table in ['secret_values', 'accounts', 'keys', 'leases', 'epochs', 'imports']) {
          await t.rawDelete('DELETE FROM "$table"');
        }
        await t.rawDelete('DELETE FROM "meta" WHERE "name" = ? OR "name" LIKE \'resets:%\'', [_spacesFlag]);
      }, exclusive: true),
    );
    _pendingRewrap = null;
    _dropKey();
    Object? failed;
    StackTrace? failedAt;
    try {
      await _withRetries<void>('forget', provider.forget);
    } catch (e, st) {
      failed = e;
      failedAt = st;
    }
    state = FluentSecretsState.noKey;
    _published = null;
    await _unlock();
    if (failed != null) Error.throwWithStackTrace(failed, failedAt!);
  }

  /// Removes every account of [space] ([spaceOf]) and forgets its import marks, in one transaction; the key and all
  /// others stay. Returns the ids it ended: those stored and those this connection read (a session of an account without
  /// a value must not write after it either).
  Future<Set<String>> resetSpace(String space) async {
    final Set<String> ids = {};
    await _writing((Transaction t) async {
      ids
        ..clear()
        ..addAll([...await _accountsIn(t), ..._epochs.keys].where((id) => spaceOf(id) == space));
      for (final String id in ids) {
        await _endAccountIn(t, _keys.accountHash(id), remove: true);
      }
      await t.rawInsert(
        'INSERT OR REPLACE INTO "meta" ("name", "value") VALUES (?, COALESCE((SELECT "value" FROM "meta" WHERE "name" = ?), 0) + 1)',
        [_resetsKey(space), _resetsKey(space)],
      );
    });
    ids.forEach(_forgetAccount);
    return ids;
  }

  /// Raises the epoch of the account [hash] in [t] (made at the base when it has none yet).
  static Future<void> _bumpEpoch(Transaction t, Uint8List hash) => t.rawInsert(
    'INSERT OR REPLACE INTO "epochs" ("account", "epoch") VALUES (?, COALESCE((SELECT "epoch" FROM "epochs" WHERE "account" = ?), $_base) + 1)',
    [hash, hash],
  );

  /// Signs the account [id] out: its values are deleted and its epoch raised in one transaction.
  Future<void> signOut(String id) => _endAccount(id, remove: false);

  /// Removes the account [id]: its values and its key (what is left in the file can never be opened again); its epoch
  /// is raised and kept.
  Future<void> removeAccount(String id) => _endAccount(id, remove: true);

  Future<void> _endAccount(String id, {required bool remove}) async {
    await _requireReady();
    final Uint8List hash = _keys.accountHash(id);
    await _repairing(() => db.transaction((Transaction t) => _endAccountIn(t, hash, remove: remove), exclusive: true));
    _forgetAccount(id, key: remove);
  }

  static Future<void> _endAccountIn(Transaction t, Uint8List hash, {required bool remove}) async {
    await t.rawDelete('DELETE FROM "secret_values" WHERE "account" = ?', [hash]);
    if (remove) await t.rawDelete('DELETE FROM "accounts" WHERE "account" = ?', [hash]);
    await _bumpEpoch(t, hash);
  }

  /// Drops what this connection keeps of the account [id], with [key] also its key.
  void _forgetAccount(String id, {bool key = true}) {
    final _Account? a = _accounts.remove(id);
    if (key && a != null) _accountKeys.remove(base64Url.encode(a.keyId));
    _epochs.remove(id);
    _values.remove(id);
  }

  Future<void> _requireReady() async {
    if (await _ready()) return;
    throw FluentLog.raise(FluentKeyException(switch (state) {
      FluentSecretsState.noKey => 'The secrets store has no key yet: the app has not opened it.',
      FluentSecretsState.keyLost => 'The key of the secrets store is gone or is another key.',
      _ when _mismatch != null => 'The secrets store was protected by the key provider "$_mismatch", but this connection uses "${provider.id}".',
      _ => 'The key of the secrets store cannot be reached for now.',
    }, missing: state == FluentSecretsState.keyLost, hint: 'Check FluentSecrets.state(); the issue of that state says what to do.'), tag: 'FluentSecrets');
  }

  // --------------------------------------------------------------------------------------------------- leases --

  /// Takes the lease [name] for [ttl] when it is free, expired or already this connection's; false when another
  /// connection holds it.
  Future<bool> tryLease(String name, Duration ttl) async {
    final int now = FluentClock.millis, until = now + ttl.inMilliseconds;
    // Each statement is atomic: of two connections only one takes a free or expired lease.
    if (await _repairing(() => db.rawUpdate('UPDATE "leases" SET "owner" = ?, "until" = ? WHERE "name" = ? AND ("owner" = ? OR "until" <= ?)', [owner, until, name, owner, now])) > 0) {
      return true;
    }
    return await _repairing(() => db.rawInsert('INSERT OR IGNORE INTO "leases" ("name", "owner", "until") VALUES (?, ?, ?)', [name, owner, until])) > 0;
  }

  /// Whether another connection holds a live lease [name] (one read, no write: a waiter asks this before [tryLease]).
  Future<bool> leaseHeldElsewhere(String name) => _leaseHeldElsewhere(name);

  Future<bool> _leaseHeldElsewhere(String name) async {
    final List<Map<String, Object?>> r = await _repairing(() => db.rawQuery('SELECT 1 FROM "leases" WHERE "name" = ? AND "owner" <> ? AND "until" > ?', [name, owner, FluentClock.millis]));
    return r.isNotEmpty;
  }

  /// Gives the lease [name] back (only when this connection holds it). The row stays, expired: the next [tryLease]
  /// takes it with one statement.
  Future<void> endLease(String name) => _repairing(() => db.rawUpdate('UPDATE "leases" SET "until" = 0 WHERE "name" = ? AND "owner" = ?', [name, owner]));

  // --------------------------------------------------------------------------------------------------- repair --

  /// Runs [f]; when it finds a table missing (dropped from outside), makes it again and runs [f] once more, reported as
  /// a repair. The wait for a file another connection holds is the library's (`FluentBusyWait`, see [openFile]).
  Future<R> _repairing<R>(Future<R> Function() f) async {
    try {
      return await f();
    } on DatabaseException catch (e) {
      if (!e.isNoSuchTableError()) rethrow;
    }
    await _createSchema();
    _issue(
      FluentIssueKind.secretsRepaired,
      'A table of the secrets store was missing and was made again.',
      details: 'It was deleted outside the store (a tool, a cleanup of the app data).',
      hint: 'Nothing to do; secrets that were in it are gone and are written again by the app (sign in again if needed).',
    );
    return f();
  }

  static Future<void> _pause(int attempt) => Future<void>.delayed(Duration(milliseconds: min(10 << min(attempt, 6), 500)));
}

/// One public call ([SecretStoreCore.inCall]): whether it looked for other connections' changes already.
final class _CallMark {
  bool checked = false;
}
