// dev.8.2: the library's own read connections with every platform's sqflite: reads next to an open transaction, long value
// lists (temp tables) on the read connections, a rebuild with foreign keys, repeated open and close. Meant for the desktop,
// Android and iOS alike (FLUENT_TEST_PLATFORM on a device).
@Timeout(Duration(seconds: 60))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common/sqlite_api.dart';

import '../helpers/schema_models.dart';

void main() {
  setUpFluentTests();

  DynamicProvider parents([FluentDbColumn? weight]) =>
      DynamicProvider('parents', () => [FluentDbColumn.text('name'), weight ?? FluentDbColumn.integer('weight')]);
  DynamicProvider children() => DynamicProvider(
    'children',
    () => [FluentDbColumn(name: 'parent_id', type: FluentDbDataType.custom, customSql: 'INTEGER REFERENCES "parents"("id") ON DELETE CASCADE')],
  );

  Future<(FluentTestDb, DynamicProvider)> open({int readers = 2, int rows = 20}) async {
    final FluentTestDb db = FluentTestDb(name: 'read_pool_${DateTime.now().microsecondsSinceEpoch}', persistent: true);
    final DynamicProvider p = parents();
    await db.open([p, children()], config: FluentDbConfig(readConnections: readers));
    addTearDown(db.close);
    expect(FluentEngine().readConnectionCount(p.dbName), readers);
    await p.saveAll([for (int i = 1; i <= rows; i++) p.row({'name': 'p$i', 'weight': i})]);
    return (db, p);
  }

  Future<List<DynamicModel>> longList(DynamicProvider p) => p.find(where: FluentFilter.inList('weight', [for (int i = 1; i <= 1500; i++) i]));

  for (final int readers in [1, 2, 4]) {
    test('$readers readers: while another connection holds a write transaction every read answers with the committed rows', () async {
      final (_, DynamicProvider p) = await open(readers: readers);
      final Database other = await FluentLifecycleHooks.openConnection(p.db.path);
      addTearDown(other.close);
      // The library saves its table statistics when it has nothing else to do; that short write must be over.
      await other.rawQuery('PRAGMA busy_timeout = 2000');
      await FluentEngine().whenIdle(const Duration(seconds: 5));
      await other.transaction((txn) async {
        await txn.rawInsert('INSERT INTO "parents" ("name", "weight") VALUES (?, ?)', ['new', 99]);
        // The holder waits for these reads: they must not wait for its commit.
        final List<int> counts = await Future.wait([for (int i = 0; i < 12; i++) p.count()]).timeout(const Duration(seconds: 10));
        expect(counts, everyElement(20));
        expect(await longList(p).timeout(const Duration(seconds: 10)), hasLength(20));
      });
      expect(await Future.wait([for (int i = 0; i < 6; i++) p.count()]), everyElement(21), reason: 'every reader sees the commit');
      expect(await longList(p), hasLength(21));
    });
  }

  for (final bool commits in [true, false]) {
    test('reads next to a FluentDb.transaction that ${commits ? 'commits' : 'rolls back'} never see an uncommitted row', () async {
      final (FluentTestDb db, DynamicProvider p) = await open();
      final Completer<void> wrote = Completer<void>();
      final Future<void> txn = FluentDb.transaction(() async {
        await p.save(p.row({'name': 'new', 'weight': 99}));
        wrote.complete();
        for (int i = 0; i < 20; i++) {
          expect(await p.count(), 21, reason: 'the transaction sees its own row');
        }
        if (!commits) throw const FormatException('undo');
      }, dbKey: db.key);
      final Future<Object?> ended = txn.then<Object?>((_) => null, onError: (Object e) => e);
      await wrote.future;
      final List<int> counts = await Future.wait([for (int i = 0; i < 12; i++) p.count()]);
      expect(await ended, commits ? isNull : isNotNull);
      expect(counts, everyElement(commits ? 21 : 20));
      expect(await longList(p), hasLength(commits ? 21 : 20));
    });
  }

  test('long value lists at once on every read connection, also next to writes', () async {
    final (_, DynamicProvider p) = await open(readers: 4);
    for (int round = 0; round < 10; round++) {
      final List<Future<void>> all = [
        for (int k = 1; k <= 12; k++)
          () async {
            final List<int> list = [for (int i = 1; i <= k; i++) i, for (int i = 0; i < 1500; i++) 100000 + i];
            expect(await p.find(where: FluentFilter.inList('weight', list)), hasLength(k));
          }(),
        p.save(p.row({'name': 'r$round', 'weight': 50000 + round})),
      ];
      await Future.wait(all);
    }
    expect(await p.count(), 30);
  });

  test('a read right after a save always sees it', () async {
    final (_, DynamicProvider p) = await open(rows: 0);
    for (int i = 1; i <= 100; i++) {
      await p.save(p.row({'name': 'x', 'weight': i}));
      expect(await p.count(), i);
    }
  });

  test('a rebuild of a parent table keeps the child rows, and the readers see the new schema', () async {
    final (FluentTestDb db, DynamicProvider p) = await open(rows: 3);
    final DynamicProvider c = children();
    await db.restart([p, c]);
    await c.saveAll([for (int i = 1; i <= 3; i++) for (int j = 0; j < 3; j++) c.row({'parent_id': i})]);
    final DynamicProvider p2 = parents(FluentDbColumn.real('weight'));
    final DynamicProvider c2 = children();
    await db.restart([p2, c2]);
    expect(await Future.wait([for (int i = 0; i < 6; i++) c2.count()]), everyElement(9));
    expect(await Future.wait([for (int i = 0; i < 6; i++) p2.count()]), everyElement(3));
    expect(await p2.db.rawQuery('PRAGMA foreign_key_check'), isEmpty);
    expect((await p2.db.rawQuery('PRAGMA foreign_keys')).first.values.first, 1);
  });

  test('30 times open, read, write and close: the file stays in WAL and whole, no issue', () async {
    final (FluentTestDb db, _) = await open(rows: 0);
    for (int i = 1; i <= 30; i++) {
      final DynamicProvider p = parents();
      await db.restart([p, children()]);
      await p.save(p.row({'name': 'x', 'weight': i}));
      expect(await Future.wait([for (int k = 0; k < 4; k++) p.count()]), everyElement(i));
      expect('${(await p.db.rawQuery('PRAGMA journal_mode')).first.values.first}'.toLowerCase(), 'wal');
      if (i == 30) expect((await p.db.rawQuery('PRAGMA integrity_check')).first.values.first, 'ok');
    }
    expect(db.warnings.where((i) => i.kind != FluentIssueKind.sharedModelType), isEmpty, reason: 'both test tables use one model class');
  });
}
