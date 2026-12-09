// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

// The crypto of the secrets store (internal, not exported): AES-256-GCM, HMAC-SHA256 and HKDF on pointycastle, the
// key chain (provider key → store key → account keys) and the format of a stored value. Nothing here touches a
// database or a platform: it is pure and runs in any isolate.

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

/// The primitives. Keys are 32 bytes (AES-256); a sealed value is `nonce (12) | ciphertext | tag (16)`.
// ignore: avoid_classes_with_only_static_members
abstract final class SecretCrypto {
  /// The length of every key.
  static const int keyLength = 32;

  /// The length of a GCM nonce.
  static const int nonceLength = 12;

  /// The length of a GCM tag.
  static const int tagLength = 16;

  /// The length of a key id (random, stored in clear next to what the key encrypted).
  static const int keyIdLength = 8;

  static final Random _random = Random.secure();

  /// [n] bytes from the platform's secure random source (four bytes per call of the source).
  static Uint8List randomBytes(int n) {
    final Uint8List b = Uint8List(n);
    for (int i = 0; i < n; i += 4) {
      int r = _random.nextInt(1 << 32);
      for (int j = i; j < i + 4 && j < n; j++) {
        b[j] = r & 0xff;
        r >>= 8;
      }
    }
    return b;
  }

  /// A new random key id.
  static Uint8List newKeyId() => randomBytes(keyIdLength);

  /// HMAC-SHA256 of [data] under [key].
  static Uint8List hmac(List<int> key, List<int> data) {
    final HMac mac = HMac(SHA256Digest(), 64)..init(KeyParameter(key is Uint8List ? key : Uint8List.fromList(key)));
    return mac.process(data is Uint8List ? data : Uint8List.fromList(data));
  }

  /// HKDF-SHA256 (RFC 5869): [length] bytes from [ikm], [salt] (none: zeros) and [info].
  static Uint8List hkdf(List<int> ikm, {List<int>? salt, required List<int> info, int length = keyLength}) {
    final Uint8List prk = hmac(salt ?? Uint8List(32), ikm);
    final BytesBuilder okm = BytesBuilder(copy: false);
    Uint8List t = Uint8List(0);
    for (int i = 1; okm.length < length; i++) {
      t = hmac(prk, [...t, ...info, i]);
      okm.add(t);
    }
    return Uint8List.fromList(okm.takeBytes().sublist(0, length));
  }

  /// HKDF with a text label as info (the labels of the key chain).
  static Uint8List derive(List<int> key, String label) => hkdf(key, info: utf8.encode('fluent_secrets $label'));

  /// AES-256-GCM: `nonce | ciphertext | tag` of [plaintext], bound to [aad]. A new random nonce unless [nonce] is
  /// given (tests only: a nonce must never be used twice with one key).
  static Uint8List seal(Uint8List key, Uint8List plaintext, {required Uint8List aad, Uint8List? nonce}) {
    _checkKey(key);
    final Uint8List n = nonce ?? randomBytes(nonceLength);
    final GCMBlockCipher gcm = GCMBlockCipher(AESEngine())..init(true, AEADParameters(KeyParameter(key), tagLength * 8, n, aad));
    final Uint8List body = gcm.process(plaintext);
    return Uint8List(nonceLength + body.length)
      ..setRange(0, nonceLength, n)
      ..setRange(nonceLength, nonceLength + body.length, body);
  }

  /// Opens a value of [seal]; null when it was changed, is too short, or was sealed with another key or AAD.
  static Uint8List? open(Uint8List key, Uint8List sealed, {required Uint8List aad}) {
    _checkKey(key);
    if (sealed.length < nonceLength + tagLength) return null;
    final GCMBlockCipher gcm = GCMBlockCipher(AESEngine())
      ..init(false, AEADParameters(KeyParameter(key), tagLength * 8, Uint8List.sublistView(sealed, 0, nonceLength), aad));
    try {
      return gcm.process(Uint8List.sublistView(sealed, nonceLength));
    } on InvalidCipherTextException {
      return null;
    } on ArgumentError {
      return null;
    }
  }

  /// Compares two byte lists in a time that does not depend on where they differ.
  static bool same(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    int d = 0;
    for (int i = 0; i < a.length; i++) {
      d |= a[i] ^ b[i];
    }
    return d == 0;
  }

  static void _checkKey(Uint8List key) {
    if (key.length != keyLength) throw ArgumentError.value(key.length, 'key length', 'must be $keyLength bytes');
  }
}

/// The keys derived from the store key: account ids are found by an HMAC of it, account keys are wrapped by it.
final class SecretStoreKeys {
  /// Derives the keys of the store key [storeKey].
  SecretStoreKeys(Uint8List storeKey)
    : _accountIdKey = SecretCrypto.derive(storeKey, 'account id'),
      _wrapKey = SecretCrypto.derive(storeKey, 'account key wrap'),
      _markKey = SecretCrypto.derive(storeKey, 'marks');

  final Uint8List _accountIdKey, _wrapKey, _markKey;
  final Map<String, Uint8List> _hashes = {};

  /// Account hashes kept at most (emptied when full: an app has a few accounts, a loop over generated ids must not grow
  /// it without bound).
  static const int maxHashes = 64;

  /// The stored form of an account id (the id itself is never stored in clear); kept per id.
  Uint8List accountHash(String accountId) {
    final Uint8List? known = _hashes[accountId];
    if (known != null) return known;
    if (_hashes.length >= maxHashes) _hashes.clear();
    return _hashes[accountId] = SecretCrypto.hmac(_accountIdKey, utf8.encode(accountId));
  }

