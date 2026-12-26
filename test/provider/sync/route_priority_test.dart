// `priority` of a route: urgent changes leave first; a parent still goes before its child, a route named in `after`
// before the one that waits for it, and the changes of one row in the order they were made.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import 'offline_models.dart';
import 'sync_todo_models.dart';

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  FluentAutoSync? sync;
  final List<String> calls = [];
  setUp(() {
    db = FluentTestDb();
    calls.clear();
  });
  tearDown(() async {
    await sync?.stop();
    sync = null;
    await db.close();
  });

  FluentRoute event<T extends FluentStorable>(String name, {int priority = 0, List<String> after = const []}) => FluentRoute.event<T>(name,
      when: (o, n) => true, window: hold, priority: priority, after: after, send: FluentSend.one((e) async {
    calls.add(name);
    return const FluentSendResult.sent();
  }));

  FluentRoute todos({int priority = 0}) => FluentRoute.state<Todo>(window: hold, priority: priority, onPush: (b) async {
    calls.add('todos');
    return const FluentPushResult.accepted();
  });

  // One call at a time: the order of the calls is the order in which the routes were served.
  Future<void> start(List<FluentRoute> routes) async =>
      sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], stableFor: Duration.zero, maxConcurrency: 1, routes: routes));

  group('between tables', () {
    late OrderProvider orders;
    late TodoProvider todoBox;
    late Leaves leaves;
    setUp(() async {
      orders = OrderProvider();
      todoBox = TodoProvider();
      leaves = Leaves();
      await db.open([orders, todoBox, leaves]);
    });

    Future<void> writeAll() async {
      await orders.save(Order(id: 1, status: 'a'));
      await todoBox.save(Todo(id: 1, title: 't'));
      await leaves.save(Leaf(id: 1, name: 'l'));
    }

    test('without a priority the setup order stays', () async {
      await start([event<Order>('orders'), todos(), event<Leaf>('leaves')]);
      await writeAll();
      await sync!.syncNow();
      expect(calls, ['orders', 'todos', 'leaves']);
    });

    test('a higher number goes first, equal ones keep the setup order, a negative one goes last', () async {
      await start([event<Order>('orders', priority: -1), todos(priority: 5), event<Leaf>('leaves', priority: 5)]);
      await writeAll();
      await sync!.syncNow();
      expect(calls, ['todos', 'leaves', 'orders']);
    });

    test('an urgent event route goes before a mirrored table declared first', () async {
      await start([todos(), event<Order>('orders', priority: 1)]);
      await writeAll();
      await sync!.syncNow();
      expect(calls, ['orders', 'todos']);
    });

    test('the changes of one row of an urgent route keep their order', () async {
      final List<String> statuses = [];
      await start([
        FluentRoute.event<Order>('orders', when: (o, n) => true, window: hold, priority: 9, send: FluentSend.one((e) async {
          statuses.add(e.model!.status);
          return const FluentSendResult.sent();
        })),
        todos(),
      ]);
      for (final String s in ['new', 'paid', 'sent']) {
        await orders.save(Order(id: 1, status: s));
      }
      await sync!.syncNow();
      expect(statuses, ['new', 'paid', 'sent']);
    });
  });

  test('a parent goes before its urgent child, and both before a route between their priorities', () async {
    final Baskets baskets = Baskets();
    final Lines lines = Lines();
    final OrderProvider orders = OrderProvider();
    await db.open([baskets, lines, orders]);
    await start([event<Basket>('baskets'), event<Order>('orders', priority: 5), event<Line>('lines', priority: 10)]);
    await orders.save(Order(id: 1, status: 'a'));
    await baskets.save(Basket(id: 1, name: 'b', lines: [Line(id: 1, title: 'x')]));
    await sync!.syncNow();
    expect(calls, ['baskets', 'lines', 'orders']);
  });

  test('a route named in `after` goes before the urgent one that waits for it, in the same run', () async {
    final OrderProvider orders = OrderProvider();
    final TodoProvider todoBox = TodoProvider();
    await db.open([orders, todoBox]);
    // The mirrored table between them would split them into two groups if the order stayed as declared.
    await start([event<Order>('create'), todos(priority: 3), event<Order>('pay', priority: 5, after: ['create'])]);
    await todoBox.save(Todo(id: 1, title: 't'));
    await orders.save(Order(id: 1, status: 'a'));
    await sync!.syncNow();
    expect(calls, ['create', 'pay', 'todos']);
  });
}
