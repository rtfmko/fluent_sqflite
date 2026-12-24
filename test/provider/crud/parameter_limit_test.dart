// dev.8.2 audit LM1 / L4: SQLite before 3.32 (Android 11 and older) takes 999 parameters per statement. The 900 cap is
// per value list and per key chunk, not per statement. Meaningful on a phone with an old SQLite; the desktop takes 32766.
@Timeout(Duration(seconds: 60))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/query_counter.dart';
import '../../helpers/relation_models.dart';
import '../../helpers/schema_models.dart';

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late DynamicProvider p;
  final List<String> columns = [for (int i = 0; i < 120; i++) 'c$i'];

  setUp(() async {
    db = FluentTestDb(name: 'params_${DateTime.now().microsecondsSinceEpoch}', persistent: true);
    p = DynamicProvider('t', () => [FluentDbColumn.integer('a'), FluentDbColumn.integer('b'), for (final String c in columns) FluentDbColumn.text(c)]);
    await db.open([p]);
    await p.save(p.row({'a': 1, 'b': 1}));
  });

  tearDown(() => db.close());

  List<int> values(int n) => [for (int i = 1; i <= n; i++) i];

  test('a chain of one operator stays flat, and a joined pair of long lists moves into temporary tables', () {
    final FluentFilter a = FluentFilter.eq('a', 1);
    expect(a.and(a).and(a.and(a)).whereClause, '("a" = ?) AND ("a" = ?) AND ("a" = ?) AND ("a" = ?)');
    expect(a.or(a).and(a).whereClause, '(("a" = ?) OR ("a" = ?)) AND ("a" = ?)');
    final FluentFilter exactly = FluentFilter.inList('a', values(450)).and(FluentFilter.inList('b', values(450)));
    expect(exactly.whereArgs, hasLength(900));
    final FluentFilter over = FluentFilter.inList('a', values(600)).and(FluentFilter.notInList('b', values(301)));
    expect(over.whereArgs, hasLength(600), reason: 'the second list is a table of the task');
    final FluentFilter three = over.and(FluentFilter.inList('a', values(600)));
    expect(three.whereArgs.length, lessThanOrEqualTo(900));
  });

  test('a wide update of rows chosen by a long list writes exactly those rows', () async {
    await p.saveAll([for (int i = 2; i <= 1000; i++) p.row({'a': i, 'b': 1})]);
    final Map<String, Object?> wide = {for (final String c in columns) c: 'w'};
    expect(await p.updateWhere(FluentFilter.inList('a', values(900)), wide), 900);
    expect(await p.count(where: FluentFilter.eq('c0', 'w').and(FluentFilter.eq('c119', 'w'))), 900);
    expect(await p.updateWhere(FluentFilter.inList('a', [2000]), wide), 0);
  });

  test('two value lists of 600 in one filter', () async {
    final FluentFilter where = FluentFilter.inList('a', values(600)).and(FluentFilter.inList('b', values(600)));
    expect(await p.find(where: where), hasLength(1));
    expect(await p.count(where: where), 1);
  });

  test('one list of 900 plus 100 other parameters', () async {
    final FluentFilter where = FluentFilter.inList('a', values(900)).and(FluentFilter.inList('b', values(100)));
    expect(await p.find(where: where), hasLength(1));
  });

  // Not the parameter count: every `and` / `or` adds a level of parentheses, and SQLite before 3.46 has a fixed
  // parser stack.
  test('a filter chained with 100 and()', () async {
    FluentFilter where = FluentFilter.gte('b', 0);
    for (int i = 0; i < 100; i++) {
      where = where.and(FluentFilter.gte('a', 0));
    }
    expect(await p.find(where: where), hasLength(1));
  });

  // The library builds such a chain itself: one `LIKE` per updated column over `_fs_metadata`.
  test('updateById of 120 columns', () async {
    expect(await p.updateById(1, {for (final String c in columns) c: 'y'}), 1);
  });

  test('updating 120 columns of rows chosen by a list of 900', () async {
    await p.updateWhere(FluentFilter.inList('a', values(900)), {for (final String c in columns) c: 'x'});
    expect(await p.count(where: FluentFilter.eq('c119', 'x')), 1);
  });

  // Conditions on related models were left out of the count: 1200 parameters in one statement.
  group('related conditions', () {
    late QueryCounter counter;
    late FluentTestDb related;
    late ArticleProvider articles;

    setUp(() async {
      counter = await QueryCounter.install();
      related = FluentTestDb(name: 'params_related_${DateTime.now().microsecondsSinceEpoch}', persistent: true);
      final List<FluentProvider> all = relationProviders();
      await related.open(all);
      articles = all.whereType<ArticleProvider>().single;
      await articles.saveAll([Article(id: 1, title: 'a', author: Person(id: 1, name: 'Ann')), Article(id: 2, title: 'b', author: Person(id: 2, name: 'Bob')), Article(id: 3, title: 'c')]);
    });

    tearDown(() async {
      await related.close();
      counter.uninstall();
    });

    FluentFilter byAuthor(FluentFilter where) => FluentFilter.related<Person>('author', where);
    FluentFilter names(int n) => FluentFilter.inList('name', ['Ann', for (int i = 1; i < n; i++) 'n$i']);

    for (final (String name, FluentFilter Function() where, List<int> found) in <(String, FluentFilter Function(), List<int>)>[
      ('ids and related ids', () => FluentFilter.ids(values(600)).and(byAuthor(FluentFilter.ids([for (int i = 2; i <= 601; i++) i]))), [2]),
      ('one list in the relation, below the limit', () => byAuthor(names(600)), [1]),
      ('ids and a related list', () => FluentFilter.ids(values(600)).and(byAuthor(names(600))), [1]),
      ('ids at two levels', () => byAuthor(FluentFilter.ids(values(600)).and(FluentFilter.notRelated('manager', FluentFilter.ids([for (int i = 2; i <= 601; i++) i])))), [1, 2]),
      ('three of 400', () => FluentFilter.ids(values(400)).and(byAuthor(FluentFilter.ids(values(400)))).and(FluentFilter.notRelated<Person>('author', FluentFilter.ids([for (int i = 2; i <= 401; i++) i]))), [1]),
      ('a count condition', () => FluentFilter.ids(values(600)).and(FluentFilter.relatedCount<Person>('author', where: FluentFilter.ids(values(600)), min: 1)), [1, 2]),
    ]) {
      test('$name bind at most 999 parameters and find the right rows', () async {
        counter.reset();
        expect((await articles.find(where: where(), orderBy: 'id', relations: FluentLoad.none)).map((a) => a.id), found);
        expect(await articles.count(where: where()), found.length);
        expect(await articles.updateWhere(where(), {'title': 'x'}), found.length);
        for (final String sql in [...counter.statements, ...counter.batchStatements]) {
          expect('?'.allMatches(sql).length, lessThanOrEqualTo(999), reason: sql.length > 80 ? sql.substring(0, 80) : sql);
        }
        expect(await articles.rawQuery("SELECT name FROM sqlite_temp_master WHERE name LIKE '__fluent_list_%'"), isEmpty, reason: 'the tables go with their task');
      });
    }

    test('450 and 450 still bind their values: no temporary table below the limit', () async {
      counter.reset();
      await articles.find(where: FluentFilter.ids(values(450)).and(byAuthor(FluentFilter.ids(values(450)))), relations: FluentLoad.none);
      expect([...counter.statements, ...counter.batchStatements].where((s) => s.contains('__fluent_list_')), isEmpty);
    });
  });
}