  /// Account hashes kept now (tests).
  int get keptHashes => _hashes.length;

  /// A name of the store's own bookkeeping ([what] of the account [accountHash]: a lease, an import mark) that nobody
  /// can tell from the account hash stored in clear.
  Uint8List mark(Uint8List accountHash, String what) => SecretCrypto.hmac(_markKey, [...accountHash, 0, ...utf8.encode(what)]);

  /// Wraps the account key [key], bound to its [keyId].
  Uint8List wrapAccountKey(Uint8List key, {required Uint8List keyId}) => SecretCrypto.seal(_wrapKey, key, aad: _wrapAad(keyId));

  /// Unwraps an account key; null when it was wrapped by another store key or for another key id.
  Uint8List? unwrapAccountKey(Uint8List wrapped, {required Uint8List keyId}) {
    final Uint8List? key = SecretCrypto.open(_wrapKey, wrapped, aad: _wrapAad(keyId));
    return key != null && key.length == SecretCrypto.keyLength ? key : null;
  }

  /// Encrypts small store data that is not a value (the list of account ids), bound to [label].
  Uint8List seal(Uint8List plaintext, String label) => SecretCrypto.seal(_wrapKey, plaintext, aad: utf8.encode('fluent_secrets $label'));

  /// Opens what [seal] made; null when changed or sealed by another store key.
  Uint8List? open(Uint8List sealed, String label) => SecretCrypto.open(_wrapKey, sealed, aad: utf8.encode('fluent_secrets $label'));

  static Uint8List _wrapAad(Uint8List keyId) => Uint8List.fromList([...utf8.encode('fluent_secrets account key '), ...keyId]);
}

/// The keys derived from an account key (DEK): one encrypts values, one hashes names. The DEK itself is never used.
final class SecretAccountKeys {
  /// Derives the keys of the account key [dek].
  SecretAccountKeys(Uint8List dek) : valueKey = SecretCrypto.derive(dek, 'value'), nameKey = SecretCrypto.derive(dek, 'name') {
    derived++;
  }

  /// How many account keys were derived in this isolate (tests: account keys are kept, not derived per call).
  static int derived = 0;

  /// Encrypts the values (AES-256-GCM).
  final Uint8List valueKey;

  /// Hashes the names (HMAC-SHA256).
  final Uint8List nameKey;

  /// The stored form of a name.
  Uint8List nameHash(String name) => SecretCrypto.hmac(nameKey, utf8.encode(name));
}

/// What a stored value holds; the first byte of its plaintext.
enum SecretKind {
  /// A string.
  string,

  /// A JSON value (map, list, number, bool) as UTF-8 text.
  json,

  /// Bytes.
  bytes,
}

/// An opened value.
final class SecretPlain {
  /// An opened value of [kind].
  const SecretPlain(this.kind, this.payload);

  /// What it holds.
  final SecretKind kind;

  /// Its bytes (UTF-8 for string and JSON).
  final Uint8List payload;
}

/// The stored form of a value: `version (1) | key id (8) | nonce (12) | ciphertext | tag (16)`. The plaintext is
/// `kind (1) | payload`; the AAD binds version, key id, account and name, so a value moved to another name, account or
/// key, or a changed version byte, never opens.
// ignore: avoid_classes_with_only_static_members
abstract final class SecretValueCodec {
  /// The format written now.
  static const int version = 1;

  static const int _head = 1 + SecretCrypto.keyIdLength;

  /// Seals [payload] of [kind] for the account [account] (its hash) and the name [name] (its hash).
  static Uint8List seal(SecretAccountKeys keys, {required Uint8List keyId, required Uint8List account, required Uint8List name, required SecretKind kind, required Uint8List payload}) {
    final Uint8List plain = Uint8List(1 + payload.length)
      ..[0] = kind.index
      ..setRange(1, 1 + payload.length, payload);
    final Uint8List body = SecretCrypto.seal(keys.valueKey, plain, aad: _aad(version, keyId, account, name));
    return Uint8List(_head + body.length)
      ..[0] = version
      ..setRange(1, _head, keyId)
      ..setRange(_head, _head + body.length, body);
  }

  /// The id of the key that sealed [stored]; null when it is too short to hold one.
  static Uint8List? keyIdOf(Uint8List stored) => stored.length < _head ? null : Uint8List.fromList(stored.sublist(1, _head));

  /// Opens a value of [seal]; null when its version is unknown, it was changed, or it belongs to another key,
  /// account or name.
  static SecretPlain? open(SecretAccountKeys keys, Uint8List stored, {required Uint8List account, required Uint8List name}) {
    if (stored.length < _head + SecretCrypto.nonceLength + SecretCrypto.tagLength + 1 || stored[0] != version) return null;
    final Uint8List keyId = Uint8List.sublistView(stored, 1, _head);
    final Uint8List? plain = SecretCrypto.open(keys.valueKey, Uint8List.sublistView(stored, _head), aad: _aad(stored[0], keyId, account, name));
    if (plain == null || plain.isEmpty || plain[0] >= SecretKind.values.length) return null;
    return SecretPlain(SecretKind.values[plain[0]], Uint8List.sublistView(plain, 1));
  }

  static Uint8List _aad(int version, Uint8List keyId, Uint8List account, Uint8List name) {
    final BytesBuilder b = BytesBuilder(copy: false)
      ..addByte(version)
      ..add(keyId)
      ..addByte(account.length)
      ..add(account)
      ..addByte(name.length)
      ..add(name);
    return b.takeBytes();
  }
}
