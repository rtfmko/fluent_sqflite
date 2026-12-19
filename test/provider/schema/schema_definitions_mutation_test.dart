// How a model's declaration becomes a table: indexes (skipped ones, the library's own), keys declared twice,
// composite keys, default values that do not fit, columns that cannot work as declared, and a pending NOT NULL
// column (custom SQL) staying nullable until it can be enforced.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../helpers/schema_models.dart';

Future<Set<String>> _indexes(Database db, String table) async =>
    {for (final r in await db.rawQuery("SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = ? AND sql IS NOT NULL", [table])) r['name']! as String};

Future<String> _sql(Database db, String table) async => (await db.rawQuery("SELECT sql FROM sqlite_master WHERE name = ?", [table])).single['sql']! as String;

Iterable<FluentIssue> _of(FluentTestDb db, FluentIssueKind kind) => db.issues.where((i) => i.kind == kind);

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  int counter = 0;
  setUp(() => db = FluentTestDb(name: 'sdm_${counter++}', persistent: true));
  tearDown(() async {
    FluentLog.reset();
    FluentDb.setupLogging(enabled: false);
    await db.close();
  });

  List<FluentDbColumn> Function() cols(List<FluentDbColumn> Function() extra) => () => [FluentDbColumn.primary(), ...extra()];

  group('indexes', () {
    test('an index on unknown columns or without columns is skipped with a hint that lists the known columns; the others are created', () async {
      final p = DynamicProvider.spec(
        't',
        TableSpec(
          columns: cols(() => [FluentDbColumn.text('name'), FluentDbColumn.text('code', indexed: true)]),
          indexes: [const FluentIndex(['name'], name: 'good'), const FluentIndex(['name', 'ghost'], name: 'bad'), const FluentIndex([], name: 'empty')],
        ),
      );
      await db.open([p]);
      final Set<String> created = await _indexes(p.db, 't');
      expect(created, containsAll(['idx_t_code', 'good']));
      expect(created, isNot(contains('bad')));
      expect(created, isNot(contains('empty')));
      final List<FluentIssue> skipped = _of(db, FluentIssueKind.indexSkipped).toList();
      expect(skipped.map((i) => i.subject), unorderedEquals(['bad', 'empty']));
      expect(skipped.firstWhere((i) => i.subject == 'bad').title, contains('ghost'));
      expect(skipped.firstWhere((i) => i.subject == 'bad').fix, contains('name'), reason: 'the hint lists the columns the table has');
    });

    test('a full-text index of the model is kept in its FTS table, it is no ordinary index', () async {
      final p = DynamicProvider.spec('t', TableSpec(columns: cols(() => [FluentDbColumn.text('title')]), indexes: const [FluentIndex.fullText(['title'])]));
      await db.open([p]);
      expect(await _indexes(p.db, 't'), {'idx_t_expiry_date'});
      expect(_of(db, FluentIssueKind.indexSkipped), isEmpty);
    });
  });

  group('keys', () {
    test('a key column that tableSchema declares too (a plain integer id) becomes the AUTOINCREMENT primary key', () async {
      final p = DynamicProvider('t', () => [FluentDbColumn.integer('id'), FluentDbColumn.text('name')]);
      await db.open([p]);
      final String sql = (await _sql(p.db, 't')).toUpperCase();
      expect(sql, contains('"ID" INTEGER PRIMARY KEY AUTOINCREMENT'));
      await p.db.insert('t', {'name': 'a'});
      await p.db.insert('t', {'name': 'b'});
      expect((await p.db.query('t', orderBy: 'id')).map((r) => r['id']), [1, 2], reason: 'the key is generated');
    });

    test('a key that says no AUTOINCREMENT is not made one because tableSchema declares the integer column too', () async {
      FluentDbColumn key() => FluentDbColumn(name: 'id', type: FluentDbDataType.integer, isPrimaryKey: true);
      final p = DynamicProvider('t', () => [FluentDbColumn.integer('id'), FluentDbColumn.text('name')], key: key);
      await db.open([p]);
      final String sql = (await _sql(p.db, 't')).toUpperCase();
      expect(sql, contains('"ID" INTEGER PRIMARY KEY'));
      expect(sql, isNot(contains('AUTOINCREMENT')));
    });

    test('a key column that is not marked as primary key is promoted with a hint, unless autoCorrectAllowed is off', () async {
      FluentDbColumn key() => FluentDbColumn(name: 'code', type: FluentDbDataType.text);
      final p = DynamicProvider('t', () => [FluentDbColumn.text('v')], key: key);
      await db.open([p]);
      expect((await _sql(p.db, 't')).toUpperCase(), contains('"CODE" TEXT PRIMARY KEY'));
      expect(_of(db, FluentIssueKind.schemaFallback).map((i) => i.title).join('|'), contains('is not marked as primary key'));
    });

    test('composite key columns are NOT NULL, never AUTOINCREMENT, and keep the settings of their tableSchema declaration (indexed)', () async {
      final p = DynamicProvider.spec(
        't',
        TableSpec(
          columns: () => [FluentDbColumn.text('region', indexed: true), FluentDbColumn.integer('code'), FluentDbColumn.text('v')],
          keys: () => [FluentDbColumn(name: 'region', type: FluentDbDataType.text, isPrimaryKey: true), FluentDbColumn(name: 'code', type: FluentDbDataType.integer, isPrimaryKey: true, isAutoIncrement: true)],
        ),
      );
      await db.open([p]);
      final List<Map<String, Object?>> info = await p.db.rawQuery("PRAGMA table_info('t')");
      expect({for (final r in info) r['name']: r['notnull']}['region'], 1);
      expect({for (final r in info) r['name']: r['notnull']}['code'], 1);
      expect((await _sql(p.db, 't')).toUpperCase(), isNot(contains('AUTOINCREMENT')));
      expect(await _indexes(p.db, 't'), contains('idx_t_region'), reason: 'the declaration in tableSchema is kept');
      expect(_of(db, FluentIssueKind.schemaFallback).map((i) => i.title).join('|'), contains('AUTOINCREMENT on composite key column "code"'));
      await expectLater(p.db.insert('t', {'region': 'x', 'code': null, 'v': 'v'}), throwsA(isA<DatabaseException>()));
    });

    test('a key column listed twice in primaryKeys is used once and reported', () async {
      FluentDbColumn a() => FluentDbColumn(name: 'a', type: FluentDbDataType.integer, isPrimaryKey: true);
      FluentDbColumn b() => FluentDbColumn(name: 'b', type: FluentDbDataType.integer, isPrimaryKey: true);
      final p = DynamicProvider.spec('t', TableSpec(columns: () => [FluentDbColumn.text('v')], keys: () => [a(), b(), a()]));
      await db.open([p]);
      expect((await _sql(p.db, 't')).toUpperCase(), contains('PRIMARY KEY ("A", "B")'));
      expect(_of(db, FluentIssueKind.schemaFallback).map((i) => i.title).join('|'), contains('Duplicate primary key column "a"'));
      expect(_of(db, FluentIssueKind.schemaFallback).map((i) => i.title).join('|'), isNot(contains('AUTOINCREMENT')), reason: 'no key column asked for AUTOINCREMENT');
    });
  });

  group('declared defaults and columns that cannot work as declared', () {
    test('a default of another type than its integer / real column is reported, a fitting one is not', () async {
      final p = DynamicProvider(
        't',
        cols(() => [
          FluentDbColumn.integer('ok_int', defaultValue: 3),
          FluentDbColumn(name: 'ok_text_int', type: FluentDbDataType.integer, defaultValue: '5'),
          FluentDbColumn(name: 'bad_int', type: FluentDbDataType.integer, defaultValue: 'abc'),
          FluentDbColumn(name: 'ok_date', type: FluentDbDataType.integer, defaultValue: DateTime.utc(2026)),
          FluentDbColumn.real('ok_real', defaultValue: 1.5),
          FluentDbColumn(name: 'ok_real_int', type: FluentDbDataType.real, defaultValue: 2),
          FluentDbColumn(name: 'bad_real', type: FluentDbDataType.real, defaultValue: 'abc'),
          FluentDbColumn(name: 'ok_expr', type: FluentDbDataType.integer, defaultValue: const FluentSqlExpression('(1 + 1)')),
        ]),
      );
      await db.open([p]);
      final String text = _of(db, FluentIssueKind.schemaFallback).map((i) => i.title).join('|');
      expect(text, contains('t.bad_int'));
      expect(text, contains('t.bad_real'));
      expect(text, isNot(contains('ok_')));
    });

    test('AUTOINCREMENT on a text column is reported and the column is created without it', () async {
      final p = DynamicProvider('t', cols(() => [FluentDbColumn(name: 'code', type: FluentDbDataType.text, isAutoIncrement: true)]));
      await db.open([p]);
      expect(_of(db, FluentIssueKind.schemaFallback).map((i) => i.title).join('|'), contains('AUTOINCREMENT on non-INTEGER column "code"'));
      expect((await _sql(p.db, 't')).toUpperCase().split('AUTOINCREMENT').length, 2, reason: 'only the id column has it');
    });

    test('a custom NOT NULL column added to a table with rows stays nullable (rows have no value) and is enforced once filled', () async {
      final v1 = DynamicProvider('t', cols(() => [FluentDbColumn.text('name')]));
      await db.open([v1]);
      await v1.db.insert('t', {'name': 'a'});
      FluentDbColumn custom() => FluentDbColumn(name: 'tag', type: FluentDbDataType.custom, customSql: 'TEXT NOT NULL');
      final v2 = DynamicProvider('t', cols(() => [FluentDbColumn.text('name'), custom()]));
      await db.restart([v2]);
      expect(_of(db, FluentIssueKind.columnKeptNullable).map((i) => i.title).join('|'), contains('"tag"'));
      final Map<String, Object?> info = (await v2.db.rawQuery("PRAGMA table_info('t')")).firstWhere((r) => r['name'] == 'tag');
      expect(info['notnull'], 0, reason: 'a row without a value cannot be NOT NULL yet');
      expect((await _sql(v2.db, 't')).toUpperCase(), isNot(contains('NOT NULL NOT NULL')));

      await v2.db.update('t', {'tag': 'filled'});
      final v3 = DynamicProvider('t', cols(() => [FluentDbColumn.text('name'), custom()]));
      await db.restart([v3]);
      final Map<String, Object?> after = (await v3.db.rawQuery("PRAGMA table_info('t')")).firstWhere((r) => r['name'] == 'tag');
      expect(after['notnull'], 1, reason: 'enforced automatically once no row is NULL');
      expect((await v3.db.query('t')).single['tag'], 'filled');
    });
  });
}
