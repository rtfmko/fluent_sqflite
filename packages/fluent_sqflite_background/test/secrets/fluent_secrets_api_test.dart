// The public API of the secrets store: values of every kind per account, expiry, one-transaction updates, watching
// (also another connection's writes), one refresh at a time (also against another connection's lease), sessions that
// end with a sign-out, imports run once, key rotation (also to another provider), reset, deleting the whole store, a
// damaged file moved aside, the size limit, the app-only calls ignored in a background task, and the states stream.
@Timeout(Duration(seconds: 30))
library;

import 'dart:async';
import 'dart:convert';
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
  Token(this.access, this.until);
  factory Token.fromJson(Map<String, dynamic> j) => Token(j['access']! as String, j['until']! as int);
  final String access;
  final int until;
  Map<String, dynamic> toJson() => {'access': access, 'until': until};
}

void main() {
  setUpFluentTests();

  late String dir;
  late CountingProvider provider;
  final FluentTestClock clock = FluentTestClock();
  final List<FluentIssue> issues = [];
  final List<Database> others = [];
  StreamSubscription<FluentIssue>? listener;

  setUp(() async {
    dir = '${await databaseFactory.getDatabasesPath()}/secrets_api_${DateTime.now().microsecondsSinceEpoch}';
    await Directory(dir).create(recursive: true);
    SecretStoreCore.retryPauses = const [Duration(milliseconds: 1), Duration(milliseconds: 1), Duration(milliseconds: 1)];
    FluentLog.forgetIssues();
    issues.clear();
    listener = FluentDb.onIssue().listen(issues.add);
    provider = newProvider();
    expect(await FluentSecrets.open(keyProvider: provider, directory: dir), FluentSecretsState.ready);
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

  /// Another connection to the store file (another isolate or process).
  Future<SecretStoreCore> other({bool app = false, FluentKeyProvider? p}) async {
    final Database db = await databaseFactory.openDatabase(file(), options: OpenDatabaseOptions(singleInstance: false));
    others.add(db);
    return SecretStoreCore.open(db, p ?? provider, app: app);
  }

  /// Waits (real I/O of the database isolate) until [done] holds.
  Future<void> until(bool Function() done) async {
    final Stopwatch w = Stopwatch()..start();
    while (!done()) {
      if (w.elapsed > const Duration(seconds: 5)) fail('timed out');
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  Future<List<FluentIssueKind>> kinds() async {
    await pumpEventQueue();
    return [for (final FluentIssue i in issues) i.kind];
  }

  group('values', () {
    test('strings, JSON values, bytes and models come back as written; readAll, names, contains, delete', () async {
      final FluentSecretStore me = FluentSecrets.account('user_1');
      await me.write('token', 'abc');
      await me.write('scopes', ['read', 'write']);
      await me.write('limits', {'max': 3});
      await me.write('count', 7);
      await me.writeBytes('raw', Uint8List.fromList([0, 1, 255]));
      await me.writeModel('session', Token('a1', 99));
      expect(await me.read('token'), 'abc');
      expect(await me.read('limits'), '{"max":3}', reason: 'JSON values read as their text');
      expect(await me.readJson<List<dynamic>>('scopes'), ['read', 'write']);
      expect(await me.readJson<int>('count'), 7);
      expect(await me.readBytes('raw'), [0, 1, 255]);
      expect(await me.read('raw'), isNull, reason: 'bytes are read with readBytes');
      expect((await me.readModel('session', Token.fromJson))!.access, 'a1');
      expect(await me.readAll(), {'token': 'abc', 'scopes': ['read', 'write'], 'limits': {'max': 3}, 'count': 7, 'raw': [0, 1, 255], 'session': {'access': 'a1', 'until': 99}});
      expect(await me.names(), unorderedEquals(['token', 'scopes', 'limits', 'count', 'raw', 'session']));
      expect(await me.contains('token'), isTrue);
      await me.delete('token');
      expect(await me.contains('token'), isFalse);
      expect(await me.read('token'), isNull);
    });

    test('readEntry tells when a value was written and when it expires; an expired value reads as null', () async {
      await FluentSecrets.write('token', 't', expiresAt: clock.now.add(const Duration(minutes: 5)));
      final FluentSecretEntry e = (await FluentSecrets.main.readEntry('token'))!;
      expect(e.value, 't');
      expect(clock.now.difference(e.updatedAt).inMilliseconds, inInclusiveRange(0, 2000));
      expect(e.expiresAt!.difference(e.updatedAt).inSeconds, inInclusiveRange(298, 300));
      clock.advance(const Duration(minutes: 5));
      expect(await FluentSecrets.read('token'), isNull);
      expect(await FluentSecrets.main.names(), isEmpty);
    });

    test('accounts keep apart; main is account "main"; accounts() lists those with a store', () async {
      await FluentSecrets.write('token', 'main');
      await FluentSecrets.account('a').write('token', 'a');
      expect(await FluentSecrets.account('main').read('token'), 'main');
      expect(await FluentSecrets.account('a').read('token'), 'a');
      expect(FluentSecrets.main, FluentSecrets.account('main'));
      expect(await FluentSecrets.accounts(), unorderedEquals(['main', 'a']));
    });

    test('writeAll writes in one transaction and null deletes', () async {
      await FluentSecrets.writeAll({'a': '1', 'b': '2'});
      await FluentSecrets.writeAll({'a': null, 'c': 3});
      expect(await FluentSecrets.main.readAll(), {'b': '2', 'c': 3});
    });

    test('a value over maxValueBytes is refused with a warning and nothing is written', () async {
      await secretsResetForTests();
      await FluentSecrets.open(keyProvider: provider, directory: dir, config: const FluentSecretsConfig(maxValueBytes: 8));
      await expectLater(FluentSecrets.write('big', '123456789'), throwsA(isA<FluentArgumentException>()));
      await expectLater(FluentSecrets.writeAll({'ok': '1', 'big': '123456789'}), throwsA(isA<FluentArgumentException>()));
      expect(await FluentSecrets.main.names(), isEmpty);
      expect(await kinds(), contains(FluentIssueKind.secretsTooLarge));
      expect(issues.map((FluentIssue i) => '${i.title} ${i.fix}').join(), isNot(contains('123456789')));
    });

    test('update reads, changes and writes in one transaction; names it leaves out stay', () async {
      await FluentSecrets.writeAll({'n': 1, 'keep': 'k'});
      final Map<String, Object?> after = await FluentSecrets.main.update((Map<String, Object?> now) => {'n': (now['n']! as int) + 1, 'gone': null});
      expect(after, {'n': 2, 'keep': 'k'});
      await Future.wait([for (int i = 0; i < 10; i++) FluentSecrets.main.update((Map<String, Object?> now) => {'n': (now['n']! as int) + 1})]);
      expect(await FluentSecrets.readJson<int>('n'), 12);
    });
  });

  group('watch', () {
    test('gives the value now, then every change: this isolate at once, another connection after a check', () async {
      final List<String?> seen = [];
      final StreamSubscription<String?> sub = FluentSecrets.watch('token').listen(seen.add);
      try {
        await until(() => seen.isNotEmpty);
        expect(seen, [null]);
        await FluentSecrets.write('token', '1');
        await until(() => seen.length == 2);
        expect(seen, [null, '1']);
        await FluentSecrets.write('token', '1');
        await FluentSecrets.write('other', 'x');
        final SecretStoreCore task = await other();
        await task.write('main', {'token': text('2')});
        clock.advance(FluentSecretsConfig.defaultWatchInterval);
        await until(() => seen.length == 3);
        expect(seen, [null, '1', '2'], reason: 'the same value is not repeated');
      } finally {
        await sub.cancel();
      }
    });
  });

  group('refresh', () {
    test('calls at once in one isolate fetch once and all get the new value', () async {
      await FluentSecrets.write('token', 'old');
      int fetches = 0;
      final Completer<void> gate = Completer();
      Future<String> fetch(String? old) async {
        fetches++;
        await gate.future;
        return 'new';
      }

      final List<Future<String?>> calls = [for (int i = 0; i < 3; i++) FluentSecrets.main.refresh('token', stale: 'old', fetch: fetch)];
      await pumpEventQueue();
      gate.complete();
      expect(await Future.wait(calls), ['new', 'new', 'new']);
      expect(fetches, 1);
      expect(await FluentSecrets.main.refresh('token', stale: 'old', fetch: fetch), 'new', reason: 'already replaced: no fetch');
      expect(fetches, 1);
    });

    test('waits for a refresh another connection runs and takes its value without fetching', () async {
      await FluentSecrets.write('token', 'old');
      final SecretStoreCore task = await other(app: true);
      final String lease = task.leaseOf('main', 'token');
      expect(await task.tryLease(lease, const Duration(minutes: 2)), isTrue);
      bool fetched = false;
      final Future<String?> waiting = FluentSecrets.main.refresh('token', stale: 'old', fetch: (_) async => (fetched = true, 'mine').$2);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await task.write('main', {'token': text('theirs')});
      await task.endLease(lease);
      expect(await waiting.timeout(const Duration(seconds: 10)), 'theirs');
      expect(fetched, isFalse);
    });

    test('a sign-out during the fetch drops its value: null, and nothing is written', () async {
      await FluentSecrets.write('token', 'old');
      final String? r = await FluentSecrets.main.refresh(
        'token',
        stale: 'old',
        fetch: (_) async {
          await FluentSecrets.signOut();
          return 'new';
        },
      );
      expect(r, isNull);
      expect(await FluentSecrets.read('token'), isNull);
    });
  });

  group('sessions and accounts', () {
    test('a session reads once; refresh updates it; a sign-out ends it', () async {
      await FluentSecrets.writeAll({'token': 't1', 'refresh': 'r1', 'baseUrl': 'https://api'});
      final FluentSecretSession s = await FluentSecrets.session();
      expect(s.account, 'main');
      expect(s['token'], 't1');
      expect(s['baseUrl'], 'https://api');
      expect(s.isCurrent, isTrue);
      expect(await s.refresh('token', fetch: (String? old) async => 't2'), 't2');
      expect(s['token'], 't2');
      expect(await FluentSecrets.read('token'), 't2');
      await FluentSecrets.signOut();
      expect(s.isCurrent, isFalse);
      expect(await s.refresh('token', fetch: (_) async => 't3'), isNull);
      expect(await FluentSecrets.read('token'), isNull);
    });

    test('importOnce reads the old store once and its mark never shows', () async {
      int reads = 0;
      Future<Map<String, Object?>> old() async {
        reads++;
        return {'token': 'from old', 'nothing': null};
      }

      await FluentSecrets.main.importOnce('secure_storage_v1', old);
      await FluentSecrets.main.importOnce('secure_storage_v1', old);
      expect(reads, 1);
      expect(await FluentSecrets.main.readAll(), {'token': 'from old'});
      expect(await FluentSecrets.main.names(), ['token']);
    });

    test('remove forgets the account and its values', () async {
      await FluentSecrets.account('a').write('token', 't');
      await FluentSecrets.account('a').remove();
      expect(await FluentSecrets.account('a').read('token'), isNull);
      expect(await FluentSecrets.accounts(), isEmpty);
    });
  });

  group('the store', () {
    test('rotateKey() wraps the store key under a new provider key; the values stay', () async {
      await FluentSecrets.write('token', 't');
      await FluentSecrets.rotateKey();
      expect(await FluentSecrets.read('token'), 't');
      await secretsResetForTests();
      expect(await FluentSecrets.open(keyProvider: provider, directory: dir), FluentSecretsState.ready);
      expect(await FluentSecrets.read('token'), 't');
    });

    test('rotateKey(to:) moves the store to another provider without losing anything', () async {
      await FluentSecrets.write('token', 't');
      final CountingProvider next = newProvider();
      await FluentSecrets.rotateKey(to: next);
      await secretsResetForTests();
      expect(await FluentSecrets.open(keyProvider: next, directory: dir), FluentSecretsState.ready);
      expect(await FluentSecrets.read('token'), 't');
      expect(next.creates, 1);
    });

    test('reset forgets every key and value and the store goes on working', () async {
      await FluentSecrets.account('a').write('token', 't');
      await FluentSecrets.reset();
      expect(await FluentSecrets.accounts(), isEmpty);
      expect(await FluentSecrets.state(), FluentSecretsState.ready);
      await FluentSecrets.write('token', 'new');
      expect(await FluentSecrets.read('token'), 'new');
    });

    test('deleteStore deletes the file and the key; the next call opens a new store', () async {
      await FluentSecrets.write('token', 't');
      await FluentSecrets.deleteStore();
      for (final String suffix in ['', '-wal', '-shm', '-journal']) {
        expect(File('${file()}$suffix').existsSync(), isFalse, reason: 'fluent_secrets.db$suffix');
      }
      expect(await FluentSecrets.read('token'), isNull);
      expect(await FluentSecrets.state(), FluentSecretsState.ready);
      expect(provider.creates, 2, reason: 'a new key for the new store');
    });

    test('a damaged file is moved aside with an autoFix and a new store opens', () async {
      await secretsResetForTests();
      await File(file()).writeAsBytes(List<int>.filled(4096, 7));
      expect(await FluentSecrets.open(keyProvider: provider, directory: dir), FluentSecretsState.ready);
      await FluentSecrets.write('token', 't');
      expect(await FluentSecrets.read('token'), 't');
      expect(Directory(dir).listSync().where((FileSystemEntity f) => f.path.contains('.corrupt-')), hasLength(1));
      expect(await kinds(), contains(FluentIssueKind.secretsRepaired));
    });

    test('close, then any call opens again with the same settings', () async {
      await FluentSecrets.write('token', 't');
      await FluentSecrets.close();
      expect(await FluentSecrets.read('token'), 't');
    });

    test('states tells the UI when the store becomes unavailable and ready again', () async {
      await secretsResetForTests();
      provider.failWith = StateError('keystore busy');
      expect(await FluentSecrets.open(keyProvider: provider, directory: dir), FluentSecretsState.unavailable);
      final List<FluentSecretsState> seen = [];
      final StreamSubscription<FluentSecretsState> sub = FluentSecrets.states.listen(seen.add);
      provider.failWith = null;
      expect(await FluentSecrets.state(), FluentSecretsState.ready);
      await pumpEventQueue();
      expect(seen, [FluentSecretsState.ready]);
      await sub.cancel();
    });
  });

  group('in a background task', () {
    test('a new store has no key: reads give null, writes are refused, app-only calls do nothing (a warning)', () async {
      await secretsResetForTests();
      final String taskDir = '$dir/task';
      await Directory(taskDir).create();
      secretsInBackground(keyProvider: provider, directory: taskDir);
      expect(await FluentSecrets.state(), FluentSecretsState.noKey);
      expect(await FluentSecrets.read('token'), isNull);
      await expectLater(FluentSecrets.write('token', 't'), throwsA(isA<FluentKeyException>()));
      await FluentSecrets.reset();
      await FluentSecrets.rotateKey();
      await FluentSecrets.deleteStore();
      expect(await kinds(), containsAll([FluentIssueKind.secretsNoKey, FluentIssueKind.ignoredCall]));
      expect(provider.creates, 1, reason: 'only the app of setUp made a key');
    });

    test('a task reads what the app wrote, with the same provider', () async {
      await FluentSecrets.write('token', 'from the app');
      await secretsResetForTests();
      secretsInBackground(keyProvider: provider, directory: dir);
      expect(await FluentSecrets.read('token'), 'from the app');
      expect(utf8.decode(utf8.encode((await FluentSecrets.session())['token']!)), 'from the app');
      await FluentSecrets.reset();
      await FluentSecrets.deleteStore();
      await FluentSecrets.rotateKey(to: newProvider());
      expect(await FluentSecrets.read('token'), 'from the app', reason: 'the app-only calls did nothing in the task');
      expect(File(file()).existsSync(), isTrue);
    });
  });
}
