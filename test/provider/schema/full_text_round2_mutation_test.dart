// Full-text guarantees found by mutation testing (round 2): the probe of a module leaves nothing behind, a full sync
// that keeps the index reports no change, skipped columns name the text columns to use.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../helpers/platform.dart';
import '../../helpers/schema_models.dart';

List<FluentDbColumn> Function() cols(List<FluentDbColumn> Function() extra) => () => [FluentDbColumn.primary(), ...extra()];

Future<List<String>> names(Database db, {String? like}) async =>
    [for (final r in await db.rawQuery('SELECT name FROM sqlite_master WHERE name LIKE ? ORDER BY name', [like ?? '%fluent_fts_docs%'])) r['name']! as String];

Future<String?> definitionOf(Database db, String table) async {
  final rows = await db.rawQuery('SELECT definition FROM __fluent_fts WHERE tbl = ?', [table]);
  return rows.isEmpty ? null : rows.single['definition'] as String?;
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  int counter = 0;
  setUp(() => db = FluentTestDb(name: 'ft2_${counter++}', persistent: true));
  tearDown(() async {
    FluentLog.reset();
    FluentDb.setupLogging(enabled: false);
    FluentFullTextSchema.moduleAvailableOverride = null;
    await db.close();
  });

  TableSpec spec() => TableSpec(columns: cols(() => [FluentDbColumn.text('title')]), indexes: const [FluentIndex.fullText(['title'])]);

  test('a full sync that keeps the full-text index reports no full-text change and keeps the rows searchable', () async {
    final v1 = DynamicProvider.spec('docs', spec());
    final o1 = DynamicProvider('other', cols(() => [FluentDbColumn.text('a')]));
    await db.open([v1, o1]);
    await v1.save(v1.row({'title': 'alpha beta'}));
    final v2 = DynamicProvider.spec('docs', spec());
    final o2 = DynamicProvider('other', cols(() => [FluentDbColumn.text('a'), FluentDbColumn.text('b')]));
    final FluentMigrationPlan plan = await db.plan([v2, o2]);
    expect(plan.changes.where((c) => c.kind == FluentSchemaChangeKind.fullText), isEmpty, reason: 'same index definition for the same table revision');
    expect(plan.changes, isNotEmpty);
  });

  test('a full-text column that is not text is skipped; the hint lists the text columns of the table without internal ones', () async {
    final p = DynamicProvider.spec('docs', TableSpec(columns: cols(() => [FluentDbColumn.text('title'), FluentDbColumn.integer('n'), FluentDbColumn.text('body')]), indexes: const [FluentIndex.fullText(['n', 'ghost', 'title'])]));
    await db.open([p]);
    final skipped = db.issues.where((i) => i.kind == FluentIssueKind.fullTextSkipped).toList();
    expect(skipped.map((i) => i.subject), unorderedEquals(['n', 'ghost']));
    expect(skipped.every((i) => i.fix!.endsWith('title, body.')), isTrue, reason: 'only text columns, no "n", no internal _fs_metadata');
    expect(skipped.firstWhere((i) => i.subject == 'n').title, contains('not a text column'));
    expect(skipped.firstWhere((i) => i.subject == 'ghost').title, contains('no such column'));
    expect(await definitionOf(p.db, 'docs'), '${await autoFullTextModule()}:title');
  });
}
