// What a schema start does around foreign keys (rebuilds, dangling rows, switching them on), found missing by mutation testing.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/schema_models.dart';

List<FluentDbColumn> parentV1() => [FluentDbColumn.primary(), FluentDbColumn.text('label')];
List<FluentDbColumn> parentV2() => [FluentDbColumn.primary(), FluentDbColumn.text('label'), FluentDbColumn.text('extra')];
List<FluentDbColumn> childCols() => [FluentDbColumn.primary(), FluentDbColumn(name: 'pid', type: FluentDbDataType.integer, customSql: 'REFERENCES "sp" ("id") ON DELETE CASCADE')];


void main() {
  setUpFluentTests();

  late FluentTestDb db;
  setUp(() => db = FluentTestDb(persistent: true));
  tearDown(() => db.close());

  List<FluentIssue> dangling() => [for (final FluentIssue i in db.issues) if (i.kind == FluentIssueKind.danglingReferences) i];

  test('with foreign keys off nothing is checked for dangling rows after a schema change', () async {
    final DynamicProvider p1 = DynamicProvider('sp', parentV1);
    await db.open([p1, DynamicProvider('sc', childCols)], config: const FluentDbConfig(enableForeignKeys: false));
    await p1.db.insert('sc', {'id': 1, 'pid': 42});
    await db.restart([DynamicProvider('sp', parentV2), DynamicProvider('sc', childCols)], config: const FluentDbConfig(enableForeignKeys: false));
    expect(dangling(), isEmpty);
  });

  test('a start that fails is recorded in the history under the table that failed', () async {
    List<FluentDbColumn> base() => [FluentDbColumn.primary(), FluentDbColumn.text('nick')];
    List<FluentDbColumn> slim() => [FluentDbColumn.primary()];
    await db.open([DynamicProvider('hist_t', base)]);
    await db.restart([DynamicProvider('hist_t', slim)]);
    final DynamicProvider bad = DynamicProvider.spec(
      'hist_t',
      TableSpec(columns: () => [FluentDbColumn.primary(), FluentDbColumn.integer('display')], migrations: const [FluentDbMigration(id: 'r', restoreColumns: {'nick': 'display'})]),
    );
    await expectLater(db.restart([bad]), throwsA(isA<FluentSchemaException>()));
    await db.restart([DynamicProvider('hist_t', slim)]);
    final FluentSchemaReport report = (await FluentDb.schemaReport(dbKey: db.key)).single;
    final FluentSchemaHistoryEntry failed = report.history.firstWhere((e) => !e.success);
    expect(failed.table, 'hist_t');
  });
}
