// Behaviour of the secrets store that the coverage audit (mutation testing, 2026-12-08) found untested: boundaries
// (expiry, keepLostFor, maxValueBytes), the busy wait, leases of others, rotation forgetting the old key, a moved
// provider kept for the next open, deleteStore forgetting the key and every side file, damage SQLite reports, a
// failed open tried again, settings changed on a reopen, sessions ended by reset / deleteStore / remove / a sign-out
// seen by refresh, refresh waiting on another connection's lease while the account signs out, update telling
// watchers, the watch timer stopping, fromKey that does not keep its key, and every write refused while not ready.
@Timeout(Duration(seconds: 60))
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:fluent_sqflite/diagnostics.dart';
import 'package:fluent_sqflite/fluent_sqflite.dart';
// ignore: implementation_imports
import 'package:fluent_sqflite/src/internal.dart' show FluentLog;
import 'package:fluent_sqflite_background/fluent_sqflite_background.dart';
import 'package:fluent_sqflite_background/src/secrets/fluent_secret_store_core.dart';
import 'package:fluent_sqflite_background/src/secrets/fluent_secrets.dart' show secretsInBackground, secretsResetForTests;
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';

import 'secret_test_helpers.dart';

class Token {
  Token(this.access);
  final String access;
  Map<String, dynamic> toJson() => {'access': access};
}

/// Unwraps to a key of the wrong length.
class ShortKeyProvider extends CountingProvider {
  ShortKeyProvider(super.inner);

  @override
  Future<Uint8List> unwrap(Uint8List wrapped) async => Uint8List(16);
}

TypeMatcher<FluentKeyException> keyError({required bool missing}) => isA<FluentKeyException>().having((FluentKeyException e) => e.missing, 'missing', missing);

