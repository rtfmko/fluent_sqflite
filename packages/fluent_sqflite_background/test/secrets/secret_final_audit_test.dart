// The final audit of the secrets store (2026-12-08: core, public API, native bridge): a values table dropped from
// outside repaired inside `update` (no deadlock), a rotation whose new wrap cannot be stored tried again, a key lease
// left by a killed app waited for once, lease names and import marks bound to the store key, one provider try per
// call while not ready, watches that do not multiply checks, epochs dropped with a new store key, `deleteStore` /
// `reset` / `open` with new settings serialized against running calls, open errors typed, `states` from the first
// open, overlapping background runs, sessions that a passing failure does not end, `importOnce` refused before its
// read, deletes that make no account, and a task that opens during a rotation.
@Timeout(Duration(seconds: 60))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fluent_sqflite/diagnostics.dart';
import 'package:fluent_sqflite/fluent_sqflite.dart';
// ignore: implementation_imports
import 'package:fluent_sqflite/src/internal.dart' show FluentClock, FluentLog;
import 'package:fluent_sqflite_background/fluent_sqflite_background.dart';
import 'package:fluent_sqflite_background/src/secrets/fluent_secret_crypto.dart';
import 'package:fluent_sqflite_background/src/secrets/fluent_secret_store_core.dart';
import 'package:fluent_sqflite_background/src/secrets/fluent_secrets.dart' show secretsInBackground, secretsResetForTests;
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';

import 'secret_test_helpers.dart';

/// A provider whose key lives in [kek] (forget really deletes it), with gates on unwrap and forget.
class VaultProvider extends FluentKeyProvider {
  VaultProvider({this.vaultId = 'vault'});

  final String vaultId;
  Uint8List? kek;
  Completer<void>? unwrapGate, forgetGate;
  final Completer<void> unwrapping = Completer<void>();
  late final FluentKeyProvider _inner = FluentKeyProvider.fromKey(
    read: () async => kek,
    store: (Uint8List k) async => kek = k,
    delete: () async {
      final Completer<void>? g = forgetGate;
      if (g != null) await g.future;
      kek = null;
    },
    id: vaultId,
  );

  @override
  String get id => vaultId;

  @override
  Future<Uint8List> wrap(Uint8List key, {required bool create}) => _inner.wrap(key, create: create);

  @override
  Future<Uint8List> unwrap(Uint8List wrapped) async {
    if (!unwrapping.isCompleted) unwrapping.complete();
    final Completer<void>? g = unwrapGate;
    if (g != null) await g.future;
    return _inner.unwrap(wrapped);
  }

  @override
  Future<void> forget() => _inner.forget();
}

