// Fixes from the audit of the dev.3 / dev.4 sync code (KNOWN_BUGS 1, 5, 6, 11, 13, 23): a failing round keeps the
// answers in flight, a lifecycle race keeps the timers, `after` names are checked, a bad entry never takes its batch
// with it, a throwing toString never hangs a run, a queued run keeps its routes, a worker renews its claim during a
// long call, an edit during a push restarts its window, and a composite-key push goes on after the last key.
@Timeout(Duration(seconds: 60))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common/sqflite.dart' show OpenDatabaseOptions, databaseFactory; // the platform's on a device

import '../../helpers/query_counter.dart';
import '../../helpers/schema_models.dart';

class Order extends FluentStorable {
  Order({this.id, required this.status});

  final int? id;
  final String status;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'status': status};
}

class OrderProvider extends FluentProvider<Order> {
  @override
  String get tableName => 'orders';

  @override
  Order get modelSample => Order(status: '');

  @override
  Order fromJson(Map<String, dynamic> json) => Order(id: json['id'] as int?, status: json['status'] as String);
}

class Todo extends FluentStorable {
  Todo({this.id, required this.title});

  final int? id;
  final String title;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title};
}

class TodoProvider extends FluentProvider<Todo> with FluentSyncable<Todo> {
  @override
  String get tableName => 'todos';

  @override
  Todo get modelSample => Todo(title: '');

  @override
  Todo fromJson(Map<String, dynamic> json) => Todo(id: json['id'] as int?, title: json['title'] as String);
}

class SyncPairs extends DynamicProvider with FluentSyncable<DynamicModel> {
  SyncPairs(super.table, super.spec) : super.spec();
}

/// An error whose text cannot be read.
class BadText implements Exception {
  @override
  String toString() => throw StateError('no text');
}

const FluentWindow hold = FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 1000000);

