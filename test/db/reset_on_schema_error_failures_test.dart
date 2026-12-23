// dev.8.2 audit M1: `resetOnSchemaError` is meant for a file whose content is the problem (damaged, or a schema it cannot
// take), not for a full disk, an I/O error, a read-only file or a file that cannot be opened now (iOS before the first
// unlock): those must keep the data and report the error.
@Timeout(Duration(seconds: 30))
library;

import 'dart:async';
import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';

import '../helpers/faults.dart';
import '../helpers/platform.dart';
import '../helpers/schema_models.dart';

void main() {
  setUpFluentTests();

  List<FluentDbColumn> v1Columns() => [FluentDbColumn.text('a')];
  List<FluentDbColumn> v2Columns() => [FluentDbColumn.text('a'), FluentDbColumn.text('b')];

  /// A file database with one row.
  Future<FluentTestDb> seeded() async {
    final FluentTestDb db = FluentTestDb(name: 'reset_${DateTime.now().microsecondsSinceEpoch}', persistent: true);
    final DynamicProvider v1 = DynamicProvider('t', v1Columns);
    await db.open([v1], resetOnSchemaError: true);
    addTearDown(db.close);
    await v1.save(v1.row({'a': 'keep me'}));
    return db;
  }

  DynamicProvider stepping(Future<void> Function(DatabaseExecutor txn) onMigrate) =>
      DynamicProvider.spec('t', TableSpec(columns: v1Columns, migrations: [FluentDbMigration(id: 's', onMigrate: onMigrate)]));

  bool recreated(FluentTestDb db) => db.issues.any((i) => i.kind == FluentIssueKind.databaseRecreated);

  /// The restart with [provider] fails, and the row is still there once the cause is gone.
  Future<void> expectKept(FluentTestDb db, DynamicProvider provider, {void Function()? heal, Matcher? error}) async {
    await expectLater(db.restart([provider], resetOnSchemaError: true), throwsA(error ?? isA<FluentException>()));
    expect(recreated(db), isFalse);
    heal?.call();
    final DynamicProvider v2 = DynamicProvider('t', v2Columns);
    await db.restart([v2], resetOnSchemaError: true);
    expect(await v2.count(), 1, reason: 'the row is still there');
  }

  group('keeps the data and throws:', () {
    bool alter(SqlCall c) => (c.sql ?? '').startsWith('ALTER TABLE');
    bool opening(SqlCall c) => c.method == 'openDatabase';
    for (final (String label, FaultKind kind, bool Function(SqlCall) where, String? message) in <(String, FaultKind, bool Function(SqlCall), String?)>[
      ('disk full during the schema change', FaultKind.full, alter, null),
      ('I/O error during the schema change', FaultKind.ioError, alter, null),
      ('read-only file', FaultKind.readOnly, alter, null),
      ('I/O error while the schema is read', FaultKind.ioError, (c) => c.isRead && c.matches('__fluent_schema'), null),
      ('disk full at the commit', FaultKind.full, (c) => c.isCommit, null),
      ('open_failed (locked iPhone)', FaultKind.ioError, opening, 'open_failed /var/mobile/Containers/app.db'),
      ('I/O error on open', FaultKind.ioError, opening, null),
    ]) {
      test(label, () async {
        final FluentTestDb db = await seeded();
        final FaultyDatabaseFactory faults = await FaultyDatabaseFactory.install();
        addTearDown(faults.uninstall);
        FluentLifecycleHooks.platformDeletesDamaged = false; // the fault is for the writable open, not for Android's check before it
        addTearDown(() => FluentLifecycleHooks.platformDeletesDamaged = null);
        faults.failWhere(where, times: 1, kind: kind, message: message);
        await expectKept(db, DynamicProvider('t', v2Columns), heal: faults.heal);
        expect(faults.injected, isNotEmpty, reason: 'the fault was hit');
      });
    }

    test('a really full database (SQLITE_FULL from SQLite itself) inside a migration step', () async {
      final FluentTestDb db = await seeded();
      await expectKept(
        db,
        stepping((txn) async {
          final int pages = (await txn.rawQuery('PRAGMA page_count')).first.values.first! as int;
          await txn.rawQuery('PRAGMA max_page_count = ${pages + 1}');
          await txn.execute('CREATE TABLE big AS SELECT randomblob(100000) AS x');
        }),
        error: isA<FluentSchemaException>().having((e) => '${e.cause}', 'cause', contains('full')),
      );
    });

    test('a file without write permission', () async {
      final FluentTestDb db = await seeded();
      final String path = FluentDb.providerOf<DynamicModel>().db.path;
      await FluentDb.close();
      await Process.run('chmod', ['444', path]);
      addTearDown(() => Process.run('chmod', ['644', path]));
      Object? error;
      try {
        await db.restart([DynamicProvider('t', v2Columns)], resetOnSchemaError: true);
      } catch (e) {
        error = e;
      }
      expect(error, isA<FluentException>());
      expect(recreated(db), isFalse);
      for (final String part in ['', '-wal', '-shm']) {
        if (File('$path$part').existsSync()) await Process.run('chmod', ['644', '$path$part']); // side files get the rights of the main one
      }
      final DynamicProvider v2 = DynamicProvider('t', v2Columns);
      await db.restart([v2], resetOnSchemaError: true);
      expect(await v2.count(), 1);
    }, skip: Platform.isWindows ? 'chmod' : desktopOnly('chmod of a file'));

    for (final (String label, Object thrown) in <(String, Object)>[
      ('no network in a migration step', const SocketException('Failed host lookup')),
      ('no space for a file a migration step writes', const FileSystemException('write failed', '/x', OSError('No space left on device', 28))),
      ('a timeout in a migration step', TimeoutException('slow server')),
      ("an HTTP client's error in a migration step", Exception('ClientException: connection closed')),
      ("the app's own bug in a migration step", StateError('the disk is full of bad data')),
    ]) {
      test(label, () async {
        final FluentTestDb db = await seeded();
        await expectKept(db, stepping((txn) async => throw thrown));
      });
    }

    test('a database opened at run time follows the same rule', () async {
      final FluentTestDb base = FluentTestDb(name: 'reset_base_${DateTime.now().microsecondsSinceEpoch}');
      await base.open([DynamicProvider('other', v1Columns)]);
      addTearDown(base.close);
      final FluentDbKey key = FluentDbKey('reset_rt_${DateTime.now().microsecondsSinceEpoch}');
      final DynamicProvider v1 = DynamicProvider('t', v1Columns);
      await FluentDbInternals.openDatabase(FluentGroup(dbKey: key, providerList: [v1], resetOnSchemaError: true));
      await v1.save(v1.row({'a': 'keep me'}));
      final String path = v1.db.path;
      await FluentDbInternals.closeDatabase(key);
      final FaultyDatabaseFactory faults = await FaultyDatabaseFactory.install();
      addTearDown(faults.uninstall);
      faults.failWhere(alter, times: 1, kind: FaultKind.full);
      await expectLater(
        FluentDbInternals.openDatabase(FluentGroup(dbKey: key, providerList: [DynamicProvider('t', v2Columns)], resetOnSchemaError: true)),
        throwsA(isA<FluentException>()),
      );
      faults.heal();
      final DynamicProvider v2 = DynamicProvider('t', v2Columns);
      await FluentDbInternals.openDatabase(FluentGroup(dbKey: key, providerList: [v2], resetOnSchemaError: true));
      expect(await v2.count(), 1);
      await FluentDbInternals.closeDatabase(key);
      await databaseFactory.deleteDatabase(path);
    });
  });

  group('recreates the file (what the setting is for):', () {
    for (final (String label, Future<void> Function(DatabaseExecutor) step) in <(String, Future<void> Function(DatabaseExecutor))>[
      ('a step with a SQL error', (txn) => txn.execute('UPDATE missing SET a = 1')),
      ('a step the rows violate', (txn) => txn.execute('CREATE TABLE u (x INTEGER CHECK (x > 5)); ').then((_) => txn.execute('INSERT INTO u SELECT 1 FROM t'))),
      ('a step that does not fit the table', (txn) => txn.execute('INSERT INTO t (no_such_column) VALUES (1)')),
    ]) {
      test(label, () async {
        final FluentTestDb db = await seeded();
        final DynamicProvider p = stepping(step);
        await db.restart([p], resetOnSchemaError: true);
        expect(recreated(db), isTrue);
        expect(await p.count(), 0);
      });
    }

    test('a damaged page found while the schema is applied', () async {
      final FluentTestDb db = await seeded();
      final File file = File(FluentDb.providerOf<DynamicModel>().db.path);
      await FluentDb.close();
      final RandomAccessFile f = await file.open(mode: FileMode.append);
      await f.setPosition(100);
      await f.writeFrom(List<int>.filled(3000, 0xAA));
      await f.close();
      final DynamicProvider p = DynamicProvider('t', v2Columns);
      await db.restart([p], resetOnSchemaError: true);
      expect(recreated(db), isTrue);
      expect(await p.count(), 0);
    });
  });
}
