// A relation that changes how it is stored between two app versions: when the data cannot be moved, nothing is lost and
// the reason is reported (`relationChanged`) with the way out.
@Timeout(Duration(seconds: 30))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common/sqlite_api.dart';

import '_helpers.dart';

/// A model with a composite key (region, code).
class GK extends FluentStorable with FluentRelations {
  GK({this.region = '', this.code = 0, this.bs});

  String region;
  int code;
  List<GB>? bs;

  static List<FluentRelation> Function() declared = () => const [];

  @override
  List<FluentDbColumn> get primaryKeys => [FluentDbColumn.text('region'), FluentDbColumn.integer('code')];

  @override
  Map<String, dynamic> buildJson() => {'region': region, 'code': code};

  @override
  List<FluentRelation> get relations => declared();
}

class GKProvider extends FluentProvider<GK> {
  @override
  String get tableName => 'g_k';

  @override
  GK get modelSample => GK();

  @override
  GK fromJson(Map<String, dynamic> json) => GK(region: json['region'] as String, code: json['code'] as int, bs: (json['bs'] as List?)?.cast<GB>());
}

Future<void> _dropColumn(DatabaseExecutor db, String table, String column) async {
  for (final Map<String, Object?> r in await db.rawQuery("SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = ? AND sql LIKE ?", [table, '%"$column"%'])) {
    await db.execute('DROP INDEX "${r['name']}"');
  }
  await db.execute('ALTER TABLE "$table" DROP COLUMN "$column"');
}

