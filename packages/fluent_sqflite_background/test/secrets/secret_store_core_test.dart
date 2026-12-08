// The core of the secrets store on a real file: the store key made once (also when two app connections start at the
// same time), a background task that never makes a key, values per account and name, expiry, the epoch of a
// sign-out, other connections' writes seen through `data_version`, leases taken over after they expire, and nothing
// readable in the file. Two connections to one file stand for the app and a background isolate.
@Timeout(Duration(seconds: 30))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fluent_sqflite_background/fluent_sqflite_background.dart';
import 'package:fluent_sqflite_background/src/secrets/fluent_secret_crypto.dart';
import 'package:fluent_sqflite_background/src/secrets/fluent_secret_store_core.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';

import 'secret_test_helpers.dart';

void main() {
  setUpFluentTests();

  late String path;
  final List<Database> opened = [];
  final FluentTestClock clock = FluentTestClock();

  setUp(() async {
    path = '${await databaseFactory.getDatabasesPath()}/secrets_${DateTime.now().microsecondsSinceEpoch}.db';
  });

  tearDown(() async {
    clock.reset();
    for (final Database d in opened) {
      await d.close();
    }
    opened.clear();
  });

  Future<SecretStoreCore> core(FluentKeyProvider p, {bool app = true}) async {
    final Database db = await databaseFactory.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
    opened.add(db);
    return SecretStoreCore.open(db, p, app: app);
  }

  Future<int> count(SecretStoreCore c, String table) async => Sqflite.firstIntValue(await c.db.rawQuery('SELECT COUNT(*) FROM "$table"'))!;

  group('the store key', () {
    test('the app makes it once; a second connection unwraps it and makes none', () async {
      final CountingProvider p = CountingProvider(FluentKeyProvider.memory(FluentKeyProvider.randomKey()));
      final SecretStoreCore a = await core(p);
      expect(a.state, FluentSecretsState.ready);
      expect(p.creates, 1);
      final SecretStoreCore b = await core(p);
      expect(b.state, FluentSecretsState.ready);
      expect(p.creates, 1, reason: 'the key is made once');
      expect(p.unwraps, 1, reason: 'the second connection only unwraps');
      expect(await count(a, 'keys'), 1);
    });

    test('a background task on a new store finds no key and makes nothing', () async {
      final CountingProvider p = CountingProvider(FluentKeyProvider.memory(FluentKeyProvider.randomKey()));
      final SecretStoreCore task = await core(p, app: false);
      expect(task.state, FluentSecretsState.noKey);
      expect(p.wraps, 0);
      expect(await count(task, 'keys'), 0);
      expect(await task.read('me', 'token'), isNull);
      await expectLater(task.write('me', {'token': text('t')}), throwsA(isA<FluentKeyException>()));
    });

    test('two app connections starting at once make one store key and read each other', () async {
      final CountingProvider p = CountingProvider(FluentKeyProvider.memory(FluentKeyProvider.randomKey()));
      final List<SecretStoreCore> both = await Future.wait([core(p), core(p)]);
      expect(await count(both[0], 'keys'), 1);
      expect(p.creates, 1);
      await both[0].write('me', {'token': text('from a')});
      expect(asText(await both[1].read('me', 'token')), 'from a');
    });

    test('another key is a lost key and an unreachable one is unavailable; nothing is deleted', () async {
      final SecretStoreCore app = await core(FluentKeyProvider.memory(FluentKeyProvider.randomKey()));
      await app.write('me', {'token': text('t')});
      final SecretStoreCore other = await core(FluentKeyProvider.memory(FluentKeyProvider.randomKey()), app: false);
      expect(other.state, FluentSecretsState.keyLost);
      expect(await other.read('me', 'token'), isNull);
      final CountingProvider busy = CountingProvider(FluentKeyProvider.memory(FluentKeyProvider.randomKey()))..failWith = StateError('keystore busy');
      final SecretStoreCore third = await core(busy, app: false);
      expect(third.state, FluentSecretsState.unavailable);
      expect(await count(app, 'keys'), 1);
      expect(await count(app, 'secret_values'), 1);
      expect(asText(await app.read('me', 'token')), 't');
    });
  });

  group('values', () {
    test('every kind comes back; null deletes; several values are written in one transaction', () async {
      final SecretStoreCore c = await core(FluentKeyProvider.memory(FluentKeyProvider.randomKey()));
      await c.write('me', {'token': text('a'), 'json': SecretPlain(SecretKind.json, Uint8List.fromList(utf8.encode('{"x":1}'))), 'raw': SecretPlain(SecretKind.bytes, Uint8List.fromList([0, 255]))});
      expect(asText(await c.read('me', 'token')), 'a');
      expect((await c.read('me', 'json'))!.plain.kind, SecretKind.json);
      expect((await c.read('me', 'raw'))!.plain.payload, [0, 255]);
      await c.write('me', {'token': null, 'raw': text('b')});
      expect(await c.read('me', 'token'), isNull);
      expect(asText(await c.read('me', 'raw')), 'b');
      expect(await c.names('me'), unorderedEquals(['json', 'raw']));
      expect(await c.read('nobody', 'token'), isNull);
    });

    test('a value read as expired once its time has passed', () async {
      final SecretStoreCore c = await core(FluentKeyProvider.memory(FluentKeyProvider.randomKey()));
      await c.write('me', {'token': text('a')}, expiresAt: clock.now.add(const Duration(minutes: 5)));
      final SecretRecord? r = await c.read('me', 'token');
      expect(asText(r), 'a');
      expect(r!.expiresAt, isNotNull);
      clock.advance(const Duration(minutes: 6));
      expect(await c.read('me', 'token'), isNull);
    });

    test('accounts keep their values apart and are listed by their ids', () async {
      final SecretStoreCore c = await core(FluentKeyProvider.memory(FluentKeyProvider.randomKey()));
      await c.write('user_1', {'token': text('one')});
      await c.write('user_2', {'token': text('two')});
      expect(asText(await c.read('user_1', 'token')), 'one');
      expect(asText(await c.read('user_2', 'token')), 'two');
      expect(await c.accounts(), unorderedEquals(['user_1', 'user_2']));
      await c.removeAccount('user_1');
      expect(await c.read('user_1', 'token'), isNull);
      expect(await c.accounts(), ['user_2']);
      expect(await count(c, 'secret_values'), 1);
    });

    test('a write of another connection is seen at once (data_version), also a removed and re-made account', () async {
      final FluentKeyProvider p = FluentKeyProvider.memory(FluentKeyProvider.randomKey());
      final SecretStoreCore app = await core(p), task = await core(p, app: false);
      await app.write('me', {'token': text('1')});
      expect(asText(await task.read('me', 'token')), '1');
      await app.write('me', {'token': text('2')});
      expect(asText(await task.read('me', 'token')), '2');
      await app.removeAccount('me');
      await app.write('me', {'token': text('3')});
      expect(asText(await task.read('me', 'token')), '3', reason: 'the new account key is found, not the cached old one');
    });

    test('nothing in the file shows a value, a name or an account id', () async {
      final SecretStoreCore c = await core(FluentKeyProvider.memory(FluentKeyProvider.randomKey()));
      await c.write('alice@example.com', {'refresh_token_name': text('SECRET-VALUE-123')});
      for (final Database d in opened) {
        await d.close();
      }
      opened.clear();
      final String all = [for (final String f in [path, '$path-wal', '$path-journal']) if (File(f).existsSync()) latin1.decode(File(f).readAsBytesSync())].join();
      expect(all, isNotEmpty);
      for (final String s in ['SECRET-VALUE-123', 'refresh_token_name', 'alice@example.com']) {
        expect(all, isNot(contains(s)));
      }
    });
  });

  group('epoch and leases', () {
    test('a write that started before a sign-out is dropped; the sign-out deletes the values', () async {
      final FluentKeyProvider p = FluentKeyProvider.memory(FluentKeyProvider.randomKey());
      final SecretStoreCore app = await core(p), task = await core(p, app: false);
      await app.write('me', {'token': text('old'), 'refresh': text('r')});
      final int epoch = await task.epoch('me');
      await app.signOut('me');
      expect(await task.write('me', {'token': text('refreshed')}, ifEpoch: epoch), isFalse);
      expect(await app.read('me', 'token'), isNull);
      expect(await app.read('me', 'refresh'), isNull);
      expect(await app.epoch('me'), epoch + 1);
      expect(await app.write('me', {'token': text('new')}, ifEpoch: epoch + 1), isTrue);
      expect(asText(await task.read('me', 'token')), 'new');
    });

    test('a lease is held by one owner until it ends or expires', () async {
      final FluentKeyProvider p = FluentKeyProvider.memory(FluentKeyProvider.randomKey());
      final SecretStoreCore a = await core(p), b = await core(p);
      expect(await a.tryLease('refresh:me', const Duration(seconds: 30)), isTrue);
      expect(await a.tryLease('refresh:me', const Duration(seconds: 30)), isTrue, reason: 'the owner may renew it');
      expect(await b.tryLease('refresh:me', const Duration(seconds: 30)), isFalse);
      clock.advance(const Duration(seconds: 31));
      expect(await b.tryLease('refresh:me', const Duration(seconds: 30)), isTrue, reason: 'an expired lease is taken over');
      await b.endLease('refresh:me');
      expect(await a.tryLease('refresh:me', const Duration(seconds: 30)), isTrue);
    });
  });
}
