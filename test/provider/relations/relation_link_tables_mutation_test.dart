// Link table sync guarantees found by mutation testing (round 2): creation and rebuilds are reported as changes,
// duplicates collapse without a loss, a stale temporary table never blocks a rebuild.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '_helpers.dart';

Future<int> _count(FluentProvider p, String table) async => (await p.db.rawQuery('SELECT COUNT(*) AS c FROM "$table"')).first['c']! as int;

Future<List<String>> _tables(FluentProvider p) async => [for (final r in await p.db.rawQuery("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name")) r['name']! as String];

String _linkChanges(FluentMigrationPlan plan) => [for (final c in plan.changes) if (c.kind == FluentSchemaChangeKind.linkTable) c.description].join(' | ');

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  tearDown(() async {
    resetG();
    await db.close();
  });

  List<FluentRelation> links() => [FluentRelation.manyToMany<GA, GB>('bs', (GA a) => a.bs, linkTable: 'ab_links', linkParentKey: 'p', linkChildKey: 'c')];

  // Another table change makes the next start run the full sync (the link tables are synchronized then).
  void forceSync(String extra) => GBase.columns[GA] = () => [FluentDbColumn.text(extra)];

  test('a new link table is reported as created; an unchanged one is left alone on the next full sync', () async {
    GBase.declared[GA] = links;
    db = FluentTestDb(persistent: true);
    expect(_linkChanges(await db.plan([GAProvider(), GBProvider()])), 'created link table of "g_a.bs"');
    final GAProvider a = GAProvider();
    await db.open([a, GBProvider()]);
    await a.db.insert('g_a', {'id': 1, 'name': 'x'});
    await a.db.insert('g_b', {'id': 1, 'name': 'y'});
    await a.db.insert('ab_links', {'p': 1, 'c': 1});

    forceSync('extra');
    final GAProvider again = GAProvider();
    expect(_linkChanges(await db.plan([again, GBProvider()])), isEmpty, reason: 'same shape: nothing to create or rebuild');
    await db.restart([again, GBProvider()]);
    expect(await _count(again, 'ab_links'), 1);
  });

  test('a link table of another shape is rebuilt, reported, and duplicate links collapse into one without a loss', () async {
    GBase.declared[GA] = links;
    final GAProvider a = GAProvider();
    db = await openG([a, GBProvider()], persistent: true);
    await a.db.insert('g_a', {'id': 1, 'name': 'x'});
    await a.db.insert('g_b', {'id': 1, 'name': 'one'});
    await a.db.insert('g_b', {'id': 2, 'name': 'two'});
    // The old shape: no key, an extra column, the same link twice.
    await a.db.execute('DROP TABLE ab_links');
    await a.db.execute('CREATE TABLE ab_links (p INTEGER, c INTEGER, note TEXT)');
    await a.db.execute("INSERT INTO ab_links (p, c, note) VALUES (1, 1, 'a'), (1, 1, 'b'), (1, 2, 'c')");
    // A stale temporary table of an interrupted earlier rebuild must not block this one.
    await a.db.execute('CREATE TABLE "__fluent_tmp_ab_links" (junk TEXT)');

    forceSync('extra');
    final GAProvider again = GAProvider();
    expect(_linkChanges(await db.plan([again, GBProvider()])), 'rebuilt link table of "g_a.bs" for its new shape');
    await db.restart([again, GBProvider()]);
    expect(await _count(again, 'ab_links'), 2, reason: '(1,1) twice is one link');
    expect(await _tables(again), isNot(contains('__fluent_old_ab_links')), reason: 'nothing was lost, so nothing is kept aside');
    expect(await _tables(again), isNot(contains('__fluent_tmp_ab_links')));
    expect(db.issues.where((i) => i.kind == FluentIssueKind.relationChanged), isEmpty);
    final cols = [for (final r in await again.db.rawQuery("PRAGMA table_info('ab_links')")) r['name']];
    expect(cols, ['p', 'c']);
  });
}