List<FluentIssue> _changed(FluentTestDb db, String text) => [for (final FluentIssue i in db.issues) if (i.kind == FluentIssueKind.relationChanged && i.title.contains(text)) i];

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  tearDown(() async {
    resetG();
    GK.declared = () => const [];
    await db.close();
  });

  /// Version 1 [first] is written and filled by [fill]; [between] changes the file; then version 2 [second] starts.
  Future<(GAProvider, GBProvider, GCProvider)> twoVersions({
    required List<FluentRelation> Function() first,
    required List<FluentRelation> Function() second,
    Future<void> Function(GAProvider a, GBProvider b)? fill,
    Future<void> Function(GAProvider a)? between,
  }) async {
    GBase.declared[GA] = first;
    GAProvider a = GAProvider();
    GBProvider b = GBProvider();
    db = await openG([a, b, GCProvider()], persistent: true);
    if (fill != null) await fill(a, b);
    if (between != null) await between(a);
    GBase.declared[GA] = second;
    a = GAProvider();
    b = GBProvider();
    final GCProvider c = GCProvider();
    await db.restart([a, b, c]);
    return (a, b, c);
  }

  group('data that stays where it was', () {
    test('a reference that became an owned child, with its old column gone', () async {
      final (GAProvider a, _, _) = await twoVersions(
        first: () => [FluentRelation.one<GA, GB>('b', (GA x) => x.b)],
        second: () => [FluentRelation.oneOwned<GA, GB>('b', (GA x) => x.b)],
        fill: (GAProvider a, GBProvider b) async => a.save(GA(name: 'x')..b = GB(name: 'target')),
        between: (GAProvider a) => _dropColumn(a.db, 'g_a', 'b_id'),
      );
      final FluentIssue issue = _changed(db, 'the old column "g_a.b_id" is gone').single;
      expect(issue.fix, contains('migration step'));
      expect(await a.count(), 1, reason: 'the rows themselves stay');
    });

    test('an owned child that became a reference to another table', () async {
      await twoVersions(
        first: () => [FluentRelation.oneOwned<GA, GB>('x', (GA a) => a.b)],
        second: () => [FluentRelation.one<GA, GC>('x', (GA a) => a.c)],
        fill: (GAProvider a, GBProvider b) async => a.save(GA(name: 'x')..b = GB(name: 'child')),
      );
      expect(_changed(db, 'it was stored in "g_b"'), hasLength(1));
    });

    test('an owned child that became a reference, with its old column gone', () async {
      await twoVersions(
        first: () => [FluentRelation.oneOwned<GA, GB>('x', (GA a) => a.b)],
        second: () => [FluentRelation.one<GA, GB>('x', (GA a) => a.b)],
        fill: (GAProvider a, GBProvider b) async => a.save(GA(name: 'x')..b = GB(name: 'child')),
        between: (GAProvider a) async => _dropColumn(a.db, 'g_b', 'ga_id'),
      );
      expect(_changed(db, 'the old column "g_b.ga_id" is gone'), hasLength(1));
    });

    test('an owned list that became a reference while an owner holds several children', () async {
      final (_, GBProvider b, _) = await twoVersions(
        first: () => [FluentRelation.many<GA, GB>('x', (GA a) => a.bs)],
        second: () => [FluentRelation.one<GA, GB>('x', (GA a) => a.b)],
        fill: (GAProvider a, GBProvider b) async {
          await a.save(GA(name: 'owner')..bs = [GB(name: '1'), GB(name: '2')]);
          await a.save(GA(name: 'single')..bs = [GB(name: '3')]);
        },
      );
      final FluentIssue issue = _changed(db, 'own several GB rows, but a reference holds one').single;
      expect(issue.title, contains('1 GA row(s)'));
      expect(await b.count(), 3, reason: 'no child is deleted');
    });

    test('an owned list that became a many-to-many of another model', () async {
      await twoVersions(
        first: () => [FluentRelation.many<GA, GB>('x', (GA a) => a.bs)],
        second: () => [FluentRelation.manyToMany<GA, GC>('x', (GA a) => a.cs)],
        fill: (GAProvider a, GBProvider b) async => a.save(GA(name: 'owner')..bs = [GB(name: '1')]),
      );
      expect(_changed(db, 'it was stored in "g_b"'), hasLength(1));
    });

    test('an owned list that became a many-to-many, with its old column gone', () async {
      await twoVersions(
        first: () => [FluentRelation.many<GA, GB>('x', (GA a) => a.bs)],
        second: () => [FluentRelation.manyToMany<GA, GB>('x', (GA a) => a.bs)],
        fill: (GAProvider a, GBProvider b) async => a.save(GA(name: 'owner')..bs = [GB(name: '1')]),
        between: (GAProvider a) async => _dropColumn(a.db, 'g_b', 'ga_id'),
      );
      expect(_changed(db, 'the old column "g_b.ga_id" is gone'), hasLength(1));
    });

    test('a many-to-many that became an owned list, with its link table gone', () async {
      await twoVersions(
        first: () => [FluentRelation.manyToMany<GA, GB>('x', (GA a) => a.bs, linkTable: 'x_links')],
        second: () => [FluentRelation.many<GA, GB>('x', (GA a) => a.bs)],
        fill: (GAProvider a, GBProvider b) async => a.save(GA(name: 'owner')..bs = [GB(name: '1')]),
        between: (GAProvider a) => a.db.execute('DROP TABLE x_links'),
      );
      expect(_changed(db, 'the old link table "x_links" is gone'), hasLength(1));
    });

    test('a storage change between kinds nothing can move is reported with both storages', () async {
      await twoVersions(
        first: () => [FluentRelation.one<GA, GB>('x', (GA a) => a.b)],
        second: () => [FluentRelation.manyToMany<GA, GB>('x', (GA a) => a.bs)],
        fill: (GAProvider a, GBProvider b) async => a.save(GA(name: 'x')..b = GB(name: 'target')),
      );
      final FluentIssue issue = _changed(db, 'it was stored as "ref|').single;
      expect(issue.title, contains('is "link|'));
    });
  });

  group('composite keys', () {
    test('dev.8 C3: a list owned by a composite-key model that became a reference moves its keys', () async {
      GK.declared = () => [FluentRelation.many<GK, GB>('x', (GK k) => k.bs)];
      GKProvider k = GKProvider();
      db = await openG([k, GBProvider()], persistent: true);
      await k.save(GK(region: 'eu', code: 1)..bs = [GB(name: 'child')]);
      await k.save(GK(region: 'us', code: 1)); // same code, other region: no child
      GK.declared = () => [FluentRelation.one<GK, GB>('x', (GK k) => null)];
      k = GKProvider();
      final GBProvider b = GBProvider();
      await db.restart([k, b]);
      expect(_changed(db, 'several columns'), isEmpty);
      expect([for (final FluentIssue i in db.issues) if (i.kind == FluentIssueKind.relationDataMoved) i.subject], ['x']);
      final List<Map<String, Object?>> rows = await k.db.rawQuery('SELECT region, code, x_id FROM g_k ORDER BY region');
      expect(rows.map((r) => (r['region'], r['x_id'] != null)), [('eu', true), ('us', false)], reason: 'only the owner of the child gets the reference');
      expect(await b.count(), 1);
    });

    test('a composite reference that became an owned child copies the keys; a child with an owner already is left', () async {
      GK.declared = () => [FluentRelation.one<GK, GB>('x', (GK k) => null)];
      GKProvider k = GKProvider();
      final GBProvider b0 = GBProvider();
      db = await openG([k, b0], persistent: true);
      await b0.save(GB(name: 'one'));
      final int childId = (await b0.findAll()).single.id!;
      await k.db.insert('g_k', {'region': 'eu', 'code': 1, 'x_id': childId});
      await k.db.insert('g_k', {'region': 'eu', 'code': 2, 'x_id': null});
      GK.declared = () => [FluentRelation.oneOwned<GK, GB>('x', (GK k) => null)];
      k = GKProvider();
      final GBProvider b = GBProvider();
      await db.restart([k, b]);
      expect(_changed(db, 'several columns'), isEmpty);
      final Map<String, Object?> child = (await b.db.rawQuery('SELECT * FROM g_b')).single;
      expect(child.entries.where((e) => e.key.startsWith('gk_')).map((e) => e.value), containsAll(['eu', 1]), reason: 'both parts of the owner key are set');
    });

    test('an owned list of a composite-key model that became many-to-many copies the links, and back', () async {
      GK.declared = () => [FluentRelation.many<GK, GB>('x', (GK k) => k.bs)];
      GKProvider k = GKProvider();
      db = await openG([k, GBProvider()], persistent: true);
      await k.save(GK(region: 'eu', code: 1)..bs = [GB(name: 'a'), GB(name: 'b')]);
      await k.save(GK(region: 'us', code: 1)..bs = [GB(name: 'c')]);
      GK.declared = () => [FluentRelation.manyToMany<GK, GB>('x', (GK k) => k.bs, linkTable: 'x_links')];
      k = GKProvider();
      await db.restart([k, GBProvider()]);
      expect(_changed(db, 'several columns'), isEmpty);
      final List<Map<String, Object?>> links = await k.db.rawQuery('SELECT * FROM x_links');
      expect(links, hasLength(3));
      expect({for (final Map<String, Object?> l in links) l.values.whereType<String>().join()}, {'eu', 'us'}, reason: 'both parts of the owner key are in the link');

      GK.declared = () => [FluentRelation.many<GK, GB>('x', (GK k) => k.bs)];
      k = GKProvider();
      final GBProvider b = GBProvider();
      await db.restart([k, b]);
      final List<Map<String, Object?>> children = await b.db.rawQuery('SELECT name, gk_region, gk_code FROM g_b ORDER BY name');
      expect(children.map((c) => (c['name'], c['gk_region'], c['gk_code'])), [('a', 'eu', 1), ('b', 'eu', 1), ('c', 'us', 1)]);
    });

    test('a child shared by several composite owners stays where it was and is reported', () async {
      GK.declared = () => [FluentRelation.one<GK, GB>('x', (GK k) => null)];
      GKProvider k = GKProvider();
      final GBProvider b0 = GBProvider();
      db = await openG([k, b0], persistent: true);
      await b0.save(GB(name: 'shared'));
      final int childId = (await b0.findAll()).single.id!;
      await k.db.insert('g_k', {'region': 'eu', 'code': 1, 'x_id': childId});
      await k.db.insert('g_k', {'region': 'eu', 'code': 2, 'x_id': childId});
      GK.declared = () => [FluentRelation.oneOwned<GK, GB>('x', (GK k) => null)];
      k = GKProvider();
      await db.restart([k, GBProvider()]);
      expect(_changed(db, 'referenced by several GK rows'), hasLength(1));
    });
  });

  group('a many-to-many that became an owned list checks the old link table against the keys', () {
    /// The columns of the link table [table], with their declared types, in order.
    Future<List<(String, String)>> linkColumns(DatabaseExecutor db, String table) async => [
      for (final Map<String, Object?> c in await db.rawQuery('PRAGMA table_info("$table")')) (c['name']! as String, '${c['type']}'),
    ];

    test('one owner column too few for a composite owner key is reported, not skipped on a column-count coincidence', () async {
      // Two owner columns + one target column were stored; one owner column + one target column now add up to
      // ownerKey + targetKey - 1, the sum the old check let through without a report.
      GK.declared = () => [FluentRelation.manyToMany<GK, GB>('x', (GK k) => k.bs, linkTable: 'x_links')];
      GKProvider k = GKProvider();
      db = await openG([k, GBProvider()], persistent: true);
      await k.save(GK(region: 'eu', code: 1)..bs = [GB(name: 'a')]);
      final List<(String, String)> columns = await linkColumns(k.db, 'x_links');
      expect(columns, hasLength(3));
      await k.db.execute(r"UPDATE __fluent_schema SET snapshot = json_set(snapshot, '$.relations.x', ?) WHERE table_name = 'g_k'", ['link|x_links|${columns[0].$1}|${columns[2].$1}']);
      GK.declared = () => [FluentRelation.many<GK, GB>('x', (GK k) => k.bs)];
      k = GKProvider();
      final GBProvider b = GBProvider();
      await db.restart([k, b]);
      expect(_changed(db, 'has 1 owner and 1 target column(s) for keys of 2 and 1 column(s)'), hasLength(1));
      expect(db.issues.where((i) => i.kind == FluentIssueKind.relationDataMoved), isEmpty);
      final Map<String, Object?> child = (await b.db.rawQuery('SELECT gk_region, gk_code FROM g_b')).single;
      expect(child.values, everyElement(isNull), reason: 'nothing was moved');
      expect(await k.db.rawQuery('SELECT * FROM x_links'), hasLength(1), reason: 'the link table is kept');
    });

    test('an old link column whose type no longer matches the key it would fill is reported and nothing moves', () async {
      await twoVersions(
        first: () => [FluentRelation.manyToMany<GA, GB>('x', (GA a) => a.bs, linkTable: 'x_links')],
        second: () => [FluentRelation.many<GA, GB>('x', (GA a) => a.bs)],
        fill: (GAProvider a, GBProvider b) async => a.save(GA(name: 'owner')..bs = [GB(name: '1')]),
        between: (GAProvider a) async {
          // The same links, stored as TEXT (as a key that changed its type between versions leaves them).
          final List<(String, String)> columns = await linkColumns(a.db, 'x_links');
          expect(columns.map((c) => c.$2), everyElement('INTEGER'));
          final String names = columns.map((c) => '"${c.$1}"').join(', ');
          await a.db.execute('CREATE TABLE x_links_text (${columns.map((c) => '"${c.$1}" TEXT NOT NULL').join(', ')})');
          await a.db.execute("INSERT INTO x_links_text ($names) SELECT ${columns.map((c) => "'k' || \"${c.$1}\"").join(', ')} FROM x_links");
          await a.db.execute('DROP TABLE x_links');
          await a.db.execute('ALTER TABLE x_links_text RENAME TO x_links');
        },
      );
      expect(_changed(db, 'is TEXT, but the key "id" it is copied for is INTEGER'), hasLength(1));
      expect(db.issues.where((i) => i.kind == FluentIssueKind.relationDataMoved), isEmpty);
      final GBProvider b = FluentDb.provider<GBProvider>();
      expect((await b.db.rawQuery('SELECT ga_id FROM g_b')).single['ga_id'], isNull, reason: 'no reference that points nowhere');
    });

    test('an old link column of a matching affinity (INT vs INTEGER) still moves', () async {
      await twoVersions(
        first: () => [FluentRelation.manyToMany<GA, GB>('x', (GA a) => a.bs, linkTable: 'x_links')],
        second: () => [FluentRelation.many<GA, GB>('x', (GA a) => a.bs)],
        fill: (GAProvider a, GBProvider b) async => a.save(GA(name: 'owner')..bs = [GB(name: '1')]),
        between: (GAProvider a) async {
          final List<(String, String)> columns = await linkColumns(a.db, 'x_links');
          final String names = columns.map((c) => '"${c.$1}"').join(', ');
          await a.db.execute('CREATE TABLE x_links_int (${columns.map((c) => '"${c.$1}" INT NOT NULL').join(', ')})');
          await a.db.execute('INSERT INTO x_links_int ($names) SELECT $names FROM x_links');
          await a.db.execute('DROP TABLE x_links');
          await a.db.execute('ALTER TABLE x_links_int RENAME TO x_links');
        },
      );
      expect(db.issues.where((i) => i.kind == FluentIssueKind.relationChanged), isEmpty);
      final GBProvider b = FluentDb.provider<GBProvider>();
      expect((await b.db.rawQuery('SELECT ga_id FROM g_b')).single['ga_id'], isNotNull);
    });
  });
}
