// Work without a network: changes made while no auto sync runs reach the event routes later, a row created and deleted
// before the server heard of it is never sent, refused changes wait for the app with their reason, children wait for
// their parents, and FluentTestDb.network plays the broken network.
@Timeout(Duration(seconds: 30))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/query_counter.dart';
import 'offline_models.dart';
import 'sync_todo_models.dart';

class KeenOrder extends Order {
  KeenOrder({super.id, required super.status, this.queue = true});

  final bool? queue;

  @override
  FluentTableConfig get tableConfig => FluentTableConfig(queueBeforeSync: queue);
}

class KeenOrderProvider extends FluentProvider<KeenOrder> {
  KeenOrderProvider({this.queue = true});

  final bool? queue;

  @override
  String get tableName => 'orders';

  @override
  KeenOrder get modelSample => KeenOrder(status: '', queue: queue);

  @override
  KeenOrder fromJson(Map<String, dynamic> json) => KeenOrder(id: json['id'] as int?, status: json['status'] as String, queue: queue);
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  FluentAutoSync? sync;
  final List<String> sent = [];
  final List<String> keys = [];
  FluentSendResult Function(FluentOutboxEntry<Object?> e)? answer;

  setUp(() {
    db = FluentTestDb(persistent: true);
    sent.clear();
    keys.clear();
    answer = null;
  });
  tearDown(() async {
    await sync?.stop();
    sync = null;
    await db.close();
  });

  FluentRoute event<T extends FluentStorable>(String name, {bool Function(T? o, T? n)? when, List<String> after = const [], bool collapse = true, bool waitForParents = true, bool coalesce = false, int maxAttempts = 5}) => FluentRoute.event<T>(
    name,
    when: when ?? (o, n) => true,
    window: hold,
    after: after,
    collapse: collapse,
    waitForParents: waitForParents,
    coalesce: coalesce,
    maxAttempts: maxAttempts,
    send: FluentSend.one((e) async {
      sent.add('$name:${e.rowKey}:${e.change}');
      keys.add(e.key);
      return answer?.call(e) ?? const FluentSendResult.sent();
    }),
  );

