// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of 'fluent_secrets.dart';

/// The secrets of one account ([FluentSecrets.account]). Values are strings, JSON values (`Map`, `List`, `num`,
/// `bool`; models through `toJson`) or bytes; each may expire.
@immutable
final class FluentSecretStore {
  const FluentSecretStore._(this.account);

  /// The account id.
  final String account;

  @override
  bool operator ==(Object other) => other is FluentSecretStore && other.account == account;

  @override
  int get hashCode => account.hashCode;

  // ------------------------------------------------------------------------------------------------- reading --

  /// The value [name] as text: a string as written, a JSON value as its JSON text; null when there is none, it
  /// expired, it is bytes ([readBytes]) or the store is not ready ([FluentSecrets.state]).
  Future<String?> read(String name) async {
    final SecretRecord? r = await FluentSecrets._use((SecretStoreCore c) => c.read(account, name));
    return r == null ? null : _text(r.plain);
  }

  /// The value [name] as written: a JSON value decoded (`Map<String, dynamic>`, `List<dynamic>`, `num`, `bool`), a
  /// string as is; null when there is none or it is not a [T].
  Future<T?> readJson<T>(String name) async {
    final SecretRecord? r = await FluentSecrets._use((SecretStoreCore c) => c.read(account, name));
    final Object? v = r == null ? null : _decode(r.plain);
    return v is T ? v : null;
  }

  /// The JSON object [name] turned into a model by [fromJson]; null when there is none.
  Future<T?> readModel<T>(String name, T Function(Map<String, dynamic> json) fromJson) async {
    final Map<String, dynamic>? json = await readJson<Map<String, dynamic>>(name);
    return json == null ? null : fromJson(json);
  }

  /// The bytes [name] ([writeBytes]); null when there is none or it is not bytes.
  Future<Uint8List?> readBytes(String name) => readJson<Uint8List>(name);

  /// The value [name] with when it was written and when it expires.
  Future<FluentSecretEntry?> readEntry(String name) async {
    final SecretRecord? r = await FluentSecrets._use((SecretStoreCore c) => c.read(account, name));
    return r == null ? null : FluentSecretEntry(_decode(r.plain), updatedAt: r.updatedAt, expiresAt: r.expiresAt);
  }

  /// Every value, decoded as [readJson] does (one query).
  Future<Map<String, Object?>> readAll() async => {
    for (final MapEntry<String, SecretRecord> e in (await FluentSecrets._use((SecretStoreCore c) => c.readAll(account))).entries) e.key: _decode(e.value.plain),
  };

  /// The names of the values (expired ones left out).
  Future<List<String>> names() => FluentSecrets._use((SecretStoreCore c) => c.names(account));

  /// Whether a value [name] exists (and has not expired).
  Future<bool> contains(String name) async => (await FluentSecrets._use((SecretStoreCore c) => c.read(account, name))) != null;

  // ------------------------------------------------------------------------------------------------- writing --

  /// Writes [value]: a `String`, or a JSON value (`Map`, `List`, `num`, `bool`, or an object with `toJson`); after
  /// [expiresAt] it reads as null. Throws a `FluentKeyException` when the store cannot be written (a task before the
  /// app made the key, a key store not reachable now) and a `FluentArgumentException` over `maxValueBytes`.
  Future<void> write(String name, Object value, {DateTime? expiresAt}) => writeAll({name: value}, expiresAt: expiresAt);

  /// Writes [model] as its `toJson()` (read it with [readModel]).
  Future<void> writeModel(String name, Object model, {DateTime? expiresAt}) async => _write({name: _encode(name, model, json: true)}, expiresAt);

  /// Writes bytes.
  Future<void> writeBytes(String name, Uint8List value, {DateTime? expiresAt}) => writeAll({name: value}, expiresAt: expiresAt);

  /// Writes [values] in one transaction; null deletes a value. All of them or none.
  Future<void> writeAll(Map<String, Object?> values, {DateTime? expiresAt}) async =>
      _write({for (final MapEntry<String, Object?> e in values.entries) e.key: e.value == null ? null : _encode(e.key, e.value!)}, expiresAt);

