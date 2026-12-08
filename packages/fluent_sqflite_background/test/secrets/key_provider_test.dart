// Key providers of the secrets store: `memory()` and `fromKey()`. A provider tells a key that is gone (final:
// `missing`) from a failure that may pass (the store retries), never treats a passing failure as lost, makes a key only
// when asked to create one, checks that its storage kept the key it made, and never puts key bytes into messages.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:fluent_sqflite/fluent_sqflite.dart';
import 'package:fluent_sqflite_background/fluent_sqflite_background.dart';
import 'package:fluent_sqflite_background/src/secrets/fluent_secret_crypto.dart';
import 'package:flutter_test/flutter_test.dart';

/// A storage for `fromKey` that counts its calls and can lose, refuse or fail.
class FakeStorage {
  Uint8List? key;
  int reads = 0, stores = 0, deletes = 0;
  bool keeps = true;
  Object? failWith;

  Future<Uint8List?> read() async {
    reads++;
    if (failWith != null) throw failWith!;
    return key;
  }

  Future<void> store(Uint8List k) async {
    stores++;
    if (failWith != null) throw failWith!;
    if (keeps) key = Uint8List.fromList(k);
  }

  Future<void> delete() async {
    deletes++;
    key = null;
  }

  FluentKeyProvider provider() => FluentKeyProvider.fromKey(read: read, store: store, delete: delete);
}

TypeMatcher<FluentKeyException> missing(bool m) => isA<FluentKeyException>().having((FluentKeyException e) => e.missing, 'missing', m);

void main() {
  final Uint8List storeKey = SecretCrypto.randomBytes(32);

  test('randomKey gives 32 new random bytes every time', () {
    expect(FluentKeyProvider.randomKey(), hasLength(32));
    expect(FluentKeyProvider.randomKey(), isNot(FluentKeyProvider.randomKey()));
  });

  group('memory()', () {
    test('a wrapped key comes back, and the wrapped bytes are not the key', () async {
      final FluentKeyProvider p = FluentKeyProvider.memory(FluentKeyProvider.randomKey());
      final Uint8List w = await p.wrap(storeKey, create: false);
      expect(base64Encode(w), isNot(contains(base64Encode(storeKey))));
      expect(await p.unwrap(w), storeKey);
      expect(p.id, 'memory');
    });

    test('a key wrapped by another provider is a missing key, not a passing failure', () async {
      final Uint8List w = await FluentKeyProvider.memory(FluentKeyProvider.randomKey()).wrap(storeKey, create: false);
      await expectLater(FluentKeyProvider.memory(FluentKeyProvider.randomKey()).unwrap(w), throwsA(missing(true)));
    });

    test('after forget the key is missing until a create makes a new one; old wraps stay missing', () async {
      final FluentKeyProvider p = FluentKeyProvider.memory(FluentKeyProvider.randomKey());
      final Uint8List old = await p.wrap(storeKey, create: false);
      await p.forget();
      await expectLater(p.unwrap(old), throwsA(missing(true)));
      await expectLater(p.wrap(storeKey, create: false), throwsA(missing(true)), reason: 'a task never makes a key');
      final Uint8List fresh = await p.wrap(storeKey, create: true);
      expect(await p.unwrap(fresh), storeKey);
      await expectLater(p.unwrap(old), throwsA(missing(true)));
    });

    test('a key that is not 32 bytes is refused when the provider is made', () {
      expect(() => FluentKeyProvider.memory(Uint8List(16)), throwsA(isA<FluentArgumentException>()));
    });
  });

  group('fromKey()', () {
    test('the first create makes and stores one key; later wraps and unwraps only read it', () async {
      final FakeStorage s = FakeStorage();
      final FluentKeyProvider p = s.provider();
      final Uint8List w1 = await p.wrap(storeKey, create: true);
      final Uint8List w2 = await p.wrap(storeKey, create: true);
      expect(s.stores, 1, reason: 'an existing key is never replaced');
      expect(s.key, hasLength(32));
      expect(await p.unwrap(w1), storeKey);
      expect(await p.unwrap(w2), storeKey);
      expect(p.id, 'fromKey');
    });

    test('without create, a storage with no key is a missing key and nothing is stored', () async {
      final FakeStorage s = FakeStorage();
      await expectLater(s.provider().wrap(storeKey, create: false), throwsA(missing(true)));
      expect(s.stores, 0);
    });

    test('a deleted or replaced key is missing for the old wraps', () async {
      final FakeStorage s = FakeStorage();
      final FluentKeyProvider p = s.provider();
      final Uint8List w = await p.wrap(storeKey, create: true);
      await p.forget();
      expect(s.deletes, 1);
      await expectLater(p.unwrap(w), throwsA(missing(true)));
      s.key = FluentKeyProvider.randomKey();
      await expectLater(p.unwrap(w), throwsA(missing(true)));
    });

    test('a storage that did not keep the key it was given is a passing failure, never a key', () async {
      final FakeStorage s = FakeStorage()..keeps = false;
      await expectLater(s.provider().wrap(storeKey, create: true), throwsA(missing(false)));
    });

    test('an error of the storage is a passing failure with the error as cause', () async {
      final FakeStorage s = FakeStorage();
      final FluentKeyProvider p = s.provider();
      final Uint8List w = await p.wrap(storeKey, create: true);
      s.failWith = StateError('keychain busy');
      await expectLater(p.unwrap(w), throwsA(missing(false).having((FluentKeyException e) => e.cause, 'cause', isA<StateError>())));
      await expectLater(p.wrap(storeKey, create: true), throwsA(missing(false)));
      s.failWith = null;
      expect(await p.unwrap(w), storeKey, reason: 'the key was never lost');
    });

    test('a stored key of the wrong length is a passing failure with a hint, never treated as lost', () async {
      final FakeStorage s = FakeStorage()..key = Uint8List(16);
      final FluentKeyException e = await s.provider().unwrap(Uint8List(60)).then<FluentKeyException>((_) => fail('no error'), onError: (Object e) => e as FluentKeyException);
      expect(e.missing, isFalse);
      expect(e.hint, contains('32'));
    });

    test('the codes say what happened, and no key bytes appear in a message', () async {
      final FakeStorage s = FakeStorage();
      final FluentKeyProvider p = s.provider();
      final Uint8List w = await p.wrap(storeKey, create: true);
      final Uint8List kept = s.key!;
      s.key = FluentKeyProvider.randomKey();
      final FluentKeyException lost = await p.unwrap(w).then<FluentKeyException>((_) => fail('no error'), onError: (Object e) => e as FluentKeyException);
      expect(lost.code, FluentErrorCode.secretsKeyLost);
      expect(FluentKeyException('busy').code, FluentErrorCode.secretsUnavailable);
      final String text = '$lost';
      for (final Uint8List k in [kept, s.key!, storeKey]) {
        expect(text, isNot(contains(base64Encode(k))));
        expect(text, isNot(contains(k.join(','))));
      }
    });
  });
}
