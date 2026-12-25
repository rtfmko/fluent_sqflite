// dev.8.4 (audit H4, M2, M3, M6): one stop rule for a whole run. The budget and the app's request to hand over hold
// between push batches and pull pages as between event calls; a started call is never dropped and its answer is stored
// (a small reserve over the budget waits for a busy file); a late error never overwrites what another executor sent;
// the app gives its claim back in the background, a killed worker's claim runs out within a minute.
@Timeout(Duration(seconds: 60))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common/sqflite.dart' show Database, OpenDatabaseOptions, databaseFactory;

import 'sync_todo_models.dart';

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late OrderProvider orders;
  late TodoProvider todos;
  late String path;
  FluentAutoSync? sync;
  final List<String> calls = [];
  final DateTime t0 = DateTime.utc(2026, 12, 9, 12);

  setUp(() async {
    calls.clear();
    db = FluentTestDb(persistent: true);
    db.clock.set(t0);
    orders = OrderProvider();
    todos = TodoProvider();
    await db.open([orders, todos]);
    path = orders.db.path;
  });

  tearDown(() async {
    await sync?.stop();
    sync = null;
    await db.close();
  });

  /// Another connection to the file (the app next to a worker, or a worker next to the app).
  Future<R> outside<R>(Future<R> Function(Database raw) body) async {
    final Database raw = await databaseFactory.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
    try {
      return await body(raw);
    } finally {
      await raw.close();
    }
  }

  Future<Map<String, Object?>> claim() => outside((raw) async => (await raw.rawQuery('SELECT * FROM __fluent_sync_owner')).single);

  Future<void> handOver() => outside((raw) => raw.rawUpdate('UPDATE __fluent_sync_owner SET wanted = 1 WHERE id = 1'));

  FluentRoute todoRoute({Future<FluentPushResult<Todo>> Function(FluentSyncBatch<Todo> b)? onPush, Future<FluentPullResult<Todo>> Function(FluentPullRequest q)? onPull, int batchSize = 2}) =>
      FluentRoute.state<Todo>(onPush: onPush, onPull: onPull, batchSize: batchSize, window: hold);

  FluentRoute orderRoute(Future<FluentSendResult> Function(FluentOutboxEntry<Order> e) answer) => FluentRoute.event<Order>(
    'orders',
    when: (o, n) => true,
    window: hold,
    send: FluentSend.one((e) {
      calls.add('order:${e.rowKey}');
      return answer(e);
    }),
  );

  /// The app starts auto sync once (it makes the tables), writes, and goes away.
  Future<void> appWrites(List<FluentRoute> routes, Future<void> Function() write) async {
    sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], routes: routes, stableFor: Duration.zero));
    await sync!.syncNow();
    calls.clear();
    await write();
    await sync!.stop();
    sync = null;
    await FluentDb.close();
  }

  Future<FluentSyncRunReport> work(List<FluentRoute> routes, {Duration? budget, FluentDbConfig? config}) => FluentDb.runSync(
    () => FluentSyncSetup(
      groups: [FluentGroup(dbKey: FluentDbKey(db.name), providerList: [OrderProvider(), TodoProvider()], config: config ?? const FluentDbConfig())],
      routes: routes,
    ),
    budget: budget,
  );

  group('state routes stop between calls (H4)', () {
    Future<void> tenTodos() => todos.saveAll([for (int i = 1; i <= 10; i++) Todo(id: i, title: 't$i')]);
    Future<FluentPushResult<Todo>> accept(FluentSyncBatch<Todo> b) async {
      calls.add('push:${b.changed.map((t) => t.id).join(',')}');
      return const FluentPushResult.accepted();
    }

    test('the budget ends a push between two batches; what was sent is stored, the rest goes next time', () async {
      await appWrites([todoRoute(onPush: accept)], tenTodos);
      final FluentSyncRunReport r = await work([
        todoRoute(onPush: (b) {
          db.clock.advance(const Duration(seconds: 20));
          return accept(b);
        }),
      ], budget: const Duration(seconds: 25));
      expect(calls, ['push:1,2', 'push:3,4'], reason: '25 s: a second call may start at 20 s, none after 40 s');
      expect((r.sent, r.failed, r.errors.length, r.skipped), (4, 0, 0, null));
      calls.clear();
      expect((await work([todoRoute(onPush: accept)])).sent, 6);
      expect(calls, ['push:5,6', 'push:7,8', 'push:9,10']);
    });

    test('the budget ends a pull between two pages, and starts no pull after a push that used it up', () async {
      await appWrites([todoRoute(onPush: accept)], tenTodos);
      Future<FluentPullResult<Todo>> page(FluentPullRequest q) async {
        calls.add('pull:${q.page}');
        db.clock.advance(const Duration(seconds: 20));
        return FluentPullResult(items: [Todo(id: 100 + q.page, title: 's')], hasMore: q.page < 5, cursor: 'c${q.page + 1}', serverTime: t0);
      }

      final FluentSyncRunReport pulled = await work([todoRoute(onPull: page)], budget: const Duration(seconds: 25));
      expect(calls, ['pull:0', 'pull:1']);
      expect((pulled.pulled, pulled.failed), (2, 0));
      calls.clear();
      final FluentSyncRunReport pushed = await work([
        todoRoute(
          onPush: (b) {
            db.clock.advance(const Duration(seconds: 30));
            return accept(b);
          },
          onPull: page,
          batchSize: 100,
        ),
      ], budget: const Duration(seconds: 25));
      expect(calls, ['push:1,2,3,4,5,6,7,8,9,10']);
      expect((pushed.sent, pushed.failed, pushed.errors.length), (10, 0, 0));
    });

    test('the app asks for the claim during a call: that call ends and is stored, no other one starts, the claim is free', () async {
      await appWrites([todoRoute(onPush: accept)], tenTodos);
      final FluentSyncRunReport r = await work([
        todoRoute(onPush: (b) async {
          if (calls.isEmpty) await handOver();
          return accept(b);
        }),
      ]);
      expect(calls, ['push:1,2']);
      expect((r.sent, r.failed, r.errors.length), (2, 0, 0));
      expect((await claim())['alive_until'], 0);
      expect(await outside((raw) => raw.rawQuery('SELECT id FROM todos WHERE sync_version > synced_version')), hasLength(8));
    });

    test('nothing left after the last batch: a budget used up by it is no failure and no stop', () async {
      await appWrites([todoRoute(onPush: accept)], tenTodos);
      final FluentSyncRunReport r = await work([
        todoRoute(
          onPush: (b) {
            db.clock.advance(const Duration(seconds: 30));
            return accept(b);
          },
          batchSize: 100,
        ),
      ], budget: const Duration(seconds: 25));
      expect((r.sent, r.failed, r.errors.length), (10, 0, 0));
    });

    test('the budget counts from the start of the worker, not from the end of its opening', () async {
      await appWrites([todoRoute(onPush: accept)], tenTodos);
      final FluentSyncRunReport r = await FluentDb.runSync(() {
        db.clock.advance(const Duration(seconds: 20)); // a slow start of the app's setup
        return FluentSyncSetup(
          groups: [FluentGroup(dbKey: FluentDbKey(db.name), providerList: [OrderProvider(), TodoProvider()])],
          routes: [
            todoRoute(onPush: (b) {
              db.clock.advance(const Duration(seconds: 6));
              return accept(b);
            }),
          ],
        );
      }, budget: const Duration(seconds: 25));
      expect(calls, ['push:1,2']);
      expect(r.sent, 2);
    });
  });

  group('late answers (M2)', () {
    Future<Map<String, Object?>> entry() => outside((raw) async => (await raw.rawQuery("SELECT status, attempts, lease_owner, last_error FROM __fluent_outbox WHERE kind = 'event'")).single);

    /// One worker call during which another executor took the entry over and left it as [other] says.
    Future<Map<String, Object?>> lateAnswer(String other, Future<FluentSendResult> Function() answer) async {
      await appWrites([orderRoute((e) async => const FluentSendResult.sent())], () => orders.save(Order(id: 1, status: 'a')));
      await work([
        orderRoute((e) async {
          await outside((raw) => raw.rawUpdate("UPDATE __fluent_outbox SET $other WHERE kind = 'event'"));
          return answer();
        }),
      ]);
      expect(calls, ['order:1']);
      return entry();
    }

    const String sentByOther = "status = 'sent', sent_at = 5, lease_owner = NULL, lease_until = NULL";
    const String takenByOther = "status = 'sending', lease_owner = 'app-x', lease_until = 99999999999999, attempts = attempts + 1";
    for (final (String name, Future<FluentSendResult> Function() answer) in [
      ('no answer', () => throw TimeoutException('late')),
      ('a 500', () => throw FluentSyncException('down', statusCode: 500)),
      ('a 401', () => throw FluentSyncException('expired', statusCode: 401)),
      ('a 400', () => throw FluentSyncException('bad', statusCode: 400)),
      ('a refusal', () async => const FluentSendResult.rejected('no')),
      ('retryLater', () async => const FluentSendResult.retryLater()),
    ]) {
      test('$name after another executor sent the entry: it stays sent', () async {
        expect(await lateAnswer(sentByOther, answer), containsPair('status', 'sent'));
      });

      test('$name while another executor sends the entry: its lease stays', () async {
        final Map<String, Object?> e = await lateAnswer(takenByOther, answer);
        expect((e['status'], e['lease_owner'], e['attempts']), ('sending', 'app-x', 2));
      });
    }

    test('a late success counts, also while another executor has the entry: it is never sent a third time', () async {
      final Map<String, Object?> e = await lateAnswer(takenByOther, () async => const FluentSendResult.sent());
      expect((e['status'], e['lease_owner']), ('sent', null));
    });
  });

  group('the claim is held no longer than needed (M3)', () {
    test('the app gives it back once its last sending in the background is over; back in front it takes it again', () async {
      int? during;
      sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], stableFor: Duration.zero, routes: [
        orderRoute((e) async {
          during = (await claim())['alive_until'] as int?;
          return const FluentSendResult.sent();
        }),
      ]));
      await sync!.syncNow();
      await orders.save(Order(id: 1, status: 'a'));
      await sync!.handleLifecycle(AppLifecycleState.paused);
      expect(calls, ['order:1']);
      expect(during, greaterThan(FluentClock.millis), reason: 'held while it sends');
      expect((await claim())['alive_until'], 0, reason: 'a worker may start at once');
      // A run asked for in the background (a push message) gives it back too.
      await orders.save(Order(id: 2, status: 'a'));
      await sync!.syncNow();
      expect(calls, ['order:1', 'order:2']);
      expect((await claim())['alive_until'], 0);
      await sync!.handleLifecycle(AppLifecycleState.resumed);
      expect((await claim())['alive_until'], greaterThan(FluentClock.millis));
    });

    test('back in front while the last sending runs: the claim stays', () async {
      final Completer<void> answer = Completer<void>();
      sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], stableFor: Duration.zero, routes: [
        orderRoute((e) async {
          await answer.future;
          return const FluentSendResult.sent();
        }),
      ]));
      await sync!.syncNow();
      await orders.save(Order(id: 1, status: 'a'));
      final Future<void> paused = sync!.handleLifecycle(AppLifecycleState.paused);
      while (calls.isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      await sync!.handleLifecycle(AppLifecycleState.resumed);
      answer.complete();
      await paused;
      await sync!.syncNow();
      expect((await claim())['alive_until'], greaterThan(FluentClock.millis));
    });

    test('a worker claims (and leases) for a minute at most, renewed while its call runs', () async {
      await appWrites([orderRoute((e) async => const FluentSendResult.sent())], () => orders.save(Order(id: 1, status: 'a')));
      final List<int> margins = [];
      Future<void> look() async {
        final int lease = await outside((raw) async => (await raw.rawQuery("SELECT lease_until FROM __fluent_outbox WHERE kind = 'event'")).single['lease_until']! as int);
        margins.addAll([((await claim())['alive_until']! as int) - FluentClock.millis, lease - FluentClock.millis]);
      }

      final FluentSyncRunReport r = await work([
        orderRoute((e) async {
          await look();
          for (int i = 0; i < 6; i++) {
            db.clock.advance(const Duration(seconds: 20));
            await Future<void>.delayed(const Duration(milliseconds: 60));
          }
          await look();
          return const FluentSendResult.sent();
        }),
      ]);
      expect(r.sent, 1);
      expect(margins, everyElement(allOf(greaterThan(0), lessThanOrEqualTo(60000))));
    });
  });

  group('storing answers after the budget (M6)', () {
    /// A worker call that uses up the budget while the app holds the file for [hold] more.
    Future<FluentSyncRunReport> storedLate(List<FluentRoute> Function(Future<void> Function() busy) routes, {required Duration hold}) async {
      Database? app;
      final FluentSyncRunReport r = await work(routes(() async {
        app = await databaseFactory.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
        await app!.execute('BEGIN IMMEDIATE');
        db.clock.advance(const Duration(seconds: 30));
        Timer(hold, () async {
          await app!.execute('COMMIT');
          await app!.close();
        });
      }), budget: const Duration(seconds: 25));
      return r;
    }

    test('an event answer waits for the file a moment longer: stored, not sent again', () async {
      await appWrites([orderRoute((e) async => const FluentSendResult.sent())], () => orders.save(Order(id: 1, status: 'a')));
      await storedLate((busy) => [
        orderRoute((e) async {
          await busy();
          return const FluentSendResult.sent();
        }),
      ], hold: const Duration(milliseconds: 400));
      expect(await outside((raw) => raw.rawQuery("SELECT status FROM __fluent_outbox WHERE kind = 'event'")), [{'status': 'sent'}]);
    });

    test('a state answer too', () async {
      await appWrites([todoRoute(onPush: (b) async => const FluentPushResult.accepted())], () => todos.save(Todo(id: 1, title: 'a')));
      await storedLate((busy) => [
        todoRoute(onPush: (b) async {
          await busy();
          return const FluentPushResult.accepted();
        }),
      ], hold: const Duration(milliseconds: 400));
      expect(await outside((raw) => raw.rawQuery('SELECT id FROM todos WHERE sync_version > synced_version')), isEmpty);
    });
  });
}
