// Relations that change how they are stored between starts (mutation round 2): only a move between known storages
// copies data; other changes keep it where it is and say so.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '_helpers.dart';

List<FluentIssue> _notMoved(FluentTestDb db) => [for (final i in db.issues) if (i.kind == FluentIssueKind.relationChanged && i.title.contains('changed how it is stored')) i];

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  tearDown(() async {
    resetG();
    await db.close();
  });

  test('an owned list that only changes its reference column moves nothing and says the data stayed', () async {
    GBase.declared[GA] = () => [FluentRelation.many<GA, GB>('bs', (GA a) => a.bs, foreignKey: 'a_id')];
    final GAProvider a = GAProvider();
    db = await openG([a, GBProvider()], persistent: true);
    await a.save(GA(name: 'owner')..bs = [GB(name: 'child')]);

    GBase.declared[GA] = () => [FluentRelation.many<GA, GB>('bs', (GA a) => a.bs, foreignKey: 'owner_ref')];
    final GAProvider again = GAProvider();
    await db.restart([again, GBProvider()]);
    expect(_notMoved(db), hasLength(1));
    expect(_notMoved(db).single.title, contains('"g_a.bs" changed how it is stored (it was stored as "owned|g_b|a_id" and is "owned|g_b|owner_ref" now)'));
    expect(issuesOf(db, FluentIssueKind.relationDataMoved), isEmpty, reason: 'an owned list stays an owned list: no key is copied');
    final rows = await again.db.query('g_b');
    expect(rows.single['owner_ref'], isNull, reason: 'the new column starts empty');
  });

  test('a many-to-many relation that keeps its link table is changed in place without a "stored differently" report; another link table is reported', () async {
    List<FluentRelation> links(String table, String parent, String child) => [FluentRelation.manyToMany<GA, GB>('bs', (GA a) => a.bs, linkTable: table, linkParentKey: parent, linkChildKey: child)];
    GBase.declared[GA] = () => links('ab_links', 'p1', 'c1');
    final GAProvider a = GAProvider();
    db = await openG([a, GBProvider()], persistent: true);
    await a.save(GA(name: 'x')..bs = [GB(name: 'one')]);

    GBase.declared[GA] = () => links('ab_links', 'p2', 'c2');
    await db.restart([GAProvider(), GBProvider()]);
    expect(_notMoved(db), isEmpty, reason: 'the same link table is brought to the new shape in place');

    GBase.declared[GA] = () => links('ab_links_v2', 'p2', 'c2');
    final GAProvider third = GAProvider();
    await db.restart([third, GBProvider()]);
    expect(_notMoved(db), hasLength(1));
    expect(_notMoved(db).single.title, contains('it was stored as "link|ab_links|p2|c2" and is "link|ab_links_v2|p2|c2" now'));
    expect(issuesOf(db, FluentIssueKind.unusedLinkTable).single.title, contains('"ab_links" of "g_a.bs" is no longer used by any relation; it is kept with its 0 link(s)'));
    expect(await third.db.query('ab_links'), isEmpty, reason: 'the old link table is kept (here empty: the earlier shape change left the links aside)');
  });
}
