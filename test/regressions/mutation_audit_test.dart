// Found by the mutation audit of the tests (2026-12): behaviour of the core that nothing noticed when it was broken.
// The sync engine's part is test/provider/sync/sync_engine_audit_test.dart.
@Timeout(Duration(seconds: 30))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/relation_models.dart';

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  final ArticleProvider articles = ArticleProvider();

  Future<void> open({FluentDbConfig config = const FluentDbConfig(), FluentConfig global = const FluentConfig()}) =>
      db.open([PersonProvider(), ProfileProvider(), CommentProvider(), TagProvider(), articles], config: config, fluentConfig: global);

  setUp(() => db = FluentTestDb(persistent: true));
  tearDown(() => db.close());

  test('a many-to-many list read for another owner only adds links: it never removes the owner\'s own', () async {
    await open();
    await articles.saveAll([
      Article(id: 1, title: 'one', tags: [Tag(id: 1, label: 'a'), Tag(id: 2, label: 'b')]),
      Article(id: 2, title: 'two', tags: [Tag(id: 3, label: 'c')]),
    ]);
    final List<Tag> tagsOfOne = (await articles.findById(1))!.tags!;
    await articles.save(Article(id: 2, title: 'two', tags: tagsOfOne));
    expect([for (final Tag t in (await articles.findById(2))!.tags!) t.label], ['a', 'b', 'c']);
    expect([for (final Tag t in (await articles.findById(1))!.tags!) t.label], ['a', 'b']);
    expect(db.warnings.where((i) => i.kind == FluentIssueKind.relationListKept), isEmpty, reason: 'adding is what such a list means');
  });

  test('saves made together tell the streams of the related tables too', () async {
    await open();
    final Set<String> changed = {};
    final StreamSubscription<FluentChangeEvent<dynamic>> sub = FluentEngine().changeStream.listen((e) => changed.add(e.table));
    await Future.wait([for (int i = 1; i <= 5; i++) articles.save(Article(id: i, title: 't$i', comments: [Comment(id: i, text: 'c')], tags: [Tag(id: i, label: 'l$i')]))]);
    await db.settle();
    await sub.cancel();
    expect(changed, containsAll(<String>['articles', 'comments', 'tags']));
  });

  test('resuming the queue ends its watchdog (a database and all databases)', () async {
    await open(global: const FluentConfig(pauseWatchdog: Duration(milliseconds: 150)));
    for (final String? name in [null, db.name]) {
      await FluentEngine().pauseQueue(dbName: name);
      FluentEngine().resumeQueue(dbName: name);
      // Paused again later: the first watchdog must not end this pause.
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await FluentEngine().pauseQueue(dbName: name);
      bool ran = false;
      final Future<void> read = articles.count().then((_) => ran = true);
      await Future<void>.delayed(const Duration(milliseconds: 90));
      expect(ran, isFalse, reason: 'the pause of ${name ?? 'all databases'} is 90 ms old');
      FluentEngine().resumeQueue(dbName: name);
      await read;
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    expect(db.issues.where((i) => i.kind == FluentIssueKind.queueResumed), isEmpty);
  });

  test('cacheSize and synchronous reach the connection', () async {
    await open(config: FluentDbConfig(cacheSize: SQLiteCacheSize.kiloBytes(1234)));
    expect((await articles.db.rawQuery('PRAGMA cache_size')).single.values.single, SQLiteCacheSize.kiloBytes(1234).rawValue);
    expect((await articles.db.rawQuery('PRAGMA synchronous')).single.values.single, 1, reason: 'NORMAL');
  });
}
