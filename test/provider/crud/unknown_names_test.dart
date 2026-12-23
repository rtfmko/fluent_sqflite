// A quoted name that no table has fails before SQLite sees it: the SQLite of iOS and Android (DQS=3) would read it as
// a string literal, so a typo would match nothing / sort by a constant without an error (KNOWN_BUGS: DQS).
@Timeout(Duration(seconds: 30))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/old_sqlite.dart';
import '../../helpers/query_counter.dart';
import '../../helpers/schema_models.dart';

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late DynamicProvider items;
  late DynamicProvider tags;
  late QueryCounter counter;

  setUp(() async {
    counter = await QueryCounter.install();
    db = FluentTestDb(name: 'names_${DateTime.now().microsecondsSinceEpoch}');
    items = DynamicProvider('un_items', () => [FluentDbColumn.integer('id'), FluentDbColumn.text('name'), FluentDbColumn.integer('qty')]);
    tags = DynamicProvider('un_tags', () => [FluentDbColumn.integer('id'), FluentDbColumn.integer('item_id'), FluentDbColumn.text('label')]);
    await db.open([items, tags]);
    await items.saveAll([items.row({'id': 1, 'name': 'a', 'qty': 2}), items.row({'id': 2, 'name': 'b', 'qty': 1})]);
    await tags.save(tags.row({'id': 1, 'item_id': 2, 'label': 'x'}));
    await db.settle();
    counter.reset();
  });

  tearDown(() async {
    counter.uninstall();
    await db.close();
  });

  Matcher noSuchColumn(String name) => throwsA(isA<FluentQueryException>().having((e) => e.message, 'message', contains('no such column "$name"')).having((e) => e.hint, 'hint', contains('typo')));

  /// Statements that reached SQLite naming [name].
  List<String> sent(String name) => [for (final String s in [...counter.statements, ...counter.batchStatements]) if (s.contains(name)) s];

  test('a misspelt column in a filter, orderBy, count, updateWhere, deleteWhere or watch fails before SQLite sees it', () async {
    await expectLater(items.find(where: FluentFilter.eq('no_such_column', 1)), noSuchColumn('no_such_column'));
    await expectLater(items.count(where: FluentFilter.isNull('no_such_column')), noSuchColumn('no_such_column'));
    await expectLater(items.find(where: FluentFilter.eq('name', 'a').and(FluentFilter.inList('no_such_column', [1, 2]))), noSuchColumn('no_such_column'));
    await expectLater(items.updateWhere(FluentFilter.eq('no_such_column', 1), {'qty': 5}), noSuchColumn('no_such_column'));
    await expectLater(items.deleteWhere(FluentFilter.gt('no_such_column', 1)), noSuchColumn('no_such_column'));
    await expectLater(items.find(orderBy: '"a,b" DESC'), noSuchColumn('a,b'));
    await expectLater(items.watch(where: FluentFilter.eq('no_such_column', 1)), emitsError(isA<FluentQueryException>()));
    expect(sent('no_such_column'), isEmpty, reason: 'iOS / Android would run these as string comparisons');
    expect(sent('a,b'), isEmpty);
    expect((await items.findAll(orderBy: 'id')).map((r) => r['qty']), [2, 1], reason: 'nothing was changed or deleted');
  });

  test('names that exist still work: other tables in a hand-written subquery, a column added from outside, quoted text, aliases', () async {
    expect((await items.find(where: const FluentFilter('"id" IN (SELECT "item_id" FROM "un_tags" WHERE "label" = ?)', ['x']))).map((r) => r['id']), [2]);
    await items.db.execute('ALTER TABLE "un_items" ADD COLUMN "extra" INTEGER');
    expect(await items.count(where: FluentFilter.isNull('extra')), 2);
    expect(await items.count(where: const FluentFilter("\"name\" = '\"nope\" = 1'")), 0, reason: 'a quoted name inside a string literal is text');
    expect((await items.find(orderBy: '"qty"')).map((r) => r['id']), [2, 1]);
    final List<Map<String, dynamic>> totals = await items.aggregate(groupBy: ['name'], values: const {'total': FluentAggregate.sum('qty')}, orderBy: '"total" DESC');
    expect(totals.map((r) => r['name']), ['a', 'b']);
  });

  test('a known name costs no extra statement once the table is read; an outside name is looked up once', () async {
    await items.find(where: FluentFilter.eq('name', 'a'), orderBy: '"qty"');
    expect(counter.statements.where((s) => s.contains('table_info')), hasLength(1), reason: "the table's own columns are read once");
    expect(counter.statements.where((s) => s.contains('sqlite_master')), isEmpty);
    counter.reset();
    await items.find(where: FluentFilter.eq('qty', 2), orderBy: '"name"');
    await items.count(where: FluentFilter.isNotNull('id'));
    expect(counter.statements.where((s) => s.contains('sqlite_master') || s.contains('table_info')), isEmpty, reason: 'other clauses on its columns cost nothing');
    items.refreshSchema();
    await items.find(where: FluentFilter.eq('name', 'a'));
    expect(counter.statements.where((s) => s.contains('table_info')), hasLength(1), reason: 'refreshSchema reads the columns again');
    counter.reset();
    await items.find(where: const FluentFilter('"id" IN (SELECT "item_id" FROM "un_tags" WHERE "label" = ?)', ['x']));
    expect(counter.statements.where((s) => s.contains('sqlite_master')), hasLength(1), reason: 'label is no column of un_items: looked up');
    counter.reset();
    await items.find(where: const FluentFilter('"id" IN (SELECT "item_id" FROM "un_tags" WHERE "label" = ?)', ['x']));
    await items.find(where: const FluentFilter('"id" IN (SELECT "item_id" FROM "un_tags" WHERE "label" = ?)', ['x']));
    expect(counter.statements.where((s) => s.contains('sqlite_master')), isEmpty, reason: 'label was found before');
  });

  test('names are matched like SQLite matches them: in any case (a regression of dev.5)', () async {
    expect((await items.find(where: FluentFilter.eq('NAME', 'a'))).map((r) => r['id']), [1]);
    expect((await items.find(orderBy: '"Qty"')).map((r) => r['id']), [2, 1]);
    expect(await items.count(where: FluentFilter.isNotNull('Name')), 2);
    expect((await items.find(where: const FluentFilter('"ID" IN (SELECT "Item_Id" FROM "un_tags" WHERE "LABEL" = ?)', ['x']))).map((r) => r['id']), [2]);
    await expectLater(items.find(where: FluentFilter.eq('NAMES', 'a')), noSuchColumn('NAMES'));
  });

  test('outside names are looked up once per database and schema: other providers and other names reuse the lookup', () async {
    await items.find(where: const FluentFilter('"id" IN (SELECT "item_id" FROM "un_tags" WHERE "label" = ?)', ['x']));
    expect(counter.statements.where((s) => s.contains('sqlite_master')), hasLength(1));
    counter.reset();
    await tags.find(where: const FluentFilter('"item_id" IN (SELECT "id" FROM "un_items" WHERE "qty" > ?)', [0]));
    await items.find(where: const FluentFilter('"id" IN (SELECT "item_id" FROM "un_tags" WHERE "label" = ? OR "item_id" = ?)', ['x', 9]));
    expect(counter.statements.where((s) => s.contains('sqlite_master')), isEmpty, reason: 'the names of the database are known');
    expect(counter.statements.where((s) => s.contains('table_info')), ['query: PRAGMA table_info("un_tags")'], reason: 'only the own columns of un_tags, once');
    counter.reset();
    await expectLater(items.find(where: FluentFilter.eq('nope', 1)), noSuchColumn('nope'));
    await expectLater(items.find(where: FluentFilter.eq('nope', 1)), noSuchColumn('nope'));
    expect(counter.statements.where((s) => s.contains('table_info')), isEmpty, reason: 'an unknown name with an unchanged schema reads no table again');
  });

  test('a table or column created from outside after the lookup is found (the schema version moved)', () async {
    await expectLater(items.find(where: const FluentFilter('"id" IN (SELECT "x" FROM "un_tags" WHERE "late" = ?)', [1])), noSuchColumn('late'));
    await items.db.execute('CREATE TABLE "un_late" ("late" INTEGER)');
    expect(await items.find(where: const FluentFilter('"id" IN (SELECT "late" FROM "un_late" WHERE "late" = ?)', [1])), isEmpty);
  });

  test('many different clauses: the checked-clause memory stays bounded and still refuses an unknown name', () async {
    for (int i = 0; i < 300; i++) {
      expect(await items.count(where: FluentFilter('"id" IN (SELECT "item_id" FROM "un_tags" WHERE "label" = ?) OR "qty" = $i', ['x'])), greaterThanOrEqualTo(1));
    }
    await expectLater(items.find(where: FluentFilter.eq('nope', 1)), noSuchColumn('nope'));
    expect(counter.statements.where((s) => s.contains('sqlite_master')), hasLength(1), reason: 'one lookup for all 300 clauses');
  });

  test('a column the schema drops is refused again after the provider learns the new schema', () async {
    expect(await items.count(where: FluentFilter.isNull('qty')), 0);
    await dropColumn(items.db, 'un_items', 'qty');
    items.refreshSchema();
    await expectLater(
      items.count(where: FluentFilter.isNull('qty')),
      throwsA(isA<FluentQueryException>().having((e) => e.message, 'message', contains('no such column "qty"')).having((e) => e.hint, 'hint', contains('no longer has it'))),
    );
  });
}
