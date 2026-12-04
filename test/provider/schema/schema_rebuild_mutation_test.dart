// Rebuild guarantees found by mutation testing (round 2): quarantine of rejected rows with composite keys, no counter
// entry for a table that gives up AUTOINCREMENT.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../helpers/schema_models.dart';

FluentDbColumn textKey(String n) => FluentDbColumn(name: n, type: FluentDbDataType.text, isPrimaryKey: true);

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  int counter = 0;
  setUp(() {
    db = FluentTestDb(name: 'srm_${counter++}', persistent: true);
    db.clock.set(DateTime.utc(2026, 1, 1));
  });
  tearDown(() async {
    FluentLog.reset();
    FluentDb.setupLogging(enabled: false);
    await db.close();
  });

  Future<List<String>> quarantines(Database raw) async => [
    for (final r in await raw.rawQuery("SELECT name FROM sqlite_master WHERE type = 'table' AND name LIKE '__fluent_rejected_%' ORDER BY name")) r['name']! as String,
  ];

  group('quarantine with a composite key', () {
    TableSpec spec({List<FluentCheck> checks = const [], bool withoutRowId = false, bool uniqueCode = false, bool keyAB = true}) => TableSpec(
      columns: () => [textKey('a'), if (keyAB) textKey('b') else FluentDbColumn.text('b'), FluentDbColumn.text('code', isUnique: uniqueCode)],
      keys: () => [textKey('a'), if (keyAB) textKey('b')],
      checks: checks,
      withoutRowId: withoutRowId,
    );

    test('a CHECK on a table with a two column key moves only the offending rows, found by the whole key', () async {
      final v1 = DynamicProvider.spec('t', spec());
      await db.open([v1]);
      for (final r in [
        ['1', '1', 'ok'],
        ['1', '2', 'bad'],
        ['2', '1', 'ok'],
        ['2', '2', 'ok'],
      ]) {
        await v1.db.insert('t', {'a': r[0], 'b': r[1], 'code': r[2]});
      }
      final v2 = DynamicProvider.spec('t', spec(checks: const [FluentCheck("code <> 'bad'")]));
      final plan = await db.plan([v2]);
      expect(plan.changes.where((c) => c.kind == FluentSchemaChangeKind.quarantineRows).map((c) => c.description), [startsWith('moved 1 row(s) the new schema rejects to "__fluent_rejected_t_r')]);
      await db.restart([v2]);
      expect([for (final r in await v2.db.query('t', orderBy: 'a, b')) '${r['a']}${r['b']}'], ['11', '21', '22']);
      final List<String> q = await quarantines(v2.db);
      expect(q, hasLength(1));
      final rows = await v2.db.query(q.single);
      expect(rows.map((r) => '${r['a']}${r['b']}'), ['12']);
      expect(db.issues.where((i) => i.kind == FluentIssueKind.rowsQuarantined), hasLength(1));
    });

    test('a WITHOUT ROWID table with a two column key that loses a key column is quarantined row by row, each row on its own key', () async {
      final v1 = DynamicProvider.spec('t', spec(withoutRowId: true));
      await db.open([v1]);
      for (final r in [
        ['1', '1'],
        ['1', '2'],
        ['2', '1'],
      ]) {
        await v1.db.insert('t', {'a': r[0], 'b': r[1], 'code': 'c${r[0]}${r[1]}'});
      }
      // The key becomes "a" alone: ('1','2') duplicates ('1','1').
      final v2 = DynamicProvider.spec('t', spec(withoutRowId: true, keyAB: false));
      await db.restart([v2]);
      expect([for (final r in await v2.db.query('t', orderBy: 'a')) '${r['a']}${r['b']}'], ['11', '21']);
      final List<String> q = await quarantines(v2.db);
      expect(q, hasLength(1));
      expect([for (final r in await v2.db.query(q.single)) '${r['a']}${r['b']}'], ['12'], reason: 'exactly the one row that lost, not its neighbours');
    });

  });

  group('AUTOINCREMENT counter', () {
    List<FluentDbColumn> base() => [FluentDbColumn.primary(), FluentDbColumn.text('name')];

    test('a table that gives up AUTOINCREMENT gets no counter entry', () async {
      final v1 = DynamicProvider('t', base);
      await db.open([v1]);
      await v1.db.insert('t', {'name': 'a'});
      final v2 = DynamicProvider.spec(
        't',
        TableSpec(columns: () => [FluentDbColumn.primary(isAutoIncrement: false), FluentDbColumn.text('name')], key: () => FluentDbColumn.primary(isAutoIncrement: false)),
      );
      await db.restart([v2]);
      final seq = await v2.db.rawQuery("SELECT seq FROM sqlite_sequence WHERE name = 't'");
      expect(seq, isEmpty, reason: 'without AUTOINCREMENT SQLite keeps no counter');
    });
  });
}
