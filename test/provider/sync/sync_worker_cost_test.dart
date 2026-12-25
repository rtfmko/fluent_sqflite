// dev.8.4 (audit L3): what a worker pays for its claim. Between two calls it reads the claim of the database it sends
// for (the app may want it back); the databases it does not send for are looked at twice a second at most, a claim just
// taken is not read again, and a claim that is still fresh is not written again.
@Timeout(Duration(seconds: 60))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common/sqflite.dart' show databaseFactory;

import '../../helpers/query_counter.dart';
import 'sync_todo_models.dart';

void main() {
  setUpFluentTests();

  late QueryCounter counter;
  final List<String> dbs = [for (int i = 0; i < 2; i++) 'cost_$i'];
  int calls = 0;
  Future<void> Function()? onCall;

  List<FluentGroup> groups() => [
    FluentGroup(dbKey: FluentDbKey(dbs[0]), providerList: [OrderProvider()]),
    FluentGroup(dbKey: FluentDbKey(dbs[1]), providerList: [TodoProvider()]),
  ];

  FluentSyncSetup setup() => FluentSyncSetup(
    groups: groups(),
    routes: [
      FluentRoute.event<Order>('orders', when: (o, n) => true, window: hold, send: FluentSend.one((e) async {
        calls++;
        await onCall?.call();
        return const FluentSendResult.sent();
      })),
      FluentRoute.state<Todo>(onPush: (b) async {
        calls++;
        return const FluentPushResult.accepted();
      }, window: hold),
    ],
    stableFor: Duration.zero,
  );

  setUp(() async {
    calls = 0;
    onCall = null;
    counter = await QueryCounter.install();
  });

  tearDown(() async {
    await FluentDb.close();
    counter.uninstall();
    for (final String db in dbs) {
      await databaseFactory.deleteDatabase('${await databaseFactory.getDatabasesPath()}/$db.db');
    }
  });

  Future<FluentSyncRunReport> worker(int orders) async {
    final FluentAutoSync app = await FluentDb.autoSync(setup);
    await FluentDb.saveAll<Order>([for (int i = 1; i <= orders; i++) Order(id: i, status: 'a')]);
    await FluentDb.save<Todo>(Todo(id: 1, title: 't'));
    await app.stop();
    await FluentDb.close();
    counter.reset();
    return FluentDb.runSync(setup);
  }

  int reads() => counter.statements.where((s) => s.startsWith('query') && s.contains('__fluent_sync_owner') && s.contains('wanted')).length;
  int writes() => counter.statements.where((s) => s.startsWith('update') && s.contains('__fluent_sync_owner') && s.contains('kind = ?')).length;

  test('one database is read between two calls, the other is not; each claim is written once', () async {
    final FluentSyncRunReport r = await worker(20);
    expect((r.sent, calls), (21, 21));
    expect(writes(), 2, reason: 'one per database');
    // 19 gaps between the calls of the orders, the end of the orders, the look before the todos.
    expect(reads(), inInclusiveRange(19, 24));
  });

  test('a run with nothing to send reads no claim more than once per database', () async {
    final FluentAutoSync app = await FluentDb.autoSync(setup);
    await app.stop();
    await FluentDb.close();
    counter.reset();
    await FluentDb.runSync(setup);
    expect(writes(), 2);
    expect(reads(), lessThanOrEqualTo(2));
  });

  test('a database the app took back is free at once, not when the next route of the worker ends', () async {
    Object? during;
    FluentSyncSetup two() => FluentSyncSetup(
      groups: groups(),
      routes: [
        FluentRoute.event<Order>('orders', when: (o, n) => true, window: hold, send: FluentSend.one((e) async {
          await FluentDb.providerOf<Order>().db.rawUpdate('UPDATE __fluent_sync_owner SET wanted = 1 WHERE id = 1');
          return const FluentSendResult.sent();
        })),
        FluentRoute.event<Order>('orders2', when: (o, n) => true, window: hold, send: FluentSend.one((e) => fail('the app has it'))),
        FluentRoute.state<Todo>(onPush: (b) async {
          during = (await FluentDb.providerOf<Order>().db.rawQuery('SELECT alive_until FROM __fluent_sync_owner WHERE id = 1')).single['alive_until'];
          return const FluentPushResult.accepted();
        }, window: hold),
      ],
      stableFor: Duration.zero,
    );
    final FluentAutoSync app = await FluentDb.autoSync(two);
    await FluentDb.save<Order>(Order(id: 1, status: 'a')); // one: the wish is seen before orders2, not between two calls
    await FluentDb.save<Todo>(Todo(id: 1, title: 't'));
    await app.stop();
    await FluentDb.close();
    final FluentSyncRunReport r = await FluentDb.runSync(two);
    expect(during, 0);
    expect((r.sent, r.retryLater), (2, true));
  });

  test('the app that wants the other database gets it while the worker still sends for the first', () async {
    bool asked = false, given = false;
    onCall = () async {
      if (calls < 3) return;
      final TodoProvider todos = FluentDb.providerOf<Todo>() as TodoProvider;
      if (!asked) {
        asked = true;
        await todos.db.rawUpdate('UPDATE __fluent_sync_owner SET wanted = 1 WHERE id = 1');
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 150));
      given = given || (await todos.db.rawQuery('SELECT alive_until FROM __fluent_sync_owner WHERE id = 1')).single['alive_until'] == 0;
    };
    final FluentSyncRunReport r = await worker(20);
    expect(given, isTrue, reason: 'within about half a second, not at the end of the orders');
    expect(r.sent, 20, reason: 'the todos are left to the app');
  });
}
