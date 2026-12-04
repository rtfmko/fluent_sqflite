// Index guarantees found by mutation testing (round 2): unique indexes of a soft-deletable table count only live rows
// (unless the index has its own condition), a primary key column needs no extra index, unknown columns are skipped.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../helpers/schema_models.dart';

class SoftDoc extends FluentStorable with FluentSoftDeletable {
  SoftDoc({this.id, this.code = '', this.name = ''});

  final int? id;
  final String code;
  final String name;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'code': code, 'name': name};

  @override
  List<FluentDbColumn> get tableSchema => [FluentDbColumn.primary(), FluentDbColumn.text('code', isUnique: true), FluentDbColumn.text('name')];

  @override
  List<FluentIndex> get indexes => const [
    FluentIndex(['name'], unique: true, name: 'uniq_name', where: "name <> ''"),
    FluentIndex(['code', 'name'], unique: true, name: 'uniq_code_name'),
    FluentIndex(['ghost'], name: 'idx_ghost'),
    FluentIndex([], name: 'idx_empty'),
    FluentIndex(['name'], name: 'uidx_docs_code'),
  ];
}

class SoftDocProvider extends FluentProvider<SoftDoc> {
  @override
  String get tableName => 'docs';

  @override
  SoftDoc get modelSample => SoftDoc();

  @override
  SoftDoc fromCacheJson(Map<String, dynamic> json) => SoftDoc(id: json['id'] as int?, code: json['code'] as String? ?? '', name: json['name'] as String? ?? '');
}

Future<Map<String, String>> indexSql(Database db, String table) async => {
  for (final r in await db.rawQuery("SELECT name, sql FROM sqlite_master WHERE type = 'index' AND tbl_name = ? AND sql IS NOT NULL", [table])) r['name']! as String: r['sql']! as String,
};

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  setUp(() => db = FluentTestDb());
  tearDown(() async {
    FluentLog.reset();
    FluentDb.setupLogging(enabled: false);
    await db.close();
  });

  test('on a soft-deletable table unique columns and unique indexes only count live rows; an index with its own condition keeps it', () async {
    final p = SoftDocProvider();
    await db.open([p]);
    final sql = await indexSql(p.db, 'docs');
    expect(sql['uidx_docs_code'], allOf(contains('UNIQUE'), contains('"deleted_at" IS NULL')));
    expect(sql['uniq_code_name'], allOf(contains('UNIQUE'), contains('"deleted_at" IS NULL')));
    expect(sql['uniq_name'], allOf(contains('UNIQUE'), contains("name <> ''")));
    expect(sql['uniq_name'], isNot(contains('deleted_at')), reason: 'the index brought its own condition');
    expect(sql, isNot(contains('idx_ghost')));
    expect(db.issues.where((i) => i.kind == FluentIssueKind.indexSkipped).map((i) => i.subject), unorderedEquals(['idx_ghost', 'idx_empty']));
    expect(sql['uidx_docs_code'], contains('"code"'), reason: 'a declared index never replaces the one the library keeps under its name');

    // The trash does not hold the unique code hostage.
    final doc = SoftDoc(code: 'c', name: 'n');
    await p.save(doc);
    await p.delete(doc);
    await p.save(SoftDoc(code: 'c', name: 'm'));
    expect(await p.count(), 1);
  });

  test('an indexed primary key column gets no second index; a column of a composite key does', () async {
    final single = DynamicProvider(
      'single',
      () => [FluentDbColumn(name: 'id', type: FluentDbDataType.text, isPrimaryKey: true, indexed: true), FluentDbColumn.text('v')],
      key: () => FluentDbColumn(name: 'id', type: FluentDbDataType.text, isPrimaryKey: true, indexed: true),
    );
    final composite = DynamicProvider.spec(
      'composite',
      TableSpec(
        columns: () => [FluentDbColumn(name: 'a', type: FluentDbDataType.text, isPrimaryKey: true, indexed: true), FluentDbColumn(name: 'b', type: FluentDbDataType.text, isPrimaryKey: true)],
        keys: () => [FluentDbColumn(name: 'a', type: FluentDbDataType.text, isPrimaryKey: true, indexed: true), FluentDbColumn(name: 'b', type: FluentDbDataType.text, isPrimaryKey: true)],
      ),
    );
    await db.open([single, composite]);
    expect((await indexSql(single.db, 'single')).keys, isNot(contains('idx_single_id')));
    expect((await indexSql(single.db, 'composite')).keys, contains('idx_composite_a'));
  });
}
