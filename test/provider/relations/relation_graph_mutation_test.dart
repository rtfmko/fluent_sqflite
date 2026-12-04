// Relation graph guarantees found by mutation testing: the clean-up of dangling references without foreign keys
// (what is deleted, cleared or left alone), rows in quarantine tables, link rows, and the decisions of the graph.
@Timeout(Duration(seconds: 30))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '_helpers.dart';

FluentRelationLink _link(FluentProvider p, String name) => p.relationLinks.singleWhere((FluentRelationLink l) => l.name == name);

Future<List<Object?>> _names(FluentProvider p, String table) async => [for (final Map<String, Object?> r in await p.db.query(table, orderBy: 'id')) r['name']];

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  tearDown(() async {
    resetG();
    await db.close();
  });

  const FluentDbConfig noKeys = FluentDbConfig(enableForeignKeys: false);

  group('cleanupOrphans: delete, clear or leave alone', () {
    test('a RESTRICT owned list leaves dangling children alone and names the owner table; a RESTRICT reference names the target table', () async {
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
      expect(await _names(b, 'g_b'), ['orphan', 'dangling'], reason: 'RESTRICT never changes rows');
      final List<String> titles = [for (final FluentIssue i in issuesOf(db, FluentIssueKind.danglingReferences)) i.title];
      expect(titles, hasLength(2));
      expect(titles.where((t) => t.contains('reference g_a rows')), hasLength(1), reason: 'the owner table of an owned list');
      expect(titles.where((t) => t.contains('reference g_c rows')), hasLength(1), reason: 'the target table of a reference');
    });
  });

  group('cleanupOrphans: rows in a quarantine table', () {
    String quarantine(String table, [int rev = 2]) => '__fluent_rejected_${table}_r$rev';

    test('a reference to a row that only sits in the quarantine of its table is kept and reported; one to nothing is cleared', () async {
      GBase.declared[GA] = () => [FluentRelation.one<GA, GB>('b', (GA a) => a.b)];
      final GAProvider a = GAProvider();
      final GBProvider b = GBProvider();
      db = await openG([a, b], config: noKeys);
      await b.db.execute('CREATE TABLE "${quarantine('g_b')}" AS SELECT * FROM g_b WHERE 0');
      await b.db.insert(quarantine('g_b'), {'id': 7, 'name': 'rejected'});
      await a.db.insert('g_a', {'id': 1, 'name': 'to-quarantined', 'b_id': 7});
      await a.db.insert('g_a', {'id': 2, 'name': 'to-nothing', 'b_id': 8});
      await a.cleanupOrphans(a.db);
      final List<Map<String, Object?>> rows = await a.db.query('g_a', orderBy: 'id');
      expect(rows.map((r) => r['b_id']), [7, isNull], reason: 'the row that may come back keeps its reference');
      final List<FluentIssue> kept = issuesOf(db, FluentIssueKind.danglingReferences);
      expect(kept, hasLength(1));
      expect(kept.single.title, startsWith('1 row(s) of "g_a"'));
      expect(kept.single.title, contains(quarantine('g_b')));
    });

    test('the quarantine of another table (or one without the key columns) protects nothing', () async {
      GBase.declared[GA] = () => [FluentRelation.one<GA, GB>('b', (GA a) => a.b)];
      final GAProvider a = GAProvider();
      final GBProvider b = GBProvider();
      db = await openG([a, b], config: noKeys);
      await b.db.execute('CREATE TABLE "${quarantine('g_b2')}" AS SELECT * FROM g_b WHERE 0');
      await b.db.insert(quarantine('g_b2'), {'id': 7, 'name': 'other table'});
      await b.db.execute('CREATE TABLE "${quarantine('g_b', 3)}" (note TEXT)');
      await a.db.insert('g_a', {'id': 1, 'name': 'x', 'b_id': 7});
      await a.cleanupOrphans(a.db);
      expect((await a.db.query('g_a')).single['b_id'], isNull);
      expect(issuesOf(db, FluentIssueKind.danglingReferences), isEmpty);
    });

    test('nothing is reported when no reference points into a quarantine; with several quarantines of a table every one protects', () async {
      GBase.declared[GA] = () => [FluentRelation.one<GA, GB>('b', (GA a) => a.b)];
      final GAProvider a = GAProvider();
      final GBProvider b = GBProvider();
      db = await openG([a, b], config: noKeys);
      await b.db.execute('CREATE TABLE "${quarantine('g_b')}" AS SELECT * FROM g_b WHERE 0');
      await b.db.insert(quarantine('g_b'), {'id': 7, 'name': 'first quarantine'});
      await b.db.execute('CREATE TABLE "${quarantine('g_b', 3)}" AS SELECT * FROM g_b WHERE 0');
      await b.db.insert(quarantine('g_b', 3), {'id': 9, 'name': 'second quarantine'});
      await a.db.insert('g_a', {'id': 1, 'name': 'to-nothing', 'b_id': 8});
      await a.cleanupOrphans(a.db);
      expect((await a.db.query('g_a')).single['b_id'], isNull);
      expect(issuesOf(db, FluentIssueKind.danglingReferences), isEmpty, reason: 'no row was kept for a quarantine');

      await a.db.insert('g_a', {'id': 2, 'name': 'to-first', 'b_id': 7});
      await a.db.insert('g_a', {'id': 3, 'name': 'to-second', 'b_id': 9});
      await a.cleanupOrphans(a.db);
      expect((await a.db.query('g_a', where: 'id > 1', orderBy: 'id')).map((r) => r['b_id']), [7, 9]);
      expect(issuesOf(db, FluentIssueKind.danglingReferences).single.title, startsWith('2 row(s)'));
    });

    test('link rows to an owner or target in quarantine are kept, other dangling link rows are removed', () async {
      GBase.declared[GA] = () => [FluentRelation.manyToMany<GA, GC>('cs', (GA a) => a.cs, linkTable: 'ac_links')];
      final GAProvider a = GAProvider();
      final GCProvider c = GCProvider();
      db = await openG([a, c], config: noKeys);
      final FluentRelationLink link = _link(a, 'cs');
      final String ownerColumn = link.linkOwnerColumns.single;
      final String targetColumn = link.linkTargetColumns.single;
      await a.save(GA(id: 1, name: 'owner'));
      await c.save(GC(id: 1, name: 'target'));
      await a.db.execute('CREATE TABLE "${quarantine('g_a')}" AS SELECT * FROM g_a WHERE 0');
      await a.db.insert(quarantine('g_a'), {'id': 7, 'name': 'rejected owner'});
      await c.db.execute('CREATE TABLE "${quarantine('g_c')}" AS SELECT * FROM g_c WHERE 0');
      await c.db.insert(quarantine('g_c'), {'id': 9, 'name': 'rejected target'});
      await a.db.insert('ac_links', {ownerColumn: 1, targetColumn: 1});
      await a.db.insert('ac_links', {ownerColumn: 7, targetColumn: 1});
      await a.db.insert('ac_links', {ownerColumn: 1, targetColumn: 9});
      await a.db.insert('ac_links', {ownerColumn: 55, targetColumn: 1});
      await a.db.insert('ac_links', {ownerColumn: 1, targetColumn: 66});
      await a.db.execute('CREATE TABLE "${quarantine('g_a', 3)}" AS SELECT * FROM g_a WHERE 0');
      await a.db.insert(quarantine('g_a', 3), {'id': 8, 'name': 'rejected owner, second quarantine'});
      await a.db.insert('ac_links', {ownerColumn: 8, targetColumn: 1});
      await a.cleanupOrphans(a.db);
      final List<Map<String, Object?>> links = await a.db.query('ac_links', orderBy: '$ownerColumn, $targetColumn');
      expect([for (final r in links) (r[ownerColumn], r[targetColumn])], [(1, 1), (1, 9), (7, 1), (8, 1)]);
    });
  });

  group('cleanupOrphans: polymorphic references', () {
    test('rows of an owned list whose rule is setNull are cleared, not deleted', () async {
      GBase.declared[GA] = () => [FluentRelation.many<GA, GB>('bs', (GA a) => a.bs, via: 'owner', onDelete: FluentOnDelete.setNull)];
      GBase.declared[GB] = () => [FluentRelation.oneOf<GB>('owner', (GB b) => b.thing, types: [GA, GC], onDelete: FluentOnDelete.setNull)];
      final GBProvider b = GBProvider();
      db = await openG([GAProvider(), b, GCProvider()], config: noKeys);
      await b.db.insert('g_b', {'name': 'orphan', 'owner_type': 'g_a', 'owner_id': 99});
      await b.cleanupOrphans(b.db);
      final Map<String, Object?> row = (await b.db.query('g_b')).single;
      expect(row['name'], 'orphan', reason: 'setNull never deletes');
      expect(row['owner_type'], isNull);
      expect(row['owner_id'], isNull);
    });

    test('with pointingTo only the references to that model are checked', () async {
      GBase.declared[GA] = () => [FluentRelation.many<GA, GB>('bs', (GA a) => a.bs, via: 'owner')];
      GBase.declared[GB] = () => [FluentRelation.oneOf<GB>('owner', (GB b) => b.thing, types: [GA, GC])];
      final GAProvider a = GAProvider();
      final GBProvider b = GBProvider();
      final GCProvider c = GCProvider();
      db = await openG([a, b, c], config: noKeys);
      await b.db.insert('g_b', {'name': 'owned-orphan', 'owner_type': 'g_a', 'owner_id': 99});
      await b.db.insert('g_b', {'name': 'plain', 'owner_type': 'g_c', 'owner_id': 98});
      await b.cleanupOrphans(b.db, pointingTo: c);
      final List<Map<String, Object?>> rows = await b.db.query('g_b', orderBy: 'id');
      expect(rows.map((r) => r['name']), ['owned-orphan', 'plain'], reason: 'g_a rows were not deleted, so nothing about them is checked');
      expect(rows.map((r) => r['owner_type']), ['g_a', isNull]);
    });
  });

  group('relations that change how they are stored', () {
    Future<(GAProvider, GBProvider)> twoVersions({
      required List<FluentRelation> Function() first,
      required List<FluentRelation> Function() second,
      Future<void> Function(GAProvider a, GBProvider b)? fill,
      Future<void> Function(GAProvider a, GBProvider b)? between,
    }) async {
      GBase.declared[GA] = first;
      GAProvider a = GAProvider();
      GBProvider b = GBProvider();
      db = await openG([a, b, GCProvider()], persistent: true);
      if (fill != null) await fill(a, b);
      if (between != null) await between(a, b);
      GBase.declared[GA] = second;
      a = GAProvider();
      b = GBProvider();
      await db.restart([a, b, GCProvider()]);
      return (a, b);
    }

    List<String> moves() => [for (final FluentIssue i in db.issues) if (i.kind == FluentIssueKind.relationDataMoved) i.title];

    test('links that become an owned list are copied into the reference column; an existing, different reference is kept and reported', () async {
      final (GAProvider a, GBProvider b) = await twoVersions(
        first: () => [FluentRelation.manyToMany<GA, GB>('bs', (GA x) => x.bs, linkTable: 'ga_gb')],
        second: () => [FluentRelation.many<GA, GB>('bs', (GA x) => x.bs)],
        fill: (GAProvider a, GBProvider b) async {
          await a.save(GA(id: 1, name: 'one')..bs = [GB(id: 1, name: 'b1'), GB(id: 2, name: 'b2')]);
          await a.save(GA(id: 2, name: 'two')..bs = [GB(id: 3, name: 'b3')]);
        },
        between: (GAProvider a, GBProvider b) async {
          // The new reference column already exists with a value that disagrees with the link table for b3.
          await b.db.execute('ALTER TABLE g_b ADD COLUMN ga_id INTEGER');
          await b.db.execute('UPDATE g_b SET ga_id = 1 WHERE id = 3');
        },
      );
      final Map<Object?, Object?> owners = {for (final r in await b.db.query('g_b')) r['id']: r['ga_id']};
      expect(owners, {1: 1, 2: 1, 3: 1}, reason: 'NULL references are filled from the links, a different one is never overwritten');
      expect(moves().single, contains('2 link(s)'));
      final List<FluentIssue> conflicts = [for (final i in db.issues) if (i.kind == FluentIssueKind.relationChanged && i.title.contains('already point to another owner')) i];
      expect(conflicts, hasLength(1));
      expect(conflicts.single.title, contains('1 GB row(s)'));
      expect(await a.db.query('ga_gb'), hasLength(3), reason: 'the link table keeps every link');
    });

    test('links that become an owned list without a conflict report no conflict', () async {
      await twoVersions(
        first: () => [FluentRelation.manyToMany<GA, GB>('bs', (GA x) => x.bs, linkTable: 'ga_gb')],
        second: () => [FluentRelation.many<GA, GB>('bs', (GA x) => x.bs)],
        fill: (GAProvider a, GBProvider b) async => a.save(GA(id: 1, name: 'one')..bs = [GB(id: 1, name: 'b1')]),
      );
      expect([for (final i in db.issues) if (i.kind == FluentIssueKind.relationChanged) i], isEmpty);
      expect(moves().single, contains('1 link(s)'));
    });

    test('a reference that becomes an owned child copies the key; a child that already has an owner keeps it', () async {
      final (GAProvider a, GBProvider b) = await twoVersions(
        first: () => [FluentRelation.one<GA, GB>('b', (GA x) => x.b)],
        second: () => [FluentRelation.oneOwned<GA, GB>('b', (GA x) => x.b)],
        fill: (GAProvider a, GBProvider b) async {
          await a.save(GA(id: 1, name: 'one')..b = GB(id: 1, name: 'b1'));
          await a.save(GA(id: 2, name: 'two')..b = GB(id: 2, name: 'b2'));
        },
        between: (GAProvider a, GBProvider b) async {
          await b.db.execute('ALTER TABLE g_b ADD COLUMN ga_id INTEGER');
          await b.db.execute('UPDATE g_b SET ga_id = 1 WHERE id = 2');
        },
      );
      final Map<Object?, Object?> owners = {for (final r in await b.db.query('g_b')) r['id']: r['ga_id']};
      expect(owners, {1: 1, 2: 1}, reason: 'the child of "two" belonged to "one" already: it is not moved');
      expect(moves().single, contains('1 key(s)'));
      expect((await a.findById(1))?.b?.name, 'b1');
    });

    test('an owned child that becomes a reference copies the key; a reference that is already set is kept', () async {
      final (GAProvider a, _) = await twoVersions(
        first: () => [FluentRelation.oneOwned<GA, GB>('b', (GA x) => x.b)],
        second: () => [FluentRelation.one<GA, GB>('b', (GA x) => x.b)],
        fill: (GAProvider a, GBProvider b) async {
          await a.save(GA(id: 1, name: 'one')..b = GB(id: 1, name: 'b1'));
          await a.save(GA(id: 2, name: 'two')..b = GB(id: 2, name: 'b2'));
        },
        between: (GAProvider a, GBProvider b) async {
          await a.db.execute('ALTER TABLE g_a ADD COLUMN b_id INTEGER');
          await a.db.execute('UPDATE g_a SET b_id = 1 WHERE id = 2');
        },
      );
      final Map<Object?, Object?> refs = {for (final r in await a.db.query('g_a')) r['id']: r['b_id']};
      expect(refs, {1: 1, 2: 1});
      expect(moves().single, contains('1 key(s)'));
    });

    test('a link table no relation uses any more is reported once with its row count and kept; owned storages are not reported', () async {
      GBase.declared[GA] = () => [FluentRelation.manyToMany<GA, GB>('bs', (GA x) => x.bs, linkTable: 'ga_gb'), FluentRelation.many<GA, GC>('cs', (GA x) => x.cs)];
      GAProvider a = GAProvider();
      GBProvider b = GBProvider();
      db = await openG([a, b, GCProvider()], persistent: true);
      await a.save(GA(id: 1, name: 'one')..bs = [GB(id: 1, name: 'b1'), GB(id: 2, name: 'b2')]..cs = [GC(id: 1, name: 'c1')]);
      GBase.declared[GA] = () => const [];
      a = GAProvider();
      b = GBProvider();
      await db.restart([a, b, GCProvider()]);
      final List<FluentIssue> unused = [for (final i in db.issues) if (i.kind == FluentIssueKind.unusedLinkTable) i];
      expect(unused, hasLength(1));
      expect(unused.single.title, allOf(contains('"ga_gb"'), contains('2 link(s)')));
      expect(await a.db.query('ga_gb'), hasLength(2), reason: 'kept with its data');
    });
  });

  group('declarations the graph cannot use', () {
    test('a relation without its related model type is skipped with a hint that shows both generic types', () async {
      GBase.declared[GA] = () => [FluentRelation.many<GA, FluentStorable>('things', (GA a) => a.bs)];
      db = await openG([GAProvider(), GBProvider()]);
      final List<FluentIssue> issues = declarationIssues(db, 'unknown');
      expect(issues, hasLength(1));
      expect(issues.single.fix, contains('Pass both generic types'));
      expect(GAProvider().relationLinks, isEmpty);
    });

    test('a relation declared for another parent model is skipped; one declared for FluentStorable is accepted', () async {
      GBase.declared[GA] = () => [
        FluentRelation.many<GB, GC>('wrong', (GB b) => b.cs),
        FluentRelation.many<FluentStorable, GB>('right', (FluentStorable a) => (a as GA).bs),
      ];
      final GAProvider a = GAProvider();
      db = await openG([a, GBProvider(), GCProvider()]);
      expect(declarationIssues(db, 'declared for GB'), hasLength(1));
      expect(a.relationLinks.map((l) => l.name), ['right']);
    });

    test('disabled foreign keys with relations are reported once; with keys on, or without relations, nothing is', () async {
      GBase.declared[GA] = () => [FluentRelation.many<GA, GB>('bs', (GA a) => a.bs)];
      db = await openG([GAProvider(), GBProvider()], config: noKeys);
      expect(issuesOf(db, FluentIssueKind.foreignKeysOff), hasLength(1));
      await db.close();

      db = await openG([GAProvider(), GBProvider()]);
      expect(issuesOf(db, FluentIssueKind.foreignKeysOff), isEmpty);
      await db.close();

      resetG();
      db = await openG([GAProvider(), GBProvider()], config: noKeys);
      expect(issuesOf(db, FluentIssueKind.foreignKeysOff), isEmpty, reason: 'nothing is related, nothing to remove');
    });
  });

  group('foreign keys switched on', () {
    test('rows written while foreign keys were off and pointing nowhere are reported at the start that switches them on, once', () async {
      GBase.declared[GA] = () => [FluentRelation.many<GA, GB>('bs', (GA a) => a.bs)];
      GAProvider a = GAProvider();
      GBProvider b = GBProvider();
      db = await openG([a, b], persistent: true, config: noKeys);
      await a.save(GA(id: 1, name: 'one')..bs = [GB(id: 1, name: 'b1')]);
      await b.db.execute('UPDATE g_b SET ga_id = 77 WHERE id = 1');
      expect(issuesOf(db, FluentIssueKind.danglingReferences).where((i) => i.title.endsWith('do not exist.')), isEmpty, reason: 'keys off: nothing is checked');

      a = GAProvider();
      b = GBProvider();
      await db.restart([a, b]);
      final List<FluentIssue> found = issuesOf(db, FluentIssueKind.danglingReferences).where((i) => i.title.endsWith('reference rows that do not exist.')).toList();
      expect(found, hasLength(1));
      expect(found.single.title, startsWith('1 row(s)'));

      await db.restart([GAProvider(), GBProvider()]);
      expect(issuesOf(db, FluentIssueKind.danglingReferences).where((i) => i.title.endsWith('reference rows that do not exist.')), hasLength(1), reason: 'not again at the next start');
    });
  });
}
