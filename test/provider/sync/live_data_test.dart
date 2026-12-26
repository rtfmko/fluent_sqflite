// applyLive: data the server sent by itself (a websocket, a push notification) is stored by the rules of a pull.
@Timeout(Duration(seconds: 30))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/query_counter.dart';
import 'offline_models.dart';
import 'sync_todo_models.dart';

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late TodoProvider todos;
  FluentAutoSync? sync;
  final DateTime t0 = DateTime.utc(2026, 5, 1, 12);
  DateTime at(int minutes) => t0.add(Duration(minutes: minutes));

  setUp(() async {
    db = FluentTestDb(persistent: true);
    todos = TodoProvider();
    await db.open([todos]);
  });
  tearDown(() async {
    await sync?.stop();
    sync = null;
    await db.close();
  });

  Future<Map<int, String>> rows() async => {for (final Todo t in await todos.findAll(orderBy: 'id')) t.id!: t.title};
  Future<FluentSyncResult<Todo>> live(List<Todo> items, {List<Object> deleted = const [], DateTime? time, FluentConflictPolicy<Todo>? conflicts, FluentRemoteDeleteBehavior? remoteDeletes}) =>
      todos.applyLive(items: items, deletedKeys: deleted, serverTime: time, conflicts: conflicts, remoteDeletes: remoteDeletes);
  Future<void> pull(List<Todo> items, {DateTime? time, List<Object> deleted = const []}) async => expect(
    (await todos.syncWithServer(strategy: FluentSyncStrategy.pull, onPull: (_) async => FluentPullResult(items: items, serverTime: time, deletedKeys: deleted))).isSuccess,
    isTrue,
  );

  group('storing', () {
    test('new, changed and deleted rows show up in watch, wait for no push, and do not move the next pull', () async {
      await pull([Todo(id: 1, title: 'a'), Todo(id: 2, title: 'b')], time: at(0));
      final FluentPullState before = await todos.pullState();
      final List<List<String>> seen = [];
      final StreamSubscription<List<Todo>> watch = todos.watch(orderBy: 'id').listen((l) => seen.add([for (final Todo t in l) t.title]));
      await db.settle();
      final FluentSyncResult<Todo> r = await live([Todo(id: 1, title: 'A'), Todo(id: 3, title: 'c')], deleted: [2], time: at(1));
      await db.settle();
      expect((r.isSuccess, r.pulled, r.remoteDeleted, r.conflicts), (true, 2, 1, 0));
      expect(seen.last, ['A', 'c']);
      expect(await todos.pendingSyncCount(), 0);
      expect(await todos.pullState(), before);
      await watch.cancel();
    });

    test('nothing, and keys nobody has', () async {
      expect((await live(const [])).isSuccess, isTrue);
      final FluentSyncResult<Todo> r = await live(const [], deleted: [77]);
      expect((r.isSuccess, r.remoteDeleted), (true, 0));
    });

    test('a row with an unsent change stays, also when the server deleted it; an unsent deletion stays deleted', () async {
      await pull([Todo(id: 1, title: 'a'), Todo(id: 2, title: 'b'), Todo(id: 3, title: 'c')]);
      await todos.updateById(1, {'title': 'mine'});
      await todos.updateById(2, {'title': 'mine'});
      await todos.deleteById(3);
      final FluentSyncResult<Todo> r = await live([Todo(id: 1, title: 'A'), Todo(id: 3, title: 'C')], deleted: [2]);
      expect(await rows(), {1: 'mine', 2: 'mine'});
      expect(r.conflicts, 2);
      expect(await todos.pendingSyncCount(), 3);
    });

    test('its own policy: the server wins, or a merge', () async {
      await pull([Todo(id: 1, title: 'a'), Todo(id: 2, title: 'b')]);
      await todos.updateById(1, {'title': 'mine'});
      await todos.updateById(2, {'title': 'mine'});
      await live([Todo(id: 1, title: 'A')], conflicts: const FluentConflictPolicy.keepServer());
      await live([Todo(id: 2, title: 'B')], conflicts: FluentConflictPolicy.merge((l, r) async => Todo(id: l.id, title: '${l.title}+${r.title}')));
      expect(await rows(), {1: 'A', 2: 'mine+B'});
      expect(await todos.pendingSyncCount(), 1);
    });

    test('deletions can be kept', () async {
      await pull([Todo(id: 1, title: 'a')]);
      await live(const [], deleted: [1], remoteDeletes: FluentRemoteDeleteBehavior.keep);
      expect(await rows(), {1: 'a'});
    });
  });

  group('late and repeated', () {
    test('older than what live data brought for the row, older than the last pull: not stored; the same again changes nothing', () async {
      await pull([Todo(id: 1, title: 'pull'), Todo(id: 2, title: 'pull')], time: at(10));
      expect((await live([Todo(id: 1, title: 'old')], deleted: [2], time: at(9))).pulled, 0);
      expect(await rows(), {1: 'pull', 2: 'pull'});
      await live([Todo(id: 1, title: 'new')], time: at(20));
      await live([Todo(id: 1, title: 'late'), Todo(id: 2, title: 'fits')], time: at(15));
      expect(await rows(), {1: 'new', 2: 'fits'});
      await live([Todo(id: 1, title: 'new')], time: at(20));
      expect(await rows(), {1: 'new', 2: 'fits'});
      expect(await todos.pendingSyncCount(), 0);
    });

    test('a late row does not bring back a deleted one, a late deletion does not remove a newer row', () async {
      await live([Todo(id: 1, title: 'a'), Todo(id: 2, title: 'b')], time: at(1));
      await live(const [], deleted: [1], time: at(5));
      await live([Todo(id: 1, title: 'late')], time: at(4));
      await live([Todo(id: 2, title: 'B')], time: at(5));
      await live(const [], deleted: [2], time: at(4));
      expect(await rows(), {2: 'B'});
    });

    test('also after a restart', () async {
      await live([Todo(id: 1, title: 'new')], time: at(5));
      await db.restart([todos = TodoProvider()]);
      await live([Todo(id: 1, title: 'late')], time: at(4));
      expect(await rows(), {1: 'new'});
    });

    test('a pull without a server time says nothing about the age; without a time the last call counts', () async {
      await pull([Todo(id: 1, title: 'pull')]); // the device clock is far ahead of the server times here
      await live([Todo(id: 1, title: 'live')], time: at(1));
      expect(await rows(), {1: 'live'});
      await live([Todo(id: 1, title: 'x')]);
      await live([Todo(id: 1, title: 'y')]);
      expect(await rows(), {1: 'y'});
    });

    test('what a pull covers and what is a week old is forgotten; clearing the table forgets all', () async {
      Future<int> known() async => (await todos.executor.rawQuery('SELECT COUNT(*) AS n FROM __fluent_live')).first['n']! as int;
      await live([Todo(id: 1, title: 'a')], time: at(1));
      await live([Todo(id: 2, title: 'b')], time: at(30));
      expect(await known(), 2);
      await pull(const [], time: at(10));
      expect(await known(), 1);
      await live([Todo(id: 3, title: 'c')], time: at(30 + 8 * 24 * 60));
      expect(await known(), 1);
      await todos.clearTable();
      expect(await known(), 0);
      await live([Todo(id: 3, title: 'back')], time: at(0));
      expect(await rows(), {3: 'back'});
    });
  });

  group('next to a sync', () {
    test('it waits for a running pull, whose answer is older; several calls are stored in order', () async {
      final Completer<void> gate = Completer<void>();
      final Future<FluentSyncResult<Todo>> running = todos.syncWithServer(
        strategy: FluentSyncStrategy.pull,
        onPull: (_) async {
          await gate.future;
          return FluentPullResult(items: [Todo(id: 1, title: 'pulled')]);
        },
      );
      await pumpEventQueue();
      final List<Future<Object?>> calls = [for (int i = 0; i < 20; i++) live([Todo(id: 1, title: 'live $i')])];
      await pumpEventQueue();
      expect(await rows(), isEmpty);
      gate.complete();
      await running;
      await Future.wait(calls);
      expect(await rows(), {1: 'live 19'});
    });

    test('inside a transaction or a sync callback it fails instead of waiting for itself', () async {
      final FluentSyncResult<Todo> r = await FluentDb.transaction(() => live([Todo(id: 1, title: 'x')]), dbKey: db.key).timeout(const Duration(seconds: 5));
      expect(r.isSuccess, isFalse);
      late FluentSyncResult<Todo> inside;
      await todos
          .syncWithServer(
            strategy: FluentSyncStrategy.pull,
            onPull: (_) async {
              inside = await live([Todo(id: 1, title: 'x')]);
              return const FluentPullResult();
            },
          )
          .timeout(const Duration(seconds: 5));
      expect(inside.isSuccess, isFalse);
      expect((await live([Todo(id: 1, title: 'after')])).isSuccess, isTrue);
      expect(await rows(), {1: 'after'});
    });

    test('data that cannot be stored fails that call only', () async {
      final FluentSyncResult<Todo> bad = await live([Todo(id: 5, title: 'ok'), Todo(id: 1, title: 'x')], conflicts: FluentConflictPolicy.merge((_, _) => throw const FormatException('broken')));
      expect(bad.isSuccess, isTrue, reason: 'nothing to merge');
      await todos.updateById(1, {'title': 'mine'});
      final FluentSyncResult<Todo> r = await live([Todo(id: 5, title: 'no'), Todo(id: 1, title: 'x')], conflicts: FluentConflictPolicy.merge((_, _) => throw const FormatException('broken')));
      expect((r.isSuccess, r.error is FluentException), (false, true));
      expect(await rows(), {1: 'mine', 5: 'ok'});
      expect((await live([Todo(id: 5, title: 'next')])).isSuccess, isTrue);
    });

    test('auto sync: the rules of the route count, the stats tell, and no request is made', () async {
      int pulls = 0;
      sync = await FluentDb.autoSync(
        () => FluentSyncSetup(
          groups: const [],
          stableFor: Duration.zero,
          routes: [
            FluentRoute.state<Todo>(
              window: hold,
              conflicts: const FluentConflictPolicy.keepServer(),
              remoteDeletes: FluentRemoteDeleteBehavior.keep,
              onPush: (_) async => const FluentPushResult.failed('offline'),
              onPull: (_) async {
                pulls++;
                return const FluentPullResult();
              },
            ),
          ],
        ),
      );
      await db.settle();
      final int before = pulls;
      await FluentDb.applyLive<Todo>(items: [Todo(id: 1, title: 'a'), Todo(id: 2, title: 'b')]);
      await todos.updateById(1, {'title': 'mine'});
      await FluentDb.applyLive<Todo>(items: [Todo(id: 1, title: 'A')], deletedKeys: [2]);
      expect(await rows(), {1: 'A', 2: 'b'});
      expect((await sync!.stats()).routes.single.live, 3);
      expect(pulls, before);
      // A reset forgets how new the live rows were, with the rest of the sync state.
      await live([Todo(id: 5, title: 'new')], time: at(5));
      await sync!.reset();
      await live([Todo(id: 5, title: 'older')], time: at(4));
      expect((await rows())[5], 'older');
    });

    test('an online-only table takes live data too', () async {
      sync = await FluentDb.autoSync(
        () => FluentSyncSetup(
          groups: const [],
          stableFor: Duration.zero,
          routes: [FluentRoute.state<Todo>(window: hold, mode: FluentTableMode.onlineOnly, onPush: (_) async => const FluentPushResult.accepted(), onPull: (_) async => const FluentPullResult())],
        ),
      );
      expect((await live([Todo(id: 1, title: 'a')])).pulled, 1);
      expect(await rows(), {1: 'a'});
    });

    test('a message costs a few statements', () async {
      final QueryCounter counter = await QueryCounter.install();
      addTearDown(counter.uninstall);
      await db.restart([todos = TodoProvider()]);
      await live([Todo(id: 1, title: 'warm')], time: at(1));
      counter.reset();
      await live([Todo(id: 1, title: 'a')], time: at(2));
      expect(counter.statements.length, lessThan(24), reason: counter.statements.join('\n'));
    });
  });

  test('a table without FluentSyncable: a failed result and a hint, no exception', () async {
    await db.close();
    db = FluentTestDb();
    await db.open([Lines()]);
    expect((await FluentDb.applyLive<Line>(items: [Line(id: 1, title: 'x')])).isSuccess, isFalse);
  });

  test('accounts: stored for the user the message was for; nothing for one who signed out or was removed', () async {
    await db.close();
    await FluentAccountRegistry.instance.reset();
    addTearDown(() async {
      await FluentDb.close();
      FluentDbInternals.reset();
      await FluentAccountRegistry.instance.reset();
    });
    await FluentDb.init(
      [FluentGroup.account(name: 'user', providers: [TodoProvider.new])],
      accounts: const FluentAccountsConfig(startAccount: FluentStartAccount.none),
    );
    await FluentDb.signIn('a');
    final TodoProvider ofA = FluentDb.providerOf<Todo>() as TodoProvider;
    await FluentDb.signIn('b');
    Future<bool> message(String account, String title) async => (await FluentDb.applyLive<Todo>(items: [Todo(id: 1, title: title)], account: account)).isSuccess;
    expect(await message('a', 'for a'), isTrue);
    expect(await FluentDb.count<Todo>(), 0, reason: 'b is signed in');
    expect((await FluentDb.findById<Todo>(1, account: 'a'))!.title, 'for a');
    expect((await FluentDb.of('a').applyLive<Todo>(items: [Todo(id: 2, title: 'x')])).pulled, 1);
    // Signed out, its changes still being sent: nothing comes in any more.
    sync = await FluentDb.autoSync(
      () => FluentSyncSetup(
        groups: const [],
        routes: const [],
        stableFor: Duration.zero,
        accountRoutes: (_) => [FluentRoute.state<Todo>(window: hold, onPush: (_) async => const FluentPushResult.failed('offline'))],
      ),
    );
    await FluentDb.save<Todo>(Todo(id: 9, title: 'unsent'), account: 'a');
    await FluentDb.signOut(account: 'a');
    expect((await FluentDb.accountStatus('a')).pending, 1);
    expect(await message('a', 'late'), isFalse);
    await sync!.stop();
    sync = null;
    await FluentDb.removeAccount('a');
    expect(await message('a', 'late'), isFalse);
    expect((await ofA.applyLive(items: [Todo(id: 1, title: 'late')], account: 'a')).isSuccess, isFalse);
    expect(await message('nobody', 'x'), isFalse);
    expect((await FluentDb.accounts()).map((a) => a.id), ['b']);
    expect(await message('b', 'for b'), isTrue);
  });

  test('a worker keeps the deletions for the app', () async {
    await pull([Todo(id: 1, title: 'a'), Todo(id: 2, title: 'b')]);
    FluentLifecycleHooks.workerMode = true;
    addTearDown(() => FluentLifecycleHooks.workerMode = false);
    final FluentSyncResult<Todo> r = await live([Todo(id: 2, title: 'B')], deleted: [1]);
    FluentLifecycleHooks.workerMode = false;
    expect(r.isSuccess, isTrue, reason: '${r.error}');
    expect(await rows(), {1: 'a', 2: 'B'});
    expect((await todos.executor.rawQuery('SELECT key FROM __fluent_deferred_deletes')).single['key'], '1');
  });
}
