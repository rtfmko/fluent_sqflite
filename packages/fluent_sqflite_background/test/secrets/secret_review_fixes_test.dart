// Fixes of the dev.5 code review of the secrets store, with the edge cases around them: one key making at a time
// per connection, rotations one after another, a pending rotation tried at once and then rarely, the caches (values,
// account keys, account hashes) across accounts, other connections, concurrent calls and their bounds, one
// `data_version` per public call, waits that send no writes, the watch timer and the app lifecycle.
@Timeout(Duration(seconds: 60))
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:fluent_sqflite/diagnostics.dart';
import 'package:fluent_sqflite/fluent_sqflite.dart';
import 'package:fluent_sqflite/src/internal.dart' show FluentLog;
import 'package:fluent_sqflite_background/fluent_sqflite_background.dart';
import 'package:fluent_sqflite_background/src/secrets/fluent_secret_crypto.dart';
import 'package:fluent_sqflite_background/src/secrets/fluent_secret_store_core.dart';
import 'package:fluent_sqflite_background/src/secrets/fluent_secrets.dart'
    show secretsInBackground, secretsLifecycleChanged, secretsResetForTests, secretsWatchTimerRuns;
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';

import 'secret_test_helpers.dart';

/// A provider that answers like a platform (a few event-loop turns), counts its calls, can fail, and tracks how many
/// of its key operations run at once.
class ProbeProvider extends FluentKeyProvider {
  ProbeProvider() : inner = FluentKeyProvider.memory(FluentKeyProvider.randomKey());

  final FluentKeyProvider inner;
  int failCreates = 0, creates = 0, unwraps = 0, forgets = 0, forgetExcepts = 0, active = 0, maxActive = 0;
  Object? failUnwrap;

  @override
  String get id => 'memory';

  Future<T> _op<T>(Future<T> Function() f) async {
    active++;
    if (active > maxActive) maxActive = active;
    try {
      await Future<void>.delayed(const Duration(milliseconds: 3));
      return await f();
    } finally {
      active--;
    }
  }

  @override
  Future<Uint8List> wrap(Uint8List key, {required bool create}) => _op(() async {
    if (create) {
      if (failCreates > 0) {
        failCreates--;
        throw StateError('keystore busy');
      }
      creates++;
    }
    return inner.wrap(key, create: create);
  });

  @override
  Future<Uint8List> unwrap(Uint8List wrapped) => _op(() async {
    unwraps++;
    if (failUnwrap != null) throw failUnwrap!;
    return inner.unwrap(wrapped);
  });

  @override
  Future<void> forget() => _op(() async {
    forgets++;
    await inner.forget();
  });

  @override
  Future<void> forgetExcept(Uint8List wrapped) async => forgetExcepts++;
}

