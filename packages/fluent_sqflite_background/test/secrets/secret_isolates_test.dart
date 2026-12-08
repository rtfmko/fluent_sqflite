// The secrets store over real isolates (Isolate.run, each with its own connection, as background tasks have):
// refreshes at once fetch once over all of them, writes of several isolates all land, and a sign-out in the app while
// a task refreshes drops the task's new token (no session comes back).
@Timeout(Duration(seconds: 60))
library;

import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:fluent_sqflite_background/fluent_sqflite_background.dart';
import 'package:fluent_sqflite_background/src/secrets/fluent_secrets.dart' show secretsInBackground, secretsResetForTests;
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Opens the store in a new isolate as a background task does (FFI sqflite, the same key, no key making).
Future<void> _task(Uint8List kek, String dir) async {
  sqfliteFfiInit();
  databaseFactoryOrNull = databaseFactoryFfi;
  secretsInBackground(keyProvider: FluentKeyProvider.memory(kek), directory: dir);
}

/// A task that refreshes the token; returns (what it got, whether it fetched).
Future<(String?, bool)> _refreshInTask(Uint8List kek, String dir, String marker) async {
  await _task(kek, dir);
  bool fetched = false;
  final String? got = await FluentSecrets.refresh(
    'token',
    stale: 'old',
    fetch: (String? old) async {
      fetched = true;
      await File(marker).writeAsString('fetching');
      await Future<void>.delayed(const Duration(milliseconds: 300));
      return 'new';
    },
  );
  await FluentSecrets.close();
  return (got, fetched);
}

Future<void> _writeInTask(Uint8List kek, String dir, int n) async {
  await _task(kek, dir);
  // A task never makes the key, but writes once the app made it.
  await FluentSecrets.account('user_$n').write('token', 't$n');
  await FluentSecrets.close();
}

void main() {
  setUpFluentTests();

  late String dir;
  late Uint8List kek;

  setUp(() async {
    dir = '${await databaseFactory.getDatabasesPath()}/secret_isolates_${DateTime.now().microsecondsSinceEpoch}';
    await Directory(dir).create(recursive: true);
    kek = FluentKeyProvider.randomKey();
    await FluentSecrets.open(keyProvider: FluentKeyProvider.memory(kek), directory: dir);
    await FluentSecrets.write('token', 'old');
  });

  tearDown(secretsResetForTests);

  test('four isolates refresh at once: one fetch, all get the new token', () async {
    final Uint8List k = kek;
    final String d = dir;
    final List<(String?, bool)> results = await Future.wait([
      for (int i = 0; i < 4; i++) Isolate.run(() => _refreshInTask(k, d, '$d/marker_$i')),
    ]);
    expect(results.map(((String?, bool) r) => r.$1), everyElement('new'));
    expect(results.where(((String?, bool) r) => r.$2), hasLength(1), reason: 'one fetch over all isolates');
    expect(await FluentSecrets.read('token'), 'new');
  });

  test('writes of several isolates all land', () async {
    final Uint8List k = kek;
    final String d = dir;
    await Future.wait([for (int i = 0; i < 4; i++) Isolate.run(() => _writeInTask(k, d, i))]);
    expect(await FluentSecrets.accounts(), unorderedEquals(['main', 'user_0', 'user_1', 'user_2', 'user_3']));
    for (int i = 0; i < 4; i++) {
      expect(await FluentSecrets.account('user_$i').read('token'), 't$i');
    }
  });

  test('a sign-out in the app while a task refreshes: the task gets null and the token stays gone', () async {
    final Uint8List k = kek;
    final String d = dir;
    final String marker = '$dir/marker';
    final Future<(String?, bool)> task = Isolate.run(() => _refreshInTask(k, d, marker));
    final Stopwatch w = Stopwatch()..start();
    while (!File(marker).existsSync()) {
      if (w.elapsed > const Duration(seconds: 10)) fail('the task never fetched');
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await FluentSecrets.signOut();
    final (String?, bool) r = await task;
    expect(r.$2, isTrue);
    expect(r.$1, isNull);
    expect(await FluentSecrets.read('token'), isNull);
  });
}
