// Keyset pagination and the keyset seek in the index (dev.8: page_seek was merged in).
@Timeout(Duration(seconds: 30))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/query_counter.dart';
import '../../helpers/schema_models.dart';



void main() {
  setUpFluentTests();

  // Keyset pagination (findPage) and the hint for paged reads without orderBy.
  group('pagination', () {
    late FluentTestDb db;
    late DynamicProvider posts;

    setUp(() async {
      db = FluentTestDb(name: 'pages_${DateTime.now().microsecondsSinceEpoch}');
      posts = DynamicProvider('posts', () => [FluentDbColumn.integer('id'), FluentDbColumn.integer('score'), FluentDbColumn.text('title')]);
      await db.open([posts]);
      // Scores repeat and one is NULL, so the key has to break ties.
      await posts.saveAll([
        for (int i = 1; i <= 25; i++) posts.row({'id': i, 'score': i == 13 ? null : i % 4, 'title': 't$i'}),
      ]);
    });

    tearDown(() => db.close());

    Future<List<int>> walk({String? orderBy, bool descending = false, int limit = 7, void Function(int page)? between}) async {
      final List<int> ids = [];
      FluentCursor? after;
      int page = 0;
      do {
        final FluentPage<DynamicModel> p = await posts.findPage(orderBy: orderBy, descending: descending, limit: limit, after: after);
        ids.addAll([for (final DynamicModel m in p.items) m.values['id'] as int]);
        after = p.next;
        between?.call(page++);
      } while (after != null);
      return ids;
    }

    test('walking all pages returns every row exactly once, in order (ties and NULL included)', () async {
      expect(await walk(), [for (int i = 1; i <= 25; i++) i], reason: 'default order: the key');

      final List<Map<String, Object?>> expectedAsc = await posts.db.rawQuery('SELECT id FROM posts ORDER BY score ASC, id ASC');
      expect(await walk(orderBy: 'score'), [for (final r in expectedAsc) r['id']]);
      final List<Map<String, Object?>> expectedDesc = await posts.db.rawQuery('SELECT id FROM posts ORDER BY score DESC, id DESC');
      expect(await walk(orderBy: 'score', descending: true, limit: 4), [for (final r in expectedDesc) r['id']]);
    });

    test('rows inserted between pages neither repeat nor shift the next page', () async {
      final FluentPage<DynamicModel> first = await posts.findPage(limit: 10);
      await posts.save(posts.row({'id': 0, 'score': 1, 'title': 'new, before the cursor'}));
      final FluentPage<DynamicModel> second = await posts.findPage(limit: 10, after: first.next);
      expect([for (final m in second.items) m.values['id']], [for (int i = 11; i <= 20; i++) i]);
    });

    test('the cursor survives as text; a cursor of another order is refused with a hint', () async {
      final FluentPage<DynamicModel> first = await posts.findPage(orderBy: 'score', limit: 5);
      final FluentCursor restored = FluentCursor.decode(first.next!.encode());
      expect(restored, first.next);
      expect((await FluentDb.findPage<DynamicModel>(orderBy: 'score', limit: 5, after: restored)).items, hasLength(5));
      await expectLater(posts.findPage(orderBy: 'title', after: restored), throwsA(isA<FluentArgumentException>().having((e) => e.hint, 'hint', contains('same orderBy'))));
      await expectLater(posts.findPage(orderBy: 'nope'), throwsA(isA<FluentArgumentException>()));
    });

    test('cursor values that do not fit the columns fail with a typed error before any SQL (known bug 3)', () async {
      final FluentPage<DynamicModel> first = await posts.findPage(orderBy: 'score', limit: 5);
      final FluentCursor good = first.next!;
      Matcher refused(String part) => throwsA(isA<FluentArgumentException>().having((e) => e.message, 'message', contains(part)).having((e) => e.hint, 'hint', isNotNull));
      await expectLater(posts.findPage(orderBy: 'score', limit: 5, after: FluentCursor(orderBy: 'score', descending: false, value: 'high', key: good.key)), refused('stores numbers'));
      await expectLater(posts.findPage(orderBy: 'score', limit: 5, after: FluentCursor(orderBy: 'score', descending: false, value: const {'a': 1}, key: good.key)), refused('not a stored value'));
      await expectLater(posts.findPage(orderBy: 'score', limit: 5, after: const FluentCursor(orderBy: 'score', descending: false, value: 1, key: {'uuid': 'x'})), refused('"id"'));
      await expectLater(posts.findPage(orderBy: 'score', limit: 5, after: const FluentCursor(orderBy: 'score', descending: false, value: 1, key: {'id': 'seven'})), refused('"id"'));
      // Text that is a number still fits a numeric column (SQLite converts it); text columns take any text.
      expect((await posts.findPage(orderBy: 'score', limit: 5, after: FluentCursor(orderBy: 'score', descending: false, value: '${good.value}', key: good.key))).items, isNotEmpty);
      final FluentPage<DynamicModel> byTitle = await posts.findPage(orderBy: 'title', limit: 5);
      expect((await posts.findPage(orderBy: 'title', limit: 5, after: FluentCursor.decode(byTitle.next!.encode()))).items, hasLength(5));
    });

    test('paged reads without orderBy get a hint once per table', () async {
      FluentLog.configure(enabled: true, console: false);
      final List<FluentIssue> hints = [];
      final sub = FluentDb.onIssue(types: {FluentIssueType.hint}).listen(hints.add);
      await posts.find(limit: 5, offset: 5);
      await posts.find(limit: 5, offset: 10);
      await posts.findFirst();
      await Future<void>.delayed(Duration.zero);
      await sub.cancel();
      FluentDb.setupLogging(enabled: false);
      expect(hints.where((h) => h.key.startsWith('unordered:')), hasLength(1));
      expect(hints.single.code, contains('findPage'));
    });
  });

  // Keyset paging seeks to the cursor in the index of its column: every page costs the same, whatever its position.
  // Before, `c > v OR (c = v AND key > k)` alone made SQLite scan the index from the first row on every page, so walking
  // a big table was quadratic (stress: 1 000 000 rows, 25 ms per page at the end). Checked by the query plan.
  group('page_seek', () {
    late QueryCounter counter;
    late FluentTestDb db;
    late DynamicProvider rows;

    setUp(() async {
      counter = await QueryCounter.install();
      db = FluentTestDb(name: 'page_seek_${DateTime.now().microsecondsSinceEpoch}', persistent: true);
      rows = DynamicProvider.spec(
        'rows',
        TableSpec(columns: () => [FluentDbColumn.integer('id'), FluentDbColumn.integer('n'), FluentDbColumn.text('name')], indexes: const [FluentIndex(['n'])]),
      );
      await db.open([rows]);
      // Ties in n (5 rows per value) and some NULLs.
      await rows.saveAll([for (int i = 1; i <= 3000; i++) rows.row({'id': i, 'n': i % 50 == 0 ? null : i % 600, 'name': 'r$i'})]);
    });

    tearDown(() async {
      await db.close();
      counter.uninstall();
    });

    Future<List<int>> walk({required bool descending}) async {
      final List<int> ids = [];
      FluentCursor? after;
      do {
        final FluentPage<DynamicModel> page = await rows.findPage(orderBy: 'n', descending: descending, limit: 70, after: after);
        ids.addAll(page.items.map((m) => m['id'] as int));
        after = page.next;
      } while (after != null);
      return ids;
    }

    Future<String> planOfLastPage() async {
      final String sql = counter.statements.lastWhere((s) => s.contains('LIMIT 71') && s.contains('>=') || s.contains('<='));
      final String query = sql.substring(sql.indexOf(':') + 2);
      final List<Map<String, Object?>> plan = await rows.db.rawQuery('EXPLAIN QUERY PLAN $query', List.filled('?'.allMatches(query).length, 1));
      return plan.map((r) => r['detail']).join(' | ');
    }

    test('ascending: every row once, in (n, id) order, and the page query seeks in the index', () async {
      final List<int> ids = await walk(descending: false);
      final List<Map<String, Object?>> expected = await rows.db.rawQuery('SELECT "id" FROM "rows" ORDER BY "n" ASC, "id" ASC');
      expect(ids, [for (final r in expected) r['id']]);
      final String plan = await planOfLastPage();
      expect(plan, contains('SEARCH'), reason: plan);
      expect(plan, isNot(contains('SCAN')), reason: plan);
    });

    test('descending (NULLs last): every row once, in order', () async {
      final List<int> ids = await walk(descending: true);
      final List<Map<String, Object?>> expected = await rows.db.rawQuery('SELECT "id" FROM "rows" ORDER BY "n" DESC, "id" DESC');
      expect(ids, [for (final r in expected) r['id']]);
    });
  });
}
