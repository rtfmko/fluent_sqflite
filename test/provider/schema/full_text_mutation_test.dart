// Full-text schema guarantees found by mutation testing: the index follows the model (removed, switched off, rebuilt
// with the table), the module of the mode, per-table mode over the database mode, triggers keep it in step, search
// words (the last one is a prefix, the others are whole words).
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../helpers/platform.dart';
import '../../helpers/schema_models.dart';

List<FluentDbColumn> Function() cols(List<FluentDbColumn> Function() extra) => () => [FluentDbColumn.primary(), ...extra()];

/// A model whose table settings come from [config].
class ConfiguredModel extends DynamicModel {
  ConfiguredModel(super.spec, this.config, {super.values});

  final FluentTableConfig config;

  @override
  FluentTableConfig get tableConfig => config;
}

class ConfiguredProvider extends DynamicProvider {
  ConfiguredProvider(String table, TableSpec spec, this.config) : super.spec(table, spec);

  final FluentTableConfig config;

  @override
  DynamicModel get modelSample => ConfiguredModel(spec, config);

  @override
  DynamicModel fromCacheJson(Map<String, dynamic> json) => ConfiguredModel(spec, config, values: json);
}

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
  setUp(() => db = FluentTestDb(name: 'ftm_${counter++}', persistent: true));
  tearDown(() async {
    FluentLog.reset();
    FluentDb.setupLogging(enabled: false);
    FluentFullTextSchema.moduleAvailableOverride = null;
    await db.close();
  });

  TableSpec spec({List<FluentIndex> indexes = const [FluentIndex.fullText(['title'])], bool extra = false, List<FluentCheck> checks = const []}) =>
      TableSpec(columns: cols(() => [FluentDbColumn.text('title'), if (extra) FluentDbColumn.text('body')]), indexes: indexes, checks: checks);

  Future<List<Object?>> titles(DynamicProvider p, String text) async => [for (final m in await p.search(text)) m['title']];

  group('the index follows the model', () {
    test('dropping the full-text index from the model removes the index table, its triggers and its record; writes keep working', () async {
      final v1 = DynamicProvider.spec('docs', spec());
      expect((await db.plan([v1])).changes.where((c) => c.kind == FluentSchemaChangeKind.fullText).map((c) => c.description), [startsWith('created full-text index')]);
      await db.open([v1]);
      expect(db.issues.where((i) => i.kind == FluentIssueKind.fullTextFallback), isEmpty, reason: 'a device with FTS reports no fallback');
      await v1.save(v1.row({'title': 'alpha beta'}));
      expect(await names(v1.db), isNotEmpty);

      final v2 = DynamicProvider.spec('docs', spec(indexes: const []));
      final FluentMigrationPlan plan = await db.plan([v2]);
      expect(plan.changes.where((c) => c.kind == FluentSchemaChangeKind.fullText).map((c) => c.description), ['removed full-text index']);
      await db.restart([v2]);
      expect(await names(v2.db), isEmpty, reason: 'no leftover table or trigger that would fail writes');
      expect(await definitionOf(v2.db, 'docs'), isNull);
      await v2.save(v2.row({'title': 'gamma'}));
      expect(await v2.db.query('docs'), hasLength(2));
    });

    test('a table setting wins over the database setting, in both directions', () async {
      final off = ConfiguredProvider('docs', spec(), const FluentTableConfig(fullText: FluentFullText.off));
      await db.open([off], config: const FluentDbConfig(fullText: FluentFullText.auto));
      expect(await names(off.db), isEmpty, reason: 'table: off beats database: auto');

      final on = ConfiguredProvider('docs', spec(), const FluentTableConfig(fullText: FluentFullText.auto));
      await db.restart([on], config: const FluentDbConfig(fullText: FluentFullText.off));
      expect(await names(on.db), isNotEmpty, reason: 'table: auto beats database: off');
    });

    test('a table setting wins over the global setting', () async {
      final p = ConfiguredProvider('docs', spec(), const FluentTableConfig(fullText: FluentFullText.off));
      await db.open([p], fluentConfig: const FluentConfig(fullText: FluentFullText.auto));
      expect(await names(p.db), isEmpty);
    });

    test('changed indexed columns rebuild the index over the existing rows', () async {
      final v1 = DynamicProvider.spec('docs', spec(extra: true));
      await db.open([v1]);
      await v1.save(v1.row({'title': 'alpha', 'body': 'omega'}));
      expect(await titles(v1, 'omega'), isEmpty, reason: 'body is not indexed yet');

      final v2 = DynamicProvider.spec('docs', spec(extra: true, indexes: const [FluentIndex.fullText(['title', 'body'])]));
      expect((await db.plan([v2])).changes.where((c) => c.kind == FluentSchemaChangeKind.fullText).map((c) => c.description), [startsWith('rebuilt full-text index')]);
      await db.restart([v2]);
      expect(await definitionOf(v2.db, 'docs'), endsWith(':title,body'));
      expect(await titles(v2, 'omega'), ['alpha'], reason: 'existing rows are indexed by the rebuild');
      expect(await titles(v2, 'alpha'), ['alpha']);
    });

    test('a rebuild of the table brings the index along: rows keep being found, new rows are indexed', () async {
      final v1 = DynamicProvider.spec('docs', spec());
      await db.open([v1]);
      await v1.save(v1.row({'title': 'alpha one'}));
      await v1.save(v1.row({'title': 'beta two'}));
      await v1.db.delete('docs', where: 'title = ?', whereArgs: ['alpha one']);

      final v2 = DynamicProvider.spec('docs', spec(checks: const [FluentCheck('length(title) > 0')]));
      await db.restart([v2]);
      expect(await titles(v2, 'beta'), ['beta two']);
      expect(await titles(v2, 'alpha'), isEmpty, reason: 'a deleted row is not found after the rebuild');
      await v2.save(v2.row({'title': 'gamma three'}));
      expect(await titles(v2, 'gamma'), ['gamma three']);
      expect(await v2.db.rawQuery('SELECT revision FROM __fluent_fts WHERE tbl = ?', ['docs']), [
        {'revision': (await v2.db.rawQuery("SELECT revision FROM __fluent_schema WHERE table_name = 'docs'")).single['revision']},
      ], reason: 'the index is recorded for the revision of the table');
    });
  });

  group('an unchanged index', () {
    test('a full sync that keeps the index still searches through it (whole words), not through LIKE', () async {
      final v1 = DynamicProvider.spec('docs', spec());
      final o1 = DynamicProvider('other', cols(() => [FluentDbColumn.text('a')]));
      await db.open([v1, o1]);
      await v1.save(v1.row({'title': 'alphabet soup'}));
      expect(await titles(v1, 'bet'), isEmpty);

      final v2 = DynamicProvider.spec('docs', spec());
      final o2 = DynamicProvider('other', cols(() => [FluentDbColumn.text('a'), FluentDbColumn.text('b')]));
      await db.restart([v2, o2]);
      expect(await titles(v2, 'bet'), isEmpty, reason: 'word search through the index, "bet" is not a word start of "alphabet"');
      expect(await titles(v2, 'alph'), ['alphabet soup']);
    });

    test('an index table that vanished is built again, so writes and searches work', () async {
      final v1 = DynamicProvider.spec('docs', spec());
      await db.open([v1]);
      await v1.save(v1.row({'title': 'alpha'}));
      await v1.db.execute('DROP TABLE "__fluent_fts_docs"');

      final v2 = DynamicProvider.spec('docs', spec());
      await db.restart([v2]);
      expect(await names(v2.db, like: '__fluent_fts_docs'), ['__fluent_fts_docs']);
      await v2.save(v2.row({'title': 'beta'}));
      expect(await titles(v2, 'beta'), ['beta']);
      expect(await titles(v2, 'alpha'), ['alpha'], reason: 'rows written before are indexed again');
    });
  });

  group('read-only databases adopt the index by the settings', () {
    Future<DynamicProvider> reader(FluentFullText? database, {FluentFullText? table, FluentFullText? global}) async {
      FluentDbInternals.reset();
      final spec0 = spec();
      final DynamicProvider p = table == null ? DynamicProvider.spec('docs', spec0) : ConfiguredProvider('docs', spec0, FluentTableConfig(fullText: table));
      await FluentDb.init(
        [FluentGroup(dbKey: db.key, providerList: [p], readOnly: true, config: FluentDbConfig(fullText: database))],
        config: FluentConfig(fullText: global ?? FluentFullText.auto),
      );
      return p;
    }

    Future<void> writeIndexed() async {
      final w = DynamicProvider.spec('docs', spec());
      await db.open([w]);
      await w.save(w.row({'title': 'alphabet soup'}));
      await db.close(keepFile: true);
    }

    test('with the index on, a word search goes through it; the table setting beats the database one, which beats the global one', () async {
      await writeIndexed();
      try {
        expect(await titles(await reader(null), 'bet'), isEmpty, reason: 'through the index');
        expect(await titles(await reader(FluentFullText.off), 'bet'), ['alphabet soup'], reason: 'database off: LIKE');
        expect(await titles(await reader(FluentFullText.off, table: FluentFullText.auto), 'bet'), isEmpty, reason: 'table on beats database off');
        expect(await titles(await reader(FluentFullText.auto, table: FluentFullText.off), 'bet'), ['alphabet soup'], reason: 'table off beats database on');
        expect(await titles(await reader(null, global: FluentFullText.off), 'bet'), ['alphabet soup'], reason: 'global off applies when nothing else says');
        expect(await titles(await reader(FluentFullText.auto, global: FluentFullText.off), 'bet'), isEmpty, reason: 'database on beats global off');
      } finally {
        await FluentDb.close();
        FluentDbInternals.reset();
      }
    });

    for (final String missing in ['__fluent_fts_docs', '__fluent_fts']) {
      test('a file without $missing searches with LIKE', () async {
        await writeIndexed();
        final Database raw = await openDatabase('${await getDatabasesPath()}/${db.name}.db');
        await raw.execute('DROP TABLE "$missing"');
        await raw.close();
        try {
          expect(await titles(await reader(null), 'bet'), ['alphabet soup']);
        } finally {
          await FluentDb.close();
          FluentDbInternals.reset();
        }
      });
    }
  });

  group('modules', () {
    test('a device without the module of the mode keeps working: no index, a fullTextFallback issue naming the missing module, LIKE searches', () async {
      // The desktop SQLite of the tests has FTS5 only (no FTS4): fts4 mode finds no module by the real probe. The SQLite
      // of iOS and Android has FTS4: there the missing module is simulated.
      if (onPlatform) FluentFullTextSchema.moduleAvailableOverride = (String module) => module != 'fts4';
      final a = DynamicProvider.spec('docs', spec());
      await db.open([a], config: const FluentDbConfig(fullText: FluentFullText.fts4));
      expect(await definitionOf(a.db, 'docs'), isNull);
      expect(await names(a.db), isEmpty);
      final String fts4Titles = db.issues.where((i) => i.kind == FluentIssueKind.fullTextFallback).map((i) => i.title).join('|');
      expect(fts4Titles, contains('no FTS4'), reason: 'fts4 mode names FTS4');
      expect(fts4Titles, isNot(contains('FTS5')));
      await a.save(a.row({'title': 'alpha beta'}));
      expect(await titles(a, 'bet'), ['alpha beta']);
    });

    test('fts4 mode on a phone builds its index with FTS4 (iOS and Android have the module)', skip: phoneOnly('the desktop SQLite has no FTS4'), () async {
      final a = DynamicProvider.spec('docs', spec());
      await db.open([a], config: const FluentDbConfig(fullText: FluentFullText.fts4));
      expect(await definitionOf(a.db, 'docs'), 'fts4:title');
      expect(db.issues.where((i) => i.kind == FluentIssueKind.fullTextFallback), isEmpty);
      await a.save(a.row({'title': 'alpha beta'}));
      expect(await titles(a, 'beta'), ['alpha beta']);
    });

    test('a device that lost FTS drops the index of an earlier run (its triggers would fail every write), auto mode names both modules', () async {
      final a = DynamicProvider.spec('docs', spec());
      await db.open([a]);
      expect(await definitionOf(a.db, 'docs'), startsWith('${await autoFullTextModule()}:'), reason: 'auto: FTS5, or FTS4 where the SQLite has no FTS5');

      FluentFullTextSchema.moduleAvailableOverride = (String module) => false;
      final b = DynamicProvider.spec('docs', spec(extra: true));
      await db.restart([b]);
      expect(await definitionOf(b.db, 'docs'), isNull);
      expect(await names(b.db), isEmpty);
      await b.save(b.row({'title': 'beta'}));
      final List<FluentIssue> fallback = db.issues.where((i) => i.kind == FluentIssueKind.fullTextFallback).toList();
      expect(fallback.length, 2, reason: 'the removed index and the missing module');
      expect(fallback.where((i) => i.title.contains('was removed')), hasLength(1));
      expect(fallback.every((i) => i.title.contains('FTS5 / FTS4')), isTrue, reason: 'auto mode names both modules');
    });

    test('an index whose record is lost is still dropped when the device has no FTS (no table or trigger is left behind)', () async {
      final a = DynamicProvider.spec('docs', spec());
      await db.open([a]);
      await a.db.execute('DELETE FROM __fluent_fts');
      FluentFullTextSchema.moduleAvailableOverride = (String module) => false;
      final b = DynamicProvider.spec('docs', spec(extra: true));
      final FluentMigrationPlan plan = await db.plan([b]);
      expect(plan.changes.where((c) => c.kind == FluentSchemaChangeKind.fullText).map((c) => c.description), [contains('no FTS module')]);
      await db.restart([b]);
      expect(await names(b.db), isEmpty);
    });

    test('without an index and without a module nothing is dropped and no issue is raised for leftovers', () async {
      FluentFullTextSchema.moduleAvailableOverride = (String module) => false;
      final p = DynamicProvider.spec('docs', spec());
      await db.open([p]);
      expect(await names(p.db), isEmpty);
      expect(db.issues.where((i) => i.kind == FluentIssueKind.fullTextFallback && i.title.contains('was removed')), isEmpty);
    });
  });

  group('triggers keep the index in step', () {
    for (final FluentFullText mode in [FluentFullText.auto]) {
      test('${mode.name}: updates and deletes of rows are reflected in the search', () async {
        final p = DynamicProvider.spec('docs', spec());
        await db.open([p], config: FluentDbConfig(fullText: mode));
        final a = await p.save(p.row({'title': 'alpha beta'}));
        await p.save(p.row({'title': 'gamma delta'}));
        expect(await titles(p, 'alpha'), ['alpha beta']);

        await p.db.update('docs', {'title': 'epsilon zeta'}, where: 'title = ?', whereArgs: ['alpha beta']);
        expect(await titles(p, 'alpha'), isEmpty, reason: 'the old words of an updated row are gone');
        expect(await titles(p, 'epsilon'), ['epsilon zeta']);

        await p.db.delete('docs', where: 'title = ?', whereArgs: ['gamma delta']);
        expect(await titles(p, 'gamma'), isEmpty, reason: 'a deleted row is not found any more');
        expect(a, isNotNull);
      });
    }
  });

  group('search words', () {
    test('the last word is a prefix, the words before it must match whole words', () async {
      final p = DynamicProvider.spec('docs', spec());
      await db.open([p]);
      await p.save(p.row({'title': 'quick brown fox'}));
      expect(await titles(p, 'quick bro'), ['quick brown fox']);
      expect(await titles(p, 'qui brown'), isEmpty, reason: 'only the last word is a prefix');
      expect(await titles(p, 'brown quick'), ['quick brown fox'], reason: 'the order of words does not matter');
    });
  });
}
