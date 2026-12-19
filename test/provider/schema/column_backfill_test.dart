// FluentDbColumn.backfill (dev.8 C4): the value old rows get when a column is NOT NULL without a default. The table is
// rebuilt with NOT NULL and filled, instead of staying nullable with a `columnKeptNullable` warning.
@Timeout(Duration(seconds: 30))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../helpers/schema_models.dart';

List<FluentDbColumn> Function() cols(List<FluentDbColumn> Function() extra) => () => [FluentDbColumn.primary(), ...extra()];

Future<Map<String, Object?>> info(Database db, String table, String column) async => (await db.rawQuery("PRAGMA table_info('$table')")).firstWhere((r) => r['name'] == column);

Future<int> revision(Database db, String table) async => (await db.query('__fluent_schema', columns: ['revision'], where: 'table_name = ?', whereArgs: [table])).single['revision']! as int;

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  int counter = 0;
  setUp(() => db = FluentTestDb(name: 'backfill_${counter++}', persistent: true));
  tearDown(() => db.close());

  Future<DynamicProvider> v1WithRows({int rows = 3}) async {
    final DynamicProvider p = DynamicProvider('t', cols(() => [FluentDbColumn.text('name')]));
    await db.open([p]);
    for (int i = 0; i < rows; i++) {
      await p.db.insert('t', {'name': 'n$i'});
    }
    return p;
  }

  List<FluentIssue> keptNullable() => [for (final FluentIssue i in db.issues) if (i.kind == FluentIssueKind.columnKeptNullable) i];

  group('a new NOT NULL column', () {
    test('on a table with rows: rebuilt with NOT NULL, every old row gets the backfill, no warning', () async {
      await v1WithRows();
      final DynamicProvider v2 = DynamicProvider('t', cols(() => [FluentDbColumn.text('name'), FluentDbColumn.text('status', isNotNull: true, backfill: 'new')]));
      await db.restart([v2]);
      expect((await info(v2.db, 't', 'status'))['notnull'], 1, reason: 'NOT NULL is enforced at once');
      expect((await v2.db.query('t', orderBy: 'id')).map((r) => r['status']), ['new', 'new', 'new']);
      expect((await v2.db.query('t', orderBy: 'id')).map((r) => r['name']), ['n0', 'n1', 'n2'], reason: 'the other columns are untouched');
      await db.settle();
      expect(keptNullable(), isEmpty);
      final int rev = await revision(v2.db, 't');
      final DynamicProvider again = DynamicProvider('t', cols(() => [FluentDbColumn.text('name'), FluentDbColumn.text('status', isNotNull: true, backfill: 'new')]));
      await db.restart([again]);
      expect(await revision(again.db, 't'), rev, reason: 'nothing is pending: the next start changes nothing');
    });

    test('a value of the column type: integer, real, boolean and a quote in text', () async {
      await v1WithRows(rows: 1);
      final DynamicProvider v2 = DynamicProvider(
        't',
        cols(() => [
          FluentDbColumn.text('name'),
          FluentDbColumn.integer('qty', isNotNull: true, backfill: 0),
          FluentDbColumn.real('price', isNotNull: true, backfill: 1.5),
          FluentDbColumn.boolean('done', isNotNull: true, backfill: false),
          FluentDbColumn.text('note', isNotNull: true, backfill: "it's"),
        ]),
      );
      await db.restart([v2]);
      final Map<String, Object?> row = (await v2.db.query('t')).single;
      expect((row['qty'], row['price'], row['done'], row['note']), (0, 1.5, 0, "it's"));
    });

    test('on an empty table the column is simply NOT NULL; later inserts need a value', () async {
      final DynamicProvider p = DynamicProvider('t', cols(() => [FluentDbColumn.text('name')]));
      await db.open([p]);
      final DynamicProvider v2 = DynamicProvider('t', cols(() => [FluentDbColumn.text('name'), FluentDbColumn.text('status', isNotNull: true, backfill: 'new')]));
      await db.restart([v2]);
      expect((await info(v2.db, 't', 'status'))['notnull'], 1);
      await expectLater(v2.db.insert('t', {'name': 'x'}), throwsA(isA<DatabaseException>()), reason: 'the backfill is for old rows only, not a default');
    });

    test('without a backfill the column stays nullable and says so (unchanged behaviour)', () async {
      await v1WithRows();
      final DynamicProvider v2 = DynamicProvider('t', cols(() => [FluentDbColumn.text('name'), FluentDbColumn.text('status', isNotNull: true)]));
      await db.restart([v2]);
      expect((await info(v2.db, 't', 'status'))['notnull'], 0);
      await db.settle();
      expect(keptNullable(), hasLength(1));
      expect(keptNullable().single.fix, contains('backfill'), reason: 'the hint names the new way out');
    });

    test('a nullable column ignores the backfill; a defaultValue wins over it', () async {
      await v1WithRows(rows: 2);
      final DynamicProvider v2 = DynamicProvider(
        't',
        cols(() => [
          FluentDbColumn.text('name'),
          FluentDbColumn.text('maybe', backfill: 'x'),
          FluentDbColumn.text('withDefault', isNotNull: true, defaultValue: 'd', backfill: 'b'),
        ]),
      );
      await db.restart([v2]);
      final List<Map<String, Object?>> rows = await v2.db.query('t');
      expect(rows.map((r) => r['maybe']), [null, null]);
      expect(rows.map((r) => r['withDefault']), ['d', 'd']);
    });
  });

  group('a nullable column that becomes NOT NULL', () {
    test('only the NULL rows are filled; rows with a value keep it', () async {
      final DynamicProvider p = DynamicProvider('t', cols(() => [FluentDbColumn.text('name'), FluentDbColumn.text('status')]));
      await db.open([p]);
      await p.db.insert('t', {'name': 'a', 'status': 'done'});
      await p.db.insert('t', {'name': 'b', 'status': null});
      await p.db.insert('t', {'name': 'c', 'status': 'open'});
      final DynamicProvider v2 = DynamicProvider('t', cols(() => [FluentDbColumn.text('name'), FluentDbColumn.text('status', isNotNull: true, backfill: 'new')]));
      await db.restart([v2]);
      expect((await v2.db.query('t', orderBy: 'id')).map((r) => r['status']), ['done', 'new', 'open']);
      expect((await info(v2.db, 't', 'status'))['notnull'], 1);
    });

    test('a column that was pending NOT NULL (added earlier without a backfill) is enforced once a backfill is given', () async {
      await v1WithRows(rows: 2);
      await db.restart([DynamicProvider('t', cols(() => [FluentDbColumn.text('name'), FluentDbColumn.text('status', isNotNull: true)]))]);
      final DynamicProvider v3 = DynamicProvider('t', cols(() => [FluentDbColumn.text('name'), FluentDbColumn.text('status', isNotNull: true, backfill: 'new')]));
      await db.restart([v3]);
      expect((await info(v3.db, 't', 'status'))['notnull'], 1);
      expect((await v3.db.query('t')).map((r) => r['status']), ['new', 'new']);
    });
  });

  group('edges', () {
    test('a backfill the type cannot store is refused with a hint', () {
      expect(() => FluentDbColumn.text('s', isNotNull: true).copyWith(backfill: 5), throwsA(isA<FluentSchemaException>().having((e) => e.hint, 'hint', contains('String for TEXT'))));
      expect(() => FluentDbColumn(name: 'n', type: FluentDbDataType.integer, backfill: 'x'), throwsA(isA<FluentSchemaException>()));
      expect(() => FluentDbColumn(name: 'r', type: FluentDbDataType.real, backfill: double.nan), throwsA(isA<FluentSchemaException>()));
      expect(FluentDbColumn.text('s').copyWith(backfill: 'ok').backfill, 'ok');
      expect(FluentDbColumn.text('s', backfill: 'ok').copyWith(backfill: null).backfill, isNull);
    });

    test('a composite key table is rebuilt and filled', () async {
      TableSpec spec(List<FluentDbColumn> extra) => TableSpec(columns: () => [FluentDbColumn.integer('user_id'), FluentDbColumn.text('day'), ...extra], keys: () => [FluentDbColumn.integer('user_id'), FluentDbColumn.text('day')]);
      final DynamicProvider p = DynamicProvider.spec('stats', spec(const []));
      await db.open([p]);
      await p.db.insert('stats', {'user_id': 1, 'day': 'mon'});
      await p.db.insert('stats', {'user_id': 1, 'day': 'tue'});
      final DynamicProvider v2 = DynamicProvider.spec('stats', spec([FluentDbColumn.integer('hits', isNotNull: true, backfill: 0)]));
      await db.restart([v2]);
      expect((await v2.db.query('stats', orderBy: 'day')).map((r) => (r['day'], r['hits'])), [('mon', 0), ('tue', 0)]);
      expect((await info(v2.db, 'stats', 'hits'))['notnull'], 1);
    });

    test('a UNIQUE column given one backfill: the first row keeps the table, the rest are quarantined, not lost', () async {
      await v1WithRows();
      final DynamicProvider v2 = DynamicProvider('t', cols(() => [FluentDbColumn.text('name'), FluentDbColumn.text('code', isNotNull: true, isUnique: true, backfill: 'same')]));
      await db.restart([v2]);
      expect(await v2.db.query('t'), hasLength(1));
      final String quarantine = (await v2.db.rawQuery("SELECT name FROM sqlite_master WHERE name LIKE '__fluent_rejected_t_%'")).single['name']! as String;
      expect(await v2.db.query(quarantine), hasLength(2), reason: 'rows that cannot be kept are moved, never dropped');
    });

    test('a full-text table is rebuilt with its index in step', () async {
      TableSpec spec(List<FluentDbColumn> extra) => TableSpec(columns: () => [FluentDbColumn.primary(), FluentDbColumn.text('title'), ...extra], indexes: const [FluentIndex.fullText(['title'])]);
      final DynamicProvider p = DynamicProvider.spec('docs', spec(const []));
      await db.open([p]);
      await p.saveAll([p.row({'title': 'apple pie'}), p.row({'title': 'banana'})]);
      final DynamicProvider v2 = DynamicProvider.spec('docs', spec([FluentDbColumn.text('lang', isNotNull: true, backfill: 'en')]));
      await db.restart([v2]);
      expect((await v2.db.query('docs')).map((r) => r['lang']), ['en', 'en']);
      expect([for (final DynamicModel m in await v2.search('apple')) m['title']], ['apple pie']);
    });

    test('the plan shows the backfill before anything runs, and a rolled-back start leaves no trace', () async {
      await v1WithRows();
      await db.close(keepFile: true);
      final List<FluentMigrationPlan> plans = await FluentDb.planMigrations([
        FluentGroup(dbKey: db.key, providerList: [DynamicProvider('t', cols(() => [FluentDbColumn.text('name'), FluentDbColumn.text('status', isNotNull: true, backfill: 'new')]))]),
      ]);
      expect(plans.single.isEmpty, isFalse);
      expect(plans.single.toString(), contains("'new'"), reason: 'the plan names the value old rows get');
      final Database raw = await openDatabase('${await getDatabasesPath()}/${db.name}.db');
      expect((await raw.rawQuery("PRAGMA table_info('t')")).map((r) => r['name']), isNot(contains('status')), reason: 'planning changed nothing');
      await raw.close();
    });

    test('changing the backfill value later changes no row (it only matters while a table is rebuilt)', () async {
      await v1WithRows(rows: 1);
      await db.restart([DynamicProvider('t', cols(() => [FluentDbColumn.text('name'), FluentDbColumn.text('status', isNotNull: true, backfill: 'new')]))]);
      final DynamicProvider v3 = DynamicProvider('t', cols(() => [FluentDbColumn.text('name'), FluentDbColumn.text('status', isNotNull: true, backfill: 'other')]));
      await db.restart([v3]);
      expect((await v3.db.query('t')).single['status'], 'new');
    });
  });
}