void main() {
  setUpFluentTests();

  late String dir;
  late StoreFile store;
  final FluentTestClock clock = FluentTestClock();
  final List<FluentIssue> issues = [];
  StreamSubscription<FluentIssue>? listener;

  setUp(() async {
    dir = '${await databaseFactory.getDatabasesPath()}/secret_review_${DateTime.now().microsecondsSinceEpoch}';
    await Directory(dir).create(recursive: true);
    store = StoreFile('$dir/${FluentSecrets.fileName}');
    SecretStoreCore.retryPauses = const [Duration(milliseconds: 1), Duration(milliseconds: 1), Duration(milliseconds: 1)];
    SecretStoreCore.keyWait = const Duration(milliseconds: 400);
    FluentLog.forgetIssues();
    issues.clear();
    listener = FluentDb.onIssue().listen(issues.add);
  });

  tearDown(() async {
    await listener?.cancel();
    await secretsResetForTests();
    await store.close();
    SecretStoreCore.retryPauses = SecretStoreCore.defaultRetryPauses;
    SecretStoreCore.keyWait = SecretStoreCore.defaultKeyWait;
    clock.reset();
  });

  Future<int> liveSlots() => store.count('keys', '"lost_at" IS NULL');

  group('one key operation at a time per connection', () {
    test('calls at once after a failed first key making make exactly one store key', () async {
      final ProbeProvider p = ProbeProvider()..failCreates = 4; // the first making and its three retries
      final SecretStoreCore app = await store.core(p);
      expect(app.state, FluentSecretsState.unavailable);
      expect(await Future.wait([for (int i = 0; i < 8; i++) app.check()]), everyElement(isTrue));
      expect(p.creates, 1, reason: 'one making for all eight calls');
      expect(p.maxActive, 1);
      expect(await liveSlots(), 1);
      await app.write('a', {'token': text('t')});
      final SecretStoreCore task = await store.core(p, app: false);
      expect(asText(await task.read('a', 'token')), 't', reason: 'the task reads the one key the app writes with');
    });

    test('calls at once while the provider is unreachable ask it once per try, not once per call', () async {
      final ProbeProvider p = ProbeProvider();
      final SecretStoreCore app = await store.core(p);
      await app.write('a', {'token': text('t')});
      final SecretStoreCore task = await store.core(p..failUnwrap = StateError('locked'), app: false);
      expect(task.state, FluentSecretsState.unavailable);
      p.unwraps = 0;
      p.failUnwrap = null;
      final List<SecretRecord?> read = await Future.wait([for (int i = 0; i < 10; i++) task.read('a', 'token')]);
      expect(read.map(asText), everyElement('t'));
      expect(p.unwraps, 1);
    });

    test('two rotations at once run one after another; the store opens with the last wrap, nothing is lost', () async {
      final ProbeProvider p = ProbeProvider();
      final SecretStoreCore app = await store.core(p);
      await app.write('a', {'token': text('t')});
      p.maxActive = 0;
      await Future.wait([app.rewrap(p, forgetOld: true), app.rewrap(p, forgetOld: true)]);
      expect(p.forgets, 2);
      expect(p.maxActive, 1, reason: 'never two key operations at once');
      final SecretStoreCore again = await store.core(p);
      expect(again.state, FluentSecretsState.ready);
      expect(asText(await again.read('a', 'token')), 't');
      expect(await store.count('keys', '"lost_at" IS NOT NULL'), 0);
    });

    test('a rotation unwraps the store key again (the raw key is not kept between calls)', () async {
      final ProbeProvider p = ProbeProvider();
      final SecretStoreCore app = await store.core(p);
      await app.write('a', {'token': text('t')});
      p.unwraps = 0;
      await app.rewrap(p, forgetOld: false);
      expect(p.unwraps, 1);
      expect(asText(await (await store.core(p, app: false)).read('a', 'token')), 't');
    });
  });

  group('a rotation whose new wrap is not stored yet', () {
    test('the next call tries once at once; later calls at most every 30 s; on success the old keys are dropped', () async {
      final ProbeProvider p = ProbeProvider();
      final SecretStoreCore app = await store.core(p);
      await app.write('a', {'token': text('t')});
      p.failCreates = 100;
      await expectLater(app.rewrap(p, forgetOld: true), throwsA(isA<FluentKeyException>()));
      final int afterRotation = 100 - p.failCreates;
      expect(asText(await app.read('a', 'token')), 't', reason: 'the key stays in this connection');
      expect(100 - p.failCreates - afterRotation, 1, reason: 'the next call: one try, no retries');
      for (int i = 0; i < 10; i++) {
        await app.read('a', 'token');
      }
      expect(100 - p.failCreates - afterRotation, 1, reason: 'no try for every call');
      clock.advance(SecretStoreCore.rewrapRetryEvery);
      p.failCreates = 0;
      final int excepts = p.forgetExcepts;
      expect(asText(await app.read('a', 'token')), 't');
      expect(p.creates, greaterThanOrEqualTo(1));
      expect(p.forgetExcepts, excepts + 1, reason: 'keys left by the failed tries are dropped');
      final SecretStoreCore fresh = await store.core(p);
      expect(asText(await fresh.read('a', 'token')), 't');
      p.failCreates = 100;
      clock.advance(SecretStoreCore.rewrapRetryEvery);
      await app.read('a', 'token');
      expect(p.failCreates, 100, reason: 'nothing pending any more');
    });

    test('another connection that took the key lease meanwhile ends the pending rotation (no endless tries)', () async {
      final ProbeProvider p = ProbeProvider();
      final SecretStoreCore app = await store.core(p);
      await app.write('a', {'token': text('t')});
      p.failCreates = 100;
      await expectLater(app.rewrap(p, forgetOld: true), throwsA(isA<FluentKeyException>()));
      clock.advance(SecretStoreCore.keyLeaseTime + const Duration(seconds: 1)); // this connection's lease ran out
      final SecretStoreCore other = await store.core(ProbeProvider()); // another app takes the lease: makes a new key
      expect(await other.tryLease(SecretStoreCore.keyLease, SecretStoreCore.keyLeaseTime), isTrue);
      final int left = p.failCreates;
      await app.check();
      clock.advance(SecretStoreCore.rewrapRetryEvery);
      await app.check();
      expect(p.failCreates, left, reason: 'the rotation was given up: no wrap tried');
    });
  });

  group('caches', () {
    late ProbeProvider p;
    late SecretStoreCore app;

    setUp(() async {
      p = ProbeProvider();
      app = await store.core(p);
    });

    test('accounts never see each other: same names, writes, sign-out and removal of one keep the other', () async {
      await app.write('a', {'token': text('A1')});
      await app.write('b', {'token': text('B1')});
      for (int i = 0; i < 3; i++) {
        expect(asText(await app.read('a', 'token')), 'A1');
        expect(asText(await app.read('b', 'token')), 'B1');
      }
      await app.write('a', {'token': text('A2')});
      expect(asText(await app.read('b', 'token')), 'B1');
      expect(asText(await app.read('a', 'token')), 'A2');
      await app.signOut('a');
      expect(await app.read('a', 'token'), isNull);
      expect(asText(await app.read('b', 'token')), 'B1');
      await app.write('a', {'token': text('A3')});
      expect(asText(await app.read('a', 'token')), 'A3');
      await app.removeAccount('a');
      expect(await app.read('a', 'token'), isNull);
      await app.write('a', {'token': text('A4')});
      expect(asText(await app.read('a', 'token')), 'A4', reason: 'a removed account comes back with a new key');
      expect(asText(await app.read('b', 'token')), 'B1');
      final SecretStoreCore fresh = await store.core(p, app: false);
      expect(asText(await fresh.read('a', 'token')), 'A4');
      expect(asText(await fresh.read('b', 'token')), 'B1');
    });

    test('another connection writes, deletes, signs out and removes: the next read sees each change', () async {
      await app.write('a', {'token': text('1'), 'keep': text('k')});
      expect(asText(await app.read('a', 'token')), '1');
      expect(await app.read('a', 'missing'), isNull); // a name known to have no value
      final SecretStoreCore task = await store.core(p, app: false);
      await task.write('a', {'token': text('2'), 'missing': text('now')});
      expect(asText(await app.read('a', 'token')), '2');
      expect(asText(await app.read('a', 'missing')), 'now', reason: 'a name known missing is read again after a change');
      await task.write('a', {'token': null});
      expect(await app.read('a', 'token'), isNull);
      final int epoch = await app.epoch('a');
      await task.signOut('a');
      expect(await app.read('a', 'keep'), isNull);
      expect(await app.epoch('a'), greaterThan(epoch));
      await task.write('a', {'token': text('3')});
      await task.removeAccount('a');
      expect(await app.read('a', 'token'), isNull);
    });

    test('account keys are kept across other connections\' changes: no new derivation per change', () async {
      await app.write('a', {'token': text('1')});
      await app.write('b', {'token': text('1')});
      final SecretStoreCore task = await store.core(p, app: false);
      await app.read('a', 'token');
      await app.read('b', 'token');
      await task.write('a', {'n': text('first')}); // the task derives its own key for "a" once
      final int derived = SecretAccountKeys.derived;
      for (int i = 0; i < 5; i++) {
        await task.write('a', {'n': text('$i')});
        expect(await task.tryLease('some lease', const Duration(minutes: 1)), isTrue);
        await task.endLease('some lease');
        expect(asText(await app.read('a', 'n')), '$i');
        expect(asText(await app.read('b', 'token')), '1');
      }
      expect(SecretAccountKeys.derived, derived, reason: 'the keys of an account key stay while its id is the same');
    });

    test('a removed account drops its keys; one made again gets new ones', () async {
      await app.write('a', {'token': text('1')});
      final int derived = SecretAccountKeys.derived;
      await app.removeAccount('a');
      await app.write('a', {'token': text('2')});
      expect(SecretAccountKeys.derived, derived + 1);
      expect(asText(await app.read('a', 'token')), '2');
    });

    test('calls at once on one name: the last write wins and no read sees a value older than the write before it', () async {
      final List<Future<void>> calls = [];
      for (int i = 0; i < 20; i++) {
        calls.add(app.write('a', {'n': text('$i')}).then((_) async {
          final int seen = int.parse(asText(await app.read('a', 'n'))!);
          expect(seen, greaterThanOrEqualTo(i));
        }));
      }
      await Future.wait(calls);
      expect(asText(await app.read('a', 'n')), '19');
      expect(asText(await (await store.core(p, app: false)).read('a', 'n')), '19');
    });

    test('the value cache stays bounded and still answers right after it was emptied', () async {
      await app.write('a', {for (int i = 0; i < 20; i++) 'v$i': text('$i')});
      for (int i = 0; i < 600; i++) {
        await app.read('a', 'missing $i');
        expect(app.cachedValues('a'), lessThanOrEqualTo(SecretStoreCore.maxCachedValues));
      }
      for (int i = 0; i < 20; i++) {
        expect(asText(await app.read('a', 'v$i')), '$i');
      }
    });

    test('a cached value still expires on time', () async {
      await app.write('a', {'token': text('t')}, expiresAt: clock.now.add(const Duration(minutes: 1)));
      expect(asText(await app.read('a', 'token')), 't');
      clock.advance(const Duration(minutes: 1));
      expect(await app.read('a', 'token'), isNull);
    });

    test('account hashes stay bounded over many accounts and stay right', () async {
      for (int i = 0; i < 150; i++) {
        await app.write('user $i', {'token': text('$i')});
      }
      for (int i = 0; i < 150; i += 7) {
        expect(asText(await app.read('user $i', 'token')), '$i');
      }
      expect(await app.accounts(), hasLength(150));
    });
  });

  group('costs', () {
    late StatementCounter sql;
    late ProbeProvider p;

    setUp(() async {
      sql = await StatementCounter.install();
      p = ProbeProvider();
      await FluentSecrets.open(keyProvider: p, directory: dir);
      await FluentSecrets.writeAll({'token': 't', 'refresh': 'r'});
    });

    tearDown(() => sql.uninstall());

    int dataVersions() => sql.statements.where((s) => s.contains('data_version')).length;

    test('the file is opened with synchronous = NORMAL (WAL)', () async {
      final Database db = await store.connect();
      final SecretStoreCore c = await SecretStoreCore.open(db, p, app: false);
      expect(Sqflite.firstIntValue(await c.db.rawQuery('PRAGMA synchronous')), 1);
    });

    test('one data_version per public call, also for calls of several steps', () async {
      await FluentSecrets.read('token');
      sql.reset();
      await FluentSecrets.main.importOnce('old', () async => {'x': 'y'});
      expect(dataVersions(), 1, reason: sql.statements.join('\n'));
      sql.reset();
      expect(await FluentSecrets.main.refresh('token', stale: 'not it', fetch: (_) async => fail('no fetch')), 't');
      expect(dataVersions(), 1, reason: sql.statements.join('\n'));
      sql.reset();
      await FluentSecrets.main.session();
      expect(dataVersions(), 1);
    });

    test('the first call after open does not read the key slot again', () async {
      await secretsResetForTests();
      await FluentSecrets.open(keyProvider: p, directory: dir);
      sql.reset();
      expect(await FluentSecrets.read('token'), 't');
      expect(sql.statements.where((s) => s.contains('"wrapped", "provider" FROM "keys"')), isEmpty, reason: sql.statements.join('\n'));
      expect(sql.count, lessThanOrEqualTo(3), reason: sql.statements.join('\n'));
    });

    test('a session fills the cache: a read after it sends one statement', () async {
      await FluentSecrets.session();
      sql.reset();
      expect(await FluentSecrets.read('refresh'), 'r');
      expect(sql.count, 1, reason: sql.statements.join('\n'));
    });

    test('a refresh that waits for another connection sends no writes while it waits, and takes its value', () async {
      final SecretStoreCore task = await store.core(p, app: false);
      final String lease = task.leaseOf('main', 'token');
      expect(await task.tryLease(lease, const Duration(minutes: 2)), isTrue);
      sql.reset();
      final Future<String?> waiting = FluentSecrets.main.refresh('token', stale: 't', fetch: (_) async => fail('the other one fetches'));
      await Future<void>.delayed(const Duration(milliseconds: 400));
      final List<String> writes = [for (final String s in sql.statements) if (s.contains('"leases"') && !s.trimLeft().startsWith('SELECT')) s];
      expect(writes.length, lessThanOrEqualTo(2), reason: 'one try of the lease, then reads only:\n${writes.join('\n')}');
      await task.write('main', {'token': text('fresh')});
      await task.endLease(lease);
      expect(await waiting.timeout(const Duration(seconds: 5)), 'fresh');
    });

    test('a refresh that waits ends with a sign-out made meanwhile', () async {
      final SecretStoreCore task = await store.core(p, app: false);
      final String lease = task.leaseOf('main', 'token');
      expect(await task.tryLease(lease, const Duration(minutes: 2)), isTrue);
      final Future<String?> waiting = FluentSecrets.main.refresh('token', stale: 't', fetch: (_) async => fail('signed out'));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await task.signOut('main');
      expect(await waiting.timeout(const Duration(seconds: 5)), isNull);
    });

    test('a lease given back is taken again with one statement', () async {
      final SecretStoreCore task = await store.core(p, app: false);
      expect(await task.tryLease('l', const Duration(minutes: 1)), isTrue);
      await task.endLease('l');
      sql.reset();
      expect(await task.tryLease('l', const Duration(minutes: 1)), isTrue);
      expect(sql.count, 1, reason: sql.statements.join('\n'));
      final SecretStoreCore other = await store.core(p, app: false);
      expect(await other.tryLease('l', const Duration(minutes: 1)), isFalse, reason: 'held again');
    });
  });

  group('watch timer', () {
    late ProbeProvider p;

    setUp(() async {
      p = ProbeProvider();
      await FluentSecrets.open(keyProvider: p, directory: dir);
    });

    Future<void> until(bool Function() done) async {
      final Stopwatch w = Stopwatch()..start();
      while (!done()) {
        if (w.elapsed > const Duration(seconds: 5)) fail('timed out');
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }

    test('stops while the app is in the background and catches up when it is back', () async {
      final List<String?> seen = [];
      final StreamSubscription<String?> sub = FluentSecrets.watch('token').listen(seen.add);
      try {
        await until(() => seen.isNotEmpty);
        expect(secretsWatchTimerRuns, isTrue);
        secretsLifecycleChanged(AppLifecycleState.paused);
        expect(secretsWatchTimerRuns, isFalse);
        final SecretStoreCore task = await store.core(p, app: false);
        await task.write('main', {'token': text('bg')});
        clock.advance(FluentSecretsConfig.defaultWatchInterval * 3);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(seen, [null], reason: 'no polling in the background');
        secretsLifecycleChanged(AppLifecycleState.resumed);
        expect(secretsWatchTimerRuns, isTrue);
        await until(() => seen.length == 2);
        expect(seen.last, 'bg');
      } finally {
        await sub.cancel();
      }
      expect(secretsWatchTimerRuns, isFalse);
    });

    test('starts again after a background run in the app isolate closed the store', () async {
      final List<String?> seen = [];
      final StreamSubscription<String?> sub = FluentSecrets.watch('token').listen(seen.add);
      try {
        await until(() => seen.isNotEmpty);
        await FluentSecrets.close(); // what runTask does first
        final void Function() restore = secretsInBackground(keyProvider: p, directory: dir);
        expect(await FluentSecrets.read('token'), isNull); // the run uses the store as a task
        await FluentSecrets.close();
        restore();
        await until(() => secretsWatchTimerRuns);
        final SecretStoreCore task = await store.core(p, app: false);
        await task.write('main', {'token': text('after')});
        clock.advance(FluentSecretsConfig.defaultWatchInterval);
        await until(() => seen.length == 2);
        expect(seen.last, 'after');
      } finally {
        await sub.cancel();
      }
    });
  });

  group('messages and small parts', () {
    test('a value that cannot be written as JSON names no secret in its error', () async {
      await FluentSecrets.open(keyProvider: ProbeProvider(), directory: dir);
      final FluentException e = await FluentSecrets.write('my-private-name', Object()).then<FluentException>((_) => fail('refused'), onError: (Object e) => e as FluentException);
      expect('${e.message} ${e.hint}', isNot(contains('my-private-name')));
    });

    test('a damaged file is moved aside under the library clock time', () async {
      clock.set(DateTime.utc(2026, 12, 9, 10));
      await File('$dir/${FluentSecrets.fileName}').writeAsBytes(List<int>.filled(4096, 7));
      await FluentSecrets.open(keyProvider: ProbeProvider(), directory: dir);
      expect(File('$dir/${FluentSecrets.fileName}.corrupt-${DateTime.utc(2026, 12, 9, 10).millisecondsSinceEpoch}').existsSync(), isTrue);
    });

    test('random bytes: every length, not all the same', () {
      for (int n = 0; n <= 9; n++) {
        expect(SecretCrypto.randomBytes(n), hasLength(n));
      }
      final Uint8List a = SecretCrypto.randomBytes(32), b = SecretCrypto.randomBytes(32);
      expect(SecretCrypto.same(a, b), isFalse);
      expect(a.toSet().length, greaterThan(8));
    });

    test('hmac gives the same result for lists and byte lists', () {
      final Uint8List key = SecretCrypto.randomBytes(32);
      expect(SecretCrypto.hmac(key, Uint8List.fromList([1, 2, 3])), SecretCrypto.hmac(List<int>.of(key), [1, 2, 3]));
    });
  });
}
