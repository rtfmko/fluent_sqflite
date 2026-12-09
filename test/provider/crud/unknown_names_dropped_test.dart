// Repro (KNOWN_BUGS: a dropped column that the model still has): on DQS=3 SQLite (iOS / Android) a name that is no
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

/// The bug is open (KNOWN_BUGS.md): the tests reproduce it and fail while this skip is set. Remove the skip to see them fail.
const String _openBug = 'KNOWN_BUGS: a dropped column the model still has is read as a string on DQS=3 (remove this skip to reproduce)';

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

  test('a dropped column that the model still has is refused, not read as a string (count)', skip: _openBug, () async {
    dqsNames.add('qty');
    // The same first call as the device test: a clause that passed while the column existed is remembered.
    expect(await items.count(where: FluentFilter.isNull('qty')), 0);
    await items.db.execute('ALTER TABLE dropped_items DROP COLUMN qty'); // unquoted: the helper rewrites only quoted names
    items.refreshSchema();
    await expectLater(items.count(where: FluentFilter.isNull('qty')), noSuchColumn('qty'));
  });

  test('a dropped column that the model still has is refused, not read as a string (find with an equality)', skip: _openBug, () async {
    dqsNames.add('qty');
    await items.db.execute('ALTER TABLE dropped_items DROP COLUMN qty');
    items.refreshSchema();
    await expectLater(items.find(where: FluentFilter.eq('qty', 2)), noSuchColumn('qty'));
  });
}
