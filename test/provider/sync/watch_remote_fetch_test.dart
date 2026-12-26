// What `watchRemote` does with everything that happens while the server is asked: local writes, syncs, other
// connections, clears, newer requests, cancels. The answer is about the time of the request and must not undo them.
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../helpers/query_counter.dart';

class Doc extends FluentStorable with FluentSoftDeletable {
  Doc({this.id, required this.name, this.region = 1});
  final int? id;
  final String name;
  final int region;
  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name, 'region': region};
}

/// A plain cache with soft delete.
class DocProvider extends FluentProvider<Doc> {
  @override
  String get tableName => 'docs';
  @override
  Doc get modelSample => Doc(name: '');
  @override
  Doc fromJson(Map<String, dynamic> j) => Doc(id: j['id'] as int?, name: j['name'] as String, region: j['region'] as int);
}

class Item extends FluentStorable {
  Item({this.id, this.uid, required this.name});
  final int? id;
  final String? uid;
  final String name;
  @override
  Map<String, dynamic> buildJson() => {'id': id, 'uid': uid, 'name': name};
  @override
  FluentTableConfig get tableConfig => const FluentTableConfig(serverKey: ['uid']);
}

/// Syncable, matched with the server by `uid`.
class ItemProvider extends FluentProvider<Item> with FluentSyncable<Item> {
  @override
  String get tableName => 'items';
  @override
  Item get modelSample => Item(uid: '', name: '');
  @override
  Item fromJson(Map<String, dynamic> j) => Item(id: j['id'] as int?, uid: j['uid'] as String?, name: j['name'] as String);
}

/// A composite key.
class Cell extends FluentStorable {
  Cell({required this.a, required this.b, required this.v});
  final int a;
  final String b;
  final String v;
  @override
  List<FluentDbColumn> get primaryKeys => [FluentDbColumn.integer('a'), FluentDbColumn.text('b')];
  @override
  Map<String, dynamic> buildJson() => {'a': a, 'b': b, 'v': v};
}

class CellProvider extends FluentProvider<Cell> {
  @override
  String get tableName => 'cells';
  @override
  Cell get modelSample => Cell(a: 0, b: '', v: '');
  @override
  Cell fromJson(Map<String, dynamic> j) => Cell(a: j['a'] as int, b: j['b'] as String, v: j['v'] as String);
}

class Post extends FluentStorable with FluentRelations {
  Post({this.id, required this.title, this.comments});
  final int? id;
  final String title;
  final List<Comment>? comments;
  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title};
  @override
  List<FluentRelation> get relations => [FluentRelation.many<Post, Comment>('comments', (p) => p.comments, foreignKey: 'post_id')];
}

class PostProvider extends FluentProvider<Post> {
  @override
  String get tableName => 'posts';
  @override
  Post get modelSample => Post(title: '');
  @override
  Post fromJson(Map<String, dynamic> j) => Post(id: j['id'] as int?, title: j['title'] as String, comments: (j['comments'] as List?)?.cast<Comment>());
}

class Comment extends FluentStorable {
  Comment({this.id, this.postId, required this.body});
  final int? id;
  final int? postId;
  final String body;
  @override
  Map<String, dynamic> buildJson() => {'id': id, 'post_id': postId, 'body': body};
}

class CommentProvider extends FluentProvider<Comment> {
  @override
  String get tableName => 'comments';
  @override
  Comment get modelSample => Comment(postId: 0, body: '');
  @override
  Comment fromJson(Map<String, dynamic> j) => Comment(id: j['id'] as int?, postId: j['post_id'] as int?, body: j['body'] as String);
}

