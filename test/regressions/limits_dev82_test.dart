// The limits of dev.8.2 step 3: NULLS FIRST / LAST on SQLite before 3.30, SQLite without JSON functions, the 999
// parameters of old SQLite counted over a whole filter, and relation reads of any depth over cyclic data.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../helpers/query_counter.dart';
import '../helpers/relation_models.dart';
import '../helpers/schema_models.dart';

final class _Rows extends DynamicProvider {
  _Rows() : super('rows', () => [FluentDbColumn.integer('rank'), FluentDbColumn.text('name')]);
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late QueryCounter counter;

  Future<void> open(List<FluentProvider> providers, {String? sqlite}) async {
    counter = await QueryCounter.install();
    if (sqlite != null) fluentSqliteVersions[databaseFactory] = sqlite;
    db = FluentTestDb(name: 'limits');
    await db.open(providers);
  }

  tearDown(() async {
    await db.close();
    counter.uninstall();
  });

  group('NULLS FIRST / LAST before SQLite 3.30', () {
    late _Rows rows;

    Future<void> seed({String? sqlite}) async {
      rows = _Rows();
      await open([rows], sqlite: sqlite);
      await rows.saveAll([
        for (final (int id, int? rank, String? name) in [(1, 2, 'b'), (2, null, null), (3, 1, 'A'), (4, null, 'c'), (5, 3, null)]) rows.row({'id': id, 'rank': rank, 'name': name}),
      ]);
      counter.reset();
    }

    Future<List<int>> ids(String orderBy) async => [for (final DynamicModel r in await rows.find(orderBy: orderBy)) r.values['id']! as int];

    const Map<String, List<int>> orders = {
      'rank NULLS FIRST, id': [2, 4, 3, 1, 5],
      'rank NULLS LAST, id': [3, 1, 5, 2, 4],
      'rank ASC NULLS LAST, id': [3, 1, 5, 2, 4],
      'rank DESC NULLS FIRST, id': [2, 4, 5, 1, 3],
      'rank DESC NULLS LAST, id': [5, 1, 3, 2, 4],
      'name COLLATE NOCASE ASC NULLS LAST, id desc': [3, 1, 4, 5, 2],
      'lower(name) nulls last, id': [3, 1, 4, 2, 5],
    };

    test('every combination sorts like the native words, which are not sent', () async {
      await seed(sqlite: '3.28.0');
      for (final MapEntry<String, List<int>> o in orders.entries) {
        expect(await ids(o.key), o.value, reason: o.key);
      }
      expect(counter.statements.where((s) => s.toUpperCase().contains('NULLS')), isEmpty);
    });

    test('a current SQLite gets the words as written', () async {
      await seed();
      if (!fluentSqliteAtLeast(30)) return markTestSkipped('this SQLite has no NULLS FIRST / LAST');
      for (final MapEntry<String, List<int>> o in orders.entries) {
        expect(await ids(o.key), o.value, reason: o.key);
      }
      expect(counter.statements.where((s) => s.toUpperCase().contains('NULLS')), isNotEmpty);
    });

    test('findFirst, findLast, findMaps and aggregate', () async {
      await seed(sqlite: '3.28.0');
      expect((await rows.findFirst(orderBy: 'rank NULLS LAST, id'))!.values['id'], 3);
      expect((await rows.findLast(orderBy: 'rank NULLS LAST'))!.values['id'], 4);
      expect((await rows.findMaps(columns: ['id'], orderBy: 'rank DESC NULLS FIRST, id', limit: 2)).map((r) => r['id']), [2, 4]);
      final List<Map<String, dynamic>> grouped = await rows.aggregate(values: {'n': const FluentAggregate.count()}, groupBy: ['rank'], orderBy: 'rank NULLS LAST');
      expect(grouped.map((r) => r['rank']), [1, 2, 3, null]);
      expect(counter.statements.where((s) => s.toUpperCase().contains('NULLS')), isEmpty);
    });
  });

  group('JSON functions', () {
    test('a missing one is a typed error that names jsonPath', () async {
      final _Rows rows = _Rows();
      await open([rows]);
      // The test SQLite has JSON: a function it lacks stands for json_extract on Android.
      await expectLater(
        rows.find(where: const FluentFilter("json_missing(name, '\$.a') = 1")),
        throwsA(isA<FluentQueryException>().having((e) => e.message, 'message', contains('no JSON functions (json_missing)')).having((e) => e.hint, 'hint', contains('jsonPath'))),
      );
    });
  });

