// `sendUnmeteredOnly` of a route: its changes wait for a network that costs nothing, stay in the queue and show up in the
// status and the stats; the other routes go on; loads and the app's own calls are not held.
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import 'offline_models.dart';
import 'sync_todo_models.dart';

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late OrderProvider orders;
  late TodoProvider todos;
  FluentAutoSync? sync;
  final List<String> sent = [];
  bool free = false;
  int asked = 0;
  int pulls = 0;
  void Function()? onCall;

  setUp(() async {
    db = FluentTestDb(persistent: true);
    sent.clear();
    free = false;
    asked = pulls = 0;
    onCall = null;
    orders = OrderProvider();
    todos = TodoProvider();
    await db.open([orders, todos]);
  });
  tearDown(() async {
    await sync?.stop();
    sync = null;
    await db.close();
  });

  bool check() {
    asked++;
    return free;
  }

  FluentRoute heavy({FluentWindow window = hold, int concurrency = 1}) => FluentRoute.event<Order>('heavy',
      when: (o, n) => true, window: window, concurrency: concurrency, sendUnmeteredOnly: true, send: FluentSend.one((e) async {
    sent.add('heavy:${e.model!.id}');
    onCall?.call();
    return const FluentSendResult.sent();
  }));

  FluentRoute light() => FluentRoute.event<Todo>('light', when: (o, n) => true, window: hold, send: FluentSend.one((e) async {
    sent.add('light:${e.model!.id}');
    return const FluentSendResult.sent();
  }));

  FluentRoute mirrored({bool pull = false, int? batchSize = 500}) => FluentRoute.state<Todo>(
    window: hold,
    batchSize: batchSize,
    sendUnmeteredOnly: true,
    onPush: (b) async {
      sent.add('push:${b.changed.map((t) => t.id).join(',')}');
      onCall?.call();
      return const FluentPushResult.accepted();
    },
    onPull: pull
        ? (q) async {
            pulls++;
            return const FluentPullResult();
          }
        : null,
  );

  final List<int> started = [];
  Future<FluentAutoSync> start(List<FluentRoute> routes, {FutureOr<bool> Function()? unmetered, FluentReachability? reachability}) async {
    started.clear();
    return sync = await FluentDb.autoSync(
      () => FluentSyncSetup(groups: const [], stableFor: Duration.zero, routes: routes, unmetered: unmetered ?? check, reachability: reachability, onSyncStarted: (_, n) => started.add(n)),
    );
  }

  Future<void> until(bool Function() done) async {
    while (!done()) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  test('a route with the rule and no check of the network fails the start with a hint', () async {
    await expectLater(
      FluentDb.autoSync(() => FluentSyncSetup(groups: const [], routes: [heavy()])),
      throwsA(isA<FluentConfigException>().having((e) => e.hint, 'hint', contains('unmetered:'))),
    );
  });

  test('a setup without such a route needs no check', () async {
    sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], routes: [light()]));
  });

  test('on a metered network the changes wait and are counted; the other routes go on; syncNow changes nothing', () async {
    await start([heavy(), light()]);
    await orders.save(Order(id: 1, status: 'a'));
    await orders.save(Order(id: 2, status: 'a'));
    await todos.save(Todo(id: 1, title: 't'));
    final FluentSyncRunReport report = await sync!.syncNow();
    expect(sent, ['light:1']);
    expect((report.sent, report.waiting, report.waitingForUnmetered, report.failed, report.errors.length), (1, 3, 2, 0, 0));
    expect((sync!.current.pending, sync!.current.waitingForUnmetered), (2, 2));
    final FluentSyncStats stats = await sync!.stats();
    expect([for (final FluentRouteStats r in stats.routes) (r.route, r.waitingForUnmetered)], [('heavy', 2), ('light', 0)]);
    expect((stats.waitingForUnmetered, stats.pending, stats.conflicts), (2, 2, 0));
    expect((await sync!.entries(route: 'heavy')).map((e) => (e.status, e.attempts)), [(FluentOutboxStatus.pending, 0), (FluentOutboxStatus.pending, 0)]);
  });

  test('only held changes: no run is announced; on a free network they go once and the counts are 0', () async {
    await start([heavy()]);
    await orders.save(Order(id: 1, status: 'a'));
    await sync!.syncNow();
    expect((sent.join(' '), started.join(' ')), ('', ''));
    free = true;
    final FluentSyncRunReport report = await sync!.syncNow();
    await sync!.syncNow();
    expect((sent.join(' '), started.join(' ')), ('heavy:1', '1'));
    expect((report.waitingForUnmetered, sync!.current.waitingForUnmetered, (await sync!.stats()).waitingForUnmetered), (0, 0, 0));
  });

  test('a check that throws counts as a metered network', () async {
    await start([heavy()], unmetered: () => throw StateError('plugin gone'));
    await orders.save(Order(id: 1, status: 'a'));
    final FluentSyncRunReport report = await sync!.syncNow();
    expect((sent.join(' '), report.waitingForUnmetered), ('', 1));
  });

  test('db.network.mobileData() holds them whatever the check says, until wifi()', () async {
    free = true;
    await start([heavy()]);
    db.network.mobileData();
    await orders.save(Order(id: 1, status: 'a'));
    await sync!.syncNow();
    expect(sent, isEmpty);
    db.network.wifi();
    await sync!.syncNow();
    expect(sent, ['heavy:1']);
  });

  test('the network turns metered during a run: the calls made so far stay, the rest waits', () async {
    free = true;
    await start([heavy()]);
    for (int i = 1; i <= 4; i++) {
      await orders.save(Order(id: i, status: 'a'));
    }
    onCall = () => free = false;
    final FluentSyncRunReport report = await sync!.syncNow();
    expect((sent.join(' '), report.sent, report.waitingForUnmetered), ('heavy:1', 1, 3));
  });

  test('a mirrored table: the push waits, the load does not', () async {
    await start([mirrored(pull: true)]);
    await todos.save(Todo(id: 1, title: 't'));
    final FluentSyncRunReport report = await sync!.syncNow();
    expect((sent.join(' '), pulls, report.waitingForUnmetered, await todos.pendingChanges()), ('', 1, 1, 1));
    expect((await sync!.stats()).routes.single.waitingForUnmetered, 1);
    free = true;
    await sync!.syncNow();
    expect((sent.join(' '), await todos.pendingChanges()), ('push:1', 0));
  });

  test('a mirrored table: the network turns metered between two batches', () async {
    free = true;
    await start([mirrored(batchSize: 1)]);
    for (int i = 1; i <= 3; i++) {
      await todos.save(Todo(id: i, title: 't'));
    }
    onCall = () => free = false;
    final FluentSyncRunReport report = await sync!.syncNow();
    expect((sent.join(' '), report.sent, report.waitingForUnmetered), ('push:1', 1, 2));
  });

  test('the app\'s own syncWithServer is not held', () async {
    await start([mirrored()]);
    await todos.save(Todo(id: 1, title: 't'));
    final FluentSyncResult<Todo> r = await todos.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (b) async => const FluentPushResult.accepted());
    expect(r.pushed, 1);
  });

  test('a child of a held parent waits with it, and both go on a free network', () async {
    await sync?.stop();
    await db.close();
    db = FluentTestDb(persistent: true);
    final Baskets baskets = Baskets();
    final Lines lines = Lines();
    await db.open([baskets, lines]);
    FluentRoute event<T extends FluentStorable>(String name, {bool wifi = false}) => FluentRoute.event<T>(name, when: (o, n) => true, window: hold, sendUnmeteredOnly: wifi, send: FluentSend.one((e) async {
      sent.add(name);
      return const FluentSendResult.sent();
    }));
    await start([event<Basket>('baskets', wifi: true), event<Line>('lines')]);
    await baskets.save(Basket(id: 1, name: 'b', lines: [Line(id: 1, title: 'x')]));
    await sync!.syncNow();
    expect((sent.join(' '), sync!.current.waitingForParent, sync!.current.waitingForUnmetered), ('', 1, 1));
    free = true;
    await sync!.syncNow();
    expect(sent, ['baskets', 'lines']);
  });

  group('by itself', () {
    test('asks again only once a minute while nothing new waits, and sends then', () async {
      await start([heavy(window: FluentWindow.immediate)]);
      await orders.save(Order(id: 1, status: 'a'));
      await until(() => sync!.current.waitingForUnmetered == 1);
      await db.settle();
      final int before = asked;
      db.clock.advance(const Duration(seconds: 50));
      await db.settle();
      expect(asked, before, reason: 'not before the recheck');
      free = true;
      db.clock.advance(const Duration(seconds: 15));
      await until(() => sent.isNotEmpty);
      await db.settle();
      expect((sent.join(' '), sync!.current.waitingForUnmetered), ('heavy:1', 0));
    });

    test('a new change while held is counted when its window ends, not only at the recheck', () async {
      await start([heavy(window: FluentWindow.immediate)]);
      await orders.save(Order(id: 1, status: 'a'));
      await until(() => sync!.current.waitingForUnmetered == 1);
      await db.settle();
      await orders.save(Order(id: 2, status: 'a'));
      await until(() => sync!.current.waitingForUnmetered == 2);
      expect((sync!.current.pending, sent.join(' ')), (2, ''));
    });

    test('a reachability stream that says online again sends without waiting for the recheck', () async {
      final StreamController<bool> online = StreamController<bool>.broadcast();
      await start([heavy(window: FluentWindow.immediate)], reachability: FluentReachability.stream(online.stream));
      await orders.save(Order(id: 1, status: 'a'));
      await until(() => sync!.current.waitingForUnmetered == 1);
      await db.settle();
      free = true;
      online.add(true);
      await until(() => sent.isNotEmpty);
      await online.close();
    });
  });

  group('a background worker', () {
    FluentSyncSetup worker() => FluentSyncSetup(groups: [FluentGroup(dbKey: FluentDbKey(db.name), providerList: [OrderProvider(), TodoProvider()])], routes: [heavy(), light()], unmetered: check);

    test('keeps to the same rule, reports what waits, and sends on a free network', () async {
      await start([heavy(), light()]);
      await sync!.stop();
      await orders.save(Order(id: 1, status: 'a'));
      await todos.save(Todo(id: 1, title: 't'));
      await FluentDb.close();
      final FluentSyncRunReport first = await FluentDb.runSync(worker);
      expect((sent.join(' '), first.sent, first.waitingForUnmetered), ('light:1', 1, 1));
      final FluentSyncRunReport only = await FluentDb.runSync(worker);
      expect((only.sent, only.waitingForUnmetered, only.isEmpty), (0, 1, true));
      free = true;
      final FluentSyncRunReport last = await FluentDb.runSync(worker);
      expect((sent.join(' '), last.sent, last.waitingForUnmetered), ('light:1 heavy:1', 1, 0));
    });
  });
}