  /// Deletes the value [name].
  Future<void> delete(String name) => _write({name: null}, null);

  /// Reads every value, gives them to [change] and writes what it returns (null deletes; names it leaves out stay),
  /// all in one transaction, so two updates never lose each other's change. Returns the values after the change.
  Future<Map<String, Object?>> update(Map<String, Object?> Function(Map<String, Object?> now) change) async {
    Map<String, Object?> after = const {};
    await FluentSecrets._use((SecretStoreCore c) => c.update(account, (Map<String, SecretRecord> now) {
      // Each value decoded once: the result is the values read plus the changes (as they read back).
      final Map<String, Object?> decoded = {for (final MapEntry<String, SecretRecord> e in now.entries) e.key: _decode(e.value.plain)};
      final Map<String, Object?> changes = change(Map.unmodifiable(decoded));
      final Map<String, SecretPlain?> encoded = {for (final MapEntry<String, Object?> e in changes.entries) e.key: e.value == null ? null : _encode(e.key, e.value!)};
      after = decoded;
      encoded.forEach((String name, SecretPlain? v) => v == null ? after.remove(name) : after[name] = _decode(v));
      return encoded;
    }));
    FluentSecrets._changed(account);
    return after;
  }

  Future<void> _write(Map<String, SecretPlain?> values, DateTime? expiresAt) async {
    await FluentSecrets._use((SecretStoreCore c) => c.write(account, values, expiresAt: expiresAt));
    FluentSecrets._changed(account);
  }

  // ---------------------------------------------------------------------------------------- watch, refresh --

  /// The value [name] (as [read]) now and after every change: writes of this isolate at once, of other isolates
  /// within `FluentSecretsConfig.watchInterval` (checked only while there are listeners, never in a background task).
  Stream<String?> watch(String name) {
    late final StreamController<String?> out;
    StreamSubscription<String>? sub;
    Future<void> chain = Future<void>.value();
    bool first = true, queued = false;
    String? last;
    // At most one check waits: a burst of changes is read once (a change during a read queues one more).
    void check() {
      if (queued) return;
      queued = true;
      chain = chain.then((_) async {
        queued = false;
        if (out.isClosed) return;
        final String? v = await read(name);
        if (!first && v == last) return;
        first = false;
        last = v;
        if (!out.isClosed) out.add(v);
      }).catchError((Object e, StackTrace st) {
        if (!out.isClosed) out.addError(e, st);
      });
    }
    out = StreamController<String?>(
      onListen: () {
        sub = FluentSecrets._changes.stream.where((String a) => a == account || a == '*').listen((_) => check());
        FluentSecrets._watchStarted();
        check();
      },
      onCancel: () async {
        await sub?.cancel();
        FluentSecrets._watchStopped();
        unawaited(out.close());
      },
    );
    return out.stream;
  }

  /// Gets a new [name] (a token) from [fetch], once at a time over all isolates and processes: a call whose [stale]
  /// value was already replaced gets the new value without fetching; calls during a refresh wait for it. Null when
  /// the account signed out meanwhile (the fetched value is dropped) or the store is not ready. An error of [fetch]
  /// reaches the caller; the next call tries again.
  Future<String?> refresh(String name, {required String? stale, required Future<String> Function(String? old) fetch}) async =>
      (await _refresh(name, stale, fetch, null)).value;

  Future<_Refreshed> _refresh(String name, String? stale, Future<String> Function(String? old) fetch, int? sessionEpoch) =>
      FluentSecrets._use((SecretStoreCore core) => _refreshOn(core, name, stale, fetch, sessionEpoch));

  Future<String?> _textOn(SecretStoreCore core, String name) async {
    final SecretRecord? r = await core.read(account, name);
    return r == null ? null : _text(r.plain);
  }