  Future<void> start(List<FluentRoute> routes) async => sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], stableFor: Duration.zero, routes: routes));

  Future<int> outbox(FluentProvider p, [String where = '1']) async => (await p.db.rawQuery('SELECT COUNT(*) AS n FROM __fluent_outbox WHERE $where')).single['n']! as int;

  group('changes made while no auto sync runs', () {
    late OrderProvider orders;
    setUp(() => orders = OrderProvider());

    test('after the first auto sync the tables of event routes record from init on; the entries come in order, with their time and state', () async {
      await db.open([orders]);
      await start([event<Order>('r', when: (o, n) => o?.status != n?.status)]);
      await orders.save(Order(id: 1, status: 'known'));
      await sync!.syncNow();
      await sync!.stop();
      sent.clear();
      orders = OrderProvider();
      await db.restart([orders]);
      db.clock.set(DateTime.utc(2027, 1, 1, 12));
      await orders.save(Order(id: 1, status: 'a'));
      await orders.save(Order(id: 2, status: 'a'));
      await orders.save(Order(id: 1, status: 'a')); // nothing changed
      await orders.updateById(2, {'status': 'b'});
      await orders.deleteById(1);
      expect(await outbox(orders, "status = 'early'"), 4);
      db.clock.advance(const Duration(hours: 5));
      await start([event<Order>('r', when: (o, n) => o?.status != n?.status)]);
      final List<FluentOutboxEntry<Object?>> waiting = (await sync!.entries(status: FluentOutboxStatus.pending)).reversed.toList();
      expect([for (final e in waiting) '${e.rowKey}:${e.change}:${(e.model! as Order).status}'], ['1:update:a', '2:insert:a', '2:update:b', '1:delete:a']);
      expect(waiting.every((e) => e.createdAt!.toUtc() == DateTime.utc(2027, 1, 1, 12)), isTrue, reason: 'the time of the change, not of the start');
      expect(await outbox(orders, "status = 'early'"), 0);
      await sync!.syncNow();
      expect(sent, unorderedEquals(['r:1:update', 'r:2:insert', 'r:2:update', 'r:1:delete']));
      expect(keys.toSet(), hasLength(keys.length));
    });

    test('before the very first auto sync nothing is recorded, and init costs no statement more; queueBeforeSync: true records', () async {
      await db.open([orders]);
      await orders.save(Order(id: 1, status: 'a'));
      expect((await orders.db.rawQuery("SELECT name FROM sqlite_master WHERE name LIKE '__fluent_outbox%' OR name = '__fluent_event_tables'")), isEmpty);
      await start([event<Order>('r')]);
      expect(await sync!.entries(), isEmpty);
      await sync!.stop();

      final KeenOrderProvider keen = KeenOrderProvider();
      final FluentTestDb other = FluentTestDb(persistent: true);
      await other.open([keen]);
      await keen.save(KeenOrder(id: 1, status: 'a'));
      await start([event<KeenOrder>('r')]);
      await sync!.syncNow();
      expect(sent, ['r:1:insert']);
      await sync!.stop();
      sync = null;
      await other.close();
    });

    test('queueBeforeSync: false never records and drops what an earlier version recorded', () async {
      await db.open([orders]);
      await start([event<Order>('r')]);
      await sync!.stop();
      await orders.save(Order(id: 1, status: 'a'));
      expect(await outbox(orders, "status = 'early'"), 1);
      final KeenOrderProvider off = KeenOrderProvider(queue: false);
      await db.restart([off]);
      expect(await outbox(off, "status = 'early'"), 0);
      await off.save(KeenOrder(id: 2, status: 'a', queue: false));
      await start([event<KeenOrder>('r')]);
      expect(await sync!.entries(), isEmpty);
    });

    test('between stop and the next start too; a rolled-back write records nothing', () async {
      await db.open([orders]);
      await start([event<Order>('r')]);
      await sync!.stop();
      await expectLater(
        FluentDb.transaction(() async {
          await orders.save(Order(id: 1, status: 'a'));
          throw StateError('no');
        }, dbKey: db.key),
        throwsStateError,
      );
      await orders.saveAll([Order(id: 2, status: 'a'), Order(id: 3, status: 'a')]);
      await orders.deleteById(2);
      await start([event<Order>('r')]);
      await sync!.syncNow();
      expect(sent, ['r:3:insert'], reason: '2 was created and deleted before anything was sent');
    });

    test('a table that lost its event route: what it recorded is dropped, and it stops recording', () async {
      final TodoProvider todos = TodoProvider();
      await db.open([orders, todos]);
      await start([event<Order>('r'), event<Todo>('t')]);
      await sync!.stop();
      await orders.save(Order(id: 1, status: 'a'));
      await todos.save(Todo(id: 1, title: 'a'));
      await start([event<Todo>('t')]);
      expect(await outbox(orders), 1);
      await sync!.stop();
      await orders.save(Order(id: 2, status: 'a'));
      expect(await outbox(orders, "status = 'early'"), 0);
    });

    test('a database opened again without a change costs one read for the list, a write one record', () async {
      await db.open([orders]);
      await start([event<Order>('r')]);
      await sync!.stop();
      final QueryCounter counter = await QueryCounter.install();
      try {
        orders = OrderProvider();
        await db.restart([orders]);
        expect(counter.statements.where((s) => s.contains('__fluent_event_tables')), hasLength(1));
        counter.reset();
        await orders.saveAll([for (int i = 1; i <= 250; i++) Order(id: i, status: 'a')]);
      } finally {
        counter.uninstall();
      }
      await start([event<Order>('r')]);
      expect(await outbox(orders, "status = 'pending'"), 250, reason: 'more than one page of records');
    });

    test('changes that wait for an auto sync for over a month raise an issue with a way out', () async {
      await db.open([orders]);
      await start([event<Order>('r')]);
      await sync!.stop();
      await orders.save(Order(id: 1, status: 'a'));
      await db.restart([OrderProvider()]);
      expect(db.issues.where((i) => i.subject == 'queueBeforeSync'), isEmpty);
      db.clock.advance(const Duration(days: 31));
      await db.restart([OrderProvider()]);
      await db.settle();
      expect(db.issues.where((i) => i.subject == 'queueBeforeSync'), hasLength(1));
    });
  });

  group('created and deleted before the server heard of it', () {
    late OrderProvider orders;
    setUp(() async {
      orders = OrderProvider();
      await db.open([orders]);
    });

    test('event routes: nothing is sent, also of routes joined by after; a journal keeps every step', () async {
      await start([event<Order>('a'), event<Order>('b', after: const ['a']), event<Order>('log', collapse: false)]);
      await orders.save(Order(id: 1, status: 'x'));
      await orders.updateById(1, {'status': 'y'});
      await orders.save(Order(id: 2, status: 'x'));
      await orders.deleteById(1);
      await sync!.syncNow();
      expect(sent.where((s) => !s.startsWith('log')), unorderedEquals(['a:2:insert', 'b:2:insert']));
      expect(sent.where((s) => s.startsWith('log:1')), ['log:1:insert', 'log:1:update', 'log:1:delete']);
    });

    test('a lost answer: the server may have the row, so the deletion is sent', () async {
      await start([event<Order>('a')]);
      await orders.save(Order(id: 1, status: 'x'));
      db.network.loseAnswers();
      await sync!.syncNow();
      db.network.online();
      await orders.deleteById(1);
      await sync!.syncNow();
      expect(sent, ['a:1:insert', 'a:1:insert', 'a:1:delete']);
      expect(keys[0], keys[1]);
    });

    for (final bool coalesce in [false, true]) {
      test('an entry whose answer was lost and that was refused at the next try is still known (coalesce: $coalesce)', () async {
        await start([event<Order>('a', coalesce: coalesce)]);
        await orders.save(Order(id: 1, status: 'x'));
        db.network.loseAnswers(calls: 1);
        await sync!.syncNow();
        answer = (_) => const FluentSendResult.rejected('no');
        await sync!.syncNow();
        await sync!.retryFailed();
        answer = null;
        await orders.deleteById(1);
        await sync!.syncNow();
        expect(sent.last, 'a:1:delete');
      });
    }

    test('a refused creation goes away with the row; created again under the same key it is sent', () async {
      await start([event<Order>('a')]);
      answer = (_) => const FluentSendResult.rejected('no');
      await orders.save(Order(id: 1, status: 'x'));
      await sync!.syncNow();
      answer = null;
      sent.clear();
      await orders.deleteById(1);
      await sync!.syncNow();
      expect(sent, isEmpty);
      expect((await sync!.stats()).dead, 0);
      await orders.save(Order(id: 1, status: 'z'));
      await sync!.syncNow();
      expect(sent, ['a:1:insert']);
    });

    test('a rolled-back deletion keeps the entries', () async {
      await start([event<Order>('a')]);
      await orders.save(Order(id: 1, status: 'x'));
      await expectLater(
        FluentDb.transaction(() async {
          await orders.deleteById(1);
          throw StateError('no');
        }, dbKey: db.key),
        throwsStateError,
      );
      await sync!.syncNow();
      expect(sent, ['a:1:insert']);
    });

    test('a thousand rows deleted at once ask for their entries in chunks, not one by one', () async {
      await start([event<Order>('a')]);
      await orders.saveAll([for (int i = 1; i <= 1000; i++) Order(id: i, status: 'x')]);
      final QueryCounter counter = await QueryCounter.install();
      try {
        await sync!.stop();
        await db.restart([orders = OrderProvider()]);
        await start([event<Order>('a')]);
        counter.reset();
        await orders.deleteWhere(FluentFilter.empty);
        expect(counter.statements.where((s) => s.startsWith('SELECT id, row_key')).length, lessThanOrEqualTo(2));
      } finally {
        counter.uninstall();
      }
      expect(await sync!.entries(), isEmpty);
    });
  });

  group('refused changes of a synced table', () {
    late TodoProvider todos;
    setUp(() async {
      todos = TodoProvider();
      await db.open([todos]);
    });

    Future<List<int>> push({Map<Object, String> reasons = const {}, List<Object> rejected = const []}) async {
      final List<int> got = [];
      await todos.syncWithServer(
        strategy: FluentSyncStrategy.push,
        onPush: (b) async {
          got.addAll(b.changed.map((t) => t.id!));
          return FluentPushResult.accepted(rejected: rejected, reasons: reasons);
        },
      );
      return got;
    }

    test('they keep their values, are listed with reason and time, and go again only after a change', () async {
      db.clock.set(DateTime.utc(2027, 1, 2));
      await todos.saveAll([Todo(id: 1, title: 'a'), Todo(id: 2, title: 'b'), Todo(id: 3, title: 'c')]);
      expect(await push(reasons: {1: 'title is taken'}, rejected: [2]), [1, 2, 3]);
      final List<FluentRejectedChange<Todo>> refused = await todos.rejectedChanges();
      expect([for (final r in refused) (r.model.title, r.reason, r.isNew, r.rejectedAt.toUtc())], [('a', 'title is taken', true, DateTime.utc(2027, 1, 2)), ('b', 'rejected by the server', true, DateTime.utc(2027, 1, 2))]);
      expect(await push(), isEmpty);
      await todos.save(Todo(id: 1, title: 'a2'));
      expect((await todos.pendingChanges(), (await todos.rejectedChanges()).length), (1, 1));
      expect(await push(), [1]);
      expect(await todos.retryRejected(keys: [1, 99]), 0, reason: '1 is synced, 99 does not exist');
      expect(await todos.retryRejected(keys: [2]), 1);
      expect(await push(), [2]);
      expect(await todos.rejectedChanges(), isEmpty);
    });

    test('dropRejected: a new row goes, a known one counts as synced, a server row takes its place', () async {
      await todos.saveAll([Todo(id: 1, title: 'a'), Todo(id: 2, title: 'b')]);
      await push();
      await todos.saveAll([Todo(id: 1, title: 'a2'), Todo(id: 2, title: 'b2'), Todo(id: 3, title: 'new')]);
      await push(rejected: [1, 2, 3]);
      expect(await todos.dropRejected(1), isTrue);
      expect(await todos.dropRejected(2, server: Todo(id: 2, title: 'server')), isTrue);
      expect(await todos.dropRejected(3), isTrue);
      expect(await todos.dropRejected(3), isFalse);
      expect([for (final Todo t in await todos.find(orderBy: 'id')) t.title], ['a2', 'server']);
      expect((await todos.pendingChanges(), (await todos.rejectedChanges()).length), (0, 0), reason: 'and no deletion of 3 is sent');
    });

    test('an edit made while the refusing push runs goes again by itself', () async {
      await todos.save(Todo(id: 1, title: 'a'));
      await todos.syncWithServer(
        strategy: FluentSyncStrategy.push,
        onPush: (b) async {
          await todos.save(Todo(id: 1, title: 'better'));
          return const FluentPushResult.accepted(rejected: [1]);
        },
      );
      expect((await todos.pendingChanges(), (await todos.rejectedChanges()).length), (1, 0));
    });

    test('deleting a refused new row tells the server nothing; after a lost answer it does', () async {
      await todos.saveAll([Todo(id: 1, title: 'a'), Todo(id: 2, title: 'b')]);
      db.network.loseAnswers(calls: 1);
      await todos.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (b) async => const FluentPushResult.accepted());
      await todos.save(Todo(id: 3, title: 'c'));
      await push(rejected: [1, 2, 3]);
      await todos.deleteWhere(FluentFilter.empty);
      final List<Object> told = [];
      await todos.syncWithServer(
        strategy: FluentSyncStrategy.push,
        onPush: (b) async {
          told.addAll(b.deletedKeys);
          return const FluentPushResult.accepted();
        },
      );
      expect(told, unorderedEquals([1, 2]));
    });

    test('watchSyncStatus and the engine show them: stats, onError, entries, retry and discard', () async {
      final List<FluentSyncError> errors = [];
      bool refuse = true;
      sync = await FluentDb.autoSync(
        () => FluentSyncSetup(
          groups: const [],
          stableFor: Duration.zero,
          onError: errors.add,
          routes: [FluentRoute.state<Todo>(window: hold, onPush: (b) async => FluentPushResult.accepted(reasons: {if (refuse) for (final Todo t in b.changed) t.id!: 'bad ${t.id}'}))],
        ),
      );
      final List<int> seen = [];
      final StreamSubscription<FluentSyncStatus> sub = todos.watchSyncStatus().listen((s) => seen.add(s.rejected));
      await todos.saveAll([Todo(id: 1, title: 'a'), Todo(id: 2, title: 'b')]);
      final FluentSyncRunReport r = await sync!.syncNow();
      expect((r.sent, r.dead), (0, 2));
      expect(errors.single.toString(), allOf(contains('bad 1'), contains('bad 2')));
      final FluentSyncStats s = await sync!.stats();
      expect((s.pending, s.dead), (0, 2));
      await db.settle();
      expect(seen.last, 2);
      final Map<Object?, FluentOutboxEntry<Object?>> by = {for (final e in await sync!.entries(status: FluentOutboxStatus.dead)) e.rowKey: e};
      expect(by[1]!.lastError, 'bad 1');
      refuse = false;
      expect(await sync!.retry(by[1]!), isTrue);
      expect(await sync!.discard(by[2]!), isTrue);
      await sync!.syncNow();
      expect((await todos.find()).map((t) => t.id), [1]);
      expect((await todos.pendingChanges(), (await todos.rejectedChanges()).length), (0, 0));
      await db.settle();
      expect(seen.last, 0);
      await sub.cancel();
    });

    test('the reason outlives keepDead while the row is refused', () async {
      sync = await FluentDb.autoSync(
        () => FluentSyncSetup(groups: const [], stableFor: Duration.zero, routes: [FluentRoute.state<Todo>(window: hold, onPush: (b) async => FluentPushResult.accepted(reasons: {for (final Todo t in b.changed) t.id!: 'why'}))]),
      );
      await todos.save(Todo(id: 1, title: 'a'));
      await sync!.syncNow();
      db.clock.advance(const Duration(days: 400));
      await sync!.syncNow();
      expect((await todos.rejectedChanges()).single.reason, 'why');
    });
  });

  group('children wait for their parent: rows', () {
    late SyncedBaskets baskets;
    late SyncedLines lines;
    setUp(() async {
      baskets = SyncedBaskets();
      lines = SyncedLines();
      await db.open([baskets, lines]);
    });

    Set<Object> refuse = {};
    Future<void> startState({bool wait = true}) => start([
      // The children first: the engine puts the parents before them.
      FluentRoute.state<Line>(window: hold, onPush: (b) async {
        sent.addAll([for (final Line l in b.changed) 'line ${l.id}']);
        return const FluentPushResult.accepted();
      }),
      FluentRoute.state<Basket>(window: hold, waitForParents: wait, onPush: (b) async {
        sent.addAll([for (final Basket l in b.changed) 'basket ${l.id}']);
        return FluentPushResult.accepted(rejected: [for (final Basket l in b.changed) if (refuse.contains(l.id)) l.id!]);
      }),
    ]);

    test('parents go first in the same run; the lines of a refused basket wait, the rest goes on; a correction frees them', () async {
      refuse = {1};
      await startState();
      await baskets.save(Basket(id: 1, name: 'a', lines: [Line(id: 11, title: 'x'), Line(id: 12, title: 'y')]));
      await baskets.save(Basket(id: 2, name: 'b', lines: [Line(id: 21, title: 'z')]));
      await sync!.syncNow();
      expect(sent, ['basket 1', 'basket 2', 'line 21']);
      final FluentSyncStats s = await sync!.stats();
      expect((s.waitingForParent, s.pending, s.dead), (2, 2, 1));
      expect(sync!.current.waitingForParent, 2);
      refuse = {};
      sent.clear();
      await baskets.updateById(1, {'name': 'better'});
      await sync!.syncNow();
      expect(sent, ['basket 1', 'line 11', 'line 12']);
      expect((await sync!.stats()).waitingForParent, 0);
    });

    test('a refused edit of a basket the server has holds no line', () async {
      refuse = {};
      await startState();
      await baskets.save(Basket(id: 1, name: 'a', lines: [Line(id: 11, title: 'x')]));
      await sync!.syncNow();
      refuse = {1};
      sent.clear();
      await baskets.updateById(1, {'name': 'bad'});
      await lines.updateById(11, {'title': 'x2'});
      await sync!.syncNow();
      expect(sent, ['basket 1', 'line 11']);
    });

    test('waitForParents: false on the parents: the lines go', () async {
      refuse = {1};
      await startState(wait: false);
      await baskets.save(Basket(id: 1, name: 'a', lines: [Line(id: 11, title: 'x')]));
      await sync!.syncNow();
      expect(sent, contains('line 11'));
    });

    test('syncWithServer without routes: only a refused parent holds its lines', () async {
      Future<List<int>> pushLines() async {
        final List<int> got = [];
        await lines.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (b) async {
          got.addAll(b.changed.map((l) => l.id!));
          return const FluentPushResult.accepted();
        });
        return got;
      }

      await baskets.save(Basket(id: 1, name: 'a', lines: [Line(id: 11, title: 'x')]));
      await baskets.save(Basket(id: 2, name: 'b', lines: [Line(id: 21, title: 'x')]));
      await baskets.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (b) async => const FluentPushResult.accepted(rejected: [1]));
      expect(await pushLines(), [21]);
      await baskets.save(Basket(id: 3, name: 'c', lines: [Line(id: 31, title: 'x')]));
      expect(await pushLines(), [31], reason: 'nobody knows when basket 3 goes');
    });
  });

  test('children wait for their parent: a tree in one table stops below a refused node, at any depth', () async {
    final Leaves leaves = Leaves();
    await db.open([leaves]);
    final Leaf root = Leaf(id: 1, name: 'root');
    final Leaf two = Leaf(id: 2, name: 'two', parent: root);
    await leaves.saveAll([root, two, Leaf(id: 3, name: 'three', parent: two), Leaf(id: 4, name: 'other')]);
    Future<List<int>> push(List<Object> rejected) async {
      final List<int> got = [];
      await leaves.syncWithServer(strategy: FluentSyncStrategy.push, batchSize: 1, onPush: (b) async {
        got.addAll(b.changed.map((l) => l.id!));
        return FluentPushResult.accepted(rejected: rejected);
      });
      return got;
    }

    expect(await push([1]), [1, 4]);
    expect(await leaves.pendingChanges(), 2);
    await leaves.retryRejected();
    expect(await push([]), [1, 2, 3]);
  });

  group('children wait for their parent: event entries', () {
    late Baskets baskets;
    late Lines lines;
    setUp(() async {
      baskets = Baskets();
      lines = Lines();
      await db.open([baskets, lines]);
    });

    Future<int> waits() async => (await baskets.db.rawQuery('SELECT COUNT(*) AS n FROM __fluent_outbox_waits')).single['n']! as int;

    test('in one run the parent goes first; a refused parent holds only its own children', () async {
      answer = (e) => e.table == 'baskets' && e.rowKey == 1 ? const FluentSendResult.rejected('no') : const FluentSendResult.sent();
      await start([event<Line>('l'), event<Basket>('b')]);
      await baskets.save(Basket(id: 1, name: 'a', lines: [Line(id: 11, title: 'x')]));
      await baskets.save(Basket(id: 2, name: 'b', lines: [Line(id: 21, title: 'x')]));
      await sync!.syncNow();
      expect(sent.toSet(), {'b:1:insert', 'b:2:insert', 'l:21:insert'});
      expect(sent.indexOf('b:2:insert'), lessThan(sent.indexOf('l:21:insert')));
      expect((await sync!.stats()).waitingForParent, 1);
      answer = null;
      sent.clear();
      await sync!.retryFailed();
      await sync!.syncNow();
      expect(sent, ['b:1:insert', 'l:11:insert']);
      expect((await sync!.stats()).pending, 0);
    });

    test('deleting the basket offline: neither it nor its lines are sent, no wait is left behind', () async {
      await start([event<Line>('l'), event<Basket>('b')]);
      await baskets.save(Basket(id: 1, name: 'a', lines: [Line(id: 11, title: 'x')]));
      expect(await waits(), 1);
      await baskets.deleteById(1);
      await sync!.syncNow();
      expect(sent, isEmpty);
      expect((await sync!.stats()).pending, 0);
    });

    test('a parent the server has costs no wait; waitForParents: false never waits', () async {
      await start([event<Line>('l'), event<Basket>('b')]);
      await baskets.save(Basket(id: 1, name: 'a'));
      await sync!.syncNow();
      await baskets.save(Basket(id: 1, name: 'a', lines: [Line(id: 11, title: 'x')]));
      expect(await waits(), 0);
      await sync!.stop();
      await start([event<Line>('l', waitForParents: false), event<Basket>('b')]);
      await baskets.save(Basket(id: 2, name: 'a', lines: [Line(id: 21, title: 'x')]));
      expect(await waits(), 0);
    });

    test('changes made before auto sync get the same waits', () async {
      await start([event<Line>('l'), event<Basket>('b')]);
      await sync!.stop();
      await baskets.save(Basket(id: 1, name: 'a', lines: [Line(id: 11, title: 'x')]));
      await start([event<Line>('l'), event<Basket>('b')]);
      expect(await waits(), 1);
      await sync!.syncNow();
      expect(sent, ['b:1:insert', 'l:11:insert']);
    });
  });

  test('event lines wait for a basket a state route pushes', () async {
    final SyncedBaskets baskets = SyncedBaskets();
    await db.open([baskets, Lines()]);
    bool refuse = true;
    await start([
      event<Line>('l'),
      FluentRoute.state<Basket>(window: hold, onPush: (b) async => FluentPushResult.accepted(rejected: [if (refuse) for (final Basket x in b.changed) x.id!])),
    ]);
    await baskets.save(Basket(id: 1, name: 'a', lines: [Line(id: 11, title: 'x')]));
    await sync!.syncNow();
    expect((sent.length, (await sync!.stats()).waitingForParent), (0, 1));
    refuse = false;
    await baskets.retryRejected();
    await sync!.syncNow();
    expect(sent, ['l:11:insert']);
  });

  test('event rows of a tree: the children of one saveAll wait in order; two rows that point at each other are sent', () async {
    final EventLeaves leaves = EventLeaves();
    await db.open([leaves]);
    await start([event<Leaf>('n')]);
    final Leaf one = Leaf(id: 1, name: 'one');
    await leaves.saveAll([Leaf(id: 2, name: 'two', parent: one), Leaf(id: 3, name: 'three', parent: Leaf(id: 2, name: 'two', parent: one))]);
    for (int i = 0; i < 4; i++) {
      await sync!.syncNow();
    }
    expect([for (final String s in sent) if (s.endsWith('insert')) s], ['n:1:insert', 'n:2:insert', 'n:3:insert']);
    sent.clear();
    await leaves.save(Leaf(id: 8, name: 'eight'));
    await leaves.save(Leaf(id: 9, name: 'nine', parent: Leaf(id: 8, name: 'eight')));
    await leaves.save(Leaf(id: 8, name: 'eight!', parent: Leaf(id: 9, name: 'nine')));
    for (int i = 0; i < 4; i++) {
      await sync!.syncNow();
    }
    expect((await sync!.stats()).pending, 0, reason: '$sent');
  });

  group('FluentTestDb.network', () {
    late TodoProvider todos;
    setUp(() async {
      todos = TodoProvider();
      await db.open([todos]);
    });

    test('offline, serverDown and loseAnswers, for a while or for some calls; closing the database resets it', () async {
      int server = 0;
      Future<FluentSyncResult<Todo>> push() => todos.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (b) async {
        server++;
        return const FluentPushResult.accepted();
      });
      await todos.save(Todo(id: 1, title: 'a'));
      db.network.offline();
      expect((await push()).isSuccess, isFalse);
      expect((server, db.network.isOffline, await todos.pendingChanges()), (0, true, 1));
      db.network.serverDown(calls: 1);
      expect((await push()).isSuccess, isFalse);
      expect(server, 0);
      db.network.loseAnswers(calls: 1);
      expect((await push()).isSuccess, isFalse);
      expect((server, await todos.pendingChanges()), (1, 1), reason: 'the server did its work, the device does not know');
      expect((await push()).isSuccess, isTrue);
      expect((server, db.network.reached, db.network.failed), (2, 2, 3));
      db.network.offline(calls: 0);
      expect(db.network.isOffline, isFalse);
      db.network.offline();
      await db.close();
      expect(FluentNetworkGate.test, isNull);
    });

    test('auto sync offline: a reachability check says no; everything goes when the network is back', () async {
      int server = 0, asked = 0;
      sync = await FluentDb.autoSync(
        () => FluentSyncSetup(
          groups: const [],
          stableFor: Duration.zero,
          reachability: FluentReachability.check(() async {
            asked++;
            return true;
          }),
          routes: [FluentRoute.state<Todo>(window: hold, onPush: (b) async {
            server += b.changed.length;
            return const FluentPushResult.accepted();
          })],
        ),
      );
      db.network.offline();
      final int before = asked;
      await todos.save(Todo(id: 1, title: 'a'));
      expect((await sync!.syncNow()).skipped, FluentSyncSkip.offline);
      expect((server, asked), (0, before));
      db.network.online();
      await sync!.syncNow();
      expect(server, 1);
    });
  });
}
