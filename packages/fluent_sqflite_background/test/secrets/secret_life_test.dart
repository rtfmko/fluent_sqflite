// Secrets that move with a renamed space, expire, are refreshed late, or are removed.
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:fluent_sqflite/fluent_sqflite.dart';
import 'package:fluent_sqflite/src/internal.dart' show FluentAccountRegistry, FluentDbInternals;
import 'package:fluent_sqflite_background/fluent_sqflite_background.dart';
import 'package:fluent_sqflite_background/src/secrets/fluent_secret_store_core.dart';
import 'package:fluent_sqflite_background/src/secrets/fluent_secrets.dart' show secretsForTask, secretsResetForTests;
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';

import 'secret_test_helpers.dart';

void main() {
  setUpFluentTests();

  late String dir;
  late CountingProvider provider;
  late FluentTestClock clock;

  Future<void> open() => FluentSecrets.open(keyProvider: provider, directory: dir);

  /// The app starts again.
  Future<void> restart() async {
    await secretsResetForTests();
    await FluentDb.close();
    FluentDbInternals.reset();
    await FluentAccountRegistry.instance.reset();
  }

  setUp(() async {
    clock = FluentTestClock()..set(DateTime(2026, 12, 1, 12));
    dir = '${await databaseFactory.getDatabasesPath()}/life_secrets_${DateTime.now().microsecondsSinceEpoch}';
    await Directory(dir).create(recursive: true);
    provider = newProvider();
  });
  tearDown(() async {
    await restart();
    clock.reset();
    for (final FileSystemEntity f in Directory(await databaseFactory.getDatabasesPath()).listSync()) {
      f.deleteSync(recursive: true);
    }
  });

  test('a renamed space keeps the expiry of its secrets', () async {
    await open();
    await FluentSecrets.account('u', space: FluentSpace('old_pack')).write('token', 't', expiresAt: clock.now.add(const Duration(hours: 1)));
    await restart();
    await open();
    final FluentSecretStore me = FluentSecrets.account('u', space: FluentSpace('new_pack', previousName: 'old_pack'));
    expect(await me.read('token'), 't');
    expect((await me.readEntry('token'))!.expiresAt, isNotNull);
    clock.advance(const Duration(hours: 2));
    expect(await me.read('token'), isNull, reason: 'expired an hour ago');
  });

  test('a renamed space: a value a background task wrote under the new name is not replaced by the old one', () async {
    await open();
    await FluentSecrets.account('u', space: FluentSpace('old_pack')).write('token', 'old');
    await restart();
    final FluentSpace now = FluentSpace('new_pack', previousName: 'old_pack');
    await secretsForTask(() async {
      await FluentSecrets.account('u', space: now).write('token', 'new');
    }, keyProvider: provider, directory: dir);
    await open();
    expect(await FluentSecrets.account('u', space: now).read('token'), 'new');
  });

  for (final bool session in [true, false]) {
    test('the token expires between reading and refresh (session: $session): refresh fetches a new one', () async {
      await open();
      final FluentSecretStore me = FluentSecrets.account('u');
      await me.write('token', 'old', expiresAt: clock.now.add(const Duration(minutes: 1)));
      final FluentSecretSession s = await me.session();
      expect(s['token'], 'old');
      clock.advance(const Duration(minutes: 2)); // the server answers 401
      int fetched = 0;
      Future<String> fetch(String? old) async {
        fetched++;
        return 'new';
      }

      final String? fresh = session ? await s.refresh('token', fetch: fetch) : await me.refresh('token', stale: 'old', fetch: fetch);
      expect((fresh, fetched), ('new', 1), reason: 'null means "signed out, stop"');
      expect(s.isCurrent, isTrue);
    });
  }

  test('a fetch longer than the lease does not overwrite the newer token of another isolate', () async {
    await open();
    final FluentSecretStore me = FluentSecrets.account('u');
    await me.write('token', 'old');
    final Completer<String> slow = Completer<String>();
    final Completer<void> began = Completer<void>();
    final Future<String?> first = me.refresh('token', stale: 'old', fetch: (_) {
      began.complete();
      return slow.future;
    });
    await began.future;
    clock.advance(const Duration(minutes: 3)); // the lease ran out
    final StoreFile file = StoreFile('$dir/${FluentSecrets.fileName}');
    final SecretStoreCore other = await file.core(provider, app: false);
    expect(await other.tryLease(other.leaseOf('u', 'token'), const Duration(minutes: 2)), isTrue);
    await other.write('u', {'token': text('newest')});
    await other.endLease(other.leaseOf('u', 'token'));
    slow.complete('late');
    expect(await first, 'newest');
    expect(asText(await other.read('u', 'token')), 'newest', reason: 'with rotating refresh tokens "late" is already revoked');
    await file.close();
  });

  test('remove(): the wrapped account key is not left in the file', () async {
    await open();
    final File f = File('$dir/${FluentSecrets.fileName}');
    for (int i = 0; i < 5; i++) {
      await FluentSecrets.account('u$i').write('token', 'secret $i');
    }
    final StoreFile file = StoreFile(f.path);
    final Database raw = await file.connect();
    final List<Uint8List> keys = [for (final Map<String, Object?> r in await raw.rawQuery('SELECT wrapped_key FROM accounts')) r['wrapped_key']! as Uint8List];
    final List<Uint8List> values = [for (final Map<String, Object?> r in await raw.rawQuery('SELECT value FROM secret_values')) r['value']! as Uint8List];
    await file.close();
    expect(keys, hasLength(5));
    for (int i = 0; i < 5; i++) {
      await FluentSecrets.account('u$i').remove();
    }
    await secretsResetForTests(); // closes: the WAL is checkpointed and removed
    int left(List<Uint8List> all) {
      final String bytes = String.fromCharCodes([
        for (final FileSystemEntity e in Directory(dir).listSync())
          if (e is File) ...e.readAsBytesSync(),
      ]);
      return all.where((k) => bytes.contains(String.fromCharCodes(k))).length;
    }

    expect((left(keys), left(values)), (0, 0), reason: 'the docs: "what is left in the file can never be read"');
  });

  test('a fetch during which the value was deleted, or the account signed out, writes nothing', () async {
    await open();
    final FluentSecretStore me = FluentSecrets.account('u');
    for (final Future<void> Function() end in [() => me.delete('token'), me.signOut]) {
      await me.write('token', 'old');
      final String? got = await me.refresh('token', stale: 'old', fetch: (_) async {
        await end();
        return 'late';
      });
      expect(got, isNull);
      expect(await me.read('token'), isNull);
    }
    expect(await me.refresh('token', stale: null, fetch: (_) async => 'first'), 'first');
  });

  test('a renamed space: every account moves, names of both sides are kept, the old ids are gone, once', () async {
    await open();
    final FluentSpace old = FluentSpace('old_pack');
    await FluentSecrets.account('a', space: old).writeAll({'token': 'ta', 'other': 'oa'});
    await FluentSecrets.account('b', space: old).write('token', 'tb');
    await FluentSecrets.account('a').write('token', 'of the app');
    await restart();
    final FluentSpace now = FluentSpace('new_pack', previousName: 'old_pack');
    await secretsForTask(() => FluentSecrets.account('a', space: now).writeAll({'token': 'newer', 'extra': 'x'}), keyProvider: provider, directory: dir);
    await open();
    expect(await FluentSecrets.account('a', space: now).readAll(), {'token': 'newer', 'other': 'oa', 'extra': 'x'});
    expect(await FluentSecrets.account('b', space: now).readAll(), {'token': 'tb'});
    expect(await FluentSecrets.account('a').read('token'), 'of the app');
    expect(await FluentSecrets.accounts(space: now), unorderedEquals(['a', 'b']));
    await FluentSecrets.account('b', space: now).delete('token');
    await restart();
    FluentSpace('new_pack', previousName: 'old_pack');
    await open();
    expect(await FluentSecrets.account('b', space: now).read('token'), isNull, reason: 'nothing is left to move again');
  });

  test('deleteWholeStore also deletes the damaged files moved aside', () async {
    await File('$dir/${FluentSecrets.fileName}').writeAsBytes(List.filled(4096, 7));
    await File('$dir/keep.txt').writeAsString('of the app');
    await open();
    expect(Directory(dir).listSync().where((f) => f.path.contains('.corrupt-')), isNotEmpty);
    await FluentSecrets.deleteWholeStore();
    expect([for (final FileSystemEntity f in Directory(dir).listSync()) f.uri.pathSegments.last], ['keep.txt']);
  });
}