  Future<_Refreshed> _refreshOn(SecretStoreCore core, String name, String? stale, Future<String> Function(String? old) fetch, int? sessionEpoch) async {
    const _Refreshed notReady = (value: null, ready: false, signedOut: false);
    final int epoch = sessionEpoch ?? await core.epoch(account);
    if (epoch < 0) return notReady;
    final String lease = core.leaseOf(account, name);
    for (int attempt = 0; ; attempt++) {
      // The epoch just read needs no second look; a session's (or a later try's) is checked.
      final int current = attempt == 0 && sessionEpoch == null ? epoch : await core.epoch(account);
      if (current < 0) return notReady;
      if (current != epoch) return (value: null, ready: true, signedOut: true);
      final String? now = await _textOn(core, name);
      if (now != stale) return (value: now, ready: true, signedOut: false);
      final Future<void>? running = FluentSecrets._refreshing[lease];
      if (running != null) {
        await running;
        continue;
      }
      // Still held by another isolate or process: wait without writing (the lease is tried once it is free).
      if (attempt > 0 && await core.leaseHeldElsewhere(lease)) {
        await _pause(core, attempt);
        continue;
      }
      // Marked before the lease is taken: the lease is this isolate's, so a second call here would renew it.
      final Completer<void> done = Completer<void>();
      FluentSecrets._refreshing[lease] = done.future;
      try {
        if (await core.tryLease(lease, _leaseTime)) {
          try {
            final String? again = await _textOn(core, name);
            if (again != stale) return (value: again, ready: true, signedOut: false);
            final String fresh = await fetch(again);
            final bool written = await core.write(account, {name: _encode(name, fresh)}, ifEpoch: epoch);
            if (!written) return (value: null, ready: true, signedOut: true);
            FluentSecrets._changed(account);
            return (value: fresh, ready: true, signedOut: false);
          } finally {
            await core.endLease(lease);
          }
        }
      } finally {
        FluentSecrets._refreshing.remove(lease)?.ignore();
        done.complete();
      }
      // Another isolate or process refreshes: look again after a growing pause (its lease ends or expires), at what
      // the file holds then. The lease is taken only once it is free: waiting sends reads, no writes.
      await _pause(core, attempt);
    }
  }

  static const Duration _leaseTime = Duration(minutes: 2);

  /// The pause before a refresh looks again; the next look reads what the file holds then.
  static Future<void> _pause(SecretStoreCore core, int attempt) async {
    await Future<void>.delayed(Duration(milliseconds: attempt < 5 ? 20 << attempt : 500));
    core.recheck();
  }

  // -------------------------------------------------------------------------------- sessions and accounts --

  /// The values of one run (a sync run: read once, one query), with the epoch they belong to.
  Future<FluentSecretSession> session() async {
    final int signOuts = FluentSecrets._signOuts[account] ?? 0, generation = FluentSecrets._generation;
    final ({int epoch, Map<String, SecretRecord> values})? now = await FluentSecrets._use((SecretStoreCore c) => c.snapshot(account));
    if (now == null) return FluentSecretSession._(this, -1, const {}, signOuts, generation);
    return FluentSecretSession._(this, now.epoch, {for (final MapEntry<String, SecretRecord> e in now.values.entries) e.key: _text(e.value.plain)}, signOuts, generation);
  }

  /// Moves values from an old store (flutter_secure_storage, shared_preferences, ...) once: [read] runs only while
  /// [id] was not imported into this account; its values (null: skipped) are written with the mark in one
  /// transaction. The mark stays after a sign-out or [remove] (the old store is never read again; delete it there);
  /// a sign-out while [read] runs drops the import. A [FluentSecrets.reset] forgets the marks.
  Future<void> importOnce(String id, Future<Map<String, Object?>> Function() read) => FluentSecrets._use((SecretStoreCore core) async {
    await core.requireReady(); // before the old store is read for nothing
    if (await core.imported(account, id)) return;
    final int epoch = await core.epoch(account);
    final Map<String, Object?> values = await read();
    final bool written = await core.write(account, {
      for (final MapEntry<String, Object?> e in values.entries)
        if (e.value != null) e.key: _encode(e.key, e.value!),
    }, ifEpoch: epoch, importMark: id);
    if (written) FluentSecrets._changed(account);
  });

  /// Signs the account out: its values are deleted and its epoch raised in one transaction, so a refresh or session
  /// that started before never writes again. The account and its key stay.
  Future<void> signOut() async {
    await FluentSecrets._use((SecretStoreCore c) => c.signOut(account));
    FluentSecrets._signOuts[account] = (FluentSecrets._signOuts[account] ?? 0) + 1;
    FluentSecrets._changed(account);
  }

