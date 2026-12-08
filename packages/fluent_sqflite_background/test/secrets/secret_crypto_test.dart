// The crypto of the secrets store: HMAC, HKDF and AES-GCM against published vectors, the value format (AAD, kind,
// version, key id) and the key chain (store key → account keys). A value must never open under another name, account,
// key or version, and a changed byte must never open at all.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:fluent_sqflite_background/src/secrets/fluent_secret_crypto.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List hex(String s) => Uint8List.fromList([for (int i = 0; i < s.length; i += 2) int.parse(s.substring(i, i + 2), radix: 16)]);

String toHex(List<int> b) => b.map((int x) => x.toRadixString(16).padLeft(2, '0')).join();

Uint8List bytes(String s) => Uint8List.fromList(utf8.encode(s));

void main() {
  group('primitives', () {
    test('HMAC-SHA256 gives the RFC 4231 value (test case 2)', () {
      expect(toHex(SecretCrypto.hmac(bytes('Jefe'), bytes('what do ya want for nothing?'))), '5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843');
    });

    test('HKDF-SHA256 gives the RFC 5869 value (test case 1)', () {
      final Uint8List okm = SecretCrypto.hkdf(hex('0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b'), salt: hex('000102030405060708090a0b0c'), info: hex('f0f1f2f3f4f5f6f7f8f9'), length: 42);
      expect(toHex(okm), '3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865');
    });

    test('AES-256-GCM gives the values of the GCM specification (test cases 13 and 14)', () {
      final Uint8List key = Uint8List(32), nonce = Uint8List(12), noAad = Uint8List(0);
      expect(toHex(SecretCrypto.seal(key, Uint8List(0), aad: noAad, nonce: nonce)), '${'00' * 12}530f8afbc74536b9a963b4f1c4cb738b');
      final Uint8List sealed = SecretCrypto.seal(key, Uint8List(16), aad: noAad, nonce: nonce);
      expect(toHex(sealed), '${'00' * 12}cea7403d4d606b6e074ec5d3baf39d18d0d1c8a799996bf0265b98b5d48ab919');
      expect(SecretCrypto.open(key, sealed, aad: noAad), Uint8List(16));
    });

    test('a sealed value opens only with its key and its AAD, and every changed byte is refused', () {
      final Uint8List key = SecretCrypto.randomBytes(32), aad = bytes('token');
      final Uint8List sealed = SecretCrypto.seal(key, bytes('secret value'), aad: aad);
      expect(utf8.decode(SecretCrypto.open(key, sealed, aad: aad)!), 'secret value');
      expect(SecretCrypto.open(SecretCrypto.randomBytes(32), sealed, aad: aad), isNull, reason: 'another key');
      expect(SecretCrypto.open(key, sealed, aad: bytes('refresh')), isNull, reason: 'another AAD');
      for (int i = 0; i < sealed.length; i++) {
        final Uint8List changed = Uint8List.fromList(sealed)..[i] ^= 1;
        expect(SecretCrypto.open(key, changed, aad: aad), isNull, reason: 'byte $i changed');
      }
      expect(SecretCrypto.open(key, sealed.sublist(0, 20), aad: aad), isNull, reason: 'too short');
      expect(SecretCrypto.open(key, Uint8List(0), aad: aad), isNull, reason: 'empty');
    });

    test('every seal takes a new random nonce', () {
      final Uint8List key = SecretCrypto.randomBytes(32);
      final Set<String> nonces = {for (int i = 0; i < 200; i++) toHex(SecretCrypto.seal(key, bytes('x'), aad: Uint8List(0)).sublist(0, 12))};
      expect(nonces, hasLength(200));
      expect(SecretCrypto.randomBytes(32), isNot(SecretCrypto.randomBytes(32)));
      expect(SecretCrypto.randomBytes(7), hasLength(7));
    });

    test('a key of the wrong length is refused before any use', () {
      expect(() => SecretCrypto.seal(Uint8List(16), bytes('x'), aad: Uint8List(0)), throwsArgumentError);
      expect(() => SecretCrypto.open(Uint8List(31), Uint8List(40), aad: Uint8List(0)), throwsArgumentError);
    });
  });

  group('key chain', () {
    test('the keys of a store and of an account are derived apart and stay the same for the same key', () {
      final Uint8List storeKey = SecretCrypto.randomBytes(32), dek = SecretCrypto.randomBytes(32);
      final SecretStoreKeys s1 = SecretStoreKeys(storeKey), s2 = SecretStoreKeys(Uint8List.fromList(storeKey));
      expect(s1.accountHash('user_42'), s2.accountHash('user_42'));
      expect(s1.accountHash('user_42'), isNot(s1.accountHash('user_43')));
      expect(s1.accountHash('user_42'), isNot(SecretStoreKeys(SecretCrypto.randomBytes(32)).accountHash('user_42')));
      final SecretAccountKeys a = SecretAccountKeys(dek), b = SecretAccountKeys(SecretCrypto.randomBytes(32));
      expect(a.valueKey, isNot(a.nameKey));
      expect(a.valueKey, isNot(dek), reason: 'the DEK itself is never used as a key');
      expect(a.nameHash('token'), SecretAccountKeys(Uint8List.fromList(dek)).nameHash('token'));
      expect(a.nameHash('token'), isNot(b.nameHash('token')), reason: 'names of two accounts never match');
      expect(a.nameHash('token'), isNot(a.nameHash('refresh')));
    });

    test('an account key wrapped by the store key opens only with that store key and that key id', () {
      final SecretStoreKeys store = SecretStoreKeys(SecretCrypto.randomBytes(32));
      final Uint8List dek = SecretCrypto.randomBytes(32), id = SecretCrypto.newKeyId();
      final Uint8List wrapped = store.wrapAccountKey(dek, keyId: id);
      expect(toHex(wrapped), isNot(contains(toHex(dek))));
      expect(store.unwrapAccountKey(wrapped, keyId: id), dek);
      expect(store.unwrapAccountKey(wrapped, keyId: SecretCrypto.newKeyId()), isNull);
      expect(SecretStoreKeys(SecretCrypto.randomBytes(32)).unwrapAccountKey(wrapped, keyId: id), isNull);
    });
  });

  group('value format', () {
    final SecretStoreKeys store = SecretStoreKeys(SecretCrypto.randomBytes(32));
    final Uint8List keyId = SecretCrypto.newKeyId();
    final SecretAccountKeys account = SecretAccountKeys(SecretCrypto.randomBytes(32));
    final Uint8List me = store.accountHash('me');

    Uint8List seal(String name, SecretKind kind, Uint8List payload) =>
        SecretValueCodec.seal(account, keyId: keyId, account: me, name: account.nameHash(name), kind: kind, payload: payload);

    test('every kind comes back as written, the empty value too', () {
      for (final SecretKind kind in SecretKind.values) {
        for (final Uint8List payload in [Uint8List(0), bytes('eyJhbGciOi.payload.sig'), SecretCrypto.randomBytes(3000)]) {
          final SecretPlain? p = SecretValueCodec.open(account, seal('token', kind, payload), account: me, name: account.nameHash('token'));
          expect(p?.kind, kind);
          expect(p?.payload, payload);
        }
      }
    });

    test('the stored bytes carry the version and the key id in clear, never the value', () {
      final Uint8List v = seal('token', SecretKind.string, bytes('my-access-token'));
      expect(v[0], SecretValueCodec.version);
      expect(SecretValueCodec.keyIdOf(v), keyId);
      expect(latin1.decode(v, allowInvalid: true), isNot(contains('my-access-token')));
    });

    test('a value moved to another name or another account, or opened with another key id, does not open', () {
      final Uint8List v = seal('token', SecretKind.string, bytes('t1'));
      expect(SecretValueCodec.open(account, v, account: me, name: account.nameHash('refresh')), isNull, reason: 'another name');
      expect(SecretValueCodec.open(account, v, account: store.accountHash('other'), name: account.nameHash('token')), isNull, reason: 'another account');
      final Uint8List otherId = Uint8List.fromList(v)..setRange(1, 1 + SecretCrypto.keyIdLength, SecretCrypto.newKeyId());
      expect(SecretValueCodec.open(account, otherId, account: me, name: account.nameHash('token')), isNull, reason: 'another key id');
      expect(SecretValueCodec.open(SecretAccountKeys(SecretCrypto.randomBytes(32)), v, account: me, name: account.nameHash('token')), isNull, reason: 'another key');
    });

    test('an unknown version, a short value or an unknown kind is not opened (never guessed)', () {
      final Uint8List v = seal('token', SecretKind.string, bytes('t1'));
      expect(SecretValueCodec.open(account, Uint8List.fromList(v)..[0] = 99, account: me, name: account.nameHash('token')), isNull);
      expect(SecretValueCodec.open(account, v.sublist(0, 5), account: me, name: account.nameHash('token')), isNull);
      expect(SecretValueCodec.keyIdOf(v.sublist(0, 3)), isNull);
      expect(SecretValueCodec.open(account, Uint8List(0), account: me, name: account.nameHash('token')), isNull);
    });
  });
}
