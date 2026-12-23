// dev.8.2 audit N1: an app does not get `databaseFactorySqflitePlugin` as its `databaseFactory`, but another instance (the
// method channel factory, set by sqflite_android). The dev.8.1 fix compared the two, so in every real app a WAL file was
// still switched to `truncate` at each open. The other tests missed it: `setUpFluentTests` sets
// `databaseFactorySqflitePlugin` itself. On the desktop AndroidLikeDatabaseFactory does what the platform does.
@Timeout(Duration(seconds: 60))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';

import '../helpers/android_factory.dart';
import '../helpers/old_sqlite.dart';
import '../helpers/platform.dart';

void main() {
  // Read while the tests are declared: before any setUpAll replaces the factory the app registered.
  final DatabaseFactory? appFactory = databaseFactoryOrNull;
  if (!onPlatform) setUpFluentTests();
  final String? skip = onPlatform && defaultTargetPlatform != TargetPlatform.android ? 'Android only' : null;

  setUp(() async {
    final DatabaseFactory? previous = databaseFactoryOrNull;
    if (onPlatform) {
      databaseFactoryOrNull = appFactory;
      addTearDown(() => databaseFactoryOrNull = previous);
    } else {
      addTearDown((await AndroidLikeDatabaseFactory.install()).uninstall);
    }
  });

  Future<String> mode(Database db) async => '${(await db.rawQuery('PRAGMA journal_mode')).first.values.first}'.toLowerCase();

  Future<String> walFile() async {
    final String path = '${await getDatabasesPath()}/app_factory_${DateTime.now().microsecondsSinceEpoch}.db';
    addTearDown(() => databaseFactory.deleteDatabase(path));
    final Database db = await FluentLifecycleHooks.openConnection(path);
    await db.rawQuery('PRAGMA journal_mode = WAL');
    await db.execute('CREATE TABLE t (v INTEGER)');
    await db.close();
    return path;
  }

  test('a WAL file stays in WAL through every open, also before onConfigure', () async {
    final String path = await walFile();
    for (int i = 0; i < 3; i++) {
      String? atConfigure;
      final Database db = await FluentLifecycleHooks.openConnection(path, singleInstance: true, onConfigure: (db) async => atConfigure = await mode(db));
      expect((atConfigure, await mode(db)), ('wal', 'wal'), reason: 'open ${i + 1}; before: truncate');
      await db.execute('INSERT INTO t VALUES ($i)');
      await db.close();
    }
  }, skip: skip);

  test('keepWal: false lets the file change its mode', () async {
    if (await opensInWal()) return markTestSkipped('Android 9 and newer put every file in WAL');
    final String path = await walFile();
    final Database db = await FluentLifecycleHooks.openConnection(path, keepWal: false);
    addTearDown(db.close);
    expect(await mode(db), isNot('wal'));
  }, skip: skip);

  test('an open while another connection writes keeps the -wal and both see every row', () async {
    final String path = await walFile();
    final Database first = await FluentLifecycleHooks.openConnection(path);
    addTearDown(first.close);
    await first.execute('INSERT INTO t VALUES (1)');
    for (int i = 0; i < 5; i++) {
      final Database second = await FluentLifecycleHooks.openConnection(path);
      await second.execute('INSERT INTO t VALUES (2)');
      await second.close();
      await first.execute('INSERT INTO t VALUES (3)');
    }
    expect(await mode(first), 'wal');
    expect((await first.rawQuery('SELECT COUNT(*) FROM t')).first.values.first, 11);
    expect((await first.rawQuery('PRAGMA integrity_check')).first.values.first, 'ok');
  }, skip: skip);
}
