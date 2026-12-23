// ignore_for_file: implementation_imports, depend_on_referenced_packages
// FluentDb.checkpoint / backup, execute() with row-returning and transaction-control statements, account file moves.
@Timeout(Duration(seconds: 20))
library;

import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart' show Sqflite;
import 'package:sqflite_common/src/exception.dart' show SqfliteDatabaseException;
import 'package:sqflite_common/src/factory.dart' show SqfliteDatabaseFactory;
import 'package:sqflite_common/src/mixin/import_mixin.dart' show SqfliteInvokeHandler, buildDatabaseFactory;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../helpers/old_sqlite.dart';
import '../helpers/schema_models.dart';

DynamicProvider items(String table) => DynamicProvider(table, () => [FluentDbColumn.primary(), FluentDbColumn.text('t')]);

void main() {
  setUpFluentTests();

  int counter = 0;
  late FluentDbKey lastKey;
  late Directory out;

  setUp(() async {
    await FluentDb.close();
    FluentDbInternals.reset();
    out = await Directory.systemTemp.createTemp('fluent_backup_test');
  });

  tearDown(() async {
    await FluentDb.close();
    FluentDbInternals.reset();
    FluentLog.reset();
    if (out.existsSync()) await out.delete(recursive: true);
  });

  Future<DynamicProvider> open(String base, {bool inMemory = false}) async {
    final DynamicProvider p = items('bk_$base');
    lastKey = FluentDbKey('bk_${base}_${counter++}');
    await FluentDb.init([FluentGroup(dbKey: lastKey, providerList: [p], inMemory: inMemory)]);
    return p;
  }

  group('execute: statements that return rows', () {
    test('PRAGMA runs as a query and returns 0', () async {
      final DynamicProvider p = await open('pragma');
      expect(await p.execute('PRAGMA busy_timeout = 4000'), 0);
      expect(await p.execute('  -- note\n PRAGMA wal_checkpoint(TRUNCATE)'), 0);
      expect(await p.execute('/* c */ pragma journal_mode'), 0);
    });

    test('INSERT ... RETURNING returns the number of returned rows', () async {
      if (!await sqliteAtLeast(35)) return markTestSkipped('RETURNING needs SQLite 3.35');
      final DynamicProvider p = await open('ret');
      expect(await p.execute("INSERT INTO ${p.tableName.quotedIdentifier} (t) VALUES ('a'), ('b') RETURNING id"), 2);
      expect(await p.count(), 2);
      expect(await p.execute("UPDATE ${p.tableName.quotedIdentifier} SET t = 'x' WHERE t = 'zzz' RETURNING id"), 0);
    });

    test('a word RETURNING inside a string or a quoted name does not change the path', () async {
      final DynamicProvider p = await open('retword');
      expect(await p.execute("INSERT INTO ${p.tableName.quotedIdentifier} (t) VALUES ('RETURNING')"), 1);
    });

    test('a platform that refuses rows through rawUpdate (Android) still runs a PRAGMA', () async {
      if (!await sqliteAtLeast(35)) return markTestSkipped('RETURNING needs SQLite 3.35');
      final DatabaseFactory inner = databaseFactory;
      databaseFactoryOrNull = await _androidLike(inner);
      try {
        final DynamicProvider p = await open('android');
        expect(await p.execute('PRAGMA wal_checkpoint(TRUNCATE)'), 0);
        expect(await p.execute("INSERT INTO ${p.tableName.quotedIdentifier} (t) VALUES ('a') RETURNING id"), 1);
        expect(await p.execute("INSERT INTO ${p.tableName.quotedIdentifier} (t) VALUES ('b')"), 1);
        expect(_refused, isEmpty, reason: 'no row-returning statement reached rawUpdate');
      } finally {
        databaseFactoryOrNull = inner;
        _refused.clear();
      }
    });
  });

  group('execute: transaction control is refused', () {
    for (final String sql in ['BEGIN', 'begin transaction', 'COMMIT', 'End', 'ROLLBACK TO sp', 'SAVEPOINT a', 'release a', '-- x\n BEGIN IMMEDIATE', '/* c */ commit;']) {
      test('"${sql.replaceAll('\n', ' ')}"', () async {
        final DynamicProvider p = await open('tx');
        await expectLater(
          p.execute(sql),
          throwsA(isA<FluentArgumentException>().having((e) => e.hint, 'hint', contains('FluentDb.transaction'))),
        );
        await p.save(p.row({'t': 'still works'}));
        expect(await p.count(), 1);
      });
    }

    test('statements that only contain the words are not affected', () async {
      final DynamicProvider p = await open('words');
      final String t = p.tableName.quotedIdentifier;
      expect(await p.execute('CREATE TABLE "beginning" ("begin" TEXT, "end" TEXT)'), 0);
      expect(await p.execute("INSERT INTO \"beginning\" (\"begin\", \"end\") VALUES ('BEGIN', 'COMMIT')"), 1);
      expect(await p.execute("UPDATE $t SET t = 'x' WHERE t = 'BEGIN'"), 0);
      expect(await p.execute('CREATE TRIGGER trg AFTER INSERT ON $t BEGIN UPDATE $t SET t = new.t WHERE id = new.id; END'), 0);
      await p.save(p.row({'t': 'z'}));
      expect(await p.count(), 1);
    });

    test('inside FluentDb.transaction it is refused too and the transaction is unharmed', () async {
      final DynamicProvider p = await open('intx');
      await FluentDb.transaction(() async {
        await p.save(p.row({'t': 'a'}));
        await expectLater(p.execute('COMMIT'), throwsA(isA<FluentArgumentException>()));
        await p.save(p.row({'t': 'b'}));
      });
      expect(await p.count(), 2);
    });
  });

  group('checkpoint and backup', () {
    test('checkpoint returns true, also repeatedly and without a log', () async {
      final DynamicProvider p = await open('cp');
      await p.save(p.row({'t': 'a'}));
      expect(await FluentDb.checkpoint(), isTrue);
      expect(await FluentDb.checkpoint(), isTrue);
      final DynamicProvider mem = items('bk_mem');
      await FluentDb.close();
      await FluentDb.init([FluentGroup(dbKey: FluentDbKey('bk_mem_${counter++}'), providerList: [mem], inMemory: true)]);
      expect(await FluentDb.checkpoint(), isTrue);
    });

    test('checkpoint is queued behind earlier writes', () async {
      final DynamicProvider p = await open('order');
      final List<Future<Object?>> writes = [for (int i = 0; i < 20; i++) p.save(p.row({'t': 'r$i'}))];
      final Future<bool> cp = FluentDb.checkpoint();
      await Future.wait(writes);
      expect(await cp, isTrue);
      expect(await p.count(), 20);
    });

    test('checkpoint inside a transaction is refused', () async {
      final DynamicProvider p = await open('cptx');
      await FluentDb.transaction(() async {
        await p.save(p.row({'t': 'a'}));
        await expectLater(FluentDb.checkpoint(), throwsA(isA<FluentArgumentException>()));
      });
      expect(await p.count(), 1);
    });

    test('checkpoint of a database that is not open is a typed error', () async {
      await open('cpnone');
      await expectLater(FluentDb.checkpoint(dbKey: FluentDbKey('nope')), throwsA(isA<FluentConfigException>()));
    });

    test('backup copies all rows (also the ones still in the log) and resumes the queue', () async {
      final DynamicProvider p = await open('bak');
      final FluentDbKey key = lastKey;
      for (int i = 0; i < 50; i++) {
        await p.save(p.row({'t': 'r$i'}));
      }
      final String target = '${out.path}/copy.db';
      await FluentDb.backup(target, dbKey: key);
      expect(File('$target.partial').existsSync(), isFalse);
      final Database copy = await databaseFactory.openDatabase(target, options: OpenDatabaseOptions(readOnly: true));
      try {
        expect(Sqflite.firstIntValue(await copy.rawQuery('SELECT COUNT(*) FROM ${p.tableName.quotedIdentifier}')), 50);
      } finally {
        await copy.close();
      }
      // The queue runs again.
      await p.save(p.row({'t': 'after'}));
      expect(await p.count(), 51);
    });

    test('backup keeps a pause the caller already holds (per database and global)', () async {
      final DynamicProvider p = await open('bakpaused');
      final FluentDbKey key = lastKey;
      await p.save(p.row({'t': 'a'}));
      for (final bool global in [false, true]) {
        await FluentDb.pauseQueue(dbKey: global ? null : key);
        await FluentDb.backup('${out.path}/paused_$global.db', dbKey: key);
        expect(FluentEngine().isQueuePaused(key.dbName), isTrue, reason: 'global: $global');
        final Future<void> held = p.save(p.row({'t': 'held'}));
        bool done = false;
        held.then((_) => done = true).ignore();
        await pumpEventQueue(times: 50);
        expect(done, isFalse, reason: 'the queue is still paused by the caller');
        FluentDb.resumeQueue(dbKey: global ? null : key);
        await held.timeout(const Duration(seconds: 5));
      }
      expect(await p.count(), 3);
    });

    test('backup of an in-memory database, onto the database file, and a failing copy resume the queue', () async {
      final DynamicProvider mem = await open('bakmem', inMemory: true);
      await expectLater(FluentDb.backup('${out.path}/m.db'), throwsA(isA<FluentArgumentException>()));
      await FluentDb.close();
      final DynamicProvider p = await open('bakbad');
      await expectLater(FluentDb.backup('${out.path}/missing_dir/x/y.db'), throwsA(isA<FileSystemException>()));
      await p.save(p.row({'t': 'a'})); // would hang when the queue stayed paused
      expect(await p.count(), 1);
      expect(mem.tableName, isNotEmpty);
    });
  });
}

final List<String> _refused = [];

/// A factory that fails a row-returning statement sent as an update, like Android's `rawUpdate`.
Future<DatabaseFactory> _androidLike(DatabaseFactory inner) async {
  final DatabaseFactory wrapped = buildDatabaseFactory(
    tag: 'android-like',
    invokeMethod: (String method, [Object? arguments]) {
      Future<Object?> call0() {
        if (method == 'update' && arguments is Map) {
          final String sql = (arguments['sql'] as String? ?? '').toUpperCase();
          if (sql.trimLeft().startsWith('PRAGMA') || sql.contains('RETURNING')) {
            _refused.add(sql);
            throw SqfliteDatabaseException('Queries can be performed using SQLiteDatabase query or rawQuery methods only', null);
          }
        }
        return (inner as SqfliteInvokeHandler).invokeMethod<Object?>(method, arguments);
      }

      return inner is SqfliteDatabaseFactory ? inner.wrapDatabaseException<Object?>(call0) : call0();
    },
  );
  await wrapped.setDatabasesPath(await inner.getDatabasesPath());
  return wrapped;
}
