// Regression (FIXED_ISSUES: a dropped column that the model still has): on DQS=3 SQLite (iOS / Android) a name that is no
// column reads as a string, so a column the table lost but the model still declares gives no error and wrong results.
// The desktop SQLite fails by itself, so the test turns `"qty"` into a string expression with `DqsDatabaseFactory`,
// installed before the database opens (the connection keeps the factory it was opened with). The name set is filled
// after the CREATE TABLE, which would otherwise be rewritten too.
@Timeout(Duration(seconds: 30))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/dqs_factory.dart';
import '../../helpers/schema_models.dart';

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late DynamicProvider items;
  late DqsDatabaseFactory dqs;
  final Set<String> dqsNames = <String>{};

  setUp(() async {
    dqsNames.clear();
    dqs = await DqsDatabaseFactory.install(dqsNames);
    db = FluentTestDb(name: 'names_dropped_${DateTime.now().microsecondsSinceEpoch}');
    items = DynamicProvider('dropped_items', () => [FluentDbColumn.integer('id'), FluentDbColumn.text('name'), FluentDbColumn.integer('qty')]);
    await db.open([items]);
    await items.saveAll([items.row({'id': 1, 'name': 'a', 'qty': 2}), items.row({'id': 2, 'name': 'b', 'qty': 1})]);
    await db.settle();
  });

  tearDown(() async {
    dqs.uninstall();
    await db.close();
  });

  Matcher noSuchColumn(String name) => throwsA(isA<FluentQueryException>().having((e) => e.message, 'message', contains('no such column "$name"')));

  test('a dropped column that the model still has is refused, not read as a string (count)', () async {
    dqsNames.add('qty');
    // The same first call as the device test: a clause that passed while the column existed is remembered.
    expect(await items.count(where: FluentFilter.isNull('qty')), 0);
    await items.db.execute('ALTER TABLE dropped_items DROP COLUMN qty'); // unquoted: the helper rewrites only quoted names
    items.refreshSchema();
    await expectLater(items.count(where: FluentFilter.isNull('qty')), noSuchColumn('qty'));
  });

  test('a dropped column that the model still has is refused, not read as a string (find with an equality)', () async {
    dqsNames.add('qty');
    await items.db.execute('ALTER TABLE dropped_items DROP COLUMN qty');
    items.refreshSchema();
    await expectLater(items.find(where: FluentFilter.eq('qty', 2)), noSuchColumn('qty'));
  });

  Matcher staleColumn(String name) => throwsA(
    isA<FluentQueryException>()
        .having((e) => e.message, 'message', contains('no such column "$name"'))
        .having((e) => e.hint, 'hint', contains('no longer has it')),
  );

  test('orderBy on a dropped column the model still has is refused, the other columns keep working', () async {
    dqsNames.add('qty');
    await items.db.execute('ALTER TABLE dropped_items DROP COLUMN qty');
    items.refreshSchema();
    await expectLater(items.find(orderBy: '"qty" DESC'), staleColumn('qty'));
    await expectLater(items.updateWhere(FluentFilter.eq('qty', 2), {'name': 'z'}), staleColumn('qty'));
    await expectLater(items.deleteWhere(FluentFilter.gt('qty', 0)), staleColumn('qty'));
    expect(dqs.rewritten.where((s) => !s.startsWith('ALTER')), isEmpty, reason: 'no statement with "qty" reached SQLite');
    expect((await items.find(where: FluentFilter.eq('name', 'a'))).map((r) => r['id']), [1]);
    expect(await items.count(), 2, reason: 'nothing was changed or deleted');
  });

  test('a dropped column is refused even when another table still has a column of that name', () async {
    dqsNames.add('qty');
    await items.db.execute('CREATE TABLE other_items (id INTEGER, qty INTEGER)');
    await items.db.execute('ALTER TABLE dropped_items DROP COLUMN qty');
    items.refreshSchema();
    await expectLater(items.count(where: FluentFilter.eq('qty', 2)), staleColumn('qty'));
    expect(dqs.rewritten.where((s) => s.contains('dropped_items') && !s.startsWith('ALTER')), isEmpty);
  });

  test('a dropped column is refused inside a transaction too, and the transaction rolls back', () async {
    dqsNames.add('qty');
    await items.db.execute('ALTER TABLE dropped_items DROP COLUMN qty');
    items.refreshSchema();
    await expectLater(
      FluentDb.transaction(() async {
        await items.deleteWhere(FluentFilter.eq('name', 'a'));
        await items.count(where: FluentFilter.isNull('qty'));
      }),
      staleColumn('qty'),
    );
    expect(await items.count(), 2);
  });

  test('a column that comes back from outside is accepted again without refreshSchema', () async {
    await items.db.execute('ALTER TABLE dropped_items DROP COLUMN qty');
    items.refreshSchema();
    await expectLater(items.count(where: FluentFilter.isNull('qty')), staleColumn('qty'));
    await items.db.execute('ALTER TABLE dropped_items ADD COLUMN qty INTEGER');
    expect(await items.count(where: FluentFilter.isNull('qty')), 2);
    expect(await items.count(where: FluentFilter.isNull('qty')), 2, reason: 'remembered: the clause passes at once');
  });

  test('a dropped table is reported as a missing table, and checked again once it exists without the column', () async {
    dqsNames.add('qty');
    expect(await items.count(where: FluentFilter.isNull('qty')), 0);
    await items.db.execute('DROP TABLE dropped_items');
    items.refreshSchema();
    final Matcher noTable = throwsA(isA<FluentQueryException>().having((e) => e.code, 'code', FluentErrorCode.noSuchTable));
    await expectLater(items.count(where: FluentFilter.isNull('qty')), noTable);
    await expectLater(items.count(where: FluentFilter.isNull('qty')), noTable, reason: 'not remembered as checked');
    await items.db.execute('CREATE TABLE dropped_items (id INTEGER PRIMARY KEY, name TEXT)');
    await expectLater(items.count(where: FluentFilter.isNull('qty')), staleColumn('qty'));
  });
}
