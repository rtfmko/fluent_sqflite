// dev.8.4: the secrets store waits for a file another connection holds like every connection of the library
// (FluentBusyWait): `busyTimeout` in all, in a background task never past its budget, not stopped by FluentDb.close; the
// file check before an Android open still sets a damaged store aside. Before, the store had a loop of its own that knew
// no budget and did not cover its open.
// ignore_for_file: invalid_use_of_internal_member
@Timeout(Duration(seconds: 60))
library;

import 'dart:async';
import 'dart:io';

import 'package:fluent_sqflite/diagnostics.dart';
// ignore: implementation_imports
import 'package:fluent_sqflite/src/internal.dart' show FluentBusyWait, FluentClock, FluentDb, FluentException, FluentLifecycleHooks;
import 'package:fluent_sqflite_background/fluent_sqflite_background.dart';
import 'package:fluent_sqflite_background/src/secrets/fluent_secret_store_core.dart';
import 'package:fluent_sqflite_background/src/secrets/fluent_secrets.dart' show secretsResetForTests;
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';

import 'secret_test_helpers.dart';

void main() {
  setUpFluentTests();

  late String dir;
  late CountingProvider provider;
  final List<Database> raws = [];
  String file() => '$dir/${FluentSecrets.fileName}';

  /// Another process holding the write lock.
  Future<Database> holder() async {
    final Database db = await databaseFactory.openDatabase(file(), options: OpenDatabaseOptions(singleInstance: false));
    raws.add(db);
    await db.execute('PRAGMA busy_timeout = 0');
    await db.execute('BEGIN IMMEDIATE');
    return db;
  }

  setUp(() async {
    dir = '${await databaseFactory.getDatabasesPath()}/secrets_busy_${DateTime.now().microsecondsSinceEpoch}';
    await Directory(dir).create(recursive: true);
    provider = newProvider();
    await FluentSecrets.open(keyProvider: provider, directory: dir);
    await FluentSecrets.write('token', 'T');
  });

  tearDown(() async {
    FluentLifecycleHooks.workerMode = false;
    FluentLifecycleHooks.platformDeletesDamaged = null;
    FluentBusyWait.workerDeadline = null;
    for (final Database db in raws) {
      await db.close();
    }
    raws.clear();
    await secretsResetForTests();
    if (Directory(dir).existsSync()) await Directory(dir).delete(recursive: true);
  });

  test('a write waits for the holder; reads do not', () async {
    final Database other = await holder();
    bool written = false;
    final Future<void> write = FluentSecrets.write('token', 'T2').then((_) => written = true);
    expect(await FluentSecrets.account('x').read('token'), isNull);
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(written, isFalse);
    expect(FluentBusyWait.liveCount(SecretStoreCore.storeName), 1);
    await other.execute('COMMIT');
    await write;
    expect(await FluentSecrets.read('token'), 'T2');
    expect(FluentBusyWait.liveCount(SecretStoreCore.storeName), 0);
  });

  test('several writes at once all go through, once each', () async {
    final Database other = await holder();
    final Future<void> all = Future.wait<void>([for (int i = 0; i < 5; i++) FluentSecrets.main.update((Map<String, Object?> now) => {'n': (now['n'] as int? ?? 0) + 1})]);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    await other.execute('COMMIT');
    await all;
    expect(await FluentSecrets.readJson<int>('n'), 5);
  });

  test('a lock nobody releases fails typed after the wait; the next call works', () async {
    FluentBusyWait.testCap = const Duration(milliseconds: 300);
    final Database other = await holder();
    await expectLater(FluentSecrets.write('token', 'x'), throwsA(isA<FluentException>()));
    await other.execute('COMMIT');
    await FluentSecrets.write('token', 'y');
    expect(await FluentSecrets.read('token'), 'y');
  });

  test('in a background task the wait ends with the budget of the run', () async {
    FluentBusyWait.testCap = null;
    final Database other = await holder();
    FluentLifecycleHooks.workerMode = true;
    FluentBusyWait.workerDeadline = FluentClock.millis + 400;
    final Stopwatch watch = Stopwatch()..start();
    await expectLater(FluentSecrets.write('token', 'x'), throwsA(isA<FluentException>()));
    expect(watch.elapsed, lessThan(const Duration(seconds: 3)), reason: 'not the 10 s of the app');
    await other.execute('COMMIT');
  });

  test('FluentDb.close while a call of the store waits does not stop it', () async {
    final Database other = await holder();
    final Future<void> write = FluentSecrets.write('token', 'T3');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await FluentDb.close();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await other.execute('COMMIT');
    await write;
    expect(await FluentSecrets.read('token'), 'T3');
  });

  test('the open waits too', () async {
    await FluentSecrets.close();
    final Database other = await databaseFactory.openDatabase(file(), options: OpenDatabaseOptions(singleInstance: false));
    raws.add(other);
    await other.execute('PRAGMA locking_mode = EXCLUSIVE');
    await other.execute('BEGIN EXCLUSIVE');
    final Future<String?> read = FluentSecrets.read('token');
    await Future<void>.delayed(const Duration(milliseconds: 250));
    await other.close();
    raws.clear();
    expect(await read, 'T');
  });

  test('a damaged file found by the check before an Android open is set aside, a new store is made', () async {
    await FluentSecrets.close();
    final File f = File(file());
    final List<int> bytes = await f.readAsBytes();
    for (int i = 200; i < bytes.length; i++) {
      bytes[i] = 0x5a; // the header stays, the pages are damaged
    }
    await f.writeAsBytes(bytes);
    for (final String suffix in ['-wal', '-shm']) {
      if (File('${f.path}$suffix').existsSync()) await File('${f.path}$suffix').delete();
    }
    FluentLifecycleHooks.platformDeletesDamaged = true;
    final List<FluentIssue> issues = [];
    final StreamSubscription<FluentIssue> sub = FluentDb.onIssue().listen(issues.add);
    expect(await FluentSecrets.open(keyProvider: provider, directory: dir), FluentSecretsState.ready);
    expect(await FluentSecrets.read('token'), isNull);
    expect([for (final FileSystemEntity e in Directory(dir).listSync()) if (e.path.contains('.corrupt-')) e], isNotEmpty);
    await pumpEventQueue();
    expect(issues.map((i) => i.kind), contains(FluentIssueKind.secretsRepaired));
    await sub.cancel();
  });
}