Future<void> eventually(bool Function() ok, String reason) async {
  for (int i = 0; i < 300 && !ok(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(ok(), isTrue, reason: reason);
}

Future<void> quiet() => Future<void>.delayed(const Duration(milliseconds: 200));

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late OrderProvider orders;
  late TodoProvider todos;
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
  });

  tearDown(() async {
    await sync?.stop();
    sync = null;
    await db.close();
  });

  FluentRoute one(String name, {Future<FluentSendResult> Function(FluentOutboxEntry<Order> e)? answer, List<String> after = const [], int maxAttempts = 10}) => FluentRoute.event<Order>(
    name,
    when: (o, n) => true,
    window: hold,
    after: after,
    maxAttempts: maxAttempts,
    send: FluentSend.one((e) async {
      calls.add('$name:${e.rowKey}');
      return answer == null ? const FluentSendResult.sent() : answer(e);
    }),
  );

  FluentSyncSetup setupOf(List<FluentRoute> routes, {Duration? pullEvery}) => FluentSyncSetup(groups: const [], stableFor: Duration.zero, routes: routes, pullEvery: pullEvery);

  Future<FluentAutoSync> start(FluentSyncSetup setup) async {
    sync = await FluentDb.autoSync(() => setup);
    await sync!.syncNow();
    calls.clear();
    return sync!;
  }

  Future<Map<String, FluentOutboxStatus>> statuses() async => {for (final FluentOutboxEntry<Object?> e in await sync!.entries(limit: 1000)) '${e.route}:${e.rowKey}': e.status};

  group('a round that fails keeps the answers in flight (1)', () {
    test('a take that throws while a call of another route runs: that answer is stored, then the error ends the run', () async {
      await start(setupOf([
        one('a', answer: (e) async {
          await Future<void>.delayed(const Duration(milliseconds: 150)); // still in flight when b's take fails
          return const FluentSendResult.sent();
        }),
        one('b'),
      ]));
      await orders.save(Order(id: 1, status: 'x'));
      // b's lease fails (as a busy file would); a's call is already in flight.
      await orders.db.execute(
        "CREATE TRIGGER fail_b BEFORE UPDATE ON __fluent_outbox WHEN NEW.route = 'b' AND NEW.status = 'sending' BEGIN SELECT RAISE(ABORT, 'boom'); END",
      );
      final FluentSyncRunReport r = await sync!.syncNow().timeout(const Duration(seconds: 10));
      expect(r.errors, isNotEmpty, reason: 'the failing take still ends the run with its error');
      expect(calls, ['a:1']);
      final Map<String, FluentOutboxStatus> s = await statuses();
      expect(s['a:1'], FluentOutboxStatus.sent, reason: 'the answer of the call in flight was stored (not left leased)');
      expect(s['b:1'], FluentOutboxStatus.pending, reason: 'the failed lease changed nothing');
      await orders.db.execute('DROP TRIGGER fail_b');
      expect((await sync!.syncNow()).sent, 1);
      expect(calls, ['a:1', 'b:1'], reason: 'a is not sent again');
    });

    test('no call in flight: the error ends the run at once', () async {
      await start(setupOf([one('b')]));
      await orders.save(Order(id: 1, status: 'x'));
      await orders.db.execute(
        "CREATE TRIGGER fail_b BEFORE UPDATE ON __fluent_outbox WHEN NEW.route = 'b' AND NEW.status = 'sending' BEGIN SELECT RAISE(ABORT, 'boom'); END",
      );
      final FluentSyncRunReport r = await sync!.syncNow().timeout(const Duration(seconds: 10));
      expect((r.errors.length, r.sent), (1, 0));
      expect(calls, isEmpty);
      await orders.db.execute('DROP TRIGGER fail_b');
    });
  });

  group('an error whose toString throws (13)', () {
    test('the run ends, the entry waits again, the text names the type', () async {
      await start(setupOf([one('a', answer: (e) async => throw BadText())]));
      await orders.save(Order(id: 1, status: 'x'));
      final FluentSyncRunReport r = await sync!.syncNow().timeout(const Duration(seconds: 10));
      expect(r.failed, 1);
      expect(r.errors.single, contains('BadText'));
      expect((await statuses())['a:1'], FluentOutboxStatus.failed);
      await sync!.stop().timeout(const Duration(seconds: 10)); // nothing left in flight
      sync = null;
    });

    test('FluentLog.textOf: a throwing toString becomes the type, long texts are cut', () {
      expect(FluentLog.textOf(BadText()), contains('BadText'));
      expect(FluentLog.textOf('x' * 10), 'x' * 10);
      final String long = FluentLog.textOf('y' * 5000);
      expect(long.length, lessThan(2100));
      expect(long, endsWith('(3000 more characters)'));
      expect(FluentLog.textOf(null), 'null');
    });
  });

  group('one bad entry never takes its batch with it (11)', () {
    FluentRoute batch(String name, {required Object? Function(List<FluentOutboxEntry<Order>> entries) fail, int maxAttempts = 2, int max = 10, List<int>? sizes}) => FluentRoute.event<Order>(
      name,
      when: (o, n) => true,
      window: hold,
      maxAttempts: maxAttempts,
      send: FluentSend.batch((entries) async {
        sizes?.add(entries.length);
        calls.add('$name:${[for (final FluentOutboxEntry<Order> e in entries) e.rowKey].join(',')}');
        final Object? error = fail(entries);
        if (error != null) throw error;
        return [for (final FluentOutboxEntry<Order> _ in entries) const FluentSendResult.sent()];
      }, max: max),
    );

    bool hasPoison(List<FluentOutboxEntry<Order>> entries) => entries.any((e) => e.model?.status == 'poison');

    test('a throwing batch: its entries go again one per call; only the bad one becomes dead', () async {
      // A 5xx (a throw of the app's code would stop the route for the run).
      await start(setupOf([batch('b', fail: (es) => hasPoison(es) ? FluentSyncException('server error', statusCode: 500) : null)]));
      await orders.saveAll([for (int i = 1; i <= 5; i++) Order(id: i, status: i == 3 ? 'poison' : 'ok')]);
      expect((await sync!.syncNow()).failed, 5);
      final FluentSyncRunReport second = await sync!.syncNow();
      expect((second.sent, second.failed, second.dead), (4, 0, 1));
      expect(calls, ['b:1,2,3,4,5', 'b:1', 'b:2', 'b:3', 'b:4', 'b:5']);
      final Map<String, FluentOutboxStatus> s = await statuses();
      expect(s['b:3'], FluentOutboxStatus.dead);
      expect([for (final int i in [1, 2, 4, 5]) s['b:$i']], everyElement(FluentOutboxStatus.sent));
    });

    test('a 4xx of the whole batch: no entry is dead at once; the bad one dies alone, at once', () async {
      await start(setupOf([batch('b', fail: (es) => hasPoison(es) ? FluentSyncException('bad request', statusCode: 400) : null, maxAttempts: 10)]));
      await orders.saveAll([for (int i = 1; i <= 3; i++) Order(id: i, status: i == 2 ? 'poison' : 'ok')]);
      final FluentSyncRunReport first = await sync!.syncNow();
      // The calls so far tell whether another run (a pause of the app sends everything) went before this one.
      expect((first.dead, first.failed), (0, 3), reason: 'calls: $calls');
      final FluentSyncRunReport second = await sync!.syncNow();
      expect((second.sent, second.dead), (2, 1), reason: 'a 4xx of a call of one entry is about that entry');
    });

    test('new entries still go in batches next to retried ones; a single-entry batch counts every try', () async {
      final List<int> sizes = [];
      await start(setupOf([batch('b', fail: (es) => hasPoison(es) ? FluentSyncException('server error', statusCode: 500) : null, maxAttempts: 3, max: 4, sizes: sizes)]));
      await orders.save(Order(id: 1, status: 'poison'));
      await sync!.syncNow(); // alone in its first call: try 1
      await orders.saveAll([for (int i = 2; i <= 9; i++) Order(id: i, status: 'ok')]);
      final FluentSyncRunReport r = await sync!.syncNow();
      expect(r.sent, 8);
      expect(sizes, [1, 1, 4, 4], reason: 'the retried entry alone, the new ones in full batches');
      expect((await sync!.syncNow()).dead, 1, reason: 'the third try of the bad entry');
    });

    test('a network failure of a batch counts no try and splits nothing', () async {
      int round = 0;
      await start(setupOf([batch('b', fail: (es) => round == 0 ? const SocketLikeTimeout() : null)]));
      await orders.saveAll([for (int i = 1; i <= 3; i++) Order(id: i, status: 'ok')]);
      expect((await sync!.syncNow()).failed, 3);
      round = 1;
      calls.clear();
      expect((await sync!.syncNow()).sent, 3);
      expect(calls, ['b:1,2,3'], reason: 'no answer is not the entries\' fault: still one batch');
    });

    test('concurrency 1: more retried entries than free slots go one call after the other, none is lost', () async {
      await start(setupOf([batch('b', fail: (es) => es.length > 1 ? FluentSyncException('only single calls work', statusCode: 500) : null, maxAttempts: 5)]));
      await orders.saveAll([for (int i = 1; i <= 6; i++) Order(id: i, status: 'ok')]);
      await sync!.syncNow();
      final FluentSyncRunReport r = await sync!.syncNow();
      expect(r.sent, 6);
      expect((await statuses()).values, everyElement(FluentOutboxStatus.sent));
    });
  });

  group('after names (6)', () {
    Future<Object?> openWith(List<FluentRoute> routes) async {
      try {
        sync = await FluentDb.autoSync(() => setupOf(routes));
        return null;
      } catch (e) {
        return e;
      }
    }

    FluentRoute todoEvent(String name) => FluentRoute.event<Todo>(name, when: (o, n) => true, window: hold, send: FluentSend.one((e) async => const FluentSendResult.sent()));

    final Map<String, (List<FluentRoute> Function(), String)> wrong = {
      'an unknown name': (() => [one('a', after: const ['nope'])], 'no route is called "nope"'),
      'itself': (() => [one('a', after: const ['a'])], 'cannot wait for itself'),
      'a route of another table': (() => [todoEvent('t'), one('a', after: const ['t'])], 'sends another table (todos)'),
      'a state route': (() => [FluentRoute.state<Todo>(name: 'st', window: hold, onPush: (b) async => const FluentPushResult.accepted()), one('a', after: const ['st'])], 'is a state route'),
      'a route declared later': (() => [one('a', after: const ['b']), one('b')], 'is declared after it'),
    };
    for (final MapEntry<String, (List<FluentRoute> Function(), String)> w in wrong.entries) {
      test('waiting for ${w.key} fails at start with a hint', () async {
        final Object? e = await openWith(w.value.$1());
        expect(e, isA<FluentConfigException>());
        expect((e! as FluentConfigException).message, contains(w.value.$2));
        expect((e as FluentConfigException).hint, contains('earlier'));
      });
    }

    test('an earlier route of the same table is fine, also several', () async {
      expect(await openWith([one('a'), one('b'), one('c', after: const ['a', 'b'])]), isNull);
      await orders.save(Order(id: 1, status: 'x'));
      await sync!.syncNow();
      expect(calls, ['a:1', 'b:1', 'c:1']);
    });
  });

  group('lifecycle (5)', () {
    test('back while the pause still sends: the timers stay on', () async {
      final Completer<void> gate = Completer<void>();
      await start(setupOf([
        one('a', answer: (e) async {
          await gate.future;
          return const FluentSendResult.sent();
        }),
        FluentRoute.state<Todo>(window: hold, onPull: (q) async {
          calls.add('pull');
          return const FluentPullResult<Todo>(items: []);
        }),
      ], pullEvery: const Duration(minutes: 1)));
      await orders.save(Order(id: 1, status: 'x'));
      final Future<void> pause = sync!.handleLifecycle(AppLifecycleState.paused);
      await eventually(() => calls.contains('a:1'), 'the pause sends what waits');
      await sync!.handleLifecycle(AppLifecycleState.resumed);
      gate.complete();
      await pause.timeout(const Duration(seconds: 10));
      await quiet();
      calls.clear();
      db.clock.advance(const Duration(minutes: 2));
      await eventually(() => calls.contains('pull'), 'the pull timer still runs: $calls');
    });

    test('paused again while the resume claims: the timers stay off', () async {
      await start(setupOf([
        FluentRoute.state<Todo>(window: hold, onPull: (q) async {
          calls.add('pull');
          return const FluentPullResult<Todo>(items: []);
        }),
      ], pullEvery: const Duration(minutes: 1)));
      await sync!.handleLifecycle(AppLifecycleState.paused);
      final Future<void> resume = sync!.handleLifecycle(AppLifecycleState.resumed);
      await sync!.handleLifecycle(AppLifecycleState.paused);
      await resume.timeout(const Duration(seconds: 10));
      await quiet();
      calls.clear();
      db.clock.advance(const Duration(minutes: 5));
      await quiet();
      expect(calls, isEmpty, reason: 'in the background nothing pulls');
    });
  });

  group('queued runs (23)', () {
    test('a syncNow(routes:) asked for during a run keeps its routes', () async {
      final Completer<void> gate = Completer<void>();
      bool wait = true;
      await start(setupOf([
        one('a', answer: (e) async {
          if (wait) await gate.future;
          return const FluentSendResult.sent();
        }),
        FluentRoute.event<Todo>('t', when: (o, n) => true, window: hold, send: FluentSend.one((e) async {
          calls.add('t:${e.rowKey}');
          return const FluentSendResult.sent();
        })),
      ]));
      await orders.save(Order(id: 1, status: 'x'));
      final Future<FluentSyncRunReport> first = sync!.syncNow(routes: const ['a']);
      await eventually(() => calls.contains('a:1'), 'the first run sends');
      wait = false;
      await orders.save(Order(id: 2, status: 'x'));
      await todos.save(Todo(id: 1, title: 't'));
      final Future<FluentSyncRunReport> queued = sync!.syncNow(routes: const ['a']);
      gate.complete();
      await first;
      await queued.timeout(const Duration(seconds: 10));
      await quiet();
      expect(calls, ['a:1', 'a:2'], reason: 'the queued run sends only route a');
      await sync!.syncNow();
      expect(calls.last, 't:1');
    });
  });

  group('a worker renews its claim during a long call (23)', () {
    test('a call longer than leaseFor: the claim stays the worker\'s', () async {
      final String name = db.name;
      await start(setupOf([one('a')]));
      await orders.save(Order(id: 1, status: 'x'));
      final String path = orders.db.path;
      await sync!.stop();
      sync = null;
      await FluentDb.close();
      final List<int> margins = [];
      FluentSyncSetup worker() => FluentSyncSetup(
        groups: [FluentGroup(dbKey: FluentDbKey(name), providerList: [OrderProvider(), TodoProvider()])],
        routes: [
          one('a', answer: (e) async {
            // 9 minutes in steps (leaseFor 5 min, renewed every 2 min).
            for (int i = 0; i < 3; i++) {
              db.clock.advance(const Duration(minutes: 3));
              await quiet();
            }
            final other = await databaseFactory.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
            final int until = (await other.rawQuery('SELECT alive_until FROM __fluent_sync_owner')).single['alive_until']! as int;
            await other.close();
            margins.add(until - db.clock.now.millisecondsSinceEpoch);
            return const FluentSendResult.sent();
          }),
        ],
      );
      final FluentSyncRunReport r = await FluentDb.runSync(worker, budget: const Duration(hours: 1));
      expect(r.sent, 1, reason: '${r.errors}');
      expect(margins.single, greaterThan(0), reason: 'the claim was renewed while the call ran');
    });
  });

  group('state push bookkeeping (23)', () {
    test('a row edited while its push runs: its window starts at that edit, not at the pushed change', () async {
      await todos.save(Todo(id: 1, title: 'a'));
      db.clock.advance(const Duration(minutes: 30));
      await todos.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (b) async {
        db.clock.advance(const Duration(minutes: 1));
        await todos.save(Todo(id: 1, title: 'b'));
        return const FluentPushResult.accepted();
      });
      expect(await todos.pendingChanges(), 1);
      final int at = (await todos.db.rawQuery('SELECT sync_changed_at FROM todos')).single['sync_changed_at']! as int;
      expect(at, t0.add(const Duration(minutes: 31)).millisecondsSinceEpoch);
      // A row not edited meanwhile keeps nothing pending and its stamp unchanged.
      await todos.save(Todo(id: 2, title: 'c'));
      final int before = (await todos.db.rawQuery('SELECT sync_changed_at FROM todos WHERE id = 2')).single['sync_changed_at']! as int;
      await todos.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (b) async => const FluentPushResult.accepted());
      expect(await todos.pendingChanges(), 0);
      expect((await todos.db.rawQuery('SELECT sync_changed_at FROM todos WHERE id = 2')).single['sync_changed_at'], before);
    });

    test('a composite key: each batch goes on after the last key of the one before, in key order', () async {
      final FluentDbColumn a = FluentDbColumn.text('a').copyWith(isPrimaryKey: true);
      final FluentDbColumn b = FluentDbColumn.integer('b').copyWith(isPrimaryKey: true);
      final SyncPairs pairs = SyncPairs('pairs', TableSpec(columns: () => [a, b, FluentDbColumn.text('name')], keys: () => [a, b]));
      final QueryCounter counter = await QueryCounter.install();
      addTearDown(counter.uninstall);
      await db.open([pairs]); // opened again through the counter
      // Keys out of order, two values of a; b goes past 9 (stored integers order as numbers).
      await pairs.saveAll([
        for (final (String, int) k in const [('y', 2), ('x', 10), ('y', 1), ('x', 2), ('x', 9)]) pairs.row({'a': k.$1, 'b': k.$2, 'name': 'n'}),
      ]);
      counter.reset();
      final List<String> pushed = [];
      await pairs.syncWithServer(strategy: FluentSyncStrategy.push, batchSize: 2, onPush: (batch) async {
        pushed.addAll([for (final DynamicModel m in batch.changed) '${m.values['a']}${m.values['b']}']);
        return const FluentPushResult.accepted();
      });
      expect(pushed, ['x2', 'x9', 'x10', 'y1', 'y2']);
      final List<String> reads = [for (final String s in counter.statements) if (s.contains('"sync_version" > "synced_version"') && s.contains('LIMIT')) s];
      expect(reads.length, greaterThanOrEqualTo(3));
      expect(reads.skip(1).every((s) => s.contains('("a" > ?) OR ("a" = ? AND "b" > ?)')), isTrue, reason: reads.join(' | '));
      expect(await pairs.pendingChanges(), 0);
    });

    test('a composite key: a row edited during the push waits for the next sync (no endless rounds)', () async {
      final FluentDbColumn a = FluentDbColumn.text('a').copyWith(isPrimaryKey: true);
      final FluentDbColumn b = FluentDbColumn.integer('b').copyWith(isPrimaryKey: true);
      final SyncPairs pairs = SyncPairs('pairs2', TableSpec(columns: () => [a, b, FluentDbColumn.text('name')], keys: () => [a, b]));
      await db.open([pairs]);
      await pairs.saveAll([for (int i = 1; i <= 6; i++) pairs.row({'a': 'k', 'b': i, 'name': 'n'})]);
      int rounds = 0;
      await pairs.syncWithServer(strategy: FluentSyncStrategy.push, batchSize: 2, onPush: (batch) async {
        if (rounds++ == 1) await pairs.save(pairs.row({'a': 'k', 'b': 1, 'name': 'edited'}));
        return const FluentPushResult.accepted();
      });
      expect(rounds, 3);
      expect(await pairs.pendingChanges(), 1);
    });
  });
}

/// A timeout as a network failure (no answer).
class SocketLikeTimeout implements TimeoutException {
  const SocketLikeTimeout();

  @override
  Duration? get duration => null;

  @override
  String? get message => 'no answer';
}
