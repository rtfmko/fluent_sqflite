// A save of many owners with owned lists must grow linearly. The stale-children check once copied the set of rows the
// save inserted for every owner (O(owners * inserted rows): 8 000 articles took 2.6 s, 32 000 would take minutes).
// A ratio between two sizes is asserted (never an absolute time): linear is ~4x for 4x the rows, quadratic ~16x.
@Timeout(Duration(seconds: 60))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/relation_models.dart';

void main() {
  setUpFluentTests();

  Future<int> timeSave(int n) async {
    final FluentTestDb db = FluentTestDb(name: 'rel_scaling_$n');
    final ArticleProvider articles = ArticleProvider();
    final CommentProvider comments = CommentProvider();
    await db.open([PersonProvider(), ProfileProvider(), comments, TagProvider(), articles]);
    final List<Article> items = [
      for (int i = 1; i <= n; i++)
        Article(id: i, title: 'a$i', comments: [for (int k = 1; k <= 3; k++) Comment(id: i * 10 + k, text: 'c')]),
    ];
    final Stopwatch sw = Stopwatch()..start();
    await articles.saveAll(items);
    final int ms = sw.elapsedMilliseconds;
    expect(await comments.count(), n * 3);
    await db.close();
    return ms;
  }

  test('saving n articles with 3 comments each grows linearly, not with n squared', () async {
    await timeSave(500); // warm up
    final int small = await timeSave(2000);
    final int large = await timeSave(8000);
    expect(large, lessThan(small * 10 + 50), reason: '2 000 articles: $small ms, 8 000: $large ms (linear ~4x, quadratic ~16x)');
  });

  test('children missing from an owner list are still removed when other owners insert rows', () async {
    final FluentTestDb db = FluentTestDb(name: 'rel_scaling_stale');
    final ArticleProvider articles = ArticleProvider();
    await db.open([PersonProvider(), ProfileProvider(), CommentProvider(), TagProvider(), articles]);
    await articles.saveAll([
      Article(id: 1, title: 'a', comments: [Comment(id: 11, text: 'x'), Comment(id: 12, text: 'y')]),
    ]);
    await articles.saveAll([
      Article(id: 1, title: 'a', comments: [Comment(id: 11, text: 'x')]),
      Article(id: 2, title: 'b', comments: [Comment(id: 21, text: 'z')]),
    ]);
    expect((await articles.findById(1))!.comments!.map((c) => c.id), [11]);
    expect((await articles.findById(2))!.comments!.map((c) => c.id), [21]);
    await db.close();
  });
}
