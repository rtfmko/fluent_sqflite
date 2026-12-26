// Mutation audit of the sync engine: what a user sees when entries fail (no answer, 401, 500), counts and attempt
// history, windows and reachability, the app lifecycle and its claim, reset / retry / discard / purge, and a worker
// that never deletes.
@Timeout(Duration(seconds: 30))
library;

import 'dart:async';
import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' show OpenDatabaseOptions, databaseFactoryFfi;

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

const FluentWindow hold = FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 1000000);

Future<void> eventually(bool Function() ok, String reason) async {
  for (int i = 0; i < 300 && !ok(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(ok(), isTrue, reason: reason);
}

/// Rows of a database file read through a second connection (the library's database may be closed).
Future<List<Map<String, Object?>>> rawRows(String path, String sql) async {
  final other = await databaseFactoryFfi.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
  try {
    return await other.rawQuery(sql);
  } finally {
    await other.close();
  }
}

/// Long enough for a run that should not start to have started.
Future<void> quiet() => Future<void>.delayed(const Duration(milliseconds: 200));

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late OrderProvider orders;
  late TodoProvider todos;
  FluentAutoSync? sync;
  final DateTime t0 = DateTime.utc(2026, 11, 21, 12);

  setUp(() async {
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

  FluentRoute orderRoute({
    String name = 'orders',
    FluentWindow window = FluentWindow.immediate,
    int maxAttempts = 10,
    int concurrency = 1,
    FutureOr<FluentSendResult> Function(FluentOutboxEntry<Order> e)? send,
  }) => FluentRoute.event<Order>(
    name,
    when: (o, n) => n != null,
    window: window,
    maxAttempts: maxAttempts,
    concurrency: concurrency,
    send: FluentSend.one((e) async => await send?.call(e) ?? const FluentSendResult.sent()),
  );

  FluentSyncSetup setupOf(List<FluentRoute> routes, {FluentReachability? reachability, FutureOr<bool> Function()? ready, int keepAttempts = 0, Duration keepSent = const Duration(days: 7), Duration keepDead = const Duration(days: 30)}) =>
      FluentSyncSetup(groups: const [], stableFor: Duration.zero, routes: routes, reachability: reachability, ready: ready, keepAttempts: keepAttempts, keepSent: keepSent, keepDead: keepDead);

  Future<FluentAutoSync> start(FluentSyncSetup setup) async {
    sync = await FluentDb.autoSync(() => setup);
    await sync!.syncNow();
    return sync!;
  }

  group('failed calls', () {
    test('no answer never makes an entry dead (maxAttempts 1): it waits, is counted failed and its error is shown', () async {
      bool up = false;
      await start(setupOf([orderRoute(maxAttempts: 1, window: hold, send: (e) => up ? const FluentSendResult.sent() : throw const SocketException('no route to host'))]));
      await orders.save(Order(id: 1, status: 'a'));
      final FluentSyncRunReport r = await sync!.syncNow();
      final FluentOutboxEntry<Object?> e = (await sync!.entries()).single;
      expect((e.status, e.attempts), (FluentOutboxStatus.failed, 0));
      expect(r.failed, 1);
      expect(r.errors.single, contains('no route to host'));
      expect(sync!.current.lastError, contains('no route to host'));
      up = true;
      await sync!.syncNow();
      expect((await sync!.entries()).single.status, FluentOutboxStatus.sent);
    });

    test('one route that loses the connection several times in a run does not stop the others (only several lost routes mean the connection is down)', () async {
      int pushes = 0;
      await start(
        setupOf([
          orderRoute(maxAttempts: 1, concurrency: 4, send: (e) => throw const SocketException('no route to host')),
          FluentRoute.state<Todo>(window: FluentWindow.immediate, onPush: (b) async {
            pushes++;
            return const FluentPushResult.accepted();
          }),
        ]),
      );
      await orders.saveAll([for (int i = 1; i <= 4; i++) Order(id: i, status: 'a')]);
      await todos.save(Todo(id: 1, title: 'x'));
      final FluentSyncRunReport r = await sync!.syncNow();
      expect(r.failed, greaterThanOrEqualTo(3), reason: 'the orders route lost its calls: ${r.errors}');
      expect(pushes, greaterThan(0), reason: 'the other route still ran');
    });

    test('401 (maxAttempts 1) keeps the entry pending, counts it failed; an automatic run does not try the route again until syncNow', () async {
      int calls = 0;
      bool signedIn = false;
      await start(setupOf([orderRoute(maxAttempts: 1, send: (e) {
        calls++;
        if (!signedIn) throw FluentSyncException('unauthorized', statusCode: 401);
        return const FluentSendResult.sent();
      })]));
      await orders.save(Order(id: 1, status: 'a'));
      await eventually(() => calls == 1, 'the change is sent by the automatic run');
      await quiet();
      final FluentOutboxEntry<Object?> e = (await sync!.entries()).single;
      expect((e.status, e.attempts), (FluentOutboxStatus.pending, 0));
      expect(sync!.current.needsAttention, {'orders'});
      await orders.save(Order(id: 2, status: 'a'));
      await quiet();
      expect(calls, 1, reason: 'a route that needs attention waits for syncNow');
      signedIn = true;
      final FluentSyncRunReport r = await sync!.syncNow();
      expect(r.sent, 2);
      expect(sync!.current.needsAttention, isEmpty);
    });

    test('a 401 run reports the entry failed (and syncNow returns the failed count)', () async {
      await start(setupOf([orderRoute(send: (e) => throw FluentSyncException('unauthorized', statusCode: 401))]));
      await orders.save(Order(id: 1, status: 'a'));
      final FluentSyncRunReport r = await sync!.syncNow();
      expect((r.sent, r.failed, r.dead), (0, 1, 0));
      expect(r.errors.single, startsWith('orders:'));
    });

    test('a server error keeps its text and the entry until the last allowed try: then it is dead', () async {
      await start(setupOf([orderRoute(maxAttempts: 2, window: hold, send: (e) => throw FluentSyncException('boom at the server', statusCode: 500))]));
      await orders.save(Order(id: 1, status: 'a'));
      await sync!.syncNow();
      FluentOutboxEntry<Object?> e = (await sync!.entries()).single;
      expect((e.status, e.attempts), (FluentOutboxStatus.failed, 1));
      expect(e.lastError, contains('boom at the server'));
      expect(e.nextAttemptAt, isNotNull);
      await sync!.syncNow();
      e = (await sync!.entries()).single;
      expect((e.status, e.attempts), (FluentOutboxStatus.dead, 2));
      expect(e.lastError, contains('boom at the server'));
    });

    test('retryLater without a reason shows the default text; a refusal shows its reason', () async {
      await start(setupOf([
        orderRoute(window: hold, send: (e) => e.rowKey == 1 ? const FluentSendResult.retryLater() : const FluentSendResult.rejected('bad data')),
      ]));
      await orders.saveAll([Order(id: 1, status: 'a'), Order(id: 2, status: 'a')]);
      await sync!.syncNow();
      final Map<Object?, FluentOutboxEntry<Object?>> by = {for (final FluentOutboxEntry<Object?> e in await sync!.entries()) e.rowKey: e};
      expect(by[1]!.status, FluentOutboxStatus.failed);
      expect(by[1]!.lastError, 'the server asked to try later');
      expect((by[2]!.status, by[2]!.lastError), (FluentOutboxStatus.dead, 'bad data'));
    });

    test('keepAttempts keeps the newest tries, in order', () async {
      int n = 0;
      await start(setupOf(keepAttempts: 2, [orderRoute(window: hold, send: (e) => throw FluentSyncException('try ${++n}', statusCode: 500))]));
      await orders.save(Order(id: 1, status: 'a'));
      for (int i = 0; i < 3; i++) {
        db.clock.advance(const Duration(seconds: 1));
        await sync!.syncNow();
      }
      final List<FluentSyncAttempt> a = await sync!.attempts((await sync!.entries()).single);
      expect([for (final FluentSyncAttempt x in a) x.error], [contains('try 3'), contains('try 2')]);
      expect(a.first.at.isAfter(a.last.at), isTrue);
    });
  });

  group('reachability and readiness', () {
    test('a probe or ready callback that throws means unreachable / not ready: nothing is sent', () async {
      bool probeThrows = true;
      await start(setupOf(reachability: FluentReachability.check(() async => probeThrows ? throw StateError('probe') : true), [orderRoute(window: hold)]));
      await orders.save(Order(id: 1, status: 'a'));
      expect((await sync!.syncNow()).skipped, FluentSyncSkip.offline);
      expect(sync!.current.online, isFalse);
      probeThrows = false;
      await sync!.stop();
      bool readyThrows = true;
      sync = await FluentDb.autoSync(() => setupOf(ready: () => readyThrows ? throw StateError('ready') : true, [orderRoute(window: hold)]));
      expect((await sync!.syncNow()).skipped, FluentSyncSkip.notReady);
      readyThrows = false;
      expect((await sync!.syncNow()).sent, 1);
    });

    test('back from offline the network must hold for stableFor: a flapping network sends nothing', () async {
      final List<bool> probes = [];
      bool up = false;
      final List<bool> script = [];
      sync = await FluentDb.autoSync(
        () => FluentSyncSetup(
          groups: const [],
          stableFor: const Duration(milliseconds: 30),
          reachability: FluentReachability.check(() async {
            final bool answer = script.isNotEmpty ? script.removeAt(0) : up;
            probes.add(answer);
            return answer;
          }),
          routes: [orderRoute(window: hold)],
        ),
      );
      await sync!.syncNow(); // offline
      await orders.save(Order(id: 1, status: 'a'));
      await sync!.handleLifecycle(AppLifecycleState.paused); // the run of a pause sees the offline state
      probes.clear();
      script.addAll([true, false]); // the first probe says online, the second (after stableFor) offline again
      await sync!.handleLifecycle(AppLifecycleState.resumed);
      await eventually(() => probes.isNotEmpty, 'probed once');
      await quiet();
      expect(probes, hasLength(1), reason: 'stableFor is library time: the second probe waits for the clock');
      db.clock.advance(const Duration(milliseconds: 30));
      await eventually(() => probes.length >= 2, 'probed twice');
      await quiet();
      expect((await sync!.entries()).single.status, FluentOutboxStatus.pending);
      expect(sync!.current.online, isFalse);
      up = true; // a stable network: the same two probes, both online
      probes.clear();
      script.addAll([true, true]);
      await sync!.handleLifecycle(AppLifecycleState.paused);
      await sync!.handleLifecycle(AppLifecycleState.resumed);
      await eventually(() => probes.isNotEmpty, 'probed once again');
      db.clock.advance(const Duration(milliseconds: 30));
      await eventually(() => sync!.current.online == true, 'online again');
      await eventually(() => probes.length >= 2, 'probed twice again');
    });
  });

  group('windows', () {
    test('maxWait sends exactly when it has passed, even when the quiet time never does', () async {
      final List<Object?> sent = [];
      await start(setupOf([orderRoute(window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(seconds: 10), maxItems: 100), send: (e) {
        sent.add(e.rowKey);
        return const FluentSendResult.sent();
      })]));
      await orders.save(Order(id: 1, status: 'a'));
      await quiet();
      expect(sent, isEmpty);
      db.clock.advance(const Duration(seconds: 9, milliseconds: 999));
      await quiet();
      expect(sent, isEmpty);
      db.clock.advance(const Duration(milliseconds: 1));
      await eventually(() => sent.length == 1, 'sent when maxWait is reached');
      await eventually(() => sync!.current.pending == 0, 'stored');
      expect(sync!.current.nextRunAt, isNull, reason: 'the wake-up that ran is not planned any more');
    });

    test('a state route is pushed only when its window is due, also in a run another route started', () async {
      final List<int> pushed = [];
      await start(setupOf([
        FluentRoute.state<Todo>(window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 100), onPush: (b) async {
          pushed.addAll([for (final Todo t in b.changed) t.id!]);
          return const FluentPushResult.accepted();
        }),
        orderRoute(),
      ]));
      await todos.save(Todo(id: 1, title: 'a'));
      await orders.save(Order(id: 1, status: 'a')); // an immediate route runs the engine
      await quiet();
      expect((await sync!.entries(route: 'orders')).single.status, FluentOutboxStatus.sent);
      expect(pushed, isEmpty);
      await sync!.syncNow();
      expect(pushed, [1]);
    });

    test('a run is announced for a pull alone (nothing waiting)', () async {
      final List<int> started = [];
      sync = await FluentDb.autoSync(
        () => FluentSyncSetup(
          groups: const [],
          stableFor: Duration.zero,
          onSyncStarted: (runner, waiting) => started.add(waiting),
          routes: [FluentRoute.state<Todo>(onPull: (q) async => const FluentPullResult(items: []))],
        ),
      );
      await sync!.syncNow();
      expect(started, isNotEmpty);
      expect(started.every((w) => w == 0), isTrue);
    });
  });

  group('probing', () {
    test('the network is probed once per run, except back from offline (then twice: it must hold)', () async {
      int probes = 0;
      bool up = false;
      sync = await FluentDb.autoSync(
        () => FluentSyncSetup(
          groups: const [],
          stableFor: const Duration(milliseconds: 20),
          reachability: FluentReachability.check(() async {
            probes++;
            return up;
          }),
          routes: [orderRoute(window: hold)],
        ),
      );
      Future<int> probesOf(Future<void> Function() action) async {
        probes = 0;
        await action();
        await quiet();
        return probes;
      }

      await sync!.syncNow(); // offline
      expect(await probesOf(() => sync!.handleLifecycle(AppLifecycleState.paused)), 1);
      expect(await probesOf(() => sync!.handleLifecycle(AppLifecycleState.resumed)), 1, reason: 'still down: one probe, no wait');
      up = true;
      expect(await probesOf(() => sync!.syncNow()), 1, reason: 'a forced run does not wait for the network to settle');
      expect(sync!.current.online, isTrue);
      expect(await probesOf(() => sync!.handleLifecycle(AppLifecycleState.paused)), 1);
      expect(await probesOf(() => sync!.handleLifecycle(AppLifecycleState.resumed)), 1, reason: 'online already: one probe');
    });
  });

  group('app lifecycle', () {
    test('paused, hidden and detached send what waits at once; inactive does not; a second "away" does nothing more', () async {
      final List<Object?> sent = [];
      await start(setupOf([orderRoute(window: hold, send: (e) {
        sent.add(e.rowKey);
        return const FluentSendResult.sent();
      })]));
      int id = 0;
      for (final AppLifecycleState away in [AppLifecycleState.paused, AppLifecycleState.hidden, AppLifecycleState.detached]) {
        sent.clear();
        await orders.save(Order(id: ++id, status: 'a'));
        await sync!.handleLifecycle(away);
        expect(sent, [id], reason: '$away');
        await orders.save(Order(id: 100 + id, status: 'a'));
        await sync!.handleLifecycle(away);
        expect(sent, [id], reason: 'already away: nothing more runs ($away)');
        await sync!.handleLifecycle(AppLifecycleState.resumed);
        await sync!.syncNow();
      }
      sent.clear();
      await orders.save(Order(id: 500, status: 'a'));
      await sync!.handleLifecycle(AppLifecycleState.inactive);
      await quiet();
      expect(sent, isEmpty);
    });

    test('coming back while the app never left pulls nothing; coming back after being away pulls', () async {
      int pulls = 0;
      await start(setupOf([FluentRoute.state<Todo>(onPull: (q) async {
        pulls++;
        return const FluentPullResult(items: []);
      })]));
      pulls = 0;
      await sync!.handleLifecycle(AppLifecycleState.resumed);
      await quiet();
      expect(pulls, 0);
      await sync!.handleLifecycle(AppLifecycleState.paused);
      db.clock.advance(const Duration(minutes: 2));
      await sync!.handleLifecycle(AppLifecycleState.resumed);
      await eventually(() => pulls == 1, 'pulled after coming back');
    });

    test('the claim is not renewed while the app is away; coming back takes it at once and renews it again', () async {
      await start(setupOf([orderRoute(window: hold)]));
      Future<int> alive() async => (await orders.db.rawQuery('SELECT alive_until FROM __fluent_sync_owner')).single['alive_until']! as int;
      await sync!.handleLifecycle(AppLifecycleState.paused);
      final int atPause = await alive();
      db.clock.advance(const Duration(minutes: 3));
      await quiet();
      expect(await alive(), atPause, reason: 'no timer renews it in the background');
      await orders.db.rawUpdate('UPDATE __fluent_sync_owner SET alive_until = 0');
      await sync!.handleLifecycle(AppLifecycleState.resumed);
      final int back = await alive();
      expect(back, greaterThan(db.clock.now.millisecondsSinceEpoch), reason: 'taken when the app came back');
      db.clock.advance(const Duration(minutes: 3));
      for (int i = 0; i < 50; i++) {
        if (await alive() > back) break;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(await alive(), greaterThan(back), reason: 'the renewing timer runs again');
    });
  });

  group('claim', () {
    test('an app that finds a live worker claim asks again in 5 seconds', () async {
      await start(setupOf([orderRoute(window: hold)]));
      await orders.db.rawUpdate("UPDATE __fluent_sync_owner SET owner = 'worker-x', kind = 'worker', alive_until = ? WHERE id = 1", [db.clock.now.add(const Duration(minutes: 5)).millisecondsSinceEpoch]);
      await orders.save(Order(id: 1, status: 'a'));
      expect((await sync!.syncNow()).skipped, FluentSyncSkip.appActive);
      expect(sync!.current.nextRunAt?.millisecondsSinceEpoch, db.clock.now.add(const Duration(seconds: 5)).millisecondsSinceEpoch);
    });
  });

  group('streams', () {
    test('status starts with the current value; progress can be listened to again after the last listener left', () async {
      await start(setupOf([orderRoute(window: hold), orderRoute(name: 'audit', window: hold)]));
      final FluentAutoSyncStatus first = await sync!.status.first.timeout(const Duration(seconds: 5));
      expect(first, same(sync!.current));
      final StreamSubscription<FluentSyncProgress> gone = sync!.progress.listen((_) {});
      await gone.cancel();
      await orders.saveAll([Order(id: 1, status: 'a'), Order(id: 2, status: 'a')]);
      final List<FluentSyncProgress> seen = [];
      final StreamSubscription<FluentSyncProgress> sub = sync!.progress.listen(seen.add);
      await sync!.syncNow();
      await quiet();
      await sub.cancel();
      expect(seen.where((p) => p.running && p.total == 4), isNotEmpty, reason: seen.join(' | '));
      expect(seen.last.sent, 4);
      expect(seen.any((p) => p.route == 'orders, audit'), isTrue, reason: 'routes that run together are named together');
    });
  });

  group('stats, retry and discard', () {
    test('stats count each route on its own: states, attempts, last send, waits and the next try', () async {
      await start(setupOf([
        orderRoute(window: hold, send: (e) => e.rowKey == 3 ? const FluentSendResult.retryLater(after: Duration(hours: 1)) : (e.rowKey == 4 ? const FluentSendResult.rejected('no') : const FluentSendResult.sent())),
        orderRoute(name: 'audit', window: hold, send: (e) => throw StateError('never asked')),
        FluentRoute.state<Todo>(window: hold, onPush: (b) async => const FluentPushResult.accepted()),
      ]));
      await orders.saveAll([Order(id: 1, status: 'a'), Order(id: 3, status: 'a'), Order(id: 4, status: 'a')]);
      db.clock.advance(const Duration(seconds: 10));
      await orders.save(Order(id: 2, status: 'a'));
      db.clock.advance(const Duration(seconds: 20));
      await sync!.syncNow(routes: ['orders']);
      await orders.save(Order(id: 5, status: 'a'));
      await todos.save(Todo(id: 1, title: 'x'));
      final FluentSyncStats st = await sync!.stats();
      final FluentRouteStats o = st.routes.firstWhere((r) => r.route == 'orders');
      expect((o.total, o.pending, o.sending, o.sent, o.failed, o.dead), (5, 1, 0, 2, 1, 1));
      expect(o.attempts, 4);
      expect(o.lastSentAt?.millisecondsSinceEpoch, db.clock.now.millisecondsSinceEpoch);
      expect(o.averageWait, const Duration(seconds: 25));
      expect(o.longestWait, const Duration(seconds: 30));
      expect(o.nextAttemptAt?.millisecondsSinceEpoch, db.clock.now.add(const Duration(hours: 1)).millisecondsSinceEpoch);
      expect(o.lastPullAt, isNull);
      final FluentRouteStats a = st.routes.firstWhere((r) => r.route == 'audit');
      expect((a.total, a.pending, a.sent, a.failed, a.dead, a.attempts), (5, 5, 0, 0, 0, 0));
      expect((a.lastSentAt, a.averageWait, a.longestWait, a.nextAttemptAt), (null, null, null, null));
      final FluentRouteStats t = st.routes.firstWhere((r) => r.route == 'state:Todo');
      expect((t.pending, t.failed, t.waitingRows), (0, 0, 1), reason: 'a state route counts rows, not entries');
    });

    test('a state route that fails shows when it tries again; a pull shows when it pulled', () async {
      await start(setupOf([FluentRoute.state<Todo>(window: FluentWindow.immediate, onPull: (q) async => const FluentPullResult(items: []), onPush: (b) async => throw FluentSyncException('down', statusCode: 500))]));
      expect((await sync!.stats()).routes.single.lastPullAt?.millisecondsSinceEpoch, db.clock.now.millisecondsSinceEpoch);
      expect((await sync!.stats()).routes.single.nextAttemptAt, isNull);
      await todos.save(Todo(id: 1, title: 'x'));
      await sync!.syncNow();
      final FluentRouteStats r = (await sync!.stats()).routes.single;
      expect(r.nextAttemptAt, isNotNull);
      expect(r.nextAttemptAt!.isAfter(db.clock.now), isTrue);
    });

    test('retryFailed(route) revives the failed and dead entries of that route only; retry says whether it did', () async {
      bool fail = true;
      await start(setupOf([
        orderRoute(window: hold, maxAttempts: 1, send: (e) => fail ? throw FluentSyncException('x', statusCode: 500) : const FluentSendResult.sent()),
        orderRoute(name: 'audit', window: hold, maxAttempts: 1, send: (e) => throw FluentSyncException('x', statusCode: 500)),
      ]));
      await orders.saveAll([Order(id: 1, status: 'a'), Order(id: 2, status: 'a')]);
      await sync!.syncNow();
      expect((await sync!.entries(status: FluentOutboxStatus.dead)).length, 4);
      fail = false;
      expect(await sync!.retryFailed(route: 'orders'), 2);
      expect((await sync!.entries(route: 'orders', status: FluentOutboxStatus.pending)).length, 2);
      expect((await sync!.entries(route: 'audit', status: FluentOutboxStatus.dead)).length, 2, reason: 'the other route is untouched');
      final FluentOutboxEntry<Object?> pending = (await sync!.entries(route: 'orders', status: FluentOutboxStatus.pending)).first;
      expect(pending.attempts, 0);
      final FluentOutboxEntry<Object?> deadAudit = (await sync!.entries(route: 'audit', status: FluentOutboxStatus.dead)).first;
      expect(await sync!.retry(pending), isFalse, reason: 'only failed or dead entries are revived');
      expect(await sync!.retryFailed(), 2, reason: 'without a route: every route');
      expect(await sync!.retry(deadAudit), isFalse, reason: 'it is pending now');
    });

    test('retry of a dead entry sends it by itself (no syncNow needed)', () async {
      bool fail = true;
      await start(setupOf([orderRoute(maxAttempts: 1, send: (e) => fail ? throw FluentSyncException('x', statusCode: 500) : const FluentSendResult.sent())]));
      await orders.save(Order(id: 1, status: 'a'));
      await eventually(() => sync!.current.dead == 1, 'dead');
      fail = false;
      expect(await sync!.retry((await sync!.entries()).single), isTrue);
      await eventually(() => sync!.current.dead == 0 && sync!.current.pending == 0, 'sent by the scheduled run');
      expect((await sync!.entries()).single.status, FluentOutboxStatus.sent);
    });

    test('retryFailed schedules the revived entries too', () async {
      bool fail = true;
      await start(setupOf([orderRoute(maxAttempts: 1, send: (e) => fail ? throw FluentSyncException('x', statusCode: 500) : const FluentSendResult.sent())]));
      await orders.save(Order(id: 1, status: 'a'));
      await eventually(() => sync!.current.dead == 1, 'dead');
      fail = false;
      expect(await sync!.retryFailed(), 1);
      await eventually(() => sync!.current.dead == 0 && sync!.current.pending == 0, 'sent by the scheduled run');
    });

    test('discard works on waiting, failed and dead entries only, and shows in watchEntries', () async {
      await start(setupOf([orderRoute(window: hold, send: (e) => e.rowKey == 2 ? const FluentSendResult.rejected('no') : const FluentSendResult.sent())]));
      await orders.saveAll([Order(id: 1, status: 'a'), Order(id: 2, status: 'a')]);
      await sync!.syncNow();
      await orders.save(Order(id: 3, status: 'a'));
      final Map<Object?, FluentOutboxEntry<Object?>> by = {for (final FluentOutboxEntry<Object?> e in await sync!.entries()) e.rowKey: e};
      final List<List<FluentOutboxEntry<Object?>>> seen = [];
      final StreamSubscription<List<FluentOutboxEntry<Object?>>> sub = sync!.watchEntries(status: FluentOutboxStatus.discarded).listen(seen.add);
      await eventually(() => seen.isNotEmpty, 'first list');
      expect(await sync!.discard(by[1]!), isFalse, reason: 'sent: nothing to discard');
      expect(await sync!.discard(by[2]!), isTrue, reason: 'dead');
      expect(await sync!.discard(by[3]!), isTrue, reason: 'waiting');
      await eventually(() => seen.last.length == 2, 'the stream shows both: ${seen.map((l) => l.length)}');
      await sub.cancel();
      await sync!.syncNow();
      expect((await sync!.entries(status: FluentOutboxStatus.sent)).map((e) => e.rowKey), [1]);
    });
  });

  group('reset and purge', () {
    test('reset forgets the pause, the error, the last run and the tries, and waits for a call in flight', () async {
      final Completer<void> release = Completer<void>();
      bool slow = false;
      await start(setupOf(keepAttempts: 5, [orderRoute(window: hold, send: (e) async {
        if (slow) await release.future;
        throw FluentSyncException('unauthorized', statusCode: 401);
      })]));
      await orders.save(Order(id: 1, status: 'a'));
      await sync!.syncNow();
      expect(sync!.current.needsAttention, {'orders'});
      expect(sync!.current.lastError, isNotNull);
      expect(sync!.current.lastRun, isNotNull);
      expect(await orders.db.rawQuery('SELECT * FROM __fluent_outbox_attempts'), isNotEmpty);
      await orders.db.rawUpdate('UPDATE __fluent_sync_owner SET wanted = 1');
      await orders.db.rawInsert("INSERT INTO __fluent_deferred_deletes (tbl, key) VALUES ('orders', '1')");
      await sync!.reset();
      expect(sync!.current.needsAttention, isEmpty);
      expect(sync!.current.lastError, isNull);
      expect(sync!.current.lastRun, isNull);
      expect(sync!.current.running, isFalse);
      expect(await orders.db.rawQuery('SELECT * FROM __fluent_outbox_attempts'), isEmpty);
      expect(await orders.db.rawQuery('SELECT * FROM __fluent_deferred_deletes'), isEmpty);
      expect((await orders.db.rawQuery('SELECT wanted FROM __fluent_sync_owner')).single['wanted'], 0);
      expect(await sync!.entries(), isEmpty);
      // A call in flight ends before the reset goes on.
      slow = true;
      await orders.save(Order(id: 2, status: 'a'));
      final Future<FluentSyncRunReport> run = sync!.syncNow();
      await eventually(() => sync!.current.running, 'the call is in flight');
      bool resetDone = false;
      final Future<void> reset = sync!.reset().then((_) => resetDone = true);
      await quiet();
      expect(resetDone, isFalse);
      release.complete();
      await run;
      await reset;
      expect(await sync!.entries(), isEmpty);
    });

    test('reset makes the next run pull again, and forgets when it last pulled', () async {
      int pulls = 0;
      await start(setupOf([FluentRoute.state<Todo>(onPull: (q) async {
        pulls++;
        return const FluentPullResult(items: []);
      })]));
      expect((await sync!.stats()).routes.single.lastPullAt, isNotNull);
      await sync!.reset();
      expect((await sync!.stats()).routes.single.lastPullAt, isNull);
      pulls = 0;
      await sync!.syncNow();
      expect(pulls, 1);
    });

    test('sent entries older than keepSent and dead ones older than keepDead are dropped, at most once an hour', () async {
      bool dead = false;
      await start(setupOf(keepSent: const Duration(minutes: 10), keepDead: const Duration(days: 2), [orderRoute(window: hold, send: (e) => dead ? const FluentSendResult.rejected('no') : const FluentSendResult.sent())]));
      await orders.save(Order(id: 1, status: 'a'));
      await sync!.syncNow();
      dead = true;
      await orders.save(Order(id: 2, status: 'a'));
      await sync!.syncNow();
      db.clock.advance(const Duration(minutes: 30));
      await sync!.syncNow(); // purged at the start (t0); within the hour: not again
      expect((await sync!.entries()).length, 2);
      db.clock.advance(const Duration(minutes: 40));
      await sync!.syncNow();
      expect([for (final FluentOutboxEntry<Object?> e in await sync!.entries()) e.rowKey], [2], reason: 'the sent entry is gone, the dead one stays');
      db.clock.advance(const Duration(days: 3));
      await sync!.syncNow();
      expect(await sync!.entries(), isEmpty);
    });
  });

  group('a worker', () {
    FluentSyncSetup worker(String name, List<FluentRoute> routes) => FluentSyncSetup(
      groups: [FluentGroup(dbKey: FluentDbKey(name), providerList: [OrderProvider(), TodoProvider()])],
      stableFor: Duration.zero,
      keepSent: const Duration(minutes: 10),
      routes: routes,
    );

    test('never deletes: the deletions of a pull are kept for the app, which applies them at its next run', () async {
      FluentRoute todoPull(List<int> gone, {bool items = false}) => FluentRoute.state<Todo>(onPull: (q) async => FluentPullResult(items: items ? [Todo(id: 1, title: 'a'), Todo(id: 2, title: 'b')] : const [], deletedKeys: gone));
      final String name = db.name;
      final String path = orders.db.path;
      await start(setupOf([todoPull(const [], items: true), orderRoute(window: hold)]));
      await sync!.stop();
      sync = null;
      await FluentDb.close();
      final FluentSyncRunReport r = await FluentDb.runSync(() => worker(name, [todoPull(const [1])]));
      expect(r.skipped, isNull);
      await FluentDb.close();
      await FluentDb.runSync(() => worker(name, [todoPull(const [])])); // another worker run: still nothing applied
      await FluentDb.close();
      expect([for (final Map<String, Object?> x in await rawRows(path, 'SELECT id FROM todos ORDER BY id')) x['id']], [1, 2], reason: 'a worker never deletes');
      expect(await rawRows(path, 'SELECT key FROM __fluent_deferred_deletes'), hasLength(1));
      sync = await FluentDb.autoSync(() => worker(name, [todoPull(const []), orderRoute(window: hold)]));
      await sync!.syncNow();
      expect([for (final Map<String, Object?> x in await rawRows(path, 'SELECT id FROM todos ORDER BY id')) x['id']], [2]);
      expect(await rawRows(path, 'SELECT key FROM __fluent_deferred_deletes'), isEmpty);
    });

    test('gives way to a live claim of the app: nothing is sent', () async {
      final String name = db.name;
      final String path = orders.db.path;
      await start(setupOf([orderRoute(window: hold)]));
      await orders.save(Order(id: 1, status: 'a'));
      await sync!.stop();
      sync = null;
      await FluentDb.close();
      final other = await databaseFactoryFfi.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
      await other.rawUpdate("UPDATE __fluent_sync_owner SET owner = 'app-x', kind = 'app', alive_until = ?, wanted = 0", [db.clock.now.add(const Duration(minutes: 5)).millisecondsSinceEpoch]);
      await other.close();
      final FluentSyncRunReport r = await FluentDb.runSync(() => worker(name, [orderRoute()]));
      expect((r.skipped, r.sent), (FluentSyncSkip.appActive, 0));
      await FluentDb.close();
      expect(await rawRows(path, "SELECT id FROM __fluent_outbox WHERE status = 'pending'"), hasLength(1));
    });

    test('does not purge old entries (the app does), reports its run with errors and routes, and keeps them for the app', () async {
      await start(setupOf(keepSent: const Duration(minutes: 10), [orderRoute(window: hold)]));
      await orders.save(Order(id: 1, status: 'a'));
      await sync!.syncNow();
      await orders.saveAll([Order(id: 2, status: 'a'), Order(id: 3, status: 'a')]);
      final String path = orders.db.path;
      await sync!.stop();
      sync = null;
      await FluentDb.close();
      final String name = db.name;
      db.clock.advance(const Duration(hours: 3));
      final FluentSyncRunReport r = await FluentDb.runSync(() => worker(name, [orderRoute(send: (e) => e.rowKey == 3 ? throw FluentSyncException('worker boom', statusCode: 500) : const FluentSendResult.sent())]));
      expect((r.sent, r.failed), (1, 1));
      await FluentDb.close();
      expect(await rawRows(path, "SELECT id FROM __fluent_outbox WHERE status = 'sent'"), hasLength(2), reason: 'the old sent entry stays: only the app purges');
      sync = await FluentDb.autoSync(() => worker(name, [orderRoute(window: hold)]));
      final List<FluentSyncRunReport> background = await sync!.backgroundRuns();
      expect(background, hasLength(1));
      expect((background.single.runner, background.single.sent, background.single.failed, background.single.skipped), (FluentSyncRunner.worker, 1, 1, null));
      expect(background.single.routes, {'orders': 1});
      expect(background.single.errors.single, contains('worker boom'));
    });
  });

  group('state routes in a run', () {
    test('push and pull of one run are one sync: both happen, and the report counts both', () async {
      final List<int> pushed = [];
      await start(setupOf([
        FluentRoute.state<Todo>(
          onPush: (b) async {
            pushed.addAll([for (final Todo t in b.changed) t.id!]);
            return const FluentPushResult.accepted();
          },
          onPull: (q) async => FluentPullResult(items: [Todo(id: 10, title: 'server')]),
        ),
      ]));
      await todos.save(Todo(id: 1, title: 'local'));
      final FluentSyncRunReport r = await sync!.syncNow();
      expect(pushed, contains(1));
      expect(r.sent, greaterThanOrEqualTo(1));
      expect(r.pulled, 1, reason: 'the pull is part of the same run');
      expect((await todos.findById(10))?.title, 'server');
    });

    test('lastPullAt moves only with a successful pull: not with a push, not with a failed pull', () async {
      bool failPull = true;
      int pushes = 0;
      sync = await FluentDb.autoSync(
        () => setupOf([
          FluentRoute.state<Todo>(
            window: FluentWindow.immediate,
            onPush: (b) async {
              pushes++;
              return const FluentPushResult.accepted();
            },
            onPull: (q) async => failPull ? throw FluentSyncException('down', statusCode: 500) : const FluentPullResult(items: []),
          ),
        ]),
      );
      await sync!.syncNow();
      expect((await sync!.stats()).routes.single.lastPullAt, isNull, reason: 'the pull failed');
      failPull = false;
      await sync!.syncNow();
      pushes = 0;
      final int pulledAt = db.clock.now.millisecondsSinceEpoch;
      expect((await sync!.stats()).routes.single.lastPullAt?.millisecondsSinceEpoch, pulledAt);
      db.clock.advance(const Duration(seconds: 10));
      await todos.save(Todo(id: 1, title: 'x'));
      await eventually(() => pushes == 1, 'pushed by the automatic run');
      await quiet();
      expect((await sync!.stats()).routes.single.lastPullAt?.millisecondsSinceEpoch, pulledAt, reason: 'a push is not a pull');
    });

    for (final (String, Duration, int) c in [('just before', const Duration(minutes: 1) - const Duration(milliseconds: 1), 0), ('exactly at', const Duration(minutes: 1), 1)]) {
      test('coming back ${c.$1} pullMinInterval: ${c.$3 == 1 ? 'pulls' : 'does not pull'}', () async {
        int pulls = 0;
        await start(setupOf([FluentRoute.state<Todo>(onPull: (q) async {
          pulls++;
          return const FluentPullResult(items: []);
        })]));
        await sync!.handleLifecycle(AppLifecycleState.paused);
        db.clock.advance(c.$2);
        pulls = 0;
        await sync!.handleLifecycle(AppLifecycleState.resumed);
        await quiet();
        expect(pulls, c.$3);
      });
    }

    test('a state route that cannot reach the server makes the app offline, one answered with 500 does not; the error goes to onError as thrown', () async {
      Object? fail = StateError('bug in the callback');
      final List<FluentSyncError> errors = [];
      sync = await FluentDb.autoSync(
        () => FluentSyncSetup(
          groups: const [],
          stableFor: Duration.zero,
          onError: errors.add,
          routes: [FluentRoute.state<Todo>(window: FluentWindow.immediate, onPush: (b) async => fail == null ? const FluentPushResult.accepted() : throw fail)],
        ),
      );
      await todos.save(Todo(id: 1, title: 'x'));
      await sync!.syncNow();
      expect(sync!.current.online, isNull, reason: 'a bug is not a network error: nothing is known');
      fail = const SocketException('no route');
      errors.clear();
      await sync!.syncNow();
      expect(sync!.current.online, isFalse);
      expect(errors, isNotEmpty);
      expect(errors.last.route, 'state:Todo');
      expect((errors.last.error as FluentException).cause, isA<SocketException>(), reason: 'the original error is kept');
      fail = FluentSyncException('server broke', statusCode: 500);
      errors.clear();
      final FluentSyncRunReport r = await sync!.syncNow();
      expect(sync!.current.online, isTrue, reason: 'the server answered');
      expect(errors.single.error, isA<FluentSyncException>());
      expect(r.failed, 1);
      expect(r.errors.single, contains('state:Todo'));
    });

    test('after losing the connection the route goes again when the offline wait ends, not after its own backoff', () async {
      bool down = true;
      final List<int> pushed = [];
      sync = await FluentDb.autoSync(
        () => FluentSyncSetup(
          groups: const [],
          stableFor: Duration.zero,
          offlineRetry: const Duration(seconds: 1),
          routes: [
            FluentRoute.state<Todo>(
              window: FluentWindow.immediate,
              onPush: (b) async {
                if (down) throw const SocketException('down');
                pushed.addAll([for (final Todo t in b.changed) t.id!]);
                return const FluentPushResult.accepted();
              },
            ),
          ],
        ),
      );
      await todos.save(Todo(id: 1, title: 'x'));
      await eventually(() => sync!.current.online == false, 'offline');
      await quiet();
      down = false;
      db.clock.advance(const Duration(seconds: 2)); // the offline wait (2 x offlineRetry) ends
      await eventually(() => pushed.isNotEmpty, 'sent at once, although the route would back off 2.5 s or more');
    });
  });

  group('overlapping runs', () {
    test('a forced sync asked while a run is on is honoured, even when an automatic request follows it', () async {
      final Completer<void> release = Completer<void>();
      bool block = true;
      await start(setupOf([
        orderRoute(name: 'audit', send: (e) async {
          if (block) {
            block = false;
            await release.future;
          }
          return const FluentSendResult.sent();
        }),
        orderRoute(window: hold),
      ]));
      await orders.save(Order(id: 1, status: 'a'));
      await eventually(() => !block, 'the automatic run is inside the first call');
      final Future<FluentSyncRunReport> forced = sync!.syncNow(); // forced
      await quiet();
      await orders.save(Order(id: 2, status: 'a')); // an automatic request follows
      await quiet();
      release.complete();
      await forced.timeout(const Duration(seconds: 10));
      final Map<Object?, FluentOutboxStatus> held = {for (final FluentOutboxEntry<Object?> e in await sync!.entries(route: 'orders')) e.rowKey: e.status};
      expect(held, {1: FluentOutboxStatus.sent, 2: FluentOutboxStatus.sent}, reason: 'the held entries went with the forced sync');
    });
  });

  group('one run, several entries', () {
    test('a pause (401) or a bug in the callback stops the route for the run: later entries are not tried; a bug says nothing about the network', () async {
      int calls = 0;
      Object? fail = StateError('bug in the callback');
      await start(setupOf([orderRoute(window: hold, send: (e) {
        calls++;
        throw fail!;
      })]));
      await orders.saveAll([for (int i = 1; i <= 3; i++) Order(id: i, status: 'a')]);
      await sync!.syncNow();
      expect(calls, 1, reason: 'a bug stops the route');
      expect(sync!.current.online, isNull, reason: 'no answer and no loss: nothing is known about the network');
      fail = FluentSyncException('unauthorized', statusCode: 401);
      calls = 0;
      await sync!.syncNow();
      expect(calls, 1, reason: '401');
      expect([for (final FluentOutboxEntry<Object?> e in await sync!.entries()) e.attempts].where((a) => a > 1), isEmpty);
    });

    test('a route paused for this run does not hold back a route that waits for it ("after") when that one has its own entries due', () async {
      bool pause = false;
      final List<String> sent = [];
      sync = await FluentDb.autoSync(
        () => FluentSyncSetup(
          groups: const [],
          stableFor: Duration.zero,
          routes: [
            FluentRoute.event<Order>('status', when: (o, n) => n != null && n.status != 'done', window: hold, send: FluentSend.one((e) async {
              if (pause) throw FluentSyncException('unauthorized', statusCode: 401);
              return const FluentSendResult.sent();
            })),
            FluentRoute.event<Order>('complete', when: (o, n) => n?.status == 'done', window: hold, after: const ['status'], send: FluentSend.one((e) async {
              sent.add('complete:${e.rowKey}');
              return e.rowKey == 3 && sent.length == 1 ? const FluentSendResult.retryLater(after: Duration.zero) : const FluentSendResult.sent();
            })),
          ],
        ),
      );
      await orders.save(Order(id: 3, status: 'done')); // only "complete" has an entry for row 3; its first try fails
      await sync!.syncNow();
      expect(sent, ['complete:3']);
      await orders.save(Order(id: 4, status: 'a')); // "status" has something to send, and fails with 401
      pause = true;
      await sync!.syncNow();
      expect(sent, ['complete:3', 'complete:3'], reason: 'the retry of row 3 does not wait for a paused route');
    });

    test('a failed call that asked to wait is tried again by the engine itself when the time has come', () async {
      int calls = 0;
      await start(setupOf([orderRoute(send: (e) => ++calls == 1 ? const FluentSendResult.retryLater(after: Duration(seconds: 30)) : const FluentSendResult.sent())]));
      await orders.save(Order(id: 1, status: 'a'));
      await eventually(() => calls == 1, 'first try');
      await eventually(() => sync!.current.failed == 1, 'stored as failed');
      db.clock.advance(const Duration(seconds: 30));
      await eventually(() => calls == 2, 'second try');
      await eventually(() => sync!.current.pending == 0, 'sent');
    });

    test('a retry that falls due while the engine plans its next wake-up runs at once (no idle back-off for it)', () async {
      int calls = 0;
      bool moved = false;
      // The clock moves between the look for the next due time and the use of its answer: the entry was not due when
      // looked at, and is due when the answer is used. It must run, not wait out the idle pause (a test clock never moves
      // past it; a real one made the retry up to 5 s late).
      FluentSyncEngine.beforeScheduleUse = () {
        if (calls >= 1 && !moved) {
          moved = true;
          db.clock.advance(const Duration(seconds: 30));
        }
      };
      addTearDown(() => FluentSyncEngine.beforeScheduleUse = null);
      await start(setupOf([orderRoute(send: (e) => ++calls == 1 ? const FluentSendResult.retryLater(after: Duration(seconds: 30)) : const FluentSendResult.sent())]));
      await orders.save(Order(id: 1, status: 'a'));
      await eventually(() => moved, 'the clock moved during the planning');
      await eventually(() => calls == 2, 'the retry ran when it fell due');
      await eventually(() => sync!.current.pending == 0, 'sent');
    });

    /// Runs that find nothing to send must not follow each other without a pause: counts the runs of a quiet moment.
    Future<int> runsWhileQuiet(List<FluentRoute> routes, Future<void> Function() act, {FutureOr<bool> Function()? ready}) async {
      int probes = 0;
      sync = await FluentDb.autoSync(
        () => setupOf(
          routes,
          ready: ready == null
              ? null
              : () {
                  probes++;
                  return ready();
                },
          reachability: FluentReachability.check(() async {
            if (ready == null) probes++;
            return true;
          }),
        ),
      );
      await sync!.syncNow();
      await act();
      await quiet();
      final int before = probes;
      await quiet();
      return probes - before;
    }

    test('a failed entry that waits for its retry is not a reason to run until it is due', () async {
      int calls = 0;
      final int runs = await runsWhileQuiet([orderRoute(send: (e) => ++calls == 1 ? const FluentSendResult.retryLater(after: Duration(seconds: 30)) : const FluentSendResult.sent())], () async {
        await orders.save(Order(id: 1, status: 'a'));
        await eventually(() => calls == 1, 'first try');
      });
      expect(runs, lessThan(2));
      db.clock.advance(const Duration(seconds: 31));
      await eventually(() => calls == 2, 'sent again when it is due');
    });

    test('an entry held by a refused one of its row is not a reason to run', () async {
      int calls = 0;
      final int runs = await runsWhileQuiet([orderRoute(send: (e) {
        calls++;
        return const FluentSendResult.rejected('no');
      })], () async {
        await orders.save(Order(id: 1, status: 'a'));
        await eventually(() => calls == 1, 'refused');
        await orders.save(Order(id: 1, status: 'b'));
      });
      expect((calls, runs < 2), (1, true), reason: '$runs runs');
    });

    test('not ready: changes wait without a run after a run; they go once the app is ready', () async {
      bool signedIn = false;
      int calls = 0;
      final int runs = await runsWhileQuiet([orderRoute(send: (e) {
        calls++;
        return const FluentSendResult.sent();
      })], () => orders.save(Order(id: 1, status: 'a')), ready: () => signedIn);
      expect((calls, runs < 2), (0, true), reason: '$runs runs');
      signedIn = true;
      db.clock.advance(const Duration(minutes: 5));
      await eventually(() => calls == 1, 'asked again later');
    });

    test('a row the server refuses in a push is not pushed again and again', () async {
      int pushes = 0;
      final int runs = await runsWhileQuiet([
        FluentRoute.state<Todo>(
          window: FluentWindow.immediate,
          onPush: (b) async {
            pushes++;
            return FluentPushResult.accepted(rejected: [for (final Todo t in b.changed) t.id!]);
          },
        ),
      ], () async {
        await todos.save(Todo(id: 1, title: 'a'));
        await eventually(() => pushes >= 1, 'pushed');
      });
      expect(runs, lessThan(2));
      expect(pushes, 1);
      db.clock.advance(const Duration(minutes: 5));
      await sync!.syncNow();
      expect(pushes, 1, reason: 'the same row would be refused again');
      await todos.save(Todo(id: 1, title: 'corrected'));
      await eventually(() => pushes == 2, 'a new change goes again');
    });

    test('a file another executor holds is not asked for without a pause', () async {
      int calls = 0;
      final int runs = await runsWhileQuiet([orderRoute(send: (e) {
        calls++;
        return const FluentSendResult.sent();
      })], () async {
        await orders.db.rawUpdate("UPDATE __fluent_sync_owner SET owner = 'other', kind = 'worker', alive_until = ?", [FluentClock.millis + 60000]);
        await orders.save(Order(id: 1, status: 'a'));
      });
      expect((calls, runs < 2), (0, true), reason: '$runs runs');
      db.clock.advance(const Duration(seconds: 70));
      await eventually(() => calls == 1, 'sent when the other one is gone');
    });

    test('entries of a killed sync go again by themselves when their lease ran out', () async {
      int calls = 0;
      await start(setupOf([orderRoute(window: const FluentWindow(), send: (e) {
        calls++;
        return const FluentSendResult.sent();
      })]));
      await orders.save(Order(id: 1, status: 'a'));
      await orders.db.rawUpdate("UPDATE __fluent_outbox SET status = 'sending', lease_owner = 'gone', lease_until = ? WHERE kind = 'event'", [FluentClock.millis + 90000]);
      await sync!.syncNow();
      db.clock.advance(const Duration(seconds: 80));
      await quiet();
      expect(calls, 0, reason: 'the other sync may still send it');
      db.clock.advance(const Duration(seconds: 11));
      await eventually(() => calls == 1, 'taken over');
    });

    test('stopping while a call is in flight lets it end and starts no further call', () async {
      final Completer<void> release = Completer<void>();
      int calls = 0;
      await start(setupOf([orderRoute(window: hold, send: (e) async {
        calls++;
        await release.future;
        return const FluentSendResult.sent();
      })]));
      await orders.saveAll([for (int i = 1; i <= 3; i++) Order(id: i, status: 'a')]);
      final Future<FluentSyncRunReport> run = sync!.syncNow();
      await eventually(() => calls == 1, 'the call is in flight');
      final FluentAutoSync s = sync!;
      sync = null;
      final Future<void> stopped = s.stop();
      await quiet();
      release.complete();
      await stopped;
      expect((await run).sent, 1);
      expect(calls, 1);
      final Map<Object?, FluentOutboxStatus> by = {for (final FluentOutboxEntry<Object?> e in await s.entries()) e.rowKey: e.status};
      expect(by, {1: FluentOutboxStatus.sent, 2: FluentOutboxStatus.pending, 3: FluentOutboxStatus.pending});
    });

    test('a budget ends the run exactly when it is used up', () async {
      final String name = db.name;
      await start(setupOf([orderRoute(window: hold)]));
      await orders.saveAll([for (int i = 1; i <= 5; i++) Order(id: i, status: 'a')]);
      await sync!.stop();
      sync = null;
      await FluentDb.close();
      final FluentSyncRunReport r = await FluentDb.runSync(
        () => FluentSyncSetup(
          groups: [FluentGroup(dbKey: FluentDbKey(name), providerList: [OrderProvider(), TodoProvider()])],
          stableFor: Duration.zero,
          routes: [orderRoute(send: (e) {
            db.clock.advance(const Duration(seconds: 5));
            return const FluentSendResult.sent();
          })],
        ),
        budget: const Duration(seconds: 10),
      );
      expect(r.sent, 2, reason: 'two calls of 5 s use the 10 s up');
    });
  });

  group('what an error means', () {
    for (final (String, Object Function(), String, int) c in [
      ('a timeout', () => TimeoutException('slow'), 'failed', 0),
      ('a handshake error', () => const HandshakeException('tls'), 'failed', 0),
      ('a TLS error', () => const TlsException('tls'), 'failed', 0),
      ('an HTTP I/O error', () => const HttpException('io'), 'failed', 0),
      ('a network error inside a sync exception', () => FluentSyncException('wrapped', cause: const SocketException('down')), 'failed', 0),
      ('a redirect status', () => FluentSyncException('moved', statusCode: 301), 'failed', 1),
      ('a 404', () => FluentSyncException('missing', statusCode: 404), 'dead', 1),
      ('a 408', () => FluentSyncException('timeout', statusCode: 408), 'failed', 1),
    ]) {
      test('${c.$1} ${c.$3 == 'dead' ? 'makes the entry dead' : (c.$4 == 0 ? 'is no fault of the entry: the try is not counted' : 'counts as a try, the entry waits')}', () async {
        await start(setupOf([orderRoute(window: hold, maxAttempts: 5, send: (e) => throw c.$2())]));
        await orders.save(Order(id: 1, status: 'a'));
        await sync!.syncNow();
        final FluentOutboxEntry<Object?> e = (await sync!.entries()).single;
        expect((e.status.name, e.attempts), (c.$3, c.$4));
      });
    }

    test('403 pauses the route like 401; a network error does not count as a try, a server error does', () async {
      Object? fail = FluentSyncException('forbidden', statusCode: 403);
      await start(setupOf([orderRoute(window: hold, maxAttempts: 5, send: (e) => throw fail!)]));
      await orders.save(Order(id: 1, status: 'a'));
      await sync!.syncNow();
      expect(sync!.current.needsAttention, {'orders'});
      expect((await sync!.entries()).single.status, FluentOutboxStatus.pending);
      fail = const SocketException('down');
      await sync!.syncNow();
      expect((await sync!.entries()).single.attempts, 0);
      fail = FluentSyncException('boom', statusCode: 503);
      await sync!.syncNow();
      expect((await sync!.entries()).single.attempts, 1);
    });
  });

  group('answers', () {
    test('a batch callback that answers with the wrong number of results fails the whole call; nothing is marked sent', () async {
      final List<FluentSyncError> errors = [];
      sync = await FluentDb.autoSync(
        () => FluentSyncSetup(
          groups: const [],
          stableFor: Duration.zero,
          onError: errors.add,
          routes: [
            FluentRoute.event<Order>('orders', when: (o, n) => n != null, window: hold, send: FluentSend.batch((b) async => [const FluentSendResult.sent()], max: 10)),
          ],
        ),
      );
      await orders.saveAll([Order(id: 1, status: 'a'), Order(id: 2, status: 'a')]);
      final FluentSyncRunReport r = await sync!.syncNow();
      expect(r.sent, 0);
      expect({for (final FluentOutboxEntry<Object?> e in await sync!.entries()) e.status}, {FluentOutboxStatus.failed});
      expect(errors.single.entries, hasLength(2));
    });

    test('the runs of the app are not kept for the next start; only unseen runs of a worker are shown', () async {
      await start(setupOf([orderRoute(window: hold)]));
      await orders.save(Order(id: 1, status: 'a'));
      await sync!.syncNow();
      expect(await orders.db.rawQuery("SELECT * FROM __fluent_sync_runs WHERE kind = 'app'"), isNotEmpty);
      await sync!.stop();
      sync = await FluentDb.autoSync(() => setupOf([orderRoute(window: hold)]));
      expect(await orders.db.rawQuery("SELECT * FROM __fluent_sync_runs WHERE kind = 'app' AND sent = 1"), isEmpty);
      expect(sync!.current.backgroundRuns, isEmpty);
    });
  });

  group('records of state routes', () {
    Future<void> foreign() async {
      // Records of other tables, other kinds and event entries that look like the pushed row (same key, "sending").
      for (final (String, String, String) r in [('orders', 'row', 'state'), ('todos', 'delete', 'state'), ('todos', 'row', 'other')]) {
        await orders.db.rawInsert(
          "INSERT INTO __fluent_outbox (tbl, kind, row_key, route, status, attempts, created_at) VALUES (?, ?, '1', ?, 'sending', 0, 1)",
          [r.$1, r.$2, r.$3],
        );
      }
    }

    Future<List<String>> states() async => [
      for (final Map<String, Object?> r in await orders.db.rawQuery("SELECT tbl, kind, route, status FROM __fluent_outbox WHERE NOT (tbl = 'todos' AND kind = 'row' AND route = 'state') ORDER BY id"))
        '${r['tbl']}/${r['kind']}/${r['route']}:${r['status']}',
    ];

    test('a failed push marks the records of its own rows failed and no others; a successful push marks them sent', () async {
      bool fail = true;
      await start(setupOf([
        FluentRoute.state<Todo>(window: FluentWindow.immediate, onPush: (b) async => fail ? throw FluentSyncException('down', statusCode: 500) : const FluentPushResult.accepted()),
      ]));
      await foreign();
      await todos.save(Todo(id: 1, title: 'a'));
      await sync!.syncNow();
      Future<Map<String, Object?>> mine() async => (await orders.db.rawQuery("SELECT status, last_error FROM __fluent_outbox WHERE tbl = 'todos' AND kind = 'row' AND route = 'state'")).single;
      expect((await mine())['status'], 'failed');
      expect((await mine())['last_error'], contains('down'));
      expect(await states(), ['orders/row/state:sending', 'todos/delete/state:sending', 'todos/row/other:sending']);
      fail = false;
      await sync!.syncNow();
      expect((await mine())['status'], 'sent');
      expect(await states(), ['orders/row/state:sending', 'todos/delete/state:sending', 'todos/row/other:sending']);
    });

    test('a cancelled-looking push (the server refuses a row) marks that row dead with the reason, the others sent', () async {
      await start(setupOf([
        FluentRoute.state<Todo>(window: FluentWindow.immediate, onPush: (b) async => FluentPushResult.accepted(rejected: [for (final Todo t in b.changed) if (t.id == 1) t.id!])),
      ]));
      await todos.saveAll([Todo(id: 1, title: 'a'), Todo(id: 2, title: 'b')]);
      await sync!.syncNow();
      final Map<Object?, FluentOutboxEntry<Object?>> by = {for (final FluentOutboxEntry<Object?> e in await sync!.entries(route: 'state:Todo')) e.rowKey: e};
      expect((by[1]!.status, by[1]!.lastError), (FluentOutboxStatus.dead, 'rejected by the server'));
      expect(by[2]!.status, FluentOutboxStatus.sent);
    });

    test('the key of a state entry is the table, the row and its version', () async {
      await start(setupOf([FluentRoute.state<Todo>(window: hold, onPush: (b) async => const FluentPushResult.accepted())]));
      await todos.save(Todo(id: 1, title: 'a'));
      await sync!.syncNow();
      final FluentOutboxEntry<Object?> e = (await sync!.entries(route: 'state:Todo')).single;
      final Object? version = (await orders.db.rawQuery("SELECT version FROM __fluent_outbox WHERE tbl = 'todos'")).single['version'];
      expect(e.key, endsWith(':${version ?? ''}'));
      expect(e.key, startsWith('todos:1:'));
    });
  });

  group('small values', () {
    test('progress counts what is left, never below zero', () {
      expect(const FluentSyncProgress(total: 5, sent: 2).remaining, 3);
      expect(const FluentSyncProgress(total: 5, sent: 3, failed: 1, dead: 1).remaining, 0);
      expect(const FluentSyncProgress(total: 1, sent: 3).remaining, 0);
    });

    test('a run report is empty only when nothing was sent, failed, refused, pulled or reported', () {
      FluentSyncRunReport report({int sent = 0, int failed = 0, int dead = 0, int pulled = 0, List<String> errors = const []}) =>
          FluentSyncRunReport(runner: FluentSyncRunner.app, startedAt: t0, endedAt: t0, sent: sent, failed: failed, dead: dead, pulled: pulled, errors: errors);
      expect(report().isEmpty, isTrue);
      expect(report(sent: 1).isEmpty, isFalse);
      expect(report(failed: 1).isEmpty, isFalse);
      expect(report(dead: 1).isEmpty, isFalse);
      expect(report(pulled: 1).isEmpty, isFalse);
      expect(report(errors: ['x']).isEmpty, isFalse);
    });
  });

  group('syncWithServer', () {
    test('a token cancelled at once starts nothing; one cancelled during a callback ends the call, and the callback failing later is not an unhandled error', () async {
      int calls = 0;
      final FluentCancelToken early = FluentCancelToken()..cancel();
      final FluentSyncResult<Todo> r = await todos.syncWithServer(strategy: FluentSyncStrategy.pull, cancel: early, onPull: (q) async {
        calls++;
        return const FluentPullResult(items: []);
      });
      expect((r.isCancelled, calls), (true, 0));
      final Completer<void> late = Completer<void>();
      final FluentCancelToken token = FluentCancelToken();
      final Future<FluentSyncResult<Todo>> running = todos.syncWithServer(strategy: FluentSyncStrategy.pull, cancel: token, onPull: (q) async {
        await late.future;
        throw StateError('too late');
      });
      await quiet();
      token.cancel();
      expect((await running).isCancelled, isTrue);
      late.complete();
      await quiet(); // an error of the abandoned callback would fail the test as an uncaught async error
    });
  });

  group('stopped engine', () {
    test('after stop nothing is sent any more, and the claim is not taken again', () async {
      final List<Object?> sent = [];
      await start(setupOf([orderRoute(window: hold, send: (e) {
        sent.add(e.rowKey);
        return const FluentSendResult.sent();
      })]));
      await orders.save(Order(id: 1, status: 'a'));
      final FluentAutoSync s = sync!;
      await s.stop();
      sync = null;
      final FluentSyncRunReport r = await s.syncNow();
      expect(sent, isEmpty);
      expect(r.sent, 0);
      expect((await orders.db.rawQuery('SELECT alive_until FROM __fluent_sync_owner')).single['alive_until'], 0);
    });
  });
}
