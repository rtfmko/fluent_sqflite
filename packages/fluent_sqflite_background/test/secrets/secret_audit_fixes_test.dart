// Fixes of the secrets audit (2026-12-08): key rotation that never loses the store key (a failure after the old key
// was forgotten is repaired in place, other connections wait for it and never mark the key lost), a provider id that
// does not match the stored one (a configuration mistake: unavailable, never lost), sign-outs and resets that a
// refresh started before can never undo (epochs kept apart from accounts, a base raised by reset), importOnce marks
// that survive a sign-out, names and account ids bound to their row, a write under a slot marked lost meanwhile, a
// failing forget in reset, close() with calls in flight, the watch timer after a reopen, settings compared by value,
// and a background run in the app isolate that leaves the app's settings as they were.
@Timeout(Duration(seconds: 60))
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:fluent_sqflite/diagnostics.dart';
import 'package:fluent_sqflite/fluent_sqflite.dart';
// ignore: implementation_imports
import 'package:fluent_sqflite/src/internal.dart' show FluentLog;
import 'package:fluent_sqflite/sync.dart';
import 'package:fluent_sqflite_background/fluent_sqflite_background.dart';
import 'package:fluent_sqflite_background/src/secrets/fluent_secret_store_core.dart';
import 'package:fluent_sqflite_background/src/secrets/fluent_secrets.dart' show secretsResetForTests;
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';

import 'secret_test_helpers.dart';

/// A memory provider whose key making can be held ([gate]) or made to fail ([failCreates] times, beyond the retries).
class GatedProvider extends FluentKeyProvider {
  GatedProvider() : inner = FluentKeyProvider.memory(FluentKeyProvider.randomKey());

  final FluentKeyProvider inner;
  Completer<void>? gate, unwrapGate;
  int failCreates = 0, forgets = 0;

  @override
  String get id => 'memory';

  @override
  Future<Uint8List> wrap(Uint8List key, {required bool create}) async {
    if (create) {
      final Completer<void>? g = gate;
      if (g != null) await g.future;
      if (failCreates > 0) {
        failCreates--;
        throw StateError('keystore busy');
      }
    }
    return inner.wrap(key, create: create);
  }

  @override
  Future<Uint8List> unwrap(Uint8List wrapped) async {
    final Completer<void>? g = unwrapGate;
    if (g != null) await g.future;
    return inner.unwrap(wrapped);
  }

  @override
  Future<void> forget() async {
    forgets++;
    await inner.forget();
  }
}

/// A provider that fails to forget.
class StubbornProvider extends CountingProvider {
  StubbornProvider() : super(FluentKeyProvider.memory(FluentKeyProvider.randomKey()));

  bool failForget = false;

  @override
  Future<void> forget() async {
    if (failForget) throw StateError('keystore busy');
    await inner.forget();
  }
}

