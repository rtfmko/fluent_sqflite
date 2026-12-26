// The load described once on the route: refreshAfter, refresh, the screen status.
@Timeout(Duration(seconds: 30))
library;

import 'dart:async';
import 'dart:ui' show AppLifecycleState;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart' show Sqflite;

import '../../helpers/query_counter.dart';
import 'offline_models.dart';
import 'sync_todo_models.dart';

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late TodoProvider todos;
  FluentAutoSync? sync;
  int pulls = 0;
  Completer<void>? holdPull;
  List<Todo> server = [];
  final List<StreamSubscription<Object?>> open = [];

  Future<FluentPullResult<Todo>> onPull(FluentPullRequest r) async {
    pulls++;
    final List<Todo> now = List.of(server);
    await holdPull?.future;
    return FluentPullResult(items: now, serverTime: FluentClock.now());
  }

  setUp(() async {
    pulls = 0;
    holdPull = null;
    server = [Todo(id: 1, title: 'a')];
    db = FluentTestDb(persistent: true);
    todos = TodoProvider();
    await db.open([todos]);
  });
  tearDown(() async {
    for (final StreamSubscription<Object?> s in open) {
      await s.cancel();
    }
    open.clear();
    await sync?.stop();
    sync = null;
    await db.close();
  });

  Future<void> start({Duration? after = const Duration(minutes: 5), FluentReachability? reachability, Duration? pullEvery, bool push = false}) async {
    sync = await FluentDb.autoSync(
      () => FluentSyncSetup(
        groups: const [],
        stableFor: Duration.zero,
        reachability: reachability,
        pullEvery: pullEvery,
        routes: [FluentRoute.state<Todo>(refreshAfter: after, onPull: onPull, window: hold, onPush: push ? (b) async => const FluentPushResult.accepted() : null)],
      ),
    );
    await db.settle();
  }

  /// The last list a watch showed.
  List<String> Function() watching(Stream<List<Todo>> stream) {
    List<String> last = const ['nothing yet'];
    open.add(stream.listen((l) => last = [for (final Todo t in l) t.title]));
    return () => last;
  }

  /// The last status.
  FluentSyncStatus Function() status() {
    FluentSyncStatus? last;
    open.add(todos.watchSyncStatus().listen((s) => last = s));
    return () => last!;
  }

  Future<void> until(FutureOr<bool> Function() done) async {
    for (int i = 0; i < 400; i++) {
      if (await done()) return;
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    fail('it never happened');
  }

  group('refreshAfter', () {
    test('a table never loaded loads at the start; young rows are not asked for again, by a trigger or a new screen', () async {
      await start();
      expect(pulls, 1);
      final List<String> Function() shown = watching(todos.watch(orderBy: 'id'));
      await db.settle();
      expect('${shown()} $pulls', '[a] 1');
      await sync!.handleLifecycle(AppLifecycleState.paused);
      await sync!.handleLifecycle(AppLifecycleState.resumed);
      await db.settle();
      expect(pulls, 1);
    });

    test('the age survives a restart of the app', () async {
      await start();
      await sync!.stop();
      await db.restart([todos = TodoProvider()]);
      db.clock.advance(const Duration(minutes: 4));
      await start();
      watching(todos.watch());
      await db.settle();
      expect(pulls, 1);
      await sync!.stop();
      db.clock.advance(const Duration(minutes: 1));
      await start();
      expect(pulls, 2);
    });

    test('a clock set back makes the rows old, not young for years', () async {
      await start();
      db.clock.advance(const Duration(days: -3));
      watching(todos.watch());
      await until(() => pulls == 2);
      await db.settle();
      expect(pulls, 2);
    });

    test('old rows show at once and are loaded behind them when a screen opens', () async {
      await start();
      await sync!.handleLifecycle(AppLifecycleState.paused);
      db.clock.advance(const Duration(minutes: 6));
      await sync!.stop();
      server = [Todo(id: 1, title: 'b')];
      holdPull = Completer<void>();
      await start();
      final List<String> Function() shown = watching(todos.watch());
      await until(() => shown().length == 1 && shown().single == 'a');
      expect(shown(), ['a']);
      holdPull!.complete();
      await until(() => shown().single == 'b');
      expect(pulls, 2, reason: 'the start and the screen are one request');
    });

    test('while a screen is open the rows are loaded again when they get old; without one they are not', () async {
      await start();
      db.clock.advance(const Duration(minutes: 30));
      await db.settle();
      expect(pulls, 1, reason: 'nobody looks');
      final List<String> Function() shown = watching(todos.watch());
      await until(() => pulls == 2);
      await db.settle();
      server = [Todo(id: 1, title: 'c')];
      db.clock.advance(const Duration(minutes: 4));
      await db.settle();
      expect(pulls, 2);
      db.clock.advance(const Duration(minutes: 1, seconds: 1));
      await until(() => shown().single == 'c');
      expect(pulls, 3);
      await open.removeLast().cancel();
      db.clock.advance(const Duration(hours: 1));
      await db.settle();
      expect(pulls, 3);
    });

    test('ten screens are one request', () async {
      await start();
      db.clock.advance(const Duration(minutes: 6));
      for (int i = 0; i < 10; i++) {
        watching(todos.watch(where: FluentFilter.eq('title', '$i')));
      }
      await db.settle();
      expect(pulls, 2);
    });

    test('the shortest time of the route and the open screens counts, and goes with its screen', () async {
      await start();
      watching(todos.watch(refreshAfter: const Duration(hours: 9)));
      watching(todos.watch(refreshAfter: const Duration(minutes: 1)));
      await db.settle();
      db.clock.advance(const Duration(minutes: 1, seconds: 1));
      await until(() => pulls == 2);
      await db.settle();
      await open.removeLast().cancel();
      db.clock.advance(const Duration(minutes: 2));
      await db.settle();
      expect(pulls, 2, reason: 'only the 5 min of the route are left');
      db.clock.advance(const Duration(minutes: 4));
      await until(() => pulls == 3);
    });

    test('watchById, watchValue and the static calls take it too, on a route without a time', () async {
      await start(after: null);
      expect(pulls, 1);
      const Duration minute = Duration(minutes: 1);
      final List<Stream<Object?> Function()> calls = [
        () => todos.watchById(1, refreshAfter: minute),
        () => todos.watchValue(() => todos.count(), refreshAfter: minute),
        () => FluentDb.watch<Todo>(refreshAfter: minute),
        () => FluentDb.watchById<Todo>(1, refreshAfter: minute),
        () => FluentDb.watchValue<Todo, int>(() => todos.count(), refreshAfter: minute),
      ];
      int expected = 1;
      for (final Stream<Object?> Function() call in calls) {
        db.clock.advance(const Duration(minutes: 2));
        await db.settle();
        expect(pulls, expected, reason: 'nobody looks');
        final StreamSubscription<Object?> s = call().listen((_) {});
        await until(() => pulls == expected + 1);
        await db.settle();
        expected++;
        await s.cancel();
      }
    });

    test('zero: every screen loads, but an open one does not load in a circle', () async {
      await start(after: Duration.zero);
      final int before = pulls;
      watching(todos.watch());
      await until(() => pulls == before + 1);
      await db.settle();
      db.clock.advance(const Duration(hours: 1));
      await db.settle();
      expect(pulls, before + 1);
      watching(todos.watch());
      await until(() => pulls == before + 2);
    });

    test('a tiny time never loads more than once a second', () async {
      await start(after: const Duration(milliseconds: 1));
      watching(todos.watch());
      await db.settle();
      final int before = pulls;
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(pulls, before);
    });

    test('changed at run time: open screens follow at once, null gives the table back to pullMinInterval', () async {
      await start(after: null);
      watching(todos.watch());
      db.clock.advance(const Duration(minutes: 10));
      await db.settle();
      expect(pulls, 1);
      sync!.setRefreshAfter<Todo>(const Duration(minutes: 5));
      await until(() => pulls == 2);
      await db.settle();
      sync!.setRefreshAfter<Todo>(null);
      db.clock.advance(const Duration(hours: 2));
      await db.settle();
      expect(pulls, 2);
      expect(() => sync!.setRefreshAfter<Order>(Duration.zero), throwsA(isA<FluentArgumentException>()));
    });

    test('it takes the place of pullEvery for its table', () async {
      await start(after: const Duration(days: 1), pullEvery: const Duration(minutes: 10));
      for (int i = 0; i < 5; i++) {
        db.clock.advance(const Duration(minutes: 11));
        await db.settle();
      }
      expect(pulls, 1);
    });

    test('syncNow loads however young the rows are; leaving the app does not', () async {
      await start(push: true);
      await sync!.syncNow();
      expect(pulls, 2);
      await todos.save(Todo(id: 7, title: 'mine'));
      await sync!.handleLifecycle(AppLifecycleState.paused);
      expect((pulls, await todos.pendingChanges()), (2, 0));
    });

    test('back online the old rows of an open screen are loaded, by the probe alone', () async {
      final StreamController<bool> net = StreamController<bool>.broadcast();
      addTearDown(net.close);
      await start();
      final List<String> Function() shown = watching(todos.watch());
      final FluentSyncStatus Function() now = status();
      await db.settle();
      db.network.offline();
      server = [Todo(id: 1, title: 'after')];
      db.clock.advance(const Duration(minutes: 6));
      await until(() => now().offline);
      expect('${shown()} $pulls', '[a] 1', reason: 'the rows on the device stay on the screen');
      db.network.online();
      await db.settle();
      db.clock.advance(const Duration(minutes: 3));
      await until(() => shown().single == 'after');
      await until(() => !now().offline);
      expect(pulls, 2);
    });

    test('a failing server is asked with growing pauses, not in a circle', () async {
      await start();
      db.clock.advance(const Duration(minutes: 6));
      db.network.serverDown();
      watching(todos.watch());
      await db.settle();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(db.network.failed, 1);
      for (int i = 0; i < 5; i++) {
        watching(todos.watch());
      }
      await db.settle();
      expect(db.network.failed, 1, reason: 'new screens wait out the pause too');
      db.network.online();
      db.clock.advance(const Duration(minutes: 1));
      await until(() => pulls == 2);
    });

    test('an emptied table is old', () async {
      await start();
      await todos.clearTable();
      final List<String> Function() shown = watching(todos.watch());
      await until(() => shown().length == 1 && shown().single == 'a');
      expect(pulls, 2);
    });

    test('without auto sync a watch works as ever', () async {
      await todos.save(Todo(id: 5, title: 'local'));
      final List<String> Function() shown = watching(todos.watch(refreshAfter: Duration.zero));
      await db.settle();
      expect('${shown()} $pulls', '[local] 0');
      await start(after: null);
      expect(pulls, 1);
    });

    test('a file of dev.8.4 gets the new column with its first load, a worker leaves it alone', () async {
      await start();
      await sync!.stop();
      Future<void> old() => todos.bookkeeping((ex) async {
        await ex.execute('DROP TABLE __fluent_sync_state');
        await ex.execute('CREATE TABLE __fluent_sync_state (tbl TEXT PRIMARY KEY, last_pull INTEGER, cursor TEXT, cursor_page INTEGER, cursor_time INTEGER)');
      }, write: true);
      await old();
      expect((await todos.pullState()).loadedAt, null);
      await db.restart([todos = TodoProvider()]);
      await start();
      expect((await todos.pullState()).loadedAt, isNotNull);
      expect(pulls, 2);
      await sync!.stop();
      await old();
      await db.restart([todos = TodoProvider()]); // a new connection: what it knew about the file is forgotten
      FluentLifecycleHooks.workerMode = true;
      addTearDown(() => FluentLifecycleHooks.workerMode = false);
      await todos.syncWithServer(strategy: FluentSyncStrategy.pull, onPull: onPull);
      FluentLifecycleHooks.workerMode = false;
      expect((await todos.pullState()).since, isNotNull);
      final int columns = Sqflite.firstIntValue(await todos.bookkeeping((ex) => ex.rawQuery("SELECT COUNT(*) FROM pragma_table_info('__fluent_sync_state')"), write: false))!;
      expect(columns, 5);
    });
  });

  test('the loads of old rows cost a few statements each, an idle screen none', () async {
    final QueryCounter counter = await QueryCounter.install();
    addTearDown(counter.uninstall);
    await db.restart([todos = TodoProvider()]);
    await start();
    watching(todos.watch());
    await db.settle();
    counter.reset();
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(counter.statements, isEmpty, reason: 'nothing polls');
    db.clock.advance(const Duration(minutes: 6));
    await until(() => pulls == 2);
    await db.settle();
    expect(counter.statements.length, lessThan(45), reason: counter.statements.join('\n'));
    expect(counter.statements.where((q) => q.contains('sqlite_master')), isEmpty);
  });

  test('a worker loads old and young rows alike, and the app then knows how young they are', () async {
    await start();
    await sync!.stop();
    await FluentDb.close();
    final FluentSyncRunReport r = await FluentDb.runSync(
      () => FluentSyncSetup(groups: [FluentGroup(dbKey: FluentDbKey(db.name), providerList: [TodoProvider()])], routes: [FluentRoute.state<Todo>(refreshAfter: const Duration(hours: 9), onPull: onPull)]),
    );
    expect((r.errors.length, pulls), (0, 2));
    await db.restart([todos = TodoProvider()]);
    await start();
    watching(todos.watch());
    await db.settle();
    expect(pulls, 2);
  });

  test('a screen that shows related rows keeps their tables fresh by the times of their own routes', () async {
    int baskets = 0, lines = 0;
    final SyncedBaskets b = SyncedBaskets();
    await db.restart([b, SyncedLines()]);
    sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], routes: [
      FluentRoute.state<Basket>(refreshAfter: const Duration(hours: 1), onPull: (r) async => FluentPullResult(items: [if (baskets++ == 0) Basket(id: 1, name: 'b')])),
      FluentRoute.state<Line>(refreshAfter: const Duration(minutes: 5), onPull: (r) async => FluentPullResult(items: [if (lines++ < 0) Line(title: '')])),
    ]));
    await db.settle();
    open.add(b.watch(refreshAfter: const Duration(minutes: 30)).listen((_) {}));
    await db.settle();
    db.clock.advance(const Duration(minutes: 6));
    await until(() => lines == 2);
    await db.settle();
    expect(baskets, 1);
    db.clock.advance(const Duration(minutes: 25));
    await until(() => baskets == 2);
  });

  group('refresh', () {
    test('loads young rows, tells what it did, and is one request for all who ask', () async {
      await start();
      server.add(Todo(id: 2, title: 'b'));
      holdPull = Completer<void>();
      final List<Future<FluentSyncResult<Todo>>> calls = [todos.refresh(), FluentDb.refresh<Todo>(), todos.refresh()];
      await db.settle();
      holdPull!.complete();
      final List<FluentSyncResult<Todo>> done = await Future.wait(calls);
      expect(done.every((r) => r.isSuccess && r.pulled == 2), true);
      expect((pulls, await todos.count()), (2, 2));
    });

    test('shares the pull of a running sync', () async {
      await start(push: true);
      holdPull = Completer<void>();
      final Future<Object?> now = sync!.syncNow();
      await until(() => pulls == 2);
      final Future<FluentSyncResult<Todo>> mine = todos.refresh();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      holdPull!.complete();
      expect((await mine).isSuccess, true);
      await now;
      expect(pulls, 2);
    });

    test('does not send, and keeps a local change', () async {
      await start(push: true);
      await todos.save(Todo(id: 1, title: 'mine'));
      expect((await todos.refresh()).conflicts, 1);
      expect((await todos.pendingChanges(), (await todos.findById(1))!.title), (1, 'mine'));
    });

    test('fails without a network, a route or auto sync, and never throws', () async {
      final FluentSyncResult<Todo> none = await todos.refresh();
      expect(none.isSuccess, false);
      expect((none.error! as FluentException).hint, contains('autoSync'));
      await start();
      db.network.offline();
      final FluentSyncResult<Todo> off = await todos.refresh();
      expect(off.isSuccess, false);
      db.network.online();
      expect((await todos.refresh()).isSuccess, true);
    });

    test('a success after an outage sends what waited', () async {
      await start(push: true);
      db.network.offline();
      await todos.save(Todo(id: 3, title: 'x'));
      await sync!.syncNow();
      expect(await todos.pendingChanges(), 1);
      db.network.online();
      await todos.refresh();
      await sync!.syncNow();
      expect(await todos.pendingChanges(), 0);
    });

    test('inside its own onPull or a transaction it is refused instead of waiting for itself', () async {
      FluentSyncResult<Todo>? inner;
      sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], routes: [
        FluentRoute.state<Todo>(onPull: (r) async {
          inner = await todos.refresh();
          return const FluentPullResult(items: []);
        }),
      ]));
      expect((await todos.refresh().timeout(const Duration(seconds: 5))).isSuccess, true);
      expect(inner!.isSuccess, false);
      final FluentSyncResult<Todo> tx = await FluentDb.transaction(() => todos.refresh()).timeout(const Duration(seconds: 5));
      expect(tx.isSuccess, false);
    });

    test('stop drops the load in flight', () async {
      await start();
      holdPull = Completer<void>();
      final Future<FluentSyncResult<Todo>> load = todos.refresh();
      await until(() => pulls == 2);
      await sync!.stop().timeout(const Duration(seconds: 5));
      expect((await load).isCancelled, true);
      holdPull!.complete();
    });

    test('ready says no: nothing is asked', () async {
      sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], ready: () => false, routes: [FluentRoute.state<Todo>(onPull: onPull)]));
      expect(((await todos.refresh()).isSuccess, pulls), (false, 0));
    });

    test('401 stops the loads of the screens until a call works', () async {
      bool signedOut = true;
      int asked = 0;
      sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], routes: [
        FluentRoute.state<Todo>(refreshAfter: const Duration(minutes: 1), onPull: (r) async {
          asked++;
          if (signedOut) throw FluentSyncException('no', statusCode: 401);
          return onPull(r);
        }),
      ]));
      await db.settle();
      expect(asked, 1);
      watching(todos.watch());
      db.clock.advance(const Duration(hours: 1));
      await db.settle();
      expect(asked, 1);
      signedOut = false;
      expect((await todos.refresh()).isSuccess, true);
      db.clock.advance(const Duration(minutes: 2));
      await until(() => asked == 3);
    });
  });

  group('screen status', () {
    test('says refreshing, when, offline and how many wait, in one stream', () async {
      await start(push: true);
      final List<FluentSyncStatus> seen = [];
      open.add(todos.watchSyncStatus().listen(seen.add));
      await db.settle();
      final DateTime first = seen.last.refreshedAt!;
      expect((seen.last.refreshing, seen.last.offline, seen.last.pending), (false, false, 0));
      db.clock.advance(const Duration(minutes: 1));
      holdPull = Completer<void>();
      final Future<Object?> load = todos.refresh();
      await until(() => seen.last.refreshing);
      holdPull!.complete();
      await load;
      await until(() => !seen.last.refreshing && seen.last.refreshedAt!.isAfter(first));
      db.network.offline();
      await todos.save(Todo(id: 9, title: 'w'));
      await todos.refresh();
      await until(() => seen.last.offline && seen.last.pending == 1);
      expect(seen.last.refreshedAt!.isAfter(first), true, reason: 'the time of the last good load stays');
      db.network.online();
      await sync!.syncNow();
      await until(() => !seen.last.offline && seen.last.pending == 0);
    });

    test('a push alone is no refresh; without auto sync the last call tells about the network', () async {
      final List<FluentSyncStatus> seen = [];
      open.add(todos.watchSyncStatus().listen(seen.add));
      await todos.save(Todo(id: 1, title: 'x'));
      await todos.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (b) async => const FluentPushResult.accepted());
      await db.settle();
      expect((seen.any((s) => s.refreshing), seen.last.refreshedAt), (false, null));
      db.network.offline();
      await todos.syncWithServer(strategy: FluentSyncStrategy.pull, onPull: onPull);
      await until(() => seen.last.offline);
      db.network.online();
      await todos.syncWithServer(strategy: FluentSyncStrategy.pull, onPull: onPull);
      await until(() => !seen.last.offline && seen.last.refreshedAt != null);
      await todos.clearTable();
      await until(() => seen.last.refreshedAt == null);
    });

    test('stats count the loads and keep the time over a restart', () async {
      await start();
      await todos.refresh();
      FluentRouteStats s = (await sync!.stats()).routes.single;
      expect((s.loads, s.lastPullAt != null), (2, true));
      await sync!.stop();
      await start();
      s = (await sync!.stats()).routes.single;
      expect((s.loads, s.lastPullAt != null), (0, true));
    });
  });
}