  /// Signs the account out and forgets its key: what is left in the file can never be read.
  Future<void> remove() async {
    await FluentSecrets._use((SecretStoreCore c) => c.removeAccount(account));
    FluentSecrets._signOuts[account] = (FluentSecrets._signOuts[account] ?? 0) + 1;
    FluentSecrets._changed(account);
  }

  // ------------------------------------------------------------------------------------------------ values --

  static SecretPlain _encode(String name, Object value, {bool json = false}) {
    final SecretPlain p;
    try {
      p = switch (value) {
        final String s when !json => SecretPlain(SecretKind.string, Uint8List.fromList(utf8.encode(s))),
        final Uint8List b when !json => SecretPlain(SecretKind.bytes, Uint8List.fromList(b)),
        _ => SecretPlain(SecretKind.json, Uint8List.fromList(utf8.encode(jsonEncode(value)))),
      };
    } on JsonUnsupportedObjectError catch (e, st) {
      throw FluentLog.raise(
        FluentArgumentException('value', 'a secret (${value.runtimeType}) cannot be written as JSON', cause: e, stackTrace: st, hint: 'Write a String, bytes, a Map / List / num / bool, or an object with toJson().'),
        tag: 'FluentSecrets',
      );
    }
    final int max = FluentSecrets._config.maxValueBytes;
    if (p.payload.length > max) {
      final FluentArgumentException e = FluentArgumentException(
        'value',
        'a secret of ${p.payload.length} bytes is over maxValueBytes ($max)',
        hint: 'Keep secrets small (tokens, keys); store big data in the app database and its key here, or raise FluentSecretsConfig.maxValueBytes.',
      );
      FluentLog.issue(
        FluentIssueKind.secretsTooLarge,
        'A secret of ${p.payload.length} bytes was refused: the limit is $max bytes.',
        hint: e.hint!,
        database: SecretStoreCore.storeName,
        error: e,
      );
      throw e;
    }
    return p;
  }

  static Object? _decode(SecretPlain p) => switch (p.kind) {
    SecretKind.string => utf8.decode(p.payload),
    SecretKind.json => jsonDecode(utf8.decode(p.payload)),
    SecretKind.bytes => Uint8List.fromList(p.payload),
  };

  static String? _text(SecretPlain p) => p.kind == SecretKind.bytes ? null : utf8.decode(p.payload);
}

/// The secrets of one run, read once ([FluentSecretStore.session]): a sync run reads them at its start, refreshes a
/// token in place, and stops when [isCurrent] turns false.
final class FluentSecretSession {
  FluentSecretSession._(this._store, this._epoch, Map<String, String?> values, this._signOuts, this._generation) : _values = Map.of(values);

  final FluentSecretStore _store;
  final int _epoch, _signOuts, _generation;
  final Map<String, String?> _values;
  bool _ended = false;

  /// The account.
  String get account => _store.account;

  /// The value [name] as read at the start (as [FluentSecretStore.read]: text; bytes give null), or as refreshed.
  String? operator [](String name) => _values[name];

  /// False once the account signed out (seen in this isolate, or by a [refresh]) or the store was reset.
  bool get isCurrent => !_ended && _epoch >= 0 && (FluentSecrets._signOuts[account] ?? 0) == _signOuts && FluentSecrets._generation == _generation;

  /// Refreshes [name] ([FluentSecretStore.refresh] with the value of this session as the stale one); the new value is
  /// kept here. Null when the account signed out since the session started: the session ends.
  Future<String?> refresh(String name, {required Future<String> Function(String? old) fetch}) async {
    if (!isCurrent) return null;
    final _Refreshed r = await _store._refresh(name, _values[name], fetch, _epoch);
    if (r.signedOut) {
      _ended = true;
      return null;
    }
    // Not ready: null for now, the session goes on. Ready: what the store holds now (null when deleted).
    if (r.ready) _values[name] = r.value;
    return r.value;
  }
}

/// What a refresh found: the value, whether the store was ready, and whether the account signed out meanwhile.
typedef _Refreshed = ({String? value, bool ready, bool signedOut});