void main() {
  setUpFluentTests();

  late String dir;
  final FluentTestClock clock = FluentTestClock();
  final List<Database> others = [];
  final List<FluentIssue> issues = [];
  StreamSubscription<FluentIssue>? listener;

  setUp(() async {
    dir = '${await databaseFactory.getDatabasesPath()}/secrets_final_${DateTime.now().microsecondsSinceEpoch}';
    await Directory(dir).create(recursive: true);
    SecretStoreCore.retryPauses = const [Duration(milliseconds: 1), Duration(milliseconds: 1), Duration(milliseconds: 1)];
    FluentLog.forgetIssues();
    issues.clear();
    listener = FluentDb.onIssue().listen(issues.add);
  });

  tearDown(() async {
    await listener?.cancel();
    await secretsResetForTests();
    for (final Database d in others) {
      await d.close();
    }
    others.clear();
    SecretStoreCore.retryPauses = SecretStoreCore.defaultRetryPauses;
    SecretStoreCore.keyWait = SecretStoreCore.defaultKeyWait;
    clock.reset();
  });

  String file() => '$dir/${FluentSecrets.fileName}';

  Future<Database> raw() async {
    final Database db = await databaseFactory.openDatabase(file(), options: OpenDatabaseOptions(singleInstance: false));
    others.add(db);
    return db;
  }

  /// A connection as the store opens it (it waits for a busy file).
  Future<Database> store() async {
    final Database db = await SecretStoreCore.openFile(file());
    others.add(db);
    return db;
  }

  Future<SecretStoreCore> other(FluentKeyProvider p, {bool app = false}) async => SecretStoreCore.open(await store(), p, app: app);

  group('core', () {
    test('update repairs a values table dropped from outside instead of waiting for itself', () async {
      await FluentSecrets.open(keyProvider: newProvider(), directory: dir);
      await FluentSecrets.write('a', '1');
      await (await raw()).execute('DROP TABLE "secret_values"');
      final Map<String, Object?> after = await FluentSecrets.main.update((_) => {'b': '2'}).timeout(const Duration(seconds: 5));
      expect(after, {'b': '2'});
      expect(issues.map((FluentIssue i) => i.kind), contains(FluentIssueKind.secretsRepaired));
    });

    test('a rotation whose new wrap cannot be stored keeps the key and stores the wrap on the next call', () async {
      final VaultProvider p = VaultProvider();
      await FluentSecrets.open(keyProvider: p, directory: dir);
      await FluentSecrets.write('token', 't');
      final Database db = await raw();
      await db.execute('CREATE TRIGGER "no_update" BEFORE UPDATE ON "keys" BEGIN SELECT RAISE(ABORT, \'disk full\'); END');
      await expectLater(FluentSecrets.rotateKey(), throwsA(isA<FluentException>()));
      await db.execute('DROP TRIGGER "no_update"');
      expect(await FluentSecrets.read('token'), 't', reason: 'the next call stores the new wrap');
      await FluentSecrets.close();
      expect(await FluentSecrets.open(keyProvider: p, directory: dir), FluentSecretsState.ready);
      expect(await FluentSecrets.read('token'), 't');
    });

    test('a key lease left by a killed app is waited for once; later calls do not wait again until it runs out', () async {
      clock.set(DateTime.utc(2026, 12, 8, 12));
      SecretStoreCore.keyWait = const Duration(milliseconds: 400);
      final CountingProvider p = newProvider();
      final SecretStoreCore task = await other(p); // makes the schema; no key yet
      expect(task.state, FluentSecretsState.noKey);
      await (await raw()).insert('"leases"', {'"name"': SecretStoreCore.keyLease, '"owner"': 'dead', '"until"': FluentClock.millis + 120000});
      expect(await FluentSecrets.open(keyProvider: p, directory: dir), FluentSecretsState.unavailable);
      final Stopwatch sw = Stopwatch()..start();
      for (int i = 0; i < 5; i++) {
        expect(await FluentSecrets.state(), FluentSecretsState.unavailable);
      }
      expect(sw.elapsed, lessThan(const Duration(milliseconds: 400)), reason: 'five calls would wait 2 s');
      clock.advance(const Duration(minutes: 3));
      expect(await FluentSecrets.state(), FluentSecretsState.ready, reason: 'the dead lease ran out');
    });

    test('lease names and import marks cannot be told from the account hash stored in clear', () async {
      await FluentSecrets.open(keyProvider: newProvider(), directory: dir);
      await FluentSecrets.write('token', 't');
      final Database db = await raw();
      final Uint8List hash = (await db.rawQuery('SELECT "account" FROM "accounts"')).single['account']! as Uint8List;
      String? lease;
      await FluentSecrets.refresh('token', stale: 't', fetch: (_) async {
        lease = (await db.rawQuery('''SELECT "name" FROM "leases" WHERE "name" LIKE 'refresh:%' ''')).single['name']! as String;
        return 'n';
      });
      expect(lease, isNotNull);
      expect(lease, isNot('refresh:${base64Url.encode(SecretCrypto.hmac(hash, utf8.encode('token')).sublist(0, 16))}'));
      await FluentSecrets.main.importOnce('old', () async => {'x': '1'});
      final Uint8List mark = (await db.rawQuery('SELECT "mark" FROM "imports"')).single['mark']! as Uint8List;
      expect(SecretCrypto.same(mark, SecretCrypto.hmac(hash, utf8.encode('import:old'))), isFalse);
      bool again = false;
      await FluentSecrets.main.importOnce('old', () async {
        again = true;
        return {'x': '2'};
      });
      expect(again, isFalse, reason: 'the mark still works');
    });

    test('while the key cannot be reached, each call asks the provider once (the retries were spent getting there)', () async {
      final CountingProvider p = newProvider();
      await FluentSecrets.open(keyProvider: p, directory: dir);
      await FluentSecrets.write('token', 't');
      await FluentSecrets.close();
      p.failWith = StateError('keychain locked');
      expect(await FluentSecrets.state(), FluentSecretsState.unavailable);
      final int before = p.unwraps;
      for (int i = 0; i < 3; i++) {
        expect(await FluentSecrets.read('token'), isNull);
      }
      expect(p.unwraps - before, 3);
      p.failWith = null;
      expect(await FluentSecrets.read('token'), 't');
    });

    test('watches of a store that is not ready ask the provider once per try, not once more per watcher', () async {
      clock.set(DateTime.utc(2026, 12, 8, 12));
      final CountingProvider p = newProvider();
      await FluentSecrets.open(keyProvider: p, directory: dir, config: const FluentSecretsConfig(watchInterval: Duration(milliseconds: 10)));
      await FluentSecrets.write('token', 't');
      await FluentSecrets.close();
      p.failWith = StateError('keychain locked');
      final StreamSubscription<String?> a = FluentSecrets.watch('token').listen((_) {});
      final StreamSubscription<String?> b = FluentSecrets.watch('token').listen((_) {});
      await Future<void>.delayed(const Duration(milliseconds: 60));
      final int before = p.unwraps;
      clock.advance(const Duration(seconds: 31));
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(p.unwraps - before, 1);
      await a.cancel();
      await b.cancel();
    });

    test('a new store key drops the epochs it raised the base over', () async {
      await FluentSecrets.open(keyProvider: newProvider(), directory: dir);
      await FluentSecrets.write('token', 't');
      await FluentSecrets.signOut();
      await FluentSecrets.account('other').remove();
      expect(Sqflite.firstIntValue(await (await raw()).rawQuery('SELECT COUNT(*) FROM "epochs"')), 2);
      await secretsResetForTests();
      expect(await FluentSecrets.open(keyProvider: newProvider(), directory: dir), FluentSecretsState.ready, reason: 'a lost key replaced');
      expect(Sqflite.firstIntValue(await (await raw()).rawQuery('SELECT COUNT(*) FROM "epochs"')), 0);
    });

    test('a task that opens while the app rotates the key gets the new wrap, never keyLost', () async {
      final VaultProvider app = VaultProvider();
      await FluentSecrets.open(keyProvider: app, directory: dir);
      await FluentSecrets.write('token', 't');
      final VaultProvider task = VaultProvider()..unwrapGate = Completer<void>();
      final Future<SecretStoreCore> opening = other(task);
      await task.unwrapping.future; // the task read the old slot and unwraps it
      await FluentSecrets.rotateKey(); // the old key is forgotten
      task.kek = app.kek; // the same platform key store
      task.unwrapGate!.complete();
      final SecretStoreCore core = await opening;
      expect(core.state, FluentSecretsState.ready);
      expect(asText(await core.read('main', 'token')), 't');
      expect(issues.map((FluentIssue i) => i.kind), isNot(contains(FluentIssueKind.secretsKeyLost)));
    });
  });

  group('costs', () {
    late StatementCounter sql;

    setUp(() async => sql = await StatementCounter.install());
    tearDown(() => sql.uninstall());

    test('a lease is taken in at most 2 statements', () async {
      final SecretStoreCore core = await other(newProvider(), app: true);
      sql.reset();
      expect(await core.tryLease('x', const Duration(minutes: 1)), isTrue);
      expect(sql.count, lessThanOrEqualTo(2), reason: sql.statements.join('\n'));
      final SecretStoreCore second = await other(newProvider(), app: true);
      sql.reset();
      expect(await second.tryLease('x', const Duration(minutes: 1)), isFalse);
      expect(sql.count, lessThanOrEqualTo(2), reason: sql.statements.join('\n'));
      expect(await core.tryLease('x', const Duration(minutes: 1)), isTrue, reason: 'renewed by its owner');
    });

    test('a refresh whose stale value was replaced already: 2 statements', () async {
      await FluentSecrets.open(keyProvider: newProvider(), directory: dir);
      await FluentSecrets.write('token', 'new');
      await FluentSecrets.read('token');
      sql.reset();
      expect(await FluentSecrets.refresh('token', stale: 'old', fetch: (_) async => fail('no fetch')), 'new');
      expect(sql.count, lessThanOrEqualTo(2), reason: sql.statements.join('\n'));
    });

    test('a watch checks once for a burst of writes, not once per write', () async {
      await FluentSecrets.open(keyProvider: newProvider(), directory: dir);
      await FluentSecrets.write('token', '-');
      final List<String?> seen = [];
      final StreamSubscription<String?> w = FluentSecrets.watch('token').listen(seen.add);
      await pumpEventQueue();
      sql.reset();
      await Future.wait([for (int i = 0; i < 20; i++) FluentSecrets.write('token', '$i')]);
      await pumpEventQueue();
      expect(seen.last, '19');
      final int pragmas = sql.statements.where((String s) => s.contains('data_version')).length;
      expect(pragmas, lessThanOrEqualTo(20 + 3), reason: 'one per write, a few for the watch');
      await w.cancel();
    });
  });

  group('public API', () {
    test('a call during deleteStore waits for it: the key it makes is never forgotten by the delete', () async {
      final VaultProvider p = VaultProvider();
      await FluentSecrets.open(keyProvider: p, directory: dir);
      await FluentSecrets.write('token', 't');
      p.forgetGate = Completer<void>();
      final Future<void> deleting = FluentSecrets.deleteStore();
      await pumpEventQueue();
      final Future<void> writing = FluentSecrets.write('token', 'new');
      await pumpEventQueue();
      p.forgetGate!.complete();
      p.forgetGate = null;
      await deleting;
      await writing;
      await FluentSecrets.close();
      expect(await FluentSecrets.open(keyProvider: p, directory: dir), FluentSecretsState.ready);
      expect(await FluentSecrets.read('token'), 'new');
      expect(issues.map((FluentIssue i) => i.kind), isNot(contains(FluentIssueKind.secretsKeyLost)));
    });

    for (final (String name, Future<void> Function() clear) in [('deleteStore', FluentSecrets.deleteStore), ('reset', FluentSecrets.reset)]) {
      test('a write made right after $name() was called (not awaited) is kept', () async {
        final VaultProvider p = VaultProvider();
        await FluentSecrets.open(keyProvider: p, directory: dir);
        await FluentSecrets.writeAll({'token': 't', 'old': 'o'});
        final Future<void> clearing = clear();
        final Future<void> writing = FluentSecrets.write('token', 'new');
        await Future.wait([clearing, writing]);
        expect(await FluentSecrets.read('token'), 'new');
        expect(await FluentSecrets.read('old'), isNull);
        await FluentSecrets.close();
        expect(await FluentSecrets.open(keyProvider: p, directory: dir), FluentSecretsState.ready);
        expect(await FluentSecrets.read('token'), 'new');
        expect(issues.map((FluentIssue i) => i.kind), isNot(contains(FluentIssueKind.secretsKeyLost)));
      });
    }

    test('open with new settings: a call made while it closes the old store goes to the new one', () async {
      final CountingProvider p = newProvider();
      await FluentSecrets.open(keyProvider: p, directory: dir);
      await FluentSecrets.write('a', 'old store');
      final String dirB = '$dir/b';
      final Future<FluentSecretsState> opening = FluentSecrets.open(keyProvider: p, directory: dirB);
      final Future<String?> reading = FluentSecrets.read('a');
      expect(await opening, FluentSecretsState.ready);
      expect(await reading, isNull, reason: 'read from the new store');
      await FluentSecrets.write('b', '1');
      expect(File('$dirB/${FluentSecrets.fileName}').existsSync(), isTrue);
      expect(await FluentSecrets.read('a'), isNull);
    });

    test('an open that fails reaches the caller typed; a value JSON cannot encode is an argument error', () async {
      final File f = File('$dir/a_file')..writeAsStringSync('x');
      await expectLater(FluentSecrets.open(keyProvider: newProvider(), directory: '${f.path}/sub'), throwsA(isA<FluentException>()));
      await FluentSecrets.open(keyProvider: newProvider(), directory: dir);
      await expectLater(FluentSecrets.write('x', Object()), throwsA(isA<FluentArgumentException>()));
    });

    test('reset waits for the calls running on the store', () async {
      await FluentSecrets.open(keyProvider: newProvider(), directory: dir);
      await FluentSecrets.write('token', 't');
      final Completer<void> gate = Completer<void>();
      final Future<String?> refreshing = FluentSecrets.refresh('token', stale: 't', fetch: (_) async {
        await gate.future;
        return 'n';
      });
      await pumpEventQueue();
      bool reset = false;
      final Future<void> resetting = FluentSecrets.reset().then((_) => reset = true);
      await pumpEventQueue();
      expect(reset, isFalse);
      gate.complete();
      expect(await refreshing, 'n');
      await resetting;
      expect(await FluentSecrets.read('token'), isNull);
    });

    test('states tells the keyLost found by the first open, then ready', () async {
      await FluentSecrets.open(keyProvider: newProvider(), directory: dir);
      await FluentSecrets.write('token', 't');
      await secretsResetForTests();
      final List<FluentSecretsState> seen = [];
      final StreamSubscription<FluentSecretsState> sub = FluentSecrets.states.listen(seen.add);
      await FluentSecrets.open(keyProvider: newProvider(), directory: dir); // the same provider id, another key
      await pumpEventQueue();
      expect(seen, containsAllInOrder([FluentSecretsState.keyLost, FluentSecretsState.ready]));
      await sub.cancel();
    });

    test('overlapping background runs in one isolate: the settings come back when the last one ends', () async {
      final CountingProvider p = newProvider();
      final void Function() first = secretsInBackground(keyProvider: p, directory: dir);
      final void Function() second = secretsInBackground(keyProvider: p, directory: dir);
      first();
      await FluentSecrets.reset();
      expect(issues.map((FluentIssue i) => i.kind), contains(FluentIssueKind.ignoredCall), reason: 'still a background run');
      second();
      await FluentSecrets.close();
      expect(await FluentSecrets.open(keyProvider: p, directory: dir), FluentSecretsState.ready, reason: 'the app again');
    });

    test('a session is not ended by a store that is not ready or a value deleted: only by a sign-out', () async {
      final VaultProvider p = VaultProvider();
      await FluentSecrets.open(keyProvider: p, directory: dir);
      await FluentSecrets.write('token', 't');
      final FluentSecretSession s = await FluentSecrets.session();
      await FluentSecrets.delete('token');
      expect(await s.refresh('token', fetch: (_) async => 'n'), isNull);
      expect(s.isCurrent, isTrue, reason: 'deleted, not signed out');
      await FluentSecrets.write('token', 't');
      final FluentSecretSession s2 = await FluentSecrets.session();
      final SecretStoreCore elsewhere = await other(p, app: true);
      await elsewhere.rewrap(VaultProvider(vaultId: 'other')..kek = FluentKeyProvider.randomKey(), forgetOld: false);
      expect(await s2.refresh('token', fetch: (_) async => 'n'), isNull, reason: 'not ready: another provider');
      expect(s2.isCurrent, isTrue);
    });

    test('importOnce before the store has a key is refused before its read runs', () async {
      secretsInBackground(keyProvider: newProvider(), directory: dir);
      bool read = false;
      await expectLater(
        FluentSecrets.main.importOnce('old', () async {
          read = true;
          return {'a': '1'};
        }),
        throwsA(isA<FluentKeyException>()),
      );
      expect(read, isFalse);
    });

    test('a delete in an account that has no store makes no account, also after remove', () async {
      await FluentSecrets.open(keyProvider: newProvider(), directory: dir);
      await FluentSecrets.account('ghost').delete('x');
      await FluentSecrets.account('ghost').writeAll({'y': null});
      await FluentSecrets.account('gone').write('a', '1');
      await FluentSecrets.account('gone').remove();
      await FluentSecrets.account('gone').delete('a');
      expect(await FluentSecrets.accounts(), isEmpty);
    });

    test('close, reset and deleteStore from a callback of a running call never wait for themselves', () async {
      await FluentSecrets.open(keyProvider: newProvider(), directory: dir);
      await FluentSecrets.write('token', 't');
      final String? fresh = await FluentSecrets.refresh('token', stale: 't', fetch: (_) async {
        await FluentSecrets.reset().timeout(const Duration(seconds: 5));
        await FluentSecrets.deleteStore().timeout(const Duration(seconds: 5));
        await FluentSecrets.close().timeout(const Duration(seconds: 5));
        return 'n';
      });
      expect(fresh, 'n', reason: 'reset and deleteStore did nothing; close waited for the refresh');
      expect(issues.where((FluentIssue i) => i.kind == FluentIssueKind.ignoredCall), hasLength(2));
      expect(await FluentSecrets.read('token'), 'n', reason: 'the store opens again');
    });

    test('deleteStore works when the store cannot open (it forgets the key and gives no error)', () async {
      final VaultProvider p = VaultProvider();
      await FluentSecrets.open(keyProvider: p, directory: dir);
      await FluentSecrets.close();
      await File(file()).delete();
      await Directory(file()).create(); // a directory where the file should be: opening fails
      final Future<void> reading = expectLater(FluentSecrets.read('token'), throwsA(isA<FluentException>()));
      await FluentSecrets.deleteStore();
      await reading;
      expect(p.kek, isNull, reason: 'the key was forgotten');
    });

    test('a write whose account key was replaced by another connection during its wait uses the stored key', () async {
      await FluentSecrets.open(keyProvider: newProvider(), directory: dir);
      await FluentSecrets.write('a', '1'); // account key 1, kept by this connection
      final Database db = await raw();
      final Map<String, Object?> first = (await db.rawQuery('SELECT * FROM "accounts"')).single;
      final List<Map<String, Object?>> firstValues = await db.rawQuery('SELECT * FROM "secret_values"');
      await FluentSecrets.main.remove();
      await FluentSecrets.write('a', '2'); // account key 2, now kept by this connection
      await db.execute('BEGIN EXCLUSIVE');
      final Future<void> writing = FluentSecrets.write('b', '3'); // waits for the lock
      await Future<void>.delayed(const Duration(milliseconds: 100));
      // Another connection puts account key 1 back (with its value) while the write waits.
      await db.rawDelete('DELETE FROM "secret_values"');
      await db.rawDelete('DELETE FROM "accounts"');
      await db.insert('"accounts"', {for (final MapEntry<String, Object?> e in first.entries) '"${e.key}"': e.value});
      for (final Map<String, Object?> v in firstValues) {
        await db.insert('"secret_values"', {for (final MapEntry<String, Object?> e in v.entries) '"${e.key}"': e.value});
      }
      await db.execute('COMMIT');
      await writing;
      await FluentSecrets.close();
      expect(await FluentSecrets.main.readAll(), {'a': '1', 'b': '3'}, reason: 'written with account key 1');
      expect(issues.map((FluentIssue i) => i.kind), isNot(contains(FluentIssueKind.secretsRepaired)));
    });

    test('open with only another watchInterval keeps the store open', () async {
      final CountingProvider p = newProvider();
      await FluentSecrets.open(keyProvider: p, directory: dir);
      final int unwraps = p.unwraps, wraps = p.wraps;
      await FluentSecrets.open(keyProvider: p, directory: dir, config: const FluentSecretsConfig(watchInterval: Duration(seconds: 3)));
      expect(p.unwraps, unwraps);
      expect(p.wraps, wraps);
    });
  });
}
