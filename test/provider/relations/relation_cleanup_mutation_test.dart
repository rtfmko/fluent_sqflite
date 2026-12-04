// Clean-up of dangling references without foreign keys (mutation round 2): RESTRICT leaves every value untouched,
// polymorphic references to a missing row follow the owner's rule.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '_helpers.dart';

FluentRelationLink _link(FluentProvider p, String name) => p.relationLinks.singleWhere((FluentRelationLink l) => l.name == name);

Future<Map<Object?, Map<String, Object?>>> _rows(FluentProvider p, String table) async => {for (final r in await p.db.query(table, orderBy: 'id')) r['name']: r};

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  tearDown(() async {
    resetG();
    await db.close();
  });

  const FluentDbConfig noKeys = FluentDbConfig(enableForeignKeys: false);

  test('RESTRICT references and owned lists keep their values: nothing is cleared, nothing is deleted', () async {
    GBase.declared[GA] = () => [FluentRelation.many<GA, GB>('bs', (GA a) => a.bs, onDelete: FluentOnDelete.restrict)];
    GBase.declared[GB] = () => [FluentRelation.one<GB, GC>('c', (GB b) => b.c, onDelete: FluentOnDelete.restrict)];
    final GAProvider a = GAProvider();
    final GBProvider b = GBProvider();
    db = await openG([a, b, GCProvider()], config: noKeys);
    final String owner = _link(a, 'bs').foreignKeys.single;
    final String reference = _link(b, 'c').foreignKeys.single;
    await b.db.insert('g_b', {'name': 'orphan', owner: 99, reference: null});
    await b.db.insert('g_b', {'name': 'dangling', owner: null, reference: 77});
    await b.cleanupOrphans(b.db);
    final rows = await _rows(b, 'g_b');
    expect(rows['orphan']![owner], 99, reason: 'the owner column of a RESTRICT list is not cleared');
    expect(rows['dangling']![reference], 77, reason: 'a RESTRICT reference is not cleared');
  });

  group('polymorphic references (oneOf)', () {
    Future<(GAProvider, GBProvider, String, String)> openPoly({FluentOnDelete? onDelete, bool bOwns = true}) async {
      GBase.declared[GA] = () => [FluentRelation.oneOf<GA>('thing', (GA x) => x.thing, types: [GB, GC], onDelete: onDelete)];
      if (bOwns) GBase.declared[GB] = () => [FluentRelation.many<GB, GA>('as', (GB x) => x.as, via: 'thing')];
      final GAProvider a = GAProvider();
      final GBProvider b = GBProvider();
      db = await openG([a, b, GCProvider()], config: noKeys);
      final FluentRelationLink thing = _link(a, 'thing');
      return (a, b, thing.typeColumn!, thing.columnsFor('g_b').single);
    }

    test('a RESTRICT polymorphic reference to a plain target leaves the row alone; a row the owner owns is deleted anyway', () async {
      final (GAProvider a, GBProvider b, String type, String key) = await openPoly(onDelete: FluentOnDelete.restrict);
      await a.db.insert('g_a', {'name': 'target-gone', type: 'g_c', key: 88});
      await a.db.insert('g_a', {'name': 'owner-gone', type: 'g_b', key: 99});
      await a.cleanupOrphans(a.db);
      final rows = await _rows(a, 'g_a');
      expect(rows.keys, ['target-gone'], reason: 'RESTRICT protects the row of a plain target, not the list its owner owns');
      expect(rows['target-gone']![type], 'g_c');
      expect(rows['target-gone']![key], 88);
      expect(issuesOf(db, FluentIssueKind.danglingReferences), hasLength(1));
      expect(b, isNotNull);
    });
  });
}