void main() {
  setUpFluentTests();
  late QueryCounter counter;
  late FluentTestDb db;
  late DocProvider docs;
  late ItemProvider items;
  late CellProvider cells;
  late PostProvider posts;
  late CommentProvider comments;

  setUp(() async {
    counter = await QueryCounter.install();
    db = FluentTestDb(persistent: true);
    docs = DocProvider();
    items = ItemProvider();
    cells = CellProvider();
    posts = PostProvider();
    comments = CommentProvider();
    await db.open([docs, items, cells, posts, comments]);
  });
  tearDown(() async {
    await db.close();
    counter.uninstall();
  });

  FluentRemoteResponse<R> ok<R extends FluentStorable>(List<R> rows) => FluentRemoteResponse(rows);
  Future<List<String>> names() async => [for (final Doc d in await docs.find(orderBy: 'id')) d.name];
  Future<List<String>> itemNames() async => [for (final Item i in await items.find(orderBy: 'uid')) i.name];
  Future<List<String>> temp() async => [for (final Map<String, Object?> r in await docs.db.rawQuery("SELECT name FROM sqlite_temp_master WHERE name LIKE '%fetch%'")) r['name']! as String];
  Future<int> marks() async => (await docs.db.rawQuery("SELECT 1 FROM sqlite_master WHERE name = '__fluent_fetch_state'")).isEmpty ? 0 : (await docs.db.rawQuery('SELECT COUNT(*) AS n FROM __fluent_fetch_state')).single['n']! as int;

  /// Another connection to the same file (a worker, another isolate): the library's one sees none of its writes.
  Future<Database> elsewhere() async {
    final Database other = await databaseFactoryFfi.openDatabase(docs.db.path, options: OpenDatabaseOptions(singleInstance: false));
    addTearDown(other.close);
    return other;
  }

  /// Runs a load of [docs]; [during] runs while each request (by its number) is on its way.
  Future<List<FluentRemoteEvent<Doc>>> load(List<Doc> Function(int request) answer, {Future<void> Function(int request)? during, FluentRemoteStore store = FluentRemoteStore.merge, FluentFilter? where, Duration? maxAge}) {
    int request = 0;
    return docs
        .watchRemote(
          fetch: () async {
            final int number = ++request;
            final List<Doc> rows = answer(number);
            await during?.call(number);
            return ok(rows);
          },
          store: store,
          where: where,
          maxAge: maxAge,
          keepWatching: false,
        )
        .toList();
  }

  group('local changes during the request (H1)', () {
    setUp(() => docs.saveAll([Doc(id: 1, name: 'a'), Doc(id: 2, name: 'b'), Doc(id: 3, name: 'c')]));
    List<Doc> server(int _) => [Doc(id: 1, name: 'A'), Doc(id: 2, name: 'B'), Doc(id: 4, name: 'D')];

    final Map<String, (Future<void> Function(), List<String> merged, List<String> full)> cases = {
      'nothing': (() async {}, ['A', 'B', 'c', 'D'], ['A', 'B', 'D']),
      'an edit': (() => docs.updateById(1, {'name': 'mine'}), ['mine', 'B', 'c', 'D'], ['mine', 'B', 'D']),
      'a delete': (() => docs.deleteById(2), ['A', 'c', 'D'], ['A', 'D']),
      'a permanent delete': (() => docs.trash.deleteForeverById(2), ['A', 'c', 'D'], ['A', 'D']),
      'an edit of a row the server lacks': (() => docs.updateById(3, {'name': 'mine'}), ['A', 'B', 'mine', 'D'], ['A', 'B', 'mine', 'D']),
      'a new row': (() => docs.save(Doc(id: 5, name: 'new')), ['A', 'B', 'c', 'D', 'new'], ['A', 'B', 'D', 'new']),
      'a new row the server also has': (() => docs.save(Doc(id: 4, name: 'mine')), ['A', 'B', 'c', 'mine'], ['A', 'B', 'mine']),
      'raw SQL': (() => docs.db.execute("UPDATE docs SET name = 'raw' WHERE id = 1"), ['raw', 'B', 'c', 'D'], ['raw', 'B', 'D']),
      'every row': (() => docs.db.execute("UPDATE docs SET name = name || '!'"), ['a!', 'b!', 'c!', 'D'], ['a!', 'b!', 'c!', 'D']),
      'a rolled back write': (
        () => FluentDb.transaction(() async {
          await docs.updateById(1, {'name': 'gone'});
          throw StateError('back');
        }).then<void>((_) {}, onError: (Object _) {}),
        ['A', 'B', 'c', 'D'],
        ['A', 'B', 'D'],
      ),
    };
    for (final MapEntry<String, (Future<void> Function(), List<String>, List<String>)> c in cases.entries) {
      for (final FluentRemoteStore store in [FluentRemoteStore.merge, FluentRemoteStore.mirror, FluentRemoteStore.replace]) {
        test('${c.key}, ${store.name}: only that row stays, the rest is stored, one request', () async {
          int requests = 0;
          final List<FluentRemoteEvent<Doc>> events = await load(server, store: store, during: (n) async {
            requests = n;
            await c.value.$1();
          });
          expect(await names(), store == FluentRemoteStore.merge ? c.value.$2 : c.value.$3);
          expect(events.last.phase, FluentRemotePhase.fresh);
          expect(requests, 1);
          await db.settle();
          expect(await temp(), isEmpty);
        });
      }
    }

    test('an empty answer: mirror removes everything but the row created meanwhile', () async {
      await load((_) => [], store: FluentRemoteStore.mirror, during: (_) async => docs.save(Doc(id: 9, name: 'new')));
      expect(await names(), ['new']);
    });

    test('replace of a part: rows outside the condition are not touched, the changed one inside stays', () async {
      await docs.saveAll([Doc(id: 7, name: 'other', region: 2)]);
      await load((_) => [Doc(id: 1, name: 'A')], store: FluentRemoteStore.replace, where: FluentFilter.eq('region', 1), during: (_) async => docs.updateById(3, {'name': 'mine'}));
      expect(await names(), ['A', 'mine', 'other']);
    });

    test('a retry asks again: what changed before it is in its answer', () async {
      int request = 0;
      await docs
          .watchRemote(
            fetch: () async {
              if (++request == 1) {
                await docs.updateById(1, {'name': 'sent'});
                throw TimeoutException('net');
              }
              return ok([Doc(id: 1, name: 'sent, seen by the server')]);
            },
            retries: 1,
            retryDelay: const Duration(milliseconds: 1),
            keepWatching: false,
          )
          .drain<void>();
      expect((await names()).first, 'sent, seen by the server');
    });

    test('a composite key: only the changed row stays', () async {
      await cells.saveAll([Cell(a: 1, b: 'x', v: '1'), Cell(a: 1, b: 'y', v: '2'), Cell(a: 2, b: 'x', v: '3')]);
      await cells
          .watchRemote(
            fetch: () async {
              await cells.save(Cell(a: 1, b: 'y', v: 'mine'));
              return ok([Cell(a: 1, b: 'x', v: 'S'), Cell(a: 1, b: 'y', v: 'S')]);
            },
            store: FluentRemoteStore.mirror,
            keepWatching: false,
          )
          .drain<void>();
      expect([for (final Cell c in await cells.find(orderBy: 'a')) '${c.a}${c.b}${c.v}']..sort(), ['1xS', '1ymine']);
    });
  });

  group('the sync runs during the request (H1, M1)', () {
    Future<void> push() => items.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (_) async => const FluentPushResult.accepted());
    Future<void> pull(List<Item> rows, {List<Object> deleted = const []}) =>
        items.syncWithServer(strategy: FluentSyncStrategy.pull, onPull: (_) async => FluentPullResult(items: rows, deletedKeys: deleted, serverTime: DateTime(2026)));
    Future<void> fetchItems(List<Item> answer, Future<void> Function() during, {FluentRemoteStore store = FluentRemoteStore.merge}) => items
        .watchRemote(
          fetch: () async {
            await during();
            return ok(answer);
          },
          store: store,
          keepWatching: false,
        )
        .drain<void>();

    for (final FluentRemoteStore store in [FluentRemoteStore.merge, FluentRemoteStore.mirror, FluentRemoteStore.replace]) {
      test('${store.name}: an edit made before and sent meanwhile stays', () async {
        await pull([Item(uid: 'u1', name: 'v1')]);
        await items.updateWhere(FluentFilter.eq('uid', 'u1'), {'name': 'mine'});
        await fetchItems([Item(uid: 'u1', name: 'v1')], push, store: store);
        expect(await itemNames(), ['mine']);
        expect(await items.pendingChanges(), 0);
      });

      test('${store.name}: a row deleted before and reported meanwhile does not come back', () async {
        await pull([Item(uid: 'u1', name: 'v1'), Item(uid: 'u2', name: 'v2')]);
        await items.deleteWhere(FluentFilter.eq('uid', 'u1'));
        await fetchItems([Item(uid: 'u1', name: 'v1'), Item(uid: 'u2', name: 'v2')], push, store: store);
        expect(await itemNames(), ['v2']);
      });

      test('${store.name}: a row created and sent meanwhile stays', () async {
        await fetchItems([], () async {
          await items.save(Item(uid: 'u5', name: 'created'));
          await push();
        }, store: store);
        expect(await itemNames(), ['created']);
      });
    }

    test('a deletion pulled meanwhile of a row that is not here: the older answer does not bring it', () async {
      await fetchItems([Item(uid: 'gone', name: 'old'), Item(uid: 'u2', name: 'v2')], () => pull([], deleted: ['gone']));
      expect(await itemNames(), ['v2']);
    });

    test('an edit not sent yet stays too, and stays pending', () async {
      await pull([Item(uid: 'u1', name: 'v1')]);
      await fetchItems([Item(uid: 'u1', name: 'v2')], () => items.updateWhere(FluentFilter.eq('uid', 'u1'), {'name': 'mine'}), store: FluentRemoteStore.mirror);
      expect(await itemNames(), ['mine']);
      expect(await items.pendingChanges(), 1);
    });
  });

  group('two requests at once (M1)', () {
    for (final FluentRemoteStore store in [FluentRemoteStore.merge, FluentRemoteStore.mirror, FluentRemoteStore.replace]) {
      for (final bool olderFirst in [true, false]) {
        test('${store.name}: the later request wins, ${olderFirst ? 'also when it answers last' : 'also when it answers first'}', () async {
          final Completer<FluentRemoteResponse<Doc>> older = Completer(), newer = Completer();
          final Future<FluentRemoteEvent<Doc>> a = docs.watchRemote(fetch: () => older.future, store: store, keepWatching: false).last;
          await db.settle();
          final Future<FluentRemoteEvent<Doc>> b = docs.watchRemote(fetch: () => newer.future, store: store, keepWatching: false).last;
          await db.settle();
          Future<void> answerOlder() async {
            older.complete(ok([Doc(id: 1, name: 'old')]));
            await a;
          }

          Future<void> answerNewer() async {
            newer.complete(ok([Doc(id: 1, name: 'new'), Doc(id: 2, name: 'added')]));
            await b;
          }

          await (olderFirst ? answerOlder() : answerNewer());
          await (olderFirst ? answerNewer() : answerOlder());
          expect(await names(), ['new', 'added']);
          expect((await a).phase, FluentRemotePhase.fresh);
        });
      }
    }

    test('an older answer does not bring back what a newer full answer lacks', () async {
      final Completer<FluentRemoteResponse<Doc>> older = Completer();
      final Future<void> a = docs.watchRemote(fetch: () => older.future, keepWatching: false).drain<void>();
      await db.settle();
      await load((_) => [Doc(id: 1, name: 'only')], store: FluentRemoteStore.mirror);
      older.complete(ok([Doc(id: 1, name: 'old'), Doc(id: 2, name: 'deleted on the server')]));
      await a;
      expect(await names(), ['only']);
    });

    test('a local edit still wins over both', () async {
      final Completer<FluentRemoteResponse<Doc>> older = Completer(), newer = Completer();
      final Future<void> a = docs.watchRemote(fetch: () => older.future, keepWatching: false).drain<void>();
      final Future<void> b = docs.watchRemote(fetch: () => newer.future, keepWatching: false).drain<void>();
      await db.settle();
      await docs.save(Doc(id: 1, name: 'mine'));
      older.complete(ok([Doc(id: 1, name: 'x')]));
      await a;
      newer.complete(ok([Doc(id: 1, name: 'y')]));
      await b;
      expect(await names(), ['mine']);
    });
  });

  group('what changed is not known: ask again', () {
    setUp(() => docs.saveAll([Doc(id: 1, name: 'a'), Doc(id: 2, name: 'b'), Doc(id: 3, name: 'c')]));

    for (final FluentRemoteStore store in [FluentRemoteStore.merge, FluentRemoteStore.mirror, FluentRemoteStore.replace]) {
      test('${store.name}: another connection wrote: the answer is dropped, the second one stored', () async {
        final Database other = await elsewhere();
        int requests = 0;
        await load((n) => [Doc(id: 1, name: 'answer $n')], store: store, during: (n) async {
          requests = n;
          if (n == 1) await other.execute("UPDATE docs SET name = 'theirs' WHERE id = 1");
        });
        expect(requests, 2);
        expect((await names()).first, 'answer 2');
      });

      test('${store.name}: a connection that writes during every request costs one more request, its rows stay', () async {
        final Database other = await elsewhere();
        int requests = 0;
        final List<FluentRemoteEvent<Doc>> events = await load((_) => [Doc(id: 1, name: 'A'), Doc(id: 2, name: 'B')], store: store, during: (n) async {
          requests = n;
          await other.execute("UPDATE docs SET name = 'theirs $n' WHERE id = 1");
          await other.execute("INSERT INTO docs (id, name, region) VALUES (${100 + n}, 'row $n', 1)");
        });
        expect(requests, 2);
        expect(events.last.phase, FluentRemotePhase.fresh);
        final List<String> now = await names();
        expect(now, containsAll(['theirs 2', 'B', 'row 2']));
        expect(now, isNot(contains('A')));
        expect(now.contains('c'), store == FluentRemoteStore.merge);
      });
    }

    test('the second request fails: the failure is shown, nothing old is stored, the cache stays', () async {
      final Database other = await elsewhere();
      int requests = 0;
      final FluentRemoteEvent<Doc> last = await docs
          .watchRemote(
            fetch: () async {
              if (++requests == 2) throw TimeoutException('no network');
              await other.execute("UPDATE docs SET name = 'theirs' WHERE id = 1");
              return ok([Doc(id: 1, name: 'old answer')]);
            },
            maxAge: const Duration(hours: 1),
            keepWatching: false,
          )
          .last;
      expect(last.phase, FluentRemotePhase.failed);
      expect((last.error! as FluentSyncException).code, FluentErrorCode.apiError);
      expect([for (final Doc d in last.items) d.name], ['theirs', 'b', 'c']);
      expect(await marks(), 0, reason: 'not marked as fresh');
    });

    test('the triggers are gone (the table was rebuilt): asked again', () async {
      int requests = 0;
      await load((n) => [Doc(id: 1, name: 'answer $n')], during: (n) async {
        requests = n;
        if (n > 1) return;
        for (final Map<String, Object?> t in await docs.db.rawQuery("SELECT name FROM sqlite_temp_master WHERE type = 'trigger'")) {
          await docs.db.execute('DROP TRIGGER temp."${t['name']}"');
        }
        await docs.db.execute("UPDATE docs SET name = 'unseen' WHERE id = 1");
      });
      expect(requests, 2);
      expect((await names()).first, 'answer 2');
    });
  });

  group('answers with related models', () {
    setUp(() => posts.save(Post(id: 1, title: 'p', comments: [Comment(id: 1, body: 'c1')])));
    Future<List<String>> bodies() async => [for (final Comment c in await comments.find(orderBy: 'id')) c.body];

    Future<(FluentRemoteEvent<Post>, int)> run(Future<void> Function(int n) during, {List<Comment>? Function()? answer}) async {
      int requests = 0;
      final FluentRemoteEvent<Post> last = await posts
          .watchRemote(
            fetch: () async {
              await during(++requests);
              return ok([Post(id: 1, title: 'P$requests', comments: answer == null ? [Comment(id: 1, body: 'C$requests')] : answer())]);
            },
            maxAge: const Duration(hours: 1),
            keepWatching: false,
          )
          .last;
      return (last, requests);
    }

    test('a related row changed once: the answer is asked for again', () async {
      final (FluentRemoteEvent<Post> last, int requests) = await run((n) async => n == 1 ? comments.updateById(1, {'body': 'mine'}) : null);
      expect((last.phase, requests), (FluentRemotePhase.fresh, 2));
      expect(await bodies(), ['C2']);
    });

    test('a related table that changes during every request: three requests, then failed; cache and age stay', () async {
      final (FluentRemoteEvent<Post> last, int requests) = await run((n) => comments.save(Comment(id: 10 + n, postId: 1, body: 'mine $n')));
      expect(requests, 3);
      expect(last.phase, FluentRemotePhase.failed);
      expect((last.error! as FluentSyncException).code, FluentErrorCode.syncFailed);
      expect(last.items.single.title, 'p');
      expect(await bodies(), ['c1', 'mine 1', 'mine 2', 'mine 3']);
      expect(await marks(), 0);
      await db.settle();
      expect(await temp(), isEmpty);
    });

    test('an answer without the relation is not asked for again', () async {
      final (FluentRemoteEvent<Post> last, int requests) = await run((n) => comments.save(Comment(id: 10, postId: 1, body: 'mine')), answer: () => null);
      expect((last.phase, requests), (FluentRemotePhase.fresh, 1));
      expect(await bodies(), ['c1', 'mine']);
    });

    test('another connection writes elsewhere all the time: the second answer is stored', () async {
      final Database other = await elsewhere();
      final (FluentRemoteEvent<Post> last, int requests) = await run((n) => other.execute("INSERT INTO docs (id, name, region) VALUES ($n, 'x', 1)"));
      expect((last.phase, requests), (FluentRemotePhase.fresh, 2));
      expect(await bodies(), ['C2']);
    });

    test('another connection writes the related table during every request: failed after three', () async {
      final Database other = await elsewhere();
      final (FluentRemoteEvent<Post> last, int requests) = await run((n) => other.execute("UPDATE comments SET body = 'theirs $n' WHERE id = 1"));
      expect((last.phase, requests), (FluentRemotePhase.failed, 3));
      expect(await bodies(), ['theirs 3']);
    });
  });

  group('a cache reset during the request is no change: the answer is stored', () {
    setUp(() => docs.saveAll([Doc(id: 1, name: 'a'), Doc(id: 2, name: 'b')]));
    final Map<String, Future<void> Function()> resets = {
      'clearTable': () => docs.clearTable(),
      'FluentDb.clear': () => FluentDb.clear(),
      'clearLocally': () => docs.clearLocally(FluentFilter.empty),
    };
    for (final MapEntry<String, Future<void> Function()> reset in resets.entries) {
      test('${reset.key}, also of a row edited just before', () async {
        await load((_) => [Doc(id: 1, name: 'A'), Doc(id: 2, name: 'B')], during: (_) async {
          await docs.updateById(1, {'name': 'mine'});
          await reset.value();
        });
        expect(await names(), ['A', 'B']);
      });
    }

    test('a row written after the reset stays', () async {
      await load((_) => [Doc(id: 1, name: 'A'), Doc(id: 2, name: 'B')], during: (_) async {
        await docs.clearTable();
        await docs.save(Doc(id: 1, name: 'mine'));
      });
      expect(await names(), ['mine', 'B']);
    });
  });

  group('an answer in pages', () {
    setUp(() => docs.saveAll([Doc(id: 1, name: 'a'), Doc(id: 2, name: 'b'), Doc(id: 3, name: 'c')]));

    Future<(List<FluentRemoteEvent<Doc>>, List<int>)> paged(int pages, Future<void> Function(int call, int page) during, {FluentRemoteStore store = FluentRemoteStore.mirror}) async {
      final List<int> asked = [];
      final List<FluentRemoteEvent<Doc>> events = await docs
          .watchRemote(
            fetchPage: (r) async {
              asked.add(r.page);
              await during(asked.length, r.page);
              return FluentRemoteResponse([Doc(id: r.page + 1, name: 'S${r.page + 1}')], hasMore: r.page + 1 < pages, cursor: '${r.page}');
            },
            store: store,
            keepWatching: false,
          )
          .toList();
      return (events, asked);
    }

    test('a row created during the first page survives the deletions after the last', () async {
      await paged(2, (_, page) async => page == 0 ? docs.save(Doc(id: 9, name: 'new')) : null);
      expect(await names(), ['S1', 'S2', 'new']);
    });

    test('a row edited before its page was asked for takes the answer; edited during it, it stays', () async {
      await paged(3, (_, page) async {
        if (page == 0) await docs.updateById(3, {'name': 'early'});
        if (page == 1) await docs.updateById(2, {'name': 'late'});
      });
      expect(await names(), ['S1', 'late', 'S3']);
    });

    test('another connection writes between the pages: the load starts again from the first page', () async {
      final Database other = await elsewhere();
      final (List<FluentRemoteEvent<Doc>> events, List<int> asked) = await paged(2, (call, _) async {
        if (call == 2) await other.execute("INSERT INTO docs (id, name, region) VALUES (50, 'theirs', 1)");
      });
      expect(asked, [0, 1, 0, 1]);
      expect(events.last.phase, FluentRemotePhase.fresh);
      expect(await names(), ['S1', 'S2']);
    });

    test('and while it goes on writing, its rows stay', () async {
      final Database other = await elsewhere();
      final (_, List<int> asked) = await paged(2, (call, _) => other.execute("INSERT INTO docs (id, name, region) VALUES (${50 + call}, 'theirs $call', 1)"));
      expect(asked, [0, 0, 1]);
      expect(await names(), ['S1', 'S2', 'theirs 2', 'theirs 3']);
    });

    test('40 pages show the first page and the end, not every page (M5)', () async {
      await docs.clearTable();
      final (List<FluentRemoteEvent<Doc>> events, _) = await paged(40, (_, _) async {});
      expect([for (final FluentRemoteEvent<Doc> e in events) (e.phase.name, e.items.length)], [('cached', 0), ('fetching', 0), ('fetching', 1), ('fresh', 40)]);
    });

    test('replace deletes for good, like a single answer (L3); rows not sent yet stay', () async {
      await paged(2, (_, _) async {}, store: FluentRemoteStore.replace);
      expect(await names(), ['S1', 'S2']);
      expect(await docs.trash.find(), isEmpty);

      await items.syncWithServer(strategy: FluentSyncStrategy.pull, onPull: (_) async => FluentPullResult(items: [Item(uid: 'x', name: 'x')]));
      await items.save(Item(uid: 'local', name: 'local'));
      await items
          .watchRemote(fetchPage: (r) async => FluentRemoteResponse([Item(uid: 'p${r.page}', name: 'p${r.page}')], hasMore: r.page == 0), store: FluentRemoteStore.replace, keepWatching: false)
          .drain<void>();
      expect(await itemNames(), ['local', 'p0', 'p1']);
      expect(await items.pendingChanges(), 1, reason: 'the local row only: no deletion to report');
    });
  });

  group('the screen (M2)', () {
    test('local writes show while the request runs, with the phase of the load', () async {
      final Completer<FluentRemoteResponse<Doc>> slow = Completer();
      final List<(String, int)> events = [];
      final StreamSubscription<FluentRemoteEvent<Doc>> sub = docs.watchRemote(fetch: () => slow.future).listen((e) => events.add((e.phase.name, e.items.length)));
      await db.settle();
      await docs.save(Doc(id: 7, name: 'typed'));
      await db.settle();
      expect(events, [('cached', 0), ('fetching', 0), ('fetching', 1)]);
      slow.complete(ok([Doc(id: 1, name: 'S')]));
      await db.settle();
      expect(events.skip(3), [('fresh', 2)], reason: 'one event for the whole answer');
      await docs.deleteById(7);
      await db.settle();
      expect(events.last, ('fresh', 1));
      await sub.cancel();
    });

    test('remoteOnly shows no cached rows before the answer', () async {
      await docs.save(Doc(id: 1, name: 'cached'));
      final Completer<FluentRemoteResponse<Doc>> slow = Completer();
      final List<(String, int)> events = [];
      final StreamSubscription<FluentRemoteEvent<Doc>> sub = docs.watchRemote(fetch: () => slow.future, source: FluentRemoteSource.remoteOnly).listen((e) => events.add((e.phase.name, e.items.length)));
      await db.settle();
      await docs.save(Doc(id: 2, name: 'x'));
      await db.settle();
      expect(events, [('fetching', 0)]);
      slow.complete(ok([Doc(id: 3, name: 'S')]));
      await db.settle();
      expect(events.last, ('fresh', 3));
      await sub.cancel();
    });

    test('another watch of the table reads once for a stored answer', () async {
      int emitted = 0;
      final StreamSubscription<List<Doc>> other = docs.watch().listen((_) => emitted++);
      await db.settle();
      await load((_) => [Doc(id: 1, name: 'S')]);
      await db.settle();
      expect(emitted, 2);
      await other.cancel();
    });
  });

  group('cancel and clean-up', () {
    test('a cancel while the server never answers leaves no trigger behind', () async {
      final StreamSubscription<FluentRemoteEvent<Doc>> sub = docs.watchRemote(fetch: () => Completer<FluentRemoteResponse<Doc>>().future).listen((_) {});
      await db.settle();
      expect(await temp(), isNotEmpty);
      await sub.cancel();
      await db.settle();
      expect(await temp(), isEmpty);
      await docs.save(Doc(id: 1, name: 'still works'));
      expect(await names(), ['still works']);
    });

    test('an answer after the cancel is not stored; a cancel right after listen neither', () async {
      final Completer<FluentRemoteResponse<Doc>> slow = Completer();
      final StreamSubscription<FluentRemoteEvent<Doc>> sub = docs.watchRemote(fetch: () => slow.future).listen((_) {});
      await db.settle();
      await sub.cancel();
      slow.complete(ok([Doc(id: 1, name: 'S')]));
      await docs.watchRemote(fetch: () async => ok([Doc(id: 2, name: 'S')])).listen((_) {}).cancel();
      await db.settle();
      expect(await names(), isEmpty);
      expect(await temp(), isEmpty);
    });

    test('a failed fetch and store: none leave nothing behind either', () async {
      await docs.watchRemote(fetch: () async => const FluentRemoteResponse.failed(500), keepWatching: false).drain<void>();
      final FluentRemoteEvent<Doc> last = await docs.watchRemote(fetch: () async => ok([Doc(id: 1, name: 'S')]), store: FluentRemoteStore.none).last;
      expect(last.items.single.name, 'S');
      await db.settle();
      expect(await temp(), isEmpty);
      expect(await names(), isEmpty);
    });

    test('inside a transaction that rolls back: nothing stays, later writes work', () async {
      await FluentDb.transaction(() async {
        await load((_) => [Doc(id: 1, name: 'S')]);
        throw StateError('back');
      }).then<void>((_) {}, onError: (Object _) {});
      await db.settle();
      expect(await temp(), isEmpty);
      await docs.save(Doc(id: 2, name: 'after'));
      expect(await names(), ['after']);
    });
  });

  group('how old the cache is', () {
    const Duration age = Duration(minutes: 5);
    int calls = 0;
    setUp(() => calls = 0);
    Future<FluentRemoteEvent<Doc>> open({Duration? maxAge = age, String? orderBy, int? limit, Set<int> clearCacheOn = const {}, int status = 200, FluentFilter? where}) => docs
        .watchRemote(
          fetch: () async {
            calls++;
            return status == 200 ? ok([Doc(id: 1, name: 'S')]) : FluentRemoteResponse<Doc>.failed(status);
          },
          maxAge: maxAge,
          orderBy: orderBy,
          limit: limit,
          where: where,
          clearCacheOn: clearCacheOn,
          keepWatching: false,
        )
        .last;

    test('a load without maxAge counts (M4)', () async {
      await open(maxAge: null);
      final FluentRemoteEvent<Doc> second = await open();
      expect((calls, second.phase, second.items.length), (1, FluentRemotePhase.fresh, 1));
    });

    test('just inside and just outside of maxAge', () async {
      await open();
      db.clock.advance(age - const Duration(seconds: 1));
      await open();
      expect(calls, 1);
      db.clock.advance(const Duration(seconds: 2));
      await open();
      expect(calls, 2);
    });

    test('a clock set back: the cache is not fresh for months (L1)', () async {
      db.clock.set(DateTime(2026, 6));
      await open();
      db.clock.set(DateTime(2026));
      await open();
      expect(calls, 2);
    });

    test('with a limit the order is part of the query, without one it is not (L2)', () async {
      await open(orderBy: 'id', limit: 5);
      await open(orderBy: 'name', limit: 5);
      expect(calls, 2);
      await open(orderBy: 'id');
      await open(orderBy: 'name');
      expect(calls, 3);
    });

    test('clearCacheOn forgets the age (H2), an unlisted status does not', () async {
      await open();
      await open(maxAge: null, status: 500, clearCacheOn: {401});
      await open();
      expect(calls, 2);
      expect(await names(), ['S']);
      await open(maxAge: null, status: 401, clearCacheOn: {401});
      expect(await names(), isEmpty);
      expect((await open()).items, hasLength(1));
      expect(calls, 4);
    });

    test('clearCacheOn of a synced table: the next pull brings the rows back (H2, M3)', () async {
      final List<DateTime?> since = [];
      Future<FluentPullResult<Item>> pull(FluentPullRequest r) async {
        since.add(r.since);
        return FluentPullResult(items: r.since == null ? [Item(uid: 'u1', name: 'a')] : const [], serverTime: DateTime(2026));
      }

      await items.syncWithServer(strategy: FluentSyncStrategy.pull, onPull: pull);
      await items.watchRemote(fetch: () async => const FluentRemoteResponse.failed(401), clearCacheOn: {401}, keepWatching: false).drain<void>();
      expect(await itemNames(), isEmpty);
      await items.syncWithServer(strategy: FluentSyncStrategy.pull, onPull: pull);
      expect(since, [null, null]);
      expect(await itemNames(), ['a']);
    });

    test('a search screen does not fill the table: the newest 1000 are kept', () async {
      await open();
      await docs.db.execute("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 1200) INSERT INTO __fluent_fetch_state SELECT 'q' || i, i FROM n");
      await open(where: FluentFilter.eq('name', 'S'));
      expect(await marks(), 1000);
      await open(where: FluentFilter.eq('name', 'S'));
      expect(calls, 2, reason: 'the newest is still known');
    });
  });

  test('the cost of a load: no statement per row besides the writes, the same for 10 and 1000 rows', () async {
    Future<int> cost(int rows) async {
      await docs.clearTable();
      final List<Doc> answer = [for (int i = 1; i <= rows; i++) Doc(id: i, name: 'n$i')];
      await db.settle();
      counter.reset();
      await load((_) => answer);
      return counter.reads + counter.writes;
    }

    await cost(1); // the first load of a database makes the bookkeeping table
    final int few = await cost(10);
    expect(few, lessThanOrEqualTo(16));
    // On a busy machine the changes of 1000 rows reach the stream in two frames, which is one read more.
    expect(await cost(1000), lessThanOrEqualTo(few + 10));
  });
}
