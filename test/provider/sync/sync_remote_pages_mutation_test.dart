// Mutation audit of watchRemote: how long a stored answer stays fresh and what a failed fetch clears (only the rows of its filter).
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

class Post extends FluentStorable {
  Post({this.id, required this.owner, required this.title});

  final int? id;
  final int owner;
  final String title;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'owner': owner, 'title': title};
}

class PostProvider extends FluentProvider<Post> with FluentSyncable<Post> {
  @override
  String get tableName => 'rp_posts';

  @override
  Post get modelSample => Post(owner: 0, title: '');

  @override
  Post fromJson(Map<String, dynamic> json) => Post(id: json['id'] as int?, owner: json['owner'] as int, title: json['title'] as String);
}


void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late PostProvider posts;
  final DateTime t0 = DateTime.utc(2026, 11, 21, 12);

  setUp(() async {
    db = FluentTestDb();
    db.clock.set(t0);
    posts = PostProvider();
    await db.open([posts]);
  });

  tearDown(() => db.close());

  Future<FluentRemoteEvent<Post>> once({
    Future<FluentRemoteResponse<Post>> Function(FluentRemoteRequest r)? fetchPage,
    FluentFilter? where,
    FluentRemoteStore store = FluentRemoteStore.merge,
    Duration? maxAge,
    Set<int> clearCacheOn = const {},
  }) => posts.watchRemote(fetchPage: fetchPage, where: where, store: store, maxAge: maxAge, clearCacheOn: clearCacheOn, keepWatching: false, source: FluentRemoteSource.cacheThenRemote).last;

  Future<List<int>> ids() async => [for (final Post p in await posts.find(orderBy: 'id')) p.id!];

  test('a stored answer is fresh for less than maxAge: exactly at maxAge the server is asked again', () async {
    int calls = 0;
    Future<FluentRemoteResponse<Post>> fetch(FluentRemoteRequest r) async {
      calls++;
      return FluentRemoteResponse([Post(id: 1, owner: 1, title: 'v$calls')]);
    }

    await once(fetchPage: fetch, maxAge: const Duration(minutes: 1));
    expect(calls, 1);
    db.clock.advance(const Duration(seconds: 59));
    final FluentRemoteEvent<Post> fresh = await once(fetchPage: fetch, maxAge: const Duration(minutes: 1));
    expect((calls, fresh.phase), (1, FluentRemotePhase.fresh), reason: 'still fresh: no fetch');
    db.clock.advance(const Duration(seconds: 1));
    final FluentRemoteEvent<Post> again = await once(fetchPage: fetch, maxAge: const Duration(minutes: 1));
    expect(calls, 2, reason: 'exactly maxAge old: fetched again');
    expect(again.items.single.title, 'v2');
  });

  group('clearCacheOn', () {
    test('a failed fetch with a listed status clears only the rows of its filter; another status clears nothing', () async {
      await posts.saveAll([Post(id: 1, owner: 1, title: 'a'), Post(id: 2, owner: 2, title: 'b')]);
      await posts.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (b) async => const FluentPushResult.accepted());
      final FluentRemoteEvent<Post> other = await once(where: FluentFilter.eq('owner', 1), clearCacheOn: {401}, fetchPage: (r) async => const FluentRemoteResponse<Post>.failed(500));
      expect(other.phase, FluentRemotePhase.failed);
      expect(await ids(), [1, 2]);
      final FluentRemoteEvent<Post> gone = await once(where: FluentFilter.eq('owner', 1), clearCacheOn: {401}, fetchPage: (r) async => const FluentRemoteResponse<Post>.failed(401));
      expect(gone.phase, FluentRemotePhase.failed);
      expect(await ids(), [2], reason: 'only the rows of the filter are cleared');
    });

    test('the same after a failure on a later page', () async {
      await posts.saveAll([Post(id: 1, owner: 1, title: 'a'), Post(id: 2, owner: 2, title: 'b')]);
      await posts.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (b) async => const FluentPushResult.accepted());
      await once(
        where: FluentFilter.eq('owner', 1),
        clearCacheOn: {403},
        fetchPage: (r) async => r.page == 0 ? FluentRemoteResponse([Post(id: 3, owner: 1, title: 'c')], hasMore: true, cursor: 'x') : const FluentRemoteResponse<Post>.failed(403),
      );
      expect(await ids(), [2], reason: 'rows of the filter cleared (also the page stored before), the others kept');
    });

  });


  group('pageKeysHeld (dev.8 A7): the keys of a mirror / replace watch are reported past the threshold', () {
    late int saved;
    setUp(() {
      saved = FluentProviderInternals.pageKeysWarnAt;
      FluentProviderInternals.pageKeysWarnAt = 5;
    });
    tearDown(() => FluentProviderInternals.pageKeysWarnAt = saved);

    Future<FluentRemoteResponse<Post>> pages(int pageCount, int perPage, FluentRemoteRequest r) async => FluentRemoteResponse(
      [for (int i = 0; i < perPage; i++) Post(id: r.page * perPage + i + 1, owner: 1, title: 't')],
      hasMore: r.page + 1 < pageCount,
      cursor: '${r.page + 1}',
    );

    int warned() => db.warnings.where((i) => i.kind == FluentIssueKind.pageKeysHeld).length;

    test('mirror past the threshold warns once, with a hint; every row is still stored', () async {
      await once(fetchPage: (r) => pages(4, 3, r), store: FluentRemoteStore.mirror);
      await db.settle();
      expect(warned(), 1, reason: '12 keys > 5, once for the whole watch, not per page');
      expect((await ids()).length, 12);
      expect(db.warnings.firstWhere((i) => i.kind == FluentIssueKind.pageKeysHeld).fix, contains('merge'));
    });

    test('exactly at the threshold is quiet, one more warns', () async {
      await once(fetchPage: (r) => pages(5, 1, r), store: FluentRemoteStore.replace);
      await db.settle();
      expect(warned(), 0, reason: '5 keys: not over');
      await once(fetchPage: (r) => pages(6, 1, r), store: FluentRemoteStore.replace);
      await db.settle();
      expect(warned(), 1);
    });

    test('merge and store none hold no keys: no warning; a single answer is no page list', () async {
      await once(fetchPage: (r) => pages(4, 3, r));
      await once(fetchPage: (r) => pages(4, 3, r), store: FluentRemoteStore.none);
      await once(fetchPage: (r) async => FluentRemoteResponse([for (int i = 1; i <= 9; i++) Post(id: i, owner: 1, title: 'x')]), store: FluentRemoteStore.mirror);
      await db.settle();
      expect(warned(), 0);
    });

    test('a second watch warns again (the count is per watch)', () async {
      await once(fetchPage: (r) => pages(4, 3, r), store: FluentRemoteStore.mirror);
      await once(fetchPage: (r) => pages(4, 3, r), store: FluentRemoteStore.mirror);
      await db.settle();
      expect(db.warnings.where((i) => i.kind == FluentIssueKind.pageKeysHeld), isNotEmpty);
    });
  });
}
