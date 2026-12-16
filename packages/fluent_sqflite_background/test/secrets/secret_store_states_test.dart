// The states of the secrets store and how it gets out of them: passing failures retried inside the call and again on
// the next call (nothing deleted), a task that finds no key and later finds the app's, a lost key replaced by the app
// (old rows kept for `keepLostFor`, then purged; never with null) while a task waits for the app's new key, a store
// key replaced by another connection, repairs of missing tables and unreadable rows — each with its issue, published
// once for a state, and never with a value, a name or an account id in it.
@Timeout(Duration(seconds: 30))
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:fluent_sqflite/diagnostics.dart';
import 'package:fluent_sqflite/fluent_sqflite.dart';
// ignore: implementation_imports
import 'package:fluent_sqflite/src/internal.dart' show FluentLog;
import 'package:fluent_sqflite_background/fluent_sqflite_background.dart';
import 'package:fluent_sqflite_background/src/secrets/fluent_secret_store_core.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';

import 'secret_test_helpers.dart';

void main() {
  setUpFluentTests();

  late StoreFile file;
  final FluentTestClock clock = FluentTestClock();
  final List<FluentIssue> issues = [];
  StreamSubscription<FluentIssue>? listener;

  setUp(() async {
    file = StoreFile('${await databaseFactory.getDatabasesPath()}/secrets_${DateTime.now().microsecondsSinceEpoch}.db');
    SecretStoreCore.retryPauses = const [Duration(milliseconds: 1), Duration(milliseconds: 1), Duration(milliseconds: 1)];
    FluentLog.forgetIssues();
    issues.clear();
    listener = FluentDb.onIssue().listen(issues.add);
  });

  tearDown(() async {
    await listener?.cancel();
    SecretStoreCore.retryPauses = SecretStoreCore.defaultRetryPauses;
    clock.reset();
    await file.close();
  });

  Future<List<FluentIssueKind>> kinds() async {
    await pumpEventQueue();
    return [for (final FluentIssue i in issues) i.kind];
  }

  test('passing failures are tried three more times, with pauses of 50, 200 and 800 ms by default', () {
    expect(SecretStoreCore.defaultRetryPauses, const [Duration(milliseconds: 50), Duration(milliseconds: 200), Duration(milliseconds: 800)]);
  });

  group('passing failures', () {
    test('a provider that fails twice is tried again inside the open; no issue', () async {
      final CountingProvider p = newProvider();
      await (await file.core(p)).write('me', {'token': text('t')});
      p.failTimes = 2;
      final SecretStoreCore c = await file.core(p, app: false);
      expect(c.state, FluentSecretsState.ready);
      expect(p.unwraps, 3);
      expect(asText(await c.read('me', 'token')), 't');
      expect(await kinds(), isEmpty);
    });

    test('a provider that keeps failing leaves the store unavailable (one warning, nothing deleted); the next call tries again', () async {
      final CountingProvider p = newProvider();
      await (await file.core(p)).write('me', {'token': text('t')});
      p.failWith = StateError('keystore busy');
      final SecretStoreCore c = await file.core(p);
      expect(c.state, FluentSecretsState.unavailable);
      expect(p.unwraps, 4, reason: 'one try and three more');
      expect(await c.read('me', 'token'), isNull);
      expect(await c.read('me', 'token'), isNull);
      expect(await kinds(), [FluentIssueKind.secretsUnavailable], reason: 'once for the state');
      expect(issues.single.error, isA<FluentKeyException>());
      expect(await file.count('keys'), 1);
      expect(await file.count('keys', '"lost_at" IS NULL'), 1, reason: 'a passing failure never makes a new key');
      expect(await file.count('secret_values'), 1);
      p.failWith = null;
      expect(asText(await c.read('me', 'token')), 't', reason: 'the next call tried again');
      expect(c.state, FluentSecretsState.ready);
    });

    test('a write while unavailable is refused with a passing key error', () async {
      final CountingProvider p = newProvider();
      await file.core(p);
      p.failWith = StateError('keystore busy');
      final SecretStoreCore c = await file.core(p);
      await expectLater(c.write('me', {'token': text('t')}), throwsA(isA<FluentKeyException>().having((FluentKeyException e) => e.missing, 'missing', isFalse)));
    });
  });

  group('no key', () {
    test('a task finds no key (one warning) and finds the key the app made later, without opening again', () async {
      final CountingProvider p = newProvider();
      final SecretStoreCore task = await file.core(p, app: false);
      expect(task.state, FluentSecretsState.noKey);
      expect(await task.read('me', 'token'), isNull);
      expect(await kinds(), [FluentIssueKind.secretsNoKey]);
      expect(issues.single.type, FluentIssueType.warning);
      await (await file.core(p)).write('me', {'token': text('from the app')});
      expect(asText(await task.read('me', 'token')), 'from the app');
      expect(task.state, FluentSecretsState.ready);
    });
  });

  group('a lost key', () {
    test('the app makes a new store key and goes on; the old rows are kept, not readable, and reported once', () async {
      await (await file.core(newProvider())).write('me', {'token': text('old')});
      final CountingProvider other = newProvider();
      final SecretStoreCore app = await file.core(other);
      expect(app.state, FluentSecretsState.ready);
      expect(other.creates, 1);
      expect(await kinds(), [FluentIssueKind.secretsKeyLost]);
      expect(issues.single.type, FluentIssueType.error);
      expect(await app.read('me', 'token'), isNull);
      expect(await app.accounts(), isEmpty);
      await app.write('me', {'token': text('new')});
      expect(asText(await app.read('me', 'token')), 'new');
      expect(await file.count('keys'), 2);
      expect(await file.count('keys', '"lost_at" IS NOT NULL'), 1);
      expect(await file.count('secret_values'), 2, reason: 'the old row is kept');
      final SecretStoreCore again = await file.core(other);
      expect(again.state, FluentSecretsState.ready);
      expect(other.creates, 1, reason: 'a lost key is replaced once');
      expect(await kinds(), [FluentIssueKind.secretsKeyLost]);
    });

    test('a task never replaces a lost key nor asks the provider again; it picks up the key the app makes', () async {
      await (await file.core(newProvider())).write('me', {'token': text('old')});
      final CountingProvider now = newProvider();
      final SecretStoreCore task = await file.core(now, app: false);
      expect(task.state, FluentSecretsState.keyLost);
      expect(await task.read('me', 'token'), isNull);
      expect(await task.read('me', 'token'), isNull);
      expect(now.unwraps, 1, reason: 'the same lost slot is not unwrapped again');
      expect(now.creates, 0);
      await expectLater(task.write('me', {'token': text('t')}), throwsA(isA<FluentKeyException>().having((FluentKeyException e) => e.missing, 'missing', isTrue)));
      await (await file.core(now)).write('me', {'token': text('new')});
      expect(now.unwraps, 2, reason: 'the app tried the lost slot once');
      expect(asText(await task.read('me', 'token')), 'new');
      expect(now.unwraps, 3, reason: 'the task unwraps the new slot once');
    });

    test('a connection notices that another one replaced the store key and never writes under the old one', () async {
      final CountingProvider first = newProvider();
      final SecretStoreCore task = await file.core(first, app: false);
      final SecretStoreCore app = await file.core(first);
      expect(task.state, FluentSecretsState.noKey);
      await app.write('me', {'token': text('old')});
      expect(asText(await task.read('me', 'token')), 'old');
      await file.core(newProvider()); // the key store of the app was reset: a new store key
      expect(await task.read('me', 'token'), isNull);
      expect(task.state, FluentSecretsState.keyLost);
      await expectLater(task.write('me', {'token': text('t')}), throwsA(isA<FluentKeyException>()));
      expect(await file.count('secret_values'), 1);
    });

    test('old rows are purged by the app once keepLostFor has passed (an autoFix); a task never purges', () async {
      await (await file.core(newProvider())).write('me', {'token': text('old'), 'refresh': text('r')});
      final CountingProvider p = newProvider();
      await (await file.core(p)).write('me', {'token': text('new')});
      clock.advance(const Duration(days: 31));
      await file.core(p, app: false);
      expect(await file.count('secret_values'), 3, reason: 'a task never deletes');
      await file.core(p);
      expect(await file.count('keys'), 1);
      expect(await file.count('accounts'), 1);
      expect(await file.count('secret_values'), 1);
      expect(await kinds(), containsAllInOrder([FluentIssueKind.secretsKeyLost, FluentIssueKind.secretsLostPurged]));
      expect(issues.last.type, FluentIssueType.autoFix);
    });

    test('they stay before keepLostFor has passed, and forever with null', () async {
      await (await file.core(newProvider())).write('me', {'token': text('old')});
      final CountingProvider p = newProvider();
      await file.core(p, keepLostFor: null);
      clock.advance(const Duration(days: 29));
      await file.core(p);
      expect(await file.count('keys'), 2);
      clock.advance(const Duration(days: 1000));
      await file.core(p, keepLostFor: null);
      expect(await file.count('keys'), 2);
      expect(await file.count('secret_values'), 1);
      expect(await kinds(), isNot(contains(FluentIssueKind.secretsLostPurged)));
    });
  });

  group('repairs', () {
    test('a table dropped from outside is made again on the next call (an autoFix); the rest goes on', () async {
      final SecretStoreCore c = await file.core(newProvider());
      await c.write('me', {'token': text('t')});
      await c.db.execute('DROP TABLE "secret_values"');
      await c.db.execute('DROP TABLE "leases"');
      await c.write('you', {'token': text('u')});
      expect(asText(await c.read('you', 'token')), 'u');
      expect(await c.tryLease('refresh:me', const Duration(seconds: 30)), isTrue);
      expect(await kinds(), contains(FluentIssueKind.secretsRepaired));
      expect(issues.firstWhere((FluentIssue i) => i.kind == FluentIssueKind.secretsRepaired).type, FluentIssueType.autoFix);
    });

    test('a row that does not open is skipped (an autoFix) and kept; the others read and it can be written again', () async {
      final SecretStoreCore c = await file.core(newProvider());
      await c.write('me', {'token': text('t'), 'refresh': text('r')});
      final List<Map<String, Object?>> rows = await c.db.rawQuery('SELECT "name", "value" FROM "secret_values"');
      final Uint8List broken = Uint8List.fromList(rows.first['value']! as Uint8List);
      broken[broken.length - 1] ^= 1;
      await c.db.rawUpdate('UPDATE "secret_values" SET "value" = ? WHERE "name" = ?', [broken, rows.first['name']]);
      final SecretStoreCore other = await file.core(c.provider);
      final List<String?> read = [asText(await other.read('me', 'token')), asText(await other.read('me', 'refresh'))];
      expect(read.whereType<String>(), hasLength(1));
      expect(await kinds(), [FluentIssueKind.secretsRepaired]);
      expect(await file.count('secret_values'), 2, reason: 'nothing is deleted');
      await other.write('me', {'token': text('t2'), 'refresh': text('r2')});
      expect(asText(await other.read('me', 'token')), 't2');
      expect(asText(await other.read('me', 'refresh')), 'r2');
    });
  });

  test('no issue shows a value, a name or an account id', () async {
    await (await file.core(newProvider())).write('alice@example.com', {'refresh_token_name': text('SECRET-VALUE-123')});
    final CountingProvider p = newProvider()..failWith = StateError('keystore busy');
    await (await file.core(p)).read('alice@example.com', 'refresh_token_name');
    p.failWith = null;
    final SecretStoreCore app = await file.core(p);
    await app.write('alice@example.com', {'refresh_token_name': text('SECRET-VALUE-123')});
    await app.db.execute('DROP TABLE "secret_values"');
    await app.write('alice@example.com', {'refresh_token_name': text('SECRET-VALUE-123')});
    await file.core(newProvider(), app: false);
    expect(await kinds(), containsAll([FluentIssueKind.secretsUnavailable, FluentIssueKind.secretsKeyLost, FluentIssueKind.secretsRepaired]));
    final String all = issues.map((FluentIssue i) => '${i.title} ${i.details} ${i.fix} ${i.code} ${i.key} ${i.error}').join('\n');
    for (final String s in ['SECRET-VALUE-123', 'refresh_token_name', 'alice@example.com']) {
      expect(all, isNot(contains(s)));
    }
  });
}
