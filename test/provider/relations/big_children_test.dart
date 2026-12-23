// Related rows over Android's 2 MB CursorWindow: relation reads (owned lists, limited lists through ROW_NUMBER(),
// many-to-many through the link table) fall back to reading the rows by key with their big values in chunks, like
// `find` does (dev.8 audit). Desktop SQLite has no window: the tests make one (`FluentProviderInternals.cursorWindowBytes`).
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/relation_models.dart';

const int _window = 60 * 1024;
const int _chunk = 8 * 1024;

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late ArticleProvider articles;

  setUp(() async {
    FluentProviderInternals.cursorWindowBytes = _window;
    FluentProviderInternals.chunkBytes = _chunk;
    db = FluentTestDb(name: 'big_children_${DateTime.now().microsecondsSinceEpoch}');
    final List<FluentProvider> providers = relationProviders();
    await db.open(providers);
    articles = providers.whereType<ArticleProvider>().single;
  });

  tearDown(() async {
    FluentProviderInternals.cursorWindowBytes = null;
    FluentProviderInternals.chunkBytes = 512 * 1024;
    await db.close();
  });

  final String bigText = 'c' * 100000;
  final String bigLabel = 't' * 90000;

  Future<int> seed() async {
    await articles.save(
      Article(
        id: 1,
        title: 'A',
        comments: [Comment(text: bigText, likes: 3), Comment(text: 'small', likes: 1), Comment(text: 'none')],
        tags: [Tag(label: bigLabel), Tag(label: 'dart')],
      ),
    );
    return 1;
  }

  test('an owned list and a many-to-many list with a child over the window come whole', () async {
    final int id = await seed();
    final Article a = (await articles.findById(id))!;
    expect(a.comments!.map((c) => c.text), [bigText, 'small', 'none']);
    expect(a.tags!.map((t) => t.label), ['dart', bigLabel], reason: 'orderBy label of the link is kept');
  });

  test('a limited list (ROW_NUMBER per owner) with a child over the window comes whole', () async {
    final int id = await seed();
    final Article a = await articles.loadRelations((await articles.findById(id))!, names: ['topComments']);
    expect(a.topComments!.map((c) => c.text), [bigText, 'small'], reason: 'likes > 0, likes DESC, limit 2');
  });

  test('two owners linked to the same big child: each owner gets it', () async {
    final Tag shared = Tag(id: 10, label: bigLabel);
    await articles.save(Article(id: 1, title: 'A', tags: [shared]));
    await articles.save(Article(id: 2, title: 'B', tags: [shared, Tag(id: 11, label: 'x')]));
    final List<Article> both = await articles.findAll(orderBy: 'id');
    expect(both.map((x) => x.id), [1, 2]);
    expect(both[0].tags!.map((t) => t.label), [bigLabel]);
    expect(both[1].tags!.map((t) => t.label), [bigLabel, 'x']..sort());
  });

  test('children that fit need no fallback', () async {
    final int before = FluentProviderInternals.chunkedRows;
    await articles.save(Article(id: 1, title: 'A', comments: [Comment(text: 'a')], tags: [Tag(label: 'b')]));
    expect((await articles.findById(1))!.comments!.single.text, 'a');
    expect(FluentProviderInternals.chunkedRows - before, 0);
  });
}