void main() {
  setUpFluentTests();

  late String dir;
  late CountingProvider provider;
  final FluentTestClock clock = FluentTestClock();
  final List<Database> others = [];
  final List<FluentIssue> issues = [];
  StreamSubscription<FluentIssue>? listener;

  setUp(() async {
    dir = '${await databaseFactory.getDatabasesPath()}/secrets_mut_${DateTime.now().microsecondsSinceEpoch}';
    await Directory(dir).create(recursive: true);
    SecretStoreCore.retryPauses = const [Duration(milliseconds: 1), Duration(milliseconds: 1), Duration(milliseconds: 1)];
    FluentLog.forgetIssues();
    issues.clear();
    listener = FluentDb.onIssue().listen(issues.add);
    provider = newProvider();
  });

  tearDown(() async {
    await listener?.cancel();
    await secretsResetForTests();
    for (final Database d in others) {
      await d.close();
    }
    others.clear();
    SecretStoreCore.retryPauses = SecretStoreCore.defaultRetryPauses;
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

  Future<SecretStoreCore> other(FluentKeyProvider p, {bool app = false, Duration? keepLostFor = SecretStoreCore.defaultKeepLostFor}) async =>
      SecretStoreCore.open(await store(), p, app: app, keepLostFor: keepLostFor);

  Future<Uint8List> storedWrap() async => (await (await raw()).rawQuery('SELECT "wrapped" FROM "keys" WHERE "lost_at" IS NULL')).single['wrapped']! as Uint8List;

  group('boundaries', () {
    test('a value is gone at its expiry exactly, in readAll and session too', () async {
      clock.set(DateTime.utc(2026, 12, 8, 12));
      await FluentSecrets.open(keyProvider: provider, directory: dir);
      await FluentSecrets.write('token', 't', expiresAt: clock.now.add(const Duration(minutes: 1)));
      await FluentSecrets.write('keep', 'k');
      clock.advance(const Duration(minutes: 1));
      expect(await FluentSecrets.main.readAll(), {'keep': 'k'});
      expect((await FluentSecrets.session())['token'], isNull);
      expect(await FluentSecrets.read('token'), isNull);
    });

    test('the rows of a lost key are purged when exactly keepLostFor has passed', () async {
      clock.set(DateTime.utc(2026, 12, 8, 12));
      await (await other(provider, app: true)).write('me', {'token': text('t')});
      await provider.forget();
      await other(provider, app: true); // marks the slot lost at this time
      clock.advance(const Duration(days: 30));
      await other(provider, app: true);
      expect(Sqflite.firstIntValue(await (await raw()).rawQuery('SELECT COUNT(*) FROM "keys" WHERE "lost_at" IS NOT NULL')), 0);
    });

    test('a value of exactly maxValueBytes is kept; one byte more is refused, for writeModel too', () async {
      await FluentSecrets.open(keyProvider: provider, directory: dir, config: const FluentSecretsConfig(maxValueBytes: 18));
      await FluentSecrets.write('a', '12345678901234567a');
      expect(await FluentSecrets.read('a'), '12345678901234567a');
      await expectLater(FluentSecrets.write('b', '12345678901234567ab'), throwsA(isA<FluentArgumentException>()));
      await expectLater(FluentSecrets.main.writeModel('m', Token('1234567890')), throwsA(isA<FluentArgumentException>()), reason: '{"access":"1234567890"} is 23 bytes');
      await expectLater(FluentSecrets.main.update((_) => {'u': '12345678901234567890'}), throwsA(isA<FluentArgumentException>()));
      expect(await FluentSecrets.main.names(), ['a']);
    });

    test('a provider that unwraps a key of the wrong length leaves the store unavailable', () async {
      await (await other(provider, app: true)).write('me', {'token': text('t')});
      final SecretStoreCore c = await other(ShortKeyProvider(provider.inner), app: true);
      expect(c.state, FluentSecretsState.unavailable);
      expect(Sqflite.firstIntValue(await (await raw()).rawQuery('SELECT COUNT(*) FROM "keys" WHERE "lost_at" IS NULL')), 1, reason: 'never treated as lost');
    });
  });

  group('connections', () {
    test('a write waits while another connection holds the file, then goes through', () async {
      final SecretStoreCore c = await other(provider, app: true);
      final Database holder = await raw();
      await holder.execute('BEGIN EXCLUSIVE');
      final Future<bool> w = c.write('me', {'token': text('t')});
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await holder.execute('COMMIT');
      expect(await w, isTrue);
      expect(asText(await c.read('me', 'token')), 't');
    });

    test('a lease is given back only by its holder', () async {
      final SecretStoreCore a = await other(provider, app: true), b = await other(provider, app: true);
      expect(await a.tryLease('x', const Duration(minutes: 1)), isTrue);
      await b.endLease('x');
      expect(await b.tryLease('x', const Duration(minutes: 1)), isFalse);
      await a.endLease('x');
      expect(await b.tryLease('x', const Duration(minutes: 1)), isTrue);
    });

    test('a refresh that waits for another connection\'s lease ends with null when the account signs out meanwhile, without fetching', () async {
      await FluentSecrets.open(keyProvider: provider, directory: dir);
      await FluentSecrets.write('token', 'old');
      final SecretStoreCore task = await other(provider);
      expect(await task.tryLease(task.leaseOf('main', 'token'), const Duration(minutes: 1)), isTrue);
      bool fetched = false;
      final Future<String?> r = FluentSecrets.refresh('token', stale: 'old', fetch: (_) async {
        fetched = true;
        return 'new';
      });
      await Future<void>.delayed(const Duration(milliseconds: 60));
      await FluentSecrets.signOut();
      expect(await r.timeout(const Duration(seconds: 10)), isNull);
      expect(fetched, isFalse);
    });
  });

  group('rotation, moves, deletes', () {
    test('rotateKey() forgets the old provider key: the old wrap no longer opens', () async {
      await FluentSecrets.open(keyProvider: provider, directory: dir);
      await FluentSecrets.write('token', 't');
      final Uint8List old = await storedWrap();
      await FluentSecrets.rotateKey();
      await expectLater(provider.unwrap(old), throwsA(keyError(missing: true)));
      expect(await provider.unwrap(await storedWrap()), hasLength(32));
    });

    test('rotateKey(to:) keeps the new provider for the next open of this isolate', () async {
      await FluentSecrets.open(keyProvider: provider, directory: dir);
      await FluentSecrets.write('token', 't');
      final CountingProvider next = newProvider();
      await FluentSecrets.rotateKey(to: next);
      await FluentSecrets.close();
      final int before = next.unwraps;
      expect(await FluentSecrets.read('token'), 't');
      expect(next.unwraps, before + 1, reason: 'opened again with the new provider');
    });

    test('deleteStore forgets the provider key and deletes every side file', () async {
      await FluentSecrets.open(keyProvider: provider, directory: dir);
      await FluentSecrets.write('token', 't');
      final Uint8List old = await storedWrap();
      for (final Database d in others) {
        await d.close();
      }
      others.clear();
      await File('${file()}-journal').writeAsString('x');
      await FluentSecrets.deleteStore();
      await expectLater(provider.unwrap(old), throwsA(keyError(missing: true)));
      for (final String s in ['', '-wal', '-shm', '-journal']) {
        expect(File('${file()}$s').existsSync(), isFalse, reason: s);
      }
    });

    test('a file SQLite reports as damaged (a valid header) is moved aside and a new store opens', () async {
      final List<int> header = [...'SQLite format 3'.codeUnits, 0];
      await File(file()).writeAsBytes([...header, ...List<int>.filled(8192, 0xEE)]);
      expect(await FluentSecrets.open(keyProvider: provider, directory: dir), FluentSecretsState.ready);
      await FluentSecrets.write('token', 't');
      expect(await FluentSecrets.read('token'), 't');
      expect([for (final FileSystemEntity f in Directory(dir).listSync()) if (f.path.contains('.corrupt-')) f.path], hasLength(1));
      await pumpEventQueue();
      expect(issues.map((FluentIssue i) => i.kind), contains(FluentIssueKind.secretsRepaired));
    });

    test('a damaged file goes aside with its WAL, shared memory and journal', () async {
      await File(file()).writeAsBytes(List<int>.filled(4096, 7));
      for (final String s in ['-wal', '-shm', '-journal']) {
        await File('${file()}$s').writeAsBytes(List<int>.filled(64, 1));
      }
      expect(await FluentSecrets.open(keyProvider: provider, directory: dir), FluentSecretsState.ready);
      final List<String> aside = [for (final FileSystemEntity f in Directory(dir).listSync()) if (f.path.contains('.corrupt-')) f.path];
      for (final String s in ['-wal', '-shm', '-journal']) {
        expect(aside.where((String p) => p.endsWith(s)), hasLength(1), reason: s);
      }
    });

    test('an open that failed is tried again by the next call', () async {
      final String blocked = '$dir/blocked';
      await File(blocked).writeAsString('a file where the directory should be');
      await FluentSecrets.open(keyProvider: provider, directory: dir); // settings
      await expectLater(FluentSecrets.open(keyProvider: provider, directory: blocked), throwsA(anything));
      await File(blocked).delete();
      expect(await FluentSecrets.open(keyProvider: provider, directory: blocked), FluentSecretsState.ready);
    });

    test('open again with a shorter keepLostFor reopens the store and purges with it', () async {
      clock.set(DateTime.utc(2026, 12, 8, 12));
      await FluentSecrets.open(keyProvider: provider, directory: dir, config: const FluentSecretsConfig(keepLostFor: null));
      await FluentSecrets.write('token', 't');
      await FluentSecrets.close();
      await provider.forget();
      await FluentSecrets.open(keyProvider: provider, directory: dir, config: const FluentSecretsConfig(keepLostFor: null)); // marks lost
      clock.advance(const Duration(days: 2));
      await FluentSecrets.open(keyProvider: provider, directory: dir, config: const FluentSecretsConfig(keepLostFor: Duration(days: 1)));
      expect(Sqflite.firstIntValue(await (await raw()).rawQuery('SELECT COUNT(*) FROM "keys" WHERE "lost_at" IS NOT NULL')), 0);
    });
  });

  group('sessions and watches', () {
    for (final String how in ['reset', 'deleteStore', 'remove']) {
      test('a session ends with $how', () async {
        await FluentSecrets.open(keyProvider: provider, directory: dir);
        await FluentSecrets.write('token', 't');
        final FluentSecretSession s = await FluentSecrets.session();
        expect(s.isCurrent, isTrue);
        switch (how) {
          case 'reset':
            await FluentSecrets.reset();
          case 'deleteStore':
            await FluentSecrets.deleteStore();
          case 'remove':
            await FluentSecrets.main.remove();
        }
        expect(s.isCurrent, isFalse);
        expect(await s.refresh('token', fetch: (_) async => 'new'), isNull);
      });
    }

    test('a sign-out by another connection ends the session at its refresh', () async {
      await FluentSecrets.open(keyProvider: provider, directory: dir);
      await FluentSecrets.write('token', 't');
      final FluentSecretSession s = await FluentSecrets.session();
      final SecretStoreCore elsewhere = await other(provider, app: true);
      await elsewhere.signOut('main');
      expect(s.isCurrent, isTrue, reason: 'not seen in this isolate yet');
      expect(await s.refresh('token', fetch: (_) async => 'new'), isNull);
      expect(s.isCurrent, isFalse);
    });

    test('a session from before a sign-out and a new sign-in elsewhere never gets the new user token', () async {
      await FluentSecrets.open(keyProvider: provider, directory: dir);
      await FluentSecrets.write('token', 'old user');
      final FluentSecretSession s = await FluentSecrets.session();
      final SecretStoreCore elsewhere = await other(provider, app: true);
      await elsewhere.signOut('main');
      expect(await elsewhere.write('main', {'token': text('new user')}), isTrue);
      bool fetched = false;
      expect(await s.refresh('token', fetch: (_) async {
        fetched = true;
        return 'fetched';
      }), isNull);
      expect(fetched, isFalse);
      expect(s.isCurrent, isFalse);
      expect(await FluentSecrets.read('token'), 'new user', reason: 'the token of the new user stays');
    });

    test('update tells the watches of this isolate at once', () async {
      await FluentSecrets.open(keyProvider: provider, directory: dir, config: const FluentSecretsConfig(watchInterval: Duration(hours: 1)));
      final List<String?> seen = [];
      final StreamSubscription<String?> sub = FluentSecrets.watch('count').listen(seen.add);
      try {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        await FluentSecrets.main.update((_) => {'count': '1'});
        final Stopwatch w = Stopwatch()..start();
        while (!seen.contains('1') && w.elapsed < const Duration(seconds: 5)) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        expect(seen, [null, '1']);
      } finally {
        await sub.cancel();
      }
    });

    test('the watch timer stops with the last listener: no statement after', () async {
      final StatementCounter counter = await StatementCounter.install();
      try {
        await FluentSecrets.open(keyProvider: provider, directory: dir, config: const FluentSecretsConfig(watchInterval: Duration(milliseconds: 10)));
        final StreamSubscription<String?> sub = FluentSecrets.watch('token').listen((_) {});
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(counter.statements.where((String s) => s.contains('data_version')), isNotEmpty, reason: 'it checks while listened to');
        await sub.cancel();
        await Future<void>.delayed(const Duration(milliseconds: 30));
        counter.reset();
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(counter.statements, isEmpty);
      } finally {
        counter.uninstall();
      }
    });
  });

  group('providers and states', () {
    test('fromKey whose store keeps another key than it was given is a passing failure, never a key', () async {
      final FluentKeyProvider p = FluentKeyProvider.fromKey(read: () async => _kept, store: (Uint8List k) async => _kept = FluentKeyProvider.randomKey(), delete: () async => _kept = null);
      _kept = null;
      await expectLater(p.wrap(FluentKeyProvider.randomKey(), create: true), throwsA(keyError(missing: false)));
    });

    test('every write is refused while the store has no key (a task before the app): FluentKeyException, not missing', () async {
      secretsInBackground(keyProvider: provider, directory: dir);
      expect(await FluentSecrets.state(), FluentSecretsState.noKey);
      final FluentSecretStore me = FluentSecrets.main;
      final List<Future<void> Function()> writes = [
        () => me.writeAll({'a': '1'}),
        () => me.update((_) => {'a': '1'}),
        me.signOut,
        me.remove,
        () => me.importOnce('v1', () async => {'a': '1'}),
      ];
      for (final Future<void> Function() w in writes) {
        await expectLater(w(), throwsA(keyError(missing: false)));
      }
      expect(await FluentSecrets.main.refresh('a', stale: null, fetch: (_) async => 'x'), isNull);
      expect((await FluentSecrets.session()).isCurrent, isFalse);
    });

    test('writes are refused with missing: true while a task sees the key lost', () async {
      await (await other(provider, app: true)).write('main', {'a': text('1')});
      await provider.forget();
      secretsInBackground(keyProvider: provider, directory: dir);
      expect(await FluentSecrets.state(), FluentSecretsState.keyLost);
      await expectLater(FluentSecrets.write('a', '2'), throwsA(keyError(missing: true)));
      await expectLater(FluentSecrets.signOut(), throwsA(keyError(missing: true)));
    });
  });
}

Uint8List? _kept;
