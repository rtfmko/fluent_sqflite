// FluentPullResult.startOver: the server can no longer say what changed since the last pull (it forgot its deletions, its
// database was put back). The table is loaded from the start; rows the server did not send go with the last page only.
@Timeout(Duration(seconds: 60))
library;

import 'dart:async';
import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/query_counter.dart';
import 'files_models.dart';
import 'online_only_test.dart' show Child, Children, Note, Notes, Parent, Parents;
import 'sync_todo_models.dart';

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late TodoProvider todos;
  late Notes notes;
  late Parents parents;
  late Children children;
  late Pics pics;

  /// The rows of the server, and what it was asked: `since?@cursor`.
  final Map<int, String> server = {};
  final List<String> asked = [];

  /// The server forgot the past: a request with a `since` or an old cursor gets "start over".
  bool forgot = false;

  setUp(() async {
    server
      ..clear()
      ..addAll({1: 'a', 2: 'b', 3: 'c'});
    asked.clear();
    forgot = false;
    db = FluentTestDb(persistent: true);
    todos = TodoProvider();
    notes = Notes();
    parents = Parents();
    children = Children();
    pics = Pics();
    await db.open([todos, notes, parents, children, pics]);
  });
  tearDown(() => db.close());

  /// Pages of [size] rows by key; [during] runs before the answer to a request (by its number, from 0).
  Future<FluentPullResult<Todo>> Function(FluentPullRequest) answers({int size = 100, FutureOr<void> Function(int call)? during, Set<int> startOverAt = const {}}) {
    int call = 0;
    return (q) async {
      final int n = call++;
      asked.add('${q.since == null ? 'all' : 'since'}@${q.cursor ?? '-'}');
      await during?.call(n);
      if (startOverAt.contains(n)) return const FluentPullResult.startOver();
      if (forgot && q.since != null) return const FluentPullResult.startOver();
      final int after = q.cursor as int? ?? 0;
      final List<int> ids = [for (final int id in server.keys.toList()..sort()) if (id > after) id];
      final List<int> page = ids.take(size).toList();
      final bool more = ids.length > size;
      return FluentPullResult(items: [for (final int id in page) Todo(id: id, title: server[id]!)], hasMore: more, cursor: more ? page.last : null, serverTime: FluentClock.now());
    };
  }

  Future<FluentSyncResult<Todo>> pull(
    Future<FluentPullResult<Todo>> Function(FluentPullRequest) onPull, {
    FluentSyncStrategy strategy = FluentSyncStrategy.pull,
    FluentConflictPolicy<Todo> conflicts = const FluentConflictPolicy.keepLocal(),
    FluentRemoteDeleteBehavior remoteDeletes = FluentRemoteDeleteBehavior.auto,
    FluentCancelToken? cancel,
  }) => todos.syncWithServer(strategy: strategy, onPush: (b) async => const FluentPushResult.accepted(), onPull: onPull, conflicts: conflicts, remoteDeletes: remoteDeletes, cancel: cancel);

  Future<List<String>> rows() async => [for (final Todo t in await todos.find(orderBy: 'id')) '${t.id}${t.title}'];
  Future<int> marks([String table = 'todos']) async => (await todos.db.rawQuery('SELECT COUNT(*) AS n FROM $table WHERE sync_mark = -1')).first['n']! as int;

  /// The device has rows 1..3 of the server, which then forgot everything it knew and lost row 2.
  Future<void> ready() async {
    expect((await pull(answers())).isSuccess, isTrue);
    asked.clear();
    server
      ..remove(2)
      ..[3] = 'c2'
      ..[4] = 'd';
    forgot = true;
  }

  group('the load', () {
    test('a server that never says it: the requests and rows are as before', () async {
      await pull(answers());
      server.remove(2); // without a deletion the device cannot know
      expect((await pull(answers())).remoteDeleted, 0);
      expect(asked, ['all@-', 'since@-']);
      expect(await rows(), ['1a', '2b', '3c']);
      expect(const FluentPullResult<Todo>().isStartOver, isFalse);
      expect(const FluentPullResult<Todo>.startOver().isStartOver, isTrue);
    });

    test('everything is asked again in the same sync; the row the server lacks goes, once', () async {
      await ready();
      final FluentSyncResult<Todo> r = await pull(answers());
      expect((r.isSuccess, r.pulled, r.remoteDeleted), (true, 3, 1));
      expect(asked, ['since@-', 'all@-']);
      expect(await rows(), ['1a', '3c2', '4d']);
      expect(await marks(), 0);
      expect((await todos.pendingSyncBatch()).isEmpty, isTrue, reason: 'the server is not told about its own deletion');
      forgot = false;
      asked.clear();
      expect((await pull(answers())).remoteDeleted, 0);
      expect(asked, ['since@-'], reason: 'the next pull is an ordinary one');
    });

    test('in pages: nothing is removed before the last page; the rows stay visible', () async {
      await ready();
      server[5] = 'e';
      final List<List<String>> seen = [];
      expect((await pull(answers(size: 2, during: (_) async => seen.add(await rows())))).isSuccess, isTrue);
      expect(asked, ['since@-', 'all@-', 'all@3']);
      expect(seen.last, ['1a', '2b', '3c2']);
      expect(await rows(), ['1a', '3c2', '4d', '5e']);
    });

    test('the server has no rows at all: the table is emptied; an empty table stays empty', () async {
      await ready();
      server.clear();
      expect((await pull(answers())).remoteDeleted, 3);
      expect(await rows(), isEmpty);
      expect((await pull(answers())).isSuccess, isTrue);
      expect(await rows(), isEmpty);
    });

    test('an answer in the middle of an ordinary pull (the cursor is too old) starts over too', () async {
      await pull(answers());
      asked.clear();
      server.remove(2);
      final FluentSyncResult<Todo> r = await pull(answers(size: 1, startOverAt: {1}));
      expect(r.isSuccess, isTrue, reason: '${r.error}');
      expect(asked, ['since@-', 'since@1', 'all@-', 'all@1']);
      expect(await rows(), ['1a', '3c']);
    });

    test('many rows (more than one statement holds): exactly the missing ones go', () async {
      server
        ..clear()
        ..addAll({for (int i = 1; i <= 2500; i++) i: 'x'});
      await pull(answers(size: 1000));
      server.removeWhere((id, _) => id.isEven);
      forgot = true;
      expect((await pull(answers(size: 700))).remoteDeleted, 1250);
      expect(await todos.count(), 1250);
      expect((await todos.find(where: const FluentFilter('id % 2 = 0'))), isEmpty);
    });
  });

  group('no endless loop', () {
    test('"start over" to a request for everything fails the sync; nothing is removed and the next sync goes on', () async {
      await ready();
      final FluentSyncResult<Todo> r = await pull(answers(startOverAt: {0, 1, 2, 3, 4}));
      expect(r.isSuccess, isFalse);
      expect(r.error, isA<FluentSyncException>().having((e) => e.code, 'code', FluentErrorCode.syncFailed).having((e) => e.hint, 'hint', contains('since')));
      expect(asked, ['since@-', 'all@-'], reason: 'one restart');
      expect(await rows(), ['1a', '2b', '3c']);
      asked.clear();
      expect((await pull(answers(startOverAt: {0}))).isSuccess, isFalse);
      expect(asked, ['all@-'], reason: 'there is nothing to start over from');
      expect((await pull(answers())).remoteDeleted, 1);
      expect(await rows(), ['1a', '3c2', '4d']);
    });

    test('a second one in a later page of the same sync fails it too', () async {
      await ready();
      expect((await pull(answers(size: 1, startOverAt: {0, 2}))).isSuccess, isFalse);
      expect(asked, ['since@-', 'all@-', 'all@1']);
      expect(await rows(), ['1a', '2b', '3c']);
      asked.clear();
      expect((await pull(answers(size: 1))).isSuccess, isTrue);
      expect(asked.first, 'all@1', reason: 'the load goes on from its page');
      expect(await rows(), ['1a', '3c2', '4d']);
    });
  });

  group('what stays', () {
    test('edited, new and refused rows, and a row deleted here is not brought back', () async {
      await ready();
      server.remove(1);
      await todos.save(Todo(id: 1, title: 'mine')); // the server lacks it
      await todos.save(Todo(id: 8, title: 'new'));
      await todos.save(Todo(id: 9, title: 'bad'));
      await todos.deleteById(3);
      await todos.syncWithServer(strategy: FluentSyncStrategy.push, where: FluentFilter.eq('id', 9), onPush: (b) async => const FluentPushResult.failed('offline'));
      await todos.syncWithServer(strategy: FluentSyncStrategy.push, where: FluentFilter.eq('id', 9), onPush: (b) async => FluentPushResult.accepted(rejected: [for (final Todo t in b.changed) t.id!]));
      await todos.save(Todo(id: 4, title: 'also mine'));
      for (final FluentConflictPolicy<Todo> policy in [const FluentConflictPolicy.keepLocal(), const FluentConflictPolicy.mergeFields()]) {
        forgot = true;
        expect((await pull(answers(), conflicts: policy)).isSuccess, isTrue);
        expect((await rows()).toSet(), containsAll(['1mine', '4also mine', '8new', '9bad']));
        expect(await rows(), isNot(contains('2b')));
      }
      expect((await todos.rejectedChanges()).map((c) => c.model.id), [9]);
      expect((await todos.pendingSyncBatch()).changed.map((t) => t.id), [1, 4, 8]);
    });

    test('rows changed while it loads: edited, created, pushed, received live, deleted and received again', () async {
      await ready();
      server
        ..remove(1)
        ..[5] = 'e'
        ..[6] = 'f';
      await pull(answers(size: 1, during: (n) async {
        if (n != 2) return;
        // Between two pages of the load.
        await todos.save(Todo(id: 1, title: 'edited'));
        await todos.save(Todo(id: 20, title: 'created'));
        // What another executor of the file stores: the row is deleted and comes back as a new one with version 1.
        await todos.applyPull(const FluentPullResult(deletedKeys: [2]), remote: const []);
        await todos.applyPull(const FluentPullResult(), remote: [Todo(id: 2, title: 'live')]);
      }));
      expect(await rows(), ['1edited', '2live', '3c2', '4d', '5e', '6f', '20created']);
    });

    test('a row pushed during an interrupted load stays, though the load does not bring it', () async {
      await ready();
      int n = 0;
      final Future<FluentPullResult<Todo>> Function(FluentPullRequest) broken = answers(size: 1, during: (_) => n++ == 2 ? throw const SocketException('gone') : null);
      expect((await pull(broken)).isSuccess, isFalse);
      await todos.save(Todo(id: 2, title: 'edited')); // was not received yet
      expect((await todos.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (_) async => const FluentPushResult.accepted())).pushed, 1);
      expect((await pull(answers(size: 1))).remoteDeleted, 0);
      expect(await rows(), ['1a', '2edited', '3c2', '4d']);
    });

    test('live data between two parts of a load: the row stays; a watchRemote answer is no loss either', () async {
      await ready();
      server.remove(1);
      int n = 0;
      expect((await pull(answers(size: 1, during: (_) => n++ == 2 ? throw const SocketException('gone') : null))).isSuccess, isFalse);
      expect((await todos.applyLive(items: [Todo(id: 1, title: 'live')])).isSuccess, isTrue);
      await todos.watchRemote(fetch: () async => FluentRemoteResponse([Todo(id: 2, title: 'fetched')]), where: FluentFilter.eq('id', 2), store: FluentRemoteStore.replace, keepWatching: false).last;
      await pull(answers(size: 1));
      expect(await rows(), ['1live', '2fetched', '3c2', '4d']);
    });

    test('a watchRemote whose request runs while a load begins still stores its answer', () async {
      await ready();
      final Completer<void> asking = Completer<void>(), go = Completer<void>();
      final Future<FluentRemoteEvent<Todo>> watched = todos.watchRemote(fetch: () async {
        asking.complete();
        await go.future;
        return FluentRemoteResponse([Todo(id: 1, title: 'fetched')]);
      }, keepWatching: false).last;
      await asking.future;
      await todos.beginFullLoad();
      go.complete();
      expect((await watched).phase, FluentRemotePhase.fresh);
      expect((await rows()).first, '1fetched');
    });

    test('a parent whose child has an unsent change stays, with the child', () async {
      await parents.syncWithServer(strategy: FluentSyncStrategy.pull, onPull: (_) async => FluentPullResult(items: [Parent(id: 1, children: [Child(id: 1)]), Parent(id: 2, children: [Child(id: 2)])]));
      await children.save(Child(id: 3, parentId: 1));
      int n = 0;
      final FluentSyncResult<Parent> r = await parents.syncWithServer(strategy: FluentSyncStrategy.pull, onPull: (_) async => n++ == 0 ? const FluentPullResult.startOver() : const FluentPullResult());
      expect(r.error, isNull);
      expect(r.remoteDeleted, 1);
      expect((await parents.find()).map((p) => p.id), [1]);
      expect((await children.pendingSyncBatch()).changed.map((c) => c.id), [3]);
      expect(await marks('parents'), 0);
    });

    test('the file of an unsent row stays', () async {
      final File source = File('${Directory.systemTemp.createTempSync('fluent_over_').path}/p.txt')..writeAsStringSync('photo');
      addTearDown(() => source.parent.deleteSync(recursive: true));
      final String name = await pics.keepFile(source.path);
      await pics.save(Pic(id: 1, title: 'mine', photo: name));
      await pics.syncWithServer(strategy: FluentSyncStrategy.pull, onPull: (_) async => FluentPullResult(items: [Pic(id: 2, title: 'srv')]));
      int n = 0;
      await pics.syncWithServer(strategy: FluentSyncStrategy.pull, onPull: (_) async => n++ == 0 ? const FluentPullResult.startOver() : const FluentPullResult());
      final Pic left = (await pics.find()).single;
      expect(left.id, 1);
      expect((await pics.fileOf(left.photo!))!.readAsStringSync(), 'photo');
    });
  });

  group('remoteDeletes', () {
    Future<void> over(FluentRemoteDeleteBehavior behavior) async {
      await notes.syncWithServer(strategy: FluentSyncStrategy.pull, onPull: (_) async => FluentPullResult(items: [for (int i = 1; i <= 3; i++) Note(id: i, text: 'n$i')]));
      await notes.deleteById(3);
      await notes.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (_) async => const FluentPushResult.accepted());
      int n = 0;
      final FluentSyncResult<Note> r = await notes.syncWithServer(
        strategy: FluentSyncStrategy.pull,
        remoteDeletes: behavior,
        onPull: (_) async => n++ == 0 ? const FluentPullResult.startOver() : FluentPullResult(items: [Note(id: 1, text: 'n1')]),
      );
      expect(r.error, isNull);
      expect(await marks('notes'), 0);
    }

    Future<(int live, int trash)> count() async => (await notes.count(), await notes.trash.count());

    test('auto and soft: to the trash; the trash itself stays', () async {
      await over(FluentRemoteDeleteBehavior.auto);
      expect(await count(), (1, 2));
      expect((await notes.pendingSyncBatch()).isEmpty, isTrue);
    });
    test('hard: for good', () async {
      await over(FluentRemoteDeleteBehavior.hard);
      expect(await count(), (1, 0));
    });
    test('keep: the rows stay', () async {
      await over(FluentRemoteDeleteBehavior.keep);
      expect(await count(), (2, 1));
    });
  });

  group('interrupted', () {
    test('offline in the middle, again and again: it goes on from its page and loses nothing', () async {
      await ready();
      server[5] = 'e';
      for (int part = 0; part < 4; part++) {
        int n = 0;
        final int allowed = part == 0 ? 2 : 1;
        final FluentSyncResult<Todo> r = await pull(answers(size: 1, during: (_) => n++ == allowed ? throw const SocketException('offline') : null));
        if (r.isSuccess) break;
        expect(await rows(), contains('2b'));
        expect(await todos.lastPull(), isNull);
      }
      expect(await rows(), ['1a', '3c2', '4d', '5e']);
      expect(asked, ['since@-', 'all@-', 'all@1', 'all@1', 'all@3', 'all@3', 'all@4', 'all@4']);
    });

    test('a cursor that cannot be kept: the load begins again, and a row that left the server meanwhile goes too', () async {
      await ready();
      Future<FluentSyncResult<Todo>> byPage(List<List<int>> pages, {int fail = 99}) {
        return pull((q) async {
          if (q.since != null) return const FluentPullResult.startOver();
          if (q.page == fail) throw const SocketException('offline');
          return FluentPullResult(items: [for (final int id in pages[q.page]) Todo(id: id, title: 'p')], hasMore: q.page < pages.length - 1);
        });
      }

      expect((await byPage([[1], [3], [4]], fail: 2)).isSuccess, isFalse);
      expect((await byPage([[3], [4]])).remoteDeleted, 2);
      expect(await rows(), ['3p', '4p']);
    });

    test('the server refuses the old cursor of the load: it begins again', () async {
      await ready();
      int n = 0;
      await pull(answers(size: 1, during: (_) => n++ == 2 ? throw const SocketException('offline') : null));
      server.remove(1); // received by the first part
      n = 0;
      expect((await pull(answers(size: 1, during: (_) => n++ == 0 ? throw FluentSyncException('cursor gone', statusCode: 410) : null))).isSuccess, isTrue);
      expect(await rows(), ['3c2', '4d']);
    });

    test('cancelled in the middle; the app starts again; the load ends', () async {
      await ready();
      final FluentCancelToken cancel = FluentCancelToken();
      expect((await pull(answers(size: 1, during: (n) => n == 2 ? cancel.cancel() : null), cancel: cancel)).isCancelled, isTrue);
      final FluentDbKey key = FluentDbKey(db.name);
      await FluentDb.close();
      todos = TodoProvider();
      await FluentDb.init([FluentGroup(dbKey: key, providerList: [todos])]);
      expect(await rows(), ['1a', '2b', '3c']);
      asked.clear();
      expect((await pull(answers(size: 1))).remoteDeleted, 1);
      expect(asked.first, 'all@1');
      expect(await rows(), ['1a', '3c2', '4d']);
    });

    test('clearTable during a load: the next pull is an ordinary first one', () async {
      await ready();
      int n = 0;
      await pull(answers(size: 1, during: (_) => n++ == 2 ? throw const SocketException('offline') : null));
      await todos.clearTable();
      expect((await pull(answers())).pulled, 3);
      expect(await rows(), ['1a', '3c2', '4d']);
    });
  });

  test('another executor took the database when the answer came: nothing is marked, nothing removed', () async {
    await ready();
    final FluentSyncResult<Todo> r = await todos.syncForEngine(
      strategy: FluentSyncStrategy.pull,
      onPush: null,
      onPull: answers(),
      where: null,
      batchSize: null,
      conflicts: const FluentConflictPolicy.keepLocal(),
      remoteDeletes: FluentRemoteDeleteBehavior.auto,
      relationSync: null,
      stop: () async => false,
      stillHeld: (_) async => false,
    );
    expect(r.isCancelled, isTrue);
    expect(await marks(), 0);
    expect(await todos.lastPull(), isNotNull);
    expect(asked, ['since@-']);
  });

  test('auto sync: a load, a run and a worker; the worker leaves the removal to the app', () async {
    await ready();
    FluentSyncSetup setup({List<FluentGroup> groups = const []}) => FluentSyncSetup(groups: groups, stableFor: Duration.zero, routes: [FluentRoute.state<Todo>(onPull: answers(), window: hold)]);
    final FluentAutoSync sync = await FluentDb.autoSync(setup);
    await sync.syncNow();
    expect(await rows(), ['1a', '3c2', '4d']);
    server.remove(4);
    expect((await todos.refresh()).remoteDeleted, 1);
    expect(await rows(), ['1a', '3c2']);
    await sync.stop();
    final FluentDbKey key = FluentDbKey(db.name);
    await FluentDb.close();
    server.remove(1);
    final FluentSyncRunReport report = await FluentDb.runSync(() => setup(groups: [FluentGroup(dbKey: key, providerList: [TodoProvider()])]));
    expect(report.errors, isEmpty);
    todos = TodoProvider();
    await FluentDb.init([FluentGroup(dbKey: key, providerList: [todos])]);
    expect(await rows(), ['1a', '3c2'], reason: 'kept for the app');
    expect((await todos.db.rawQuery('SELECT key FROM __fluent_deferred_deletes')).map((r) => r['key']), ['1']);
    forgot = false;
    final FluentAutoSync again = await FluentDb.autoSync(setup);
    await again.syncNow();
    expect(await rows(), ['3c2']);
    await again.stop();
  });

  test('cost: an ordinary pull sends no statement about it; a load two updates and one look', () async {
    await ready();
    final QueryCounter counter = await QueryCounter.install();
    addTearDown(counter.uninstall);
    final FluentDbKey key = FluentDbKey(db.name);
    await FluentDb.close();
    todos = TodoProvider();
    await FluentDb.init([FluentGroup(dbKey: key, providerList: [todos])]);
    List<String> about() => [for (final String s in counter.statements) if (RegExp(r'"sync_mark" = (-1|NULL)').hasMatch(s)) s];
    forgot = false;
    counter.reset();
    await pull(answers());
    expect(about(), isEmpty);
    forgot = true;
    counter.reset();
    await pull(answers());
    expect(about(), hasLength(3), reason: about().join('\n'));
  });
}