  group('999 parameters over a whole filter', () {
    late _Rows rows;

    Future<void> seed() async {
      rows = _Rows();
      await open([rows]);
      await rows.saveAll([for (int i = 1; i <= 30; i++) rows.row({'id': i, 'rank': i, 'name': 'n$i'})]);
      counter.reset();
    }

    List<Object> range(int from, int count) => [for (int i = from; i < from + count; i++) i];
    FluentFilter inRank(int from, [int count = 500]) => FluentFilter.inList('rank', range(from, count));

    Future<void> expectRows(FluentFilter where, List<Object> expected) async {
      expect((await rows.find(where: where, orderBy: 'id')).map((r) => r.values['id']), expected);
      expect(counter.maxArguments, lessThanOrEqualTo(999), reason: counter.widest);
      expect(await rows.count(where: where), expected.length);
    }

    test('nested groups', () async {
      await seed();
      await expectRows(inRank(1).or(inRank(1000)).and(inRank(10).or(inRank(2000))), range(10, 21));
      await expectRows(inRank(1, 300).or(inRank(1000, 300)).and(inRank(10, 300).or(inRank(2000, 300))), range(10, 21));
    });

    test('not of a group, and a group joined again', () async {
      await seed();
      final FluentFilter pair = inRank(1000).and(inRank(1000));
      await expectRows(FluentFilter.not(pair).and(FluentFilter.not(inRank(21, 600).or(inRank(3000, 300)))), range(1, 20));
    });

    test('two long key lists, and a key list with a value list', () async {
      await seed();
      await expectRows(FluentFilter.ids(range(1, 600)).and(FluentFilter.ids(range(5, 600))), range(5, 26));
      await expectRows(FluentFilter.ids(range(1, 600)).and(inRank(10, 600)), range(10, 21));
      await expectRows(FluentFilter.ids(range(1, 600)).or(FluentFilter.ids(const [])), range(1, 30));
    });

    test('a short filter binds its arguments as before', () async {
      await seed();
      await expectRows(inRank(1, 10).and(inRank(5, 10)), range(5, 6));
      expect(counter.statements.where((s) => s.contains('__fluent_list_')), isEmpty);
    });

    test('lists inside a related condition count', () async {
      await open(relationProviders());
      final ArticleProvider articles = FluentDbInternals.providersOf(db.name).whereType<ArticleProvider>().single;
      await articles.save(Article(id: 1, title: 't', comments: [Comment(id: 1, text: 'c', likes: 5)]));
      counter.reset();
      final FluentFilter liked = FluentFilter.related('comments', FluentFilter.inList('likes', range(1, 600)));
      final List<Article> found = await articles.find(where: FluentFilter.inList('id', range(1, 600)).and(liked), relations: FluentLoad.none);
      expect(found.map((a) => a.id), [1]);
      expect(counter.maxArguments, lessThanOrEqualTo(999), reason: counter.widest);
    });
  });

  group('any relation depth', () {
    late PersonProvider people;
    late CategoryProvider categories;

    Future<void> seed() async {
      await open(relationProviders());
      people = FluentDbInternals.providersOf(db.name).whereType<PersonProvider>().single;
      categories = FluentDbInternals.providersOf(db.name).whereType<CategoryProvider>().single;
    }

    Future<void> cycle() async {
      await people.save(Person(id: 1, name: 'a'));
      await people.save(Person(id: 2, name: 'b', manager: Person(id: 1, name: 'a')));
      await people.rawQuery('SELECT 1');
      await people.execute('UPDATE people SET manager_id = 2 WHERE id = 1');
    }

    int chain(Person? p) => p == null ? 0 : 1 + chain(p.manager);

    test('a cycle loads as before up to 8 levels and ends after them', () async {
      await seed();
      await cycle();
      expect(chain(await people.findById(1, maxDepth: 3)), 4);
      expect(chain(await people.findById(1, maxDepth: 8)), 9);
      final Person deep = (await people.findById(1, maxDepth: 1000000))!;
      expect(chain(deep), 9);
      Person last = deep;
      while (last.manager != null) {
        last = last.manager!;
      }
      expect(last.unloadedRelations, contains('manager'));
      for (final Person p in await people.find(maxDepth: 1000000)) {
        expect(chain(p), 9);
      }
    });

    test('a row that manages itself', () async {
      await seed();
      await people.save(Person(id: 1, name: 'a'));
      await people.execute('UPDATE people SET manager_id = 1');
      expect(chain(await people.findById(1, maxDepth: 500)), 9);
    });

    test('a deep tree without a cycle loads whole, also with every level among the roots', () async {
      await seed();
      for (int i = 1; i <= 30; i++) {
        await categories.save(Category(id: i, name: 'c$i'));
        if (i > 1) await categories.execute('UPDATE categories SET parent_id = ${i - 1} WHERE id = $i');
      }
      int depth(Category? c) => c == null ? 0 : 1 + depth(c.parent);
      for (final Category c in await categories.find(maxDepth: 100, orderBy: 'id')) {
        expect(depth(c), c.id, reason: 'category ${c.id}');
      }
    });

    test('a cycle through owned lists and a many-to-many ends too', () async {
      await seed();
      for (int i = 1; i <= 3; i++) {
        await categories.save(Category(id: i, name: 'c$i'));
      }
      await categories.execute('UPDATE categories SET parent_id = CASE id WHEN 1 THEN 3 ELSE id - 1 END');
      int down(Category c, int level) => (c.children ?? const []).fold(level, (deepest, child) {
        final int d = down(child, level + 1);
        return d > deepest ? d : deepest;
      });
      final Category root = (await categories.findById(1, maxDepth: 1000000))!;
      expect(down(root, 0), lessThanOrEqualTo(10));
      expect(down(root, 0), greaterThanOrEqualTo(8));

      final ArticleProvider articles = FluentDbInternals.providersOf(db.name).whereType<ArticleProvider>().single;
      await articles.save(Article(id: 1, title: 't', tags: [Tag(id: 1, label: 'x')]));
      final Article? article = await articles.findById(1, maxDepth: 1000000, relations: FluentLoad.all);
      expect(article!.tags!.single.label, 'x');
    });

    test('a watch of any depth over a cycle emits', () async {
      await seed();
      await cycle();
      final List<Person> first = await people.watch(maxDepth: 1 << 40, orderBy: 'id').first.timeout(const Duration(seconds: 10));
      expect(first.map((p) => chain(p)), [9, 9]);
    });
  });
}