void main() {
  setUpFluentTests();

  late String dir;
  final List<Database> others = [];
  final List<FluentIssue> issues = [];
  StreamSubscription<FluentIssue>? listener;

  setUp(() async {
    dir = '${await databaseFactory.getDatabasesPath()}/secrets_audit_${DateTime.now().microsecondsSinceEpoch}';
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
  });

  String file() => '$dir/${FluentSecrets.fileName}';

  /// Another connection to the store file (another isolate or process).
  Future<SecretStoreCore> other(FluentKeyProvider p, {bool app = false}) async {
    final Database db = await databaseFactory.openDatabase(file(), options: OpenDatabaseOptions(singleInstance: false));
    others.add(db);
    return SecretStoreCore.open(db, p, app: app);
  }

  Future<int> lostSlots() async {
    final Database db = await databaseFactory.openDatabase(file(), options: OpenDatabaseOptions(singleInstance: false));
    others.add(db);
    return Sqflite.firstIntValue(await db.rawQuery('SELECT COUNT(*) FROM "keys" WHERE "lost_at" IS NOT NULL'))!;
  }

  group('key rotation', () {
    test('a key making that fails after the old key was forgotten throws, and the next call wraps the key again: nothing is lost', () async {
      final GatedProvider p = GatedProvider();
      await FluentSecrets.open(keyProvider: p, directory: dir);
      await FluentSecrets.write('token', 't');
      p.failCreates = 4; // one try and three retries
      await expectLater(FluentSecrets.rotateKey(), throwsA(isA<FluentKeyException>()));
      expect(p.forgets, 1);
      expect(await FluentSecrets.read('token'), 't', reason: 'the next call wraps the store key again');
      final SecretStoreCore fresh = await other(p, app: true);
      expect(fresh.state, FluentSecretsState.ready);
      expect(asText(await fresh.read('main', 'token')), 't');
      expect(await lostSlots(), 0);
    });

    test('another app connection that unwraps while the key is rotated waits for it and never marks the key lost', () async {
      final GatedProvider p = GatedProvider();
      await FluentSecrets.open(keyProvider: p, directory: dir);
      await FluentSecrets.write('token', 't');
      p.gate = Completer<void>();
      final Future<void> rotating = FluentSecrets.rotateKey();
      await Future<void>.delayed(const Duration(milliseconds: 50)); // the old key is forgotten, the new one held
      final Future<SecretStoreCore> b = other(p, app: true);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      p.gate!.complete();
      p.gate = null;
      await rotating;
      final SecretStoreCore c = await b;
      expect(c.state, FluentSecretsState.ready);
      expect(asText(await c.read('main', 'token')), 't');
      expect(await lostSlots(), 0);
      expect(await FluentSecrets.read('token'), 't');
    });

    test('an app connection whose unwrap of the old wrap failed after the rotation ended tries the new wrap, never marks it lost', () async {
      final GatedProvider p = GatedProvider();
      await FluentSecrets.open(keyProvider: p, directory: dir);
      await FluentSecrets.write('token', 't');
      p.unwrapGate = Completer<void>();
      final Future<SecretStoreCore> b = other(p, app: true); // reads the slot (old wrap), its unwrap is held
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final Completer<void> held = p.unwrapGate!;
      p.unwrapGate = null;
      await FluentSecrets.rotateKey(); // done and its lease given back before b's unwrap answers
      held.complete(); // the old wrap no longer opens: b takes the lease and finds the same slot with a new wrap
      final SecretStoreCore c = await b;
      expect(c.state, FluentSecretsState.ready);
      expect(asText(await c.read('main', 'token')), 't');
      expect(await lostSlots(), 0);
    });

    test('a task that found the key missing during a rotation is unavailable (no lost key reported) and reads once the new wrap is stored', () async {
      final GatedProvider p = GatedProvider();
      await FluentSecrets.open(keyProvider: p, directory: dir);
      await FluentSecrets.write('token', 't');
      p.gate = Completer<void>();
      final Future<void> rotating = FluentSecrets.rotateKey();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final SecretStoreCore task = await other(p);
      expect(task.state, FluentSecretsState.unavailable);
      await pumpEventQueue();
      expect(issues.map((FluentIssue i) => i.kind), isNot(contains(FluentIssueKind.secretsKeyLost)));
      p.gate!.complete();
      p.gate = null;
      await rotating;
      expect(asText(await task.read('main', 'token')), 't');
      expect(await lostSlots(), 0);
    });
  });

  group('provider', () {
    test('a provider other than the stored one is a configuration mistake: unavailable, never lost; the right one reads again', () async {
      final CountingProvider p = newProvider();
      await FluentSecrets.open(keyProvider: p, directory: dir);
      await FluentSecrets.write('token', 't');
      await FluentSecrets.close();
      final FluentKeyProvider wrong = FluentKeyProvider.fromKey(read: () async => FluentKeyProvider.randomKey(), store: (_) async {}, delete: () async {}, id: 'vault');
      expect(await FluentSecrets.open(keyProvider: wrong, directory: dir), FluentSecretsState.unavailable);
      expect(await FluentSecrets.read('token'), isNull);
      await expectLater(FluentSecrets.write('token', 'x'), throwsA(isA<FluentKeyException>()));
      expect(await lostSlots(), 0);
      await pumpEventQueue();
      final FluentIssue issue = issues.lastWhere((FluentIssue i) => i.kind == FluentIssueKind.secretsUnavailable);
      expect('${issue.title} ${issue.fix}', contains('vault'));
      expect(await FluentSecrets.open(keyProvider: p, directory: dir), FluentSecretsState.ready);
      expect(await FluentSecrets.read('token'), 't');
    });

    test('settings equal by value do not reopen the store', () async {
      final CountingProvider p = newProvider();
      await FluentSecrets.open(keyProvider: p, directory: dir, config: FluentSecretsConfig(keepLostFor: Duration(days: DateTime.now().year > 0 ? 30 : 1)));
      final int unwraps = p.unwraps, creates = p.creates;
      await FluentSecrets.open(keyProvider: p, directory: dir, config: FluentSecretsConfig(keepLostFor: Duration(days: DateTime.now().year > 0 ? 30 : 1)));
      await FluentSecrets.read('x');
      expect((p.unwraps, p.creates), (unwraps, creates), reason: 'the same store, not opened again');
      expect(const FluentSecretsConfig(maxValueBytes: 1), isNot(const FluentSecretsConfig(maxValueBytes: 2)));
    });
  });

  group('sign-out, remove, reset against a refresh that started before', () {
    test('remove during the fetch: the refresh returns null and writes nothing', () async {
      await FluentSecrets.open(keyProvider: newProvider(), directory: dir);
      final FluentSecretStore me = FluentSecrets.account('u');
      await me.write('token', 'old');
      final String? fresh = await me.refresh('token', stale: 'old', fetch: (_) async {
        await me.remove();
        return 'new';
      });
      expect(fresh, isNull);
      expect(await me.read('token'), isNull);
    });

    test('a first sign-in (no account yet) signed out during the fetch: nothing is written', () async {
      await FluentSecrets.open(keyProvider: newProvider(), directory: dir);
      final FluentSecretStore me = FluentSecrets.account('u');
      final String? fresh = await me.refresh('token', stale: null, fetch: (_) async {
        await me.signOut();
        return 'new';
      });
      expect(fresh, isNull);
      expect(await me.read('token'), isNull);
    });

    test('a reset by the app drops what a session of another connection would write', () async {
      final CountingProvider p = newProvider();
      await FluentSecrets.open(keyProvider: p, directory: dir);
      await FluentSecrets.write('token', 'old');
      final SecretStoreCore task = await other(p);
      final int epoch = await task.epoch('main');
      await FluentSecrets.reset();
      expect(await task.write('main', {'token': text('new')}, ifEpoch: epoch), isFalse);
      expect(await FluentSecrets.read('token'), isNull);
    });

    test('a reset after sign-outs: epochs of the new store start above every old one', () async {
      final CountingProvider p = newProvider();
      await FluentSecrets.open(keyProvider: p, directory: dir);
      await FluentSecrets.write('token', 'old');
      await FluentSecrets.signOut();
      await FluentSecrets.write('token', 'old');
      final SecretStoreCore task = await other(p);
      final int epoch = await task.epoch('main');
      await FluentSecrets.reset();
      expect(await task.write('main', {'token': text('new')}, ifEpoch: epoch), isFalse);
      expect(await FluentSecrets.read('token'), isNull);
    });

    test('a lost key replaced by the app: a refresh that read its epoch before writes nothing into the new store', () async {
      final CountingProvider p = newProvider();
      final SecretStoreCore app = await other(p, app: true);
      await app.write('main', {'token': text('old')});
      final SecretStoreCore task = await other(p);
      final int epoch = await task.epoch('main');
      await p.forget(); // the platform key is gone (a reset key store)
      final SecretStoreCore again = await other(p, app: true); // marks the slot lost, makes a new key
      expect(again.state, FluentSecretsState.ready);
      expect(await task.write('main', {'token': text('stale')}, ifEpoch: epoch), isFalse);
      expect(await again.read('main', 'token'), isNull);
    });

    test('remove keeps the epoch: a session started before stays refused after the account is made again', () async {
      final CountingProvider p = newProvider();
      await FluentSecrets.open(keyProvider: p, directory: dir);
      final FluentSecretStore me = FluentSecrets.account('u');
      await me.write('token', 'a');
      final SecretStoreCore task = await other(p);
      final int epoch = await task.epoch('u');
      await me.remove();
      await me.write('other', 'b'); // the account is made again
      expect(await task.write('u', {'token': text('stale')}, ifEpoch: epoch), isFalse);
      expect(await me.read('token'), isNull);
    });
  });

  group('importOnce', () {
    test('a sign-out keeps the mark: the old store is never read again', () async {
      await FluentSecrets.open(keyProvider: newProvider(), directory: dir);
      int reads = 0;
      Future<Map<String, Object?>> legacy() async {
        reads++;
        return {'token': 'legacy'};
      }

      await FluentSecrets.main.importOnce('v1', legacy);
      await FluentSecrets.signOut();
      await FluentSecrets.main.importOnce('v1', legacy);
      expect(reads, 1);
      expect(await FluentSecrets.read('token'), isNull);
    });

    test('two connections importing at once: the old store is written once', () async {
      final CountingProvider p = newProvider();
      final SecretStoreCore a = await other(p, app: true), b = await other(p, app: true);
      expect(await a.imported('main', 'v1'), isFalse);
      expect(await b.imported('main', 'v1'), isFalse);
      expect(await a.write('main', {'token': text('from a')}, importMark: 'v1'), isTrue);
      expect(await b.write('main', {'token': text('from b')}, importMark: 'v1'), isFalse);
      expect(asText(await b.read('main', 'token')), 'from a');
      expect(await b.imported('main', 'v1'), isTrue);
    });

    test('a sign-out while the old store is read drops the import', () async {
      await FluentSecrets.open(keyProvider: newProvider(), directory: dir);
      await FluentSecrets.main.importOnce('v1', () async {
        await FluentSecrets.signOut();
        return {'token': 'legacy'};
      });
      expect(await FluentSecrets.read('token'), isNull);
    });
  });

  group('rows bound to their place', () {
    test('names swapped on disk are skipped (a repair), never read under the other name', () async {
      await FluentSecrets.open(keyProvider: newProvider(), directory: dir);
      await FluentSecrets.writeAll({'access': 'AAA', 'refresh': 'RRR'});
      final Database db = await databaseFactory.openDatabase(file(), options: OpenDatabaseOptions(singleInstance: false));
      others.add(db);
      final List<Map<String, Object?>> rows = await db.rawQuery('SELECT "name", "name_sealed" FROM "secret_values"');
      await db.rawUpdate('UPDATE "secret_values" SET "name_sealed" = ? WHERE "name" = ?', [rows[1]['name_sealed'], rows[0]['name']]);
      await db.rawUpdate('UPDATE "secret_values" SET "name_sealed" = ? WHERE "name" = ?', [rows[0]['name_sealed'], rows[1]['name']]);
      await FluentSecrets.close();
      final Map<String, Object?> all = await FluentSecrets.main.readAll();
      expect(all, isEmpty, reason: 'both rows are skipped: $all');
      expect(await FluentSecrets.main.names(), isEmpty);
      expect(await FluentSecrets.read('access'), 'AAA', reason: 'a read by name still finds its own row');
      await pumpEventQueue();
      expect(issues.map((FluentIssue i) => i.kind), contains(FluentIssueKind.secretsRepaired));
    });

    test('account ids swapped on disk are skipped by accounts()', () async {
      await FluentSecrets.open(keyProvider: newProvider(), directory: dir);
      await FluentSecrets.account('a').write('x', '1');
      await FluentSecrets.account('b').write('x', '2');
      final Database db = await databaseFactory.openDatabase(file(), options: OpenDatabaseOptions(singleInstance: false));
      others.add(db);
      final List<Map<String, Object?>> rows = await db.rawQuery('SELECT "account", "id_sealed" FROM "accounts"');
      await db.rawUpdate('UPDATE "accounts" SET "id_sealed" = ? WHERE "account" = ?', [rows[1]['id_sealed'], rows[0]['account']]);
      await db.rawUpdate('UPDATE "accounts" SET "id_sealed" = ? WHERE "account" = ?', [rows[0]['id_sealed'], rows[1]['account']]);
      await FluentSecrets.close();
      expect(await FluentSecrets.accounts(), isEmpty);
    });
  });

  group('the store key', () {
    test('a write after the slot was marked lost by the same connection lands under the new key', () async {
      final CountingProvider p = newProvider();
      final SecretStoreCore a = await other(p, app: true);
      await a.write('me', {'token': text('t')});
      // Marked lost through this very connection: its data_version does not change, its cache still holds the key.
      await a.db.rawUpdate('UPDATE "keys" SET "lost_at" = 1');
      expect(await a.write('me', {'token': text('after')}), isTrue);
      final SecretStoreCore b = await other(p, app: true);
      expect(asText(await b.read('me', 'token')), 'after', reason: 'written under the current key, readable');
    });

    test('reset with a provider that fails to forget: the error reaches the caller, the store works on a new key', () async {
      final StubbornProvider p = StubbornProvider();
      await FluentSecrets.open(keyProvider: p, directory: dir);
      await FluentSecrets.write('token', 't');
      p.failForget = true;
      await expectLater(FluentSecrets.reset(), throwsA(isA<FluentKeyException>()));
      expect(await FluentSecrets.read('token'), isNull);
      await FluentSecrets.write('token', 'n');
      final SecretStoreCore b = await other(p, app: true);
      expect(asText(await b.read('main', 'token')), 'n', reason: 'written under a slot that exists');
    });
  });

  group('the store of the isolate', () {
    test('close() waits for calls in flight: they end normally', () async {
      await FluentSecrets.open(keyProvider: newProvider(), directory: dir);
      final Future<void> w = FluentSecrets.writeAll({'a': '1', 'b': '2'});
      await FluentSecrets.close();
      await w;
      expect(await FluentSecrets.read('a'), '1');
    });

    test('a watch started before close() sees other connections again after the store reopens', () async {
      final CountingProvider p = newProvider();
      await FluentSecrets.open(keyProvider: p, directory: dir, config: const FluentSecretsConfig(watchInterval: Duration(milliseconds: 20)));
      final List<String?> seen = [];
      final StreamSubscription<String?> sub = FluentSecrets.watch('token').listen(seen.add);
      try {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        await FluentSecrets.close();
        await FluentSecrets.read('x'); // opens again
        final SecretStoreCore b = await other(p, app: true);
        await b.write('main', {'token': text('from b')});
        final Stopwatch w = Stopwatch()..start();
        while (!seen.contains('from b') && w.elapsed < const Duration(seconds: 5)) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(seen, contains('from b'));
      } finally {
        await sub.cancel();
      }
    });

    test('a background run in the app isolate (runTask) leaves the app settings as they were', () async {
      final CountingProvider p = newProvider();
      await FluentSecrets.open(keyProvider: p, directory: dir);
      await FluentSecrets.write('token', 't');
      await FluentBackgroundSync.runTask('other', null, () => FluentSyncSetup(groups: const [], routes: const []), otherTasks: (_, _) async => true, keyProvider: p, secretsDirectory: dir);
      await FluentSecrets.reset();
      expect(await FluentSecrets.read('token'), isNull, reason: 'reset ran: the isolate is the app again');
    });
  });
}
