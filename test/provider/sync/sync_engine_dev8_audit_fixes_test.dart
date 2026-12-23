// dev.8 audit fixes of the sync engine: a worker's "locked while opening" is decided by the cause (busy and locked,
// result code first), server waits are kept within [0, fluentMaxRetryDelay], stableFor waits in library time and ends
// with stop(), a reachability stream is let go when the engine stops (no leaked subscription), and the app takes off
// the deferred-deletion list only the keys it applied.
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';
import 'dart:io' show HttpDate;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common/sqlite_api.dart' show Batch, DatabaseException;
import 'package:sqflite_common/src/exception.dart' show SqfliteDatabaseException; // ignore: implementation_imports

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

Future<void> eventually(bool Function() ok, String reason) async {
  for (int i = 0; i < 300 && !ok(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(ok(), isTrue, reason: reason);
}

Future<void> quiet() => Future<void>.delayed(const Duration(milliseconds: 150));

void main() {
  setUpFluentTests();

  group('a worker\'s locked open (isLockedOpen)', () {
    DatabaseException sqlite(String message, {int? code}) => SqfliteDatabaseException(message, null, resultCode: code);
    FluentConfigException openFailed(Object cause, {FluentErrorCode code = FluentErrorCode.invalidConfiguration, String message = 'Database "x" failed'}) =>
        FluentConfigException(message, code: code, cause: cause);

    test('busy and locked by result code, also the extended codes', () {
      expect(FluentSyncEngine.isLockedOpen(openFailed(sqlite('x', code: 5))), isTrue, reason: 'SQLITE_BUSY');
      expect(FluentSyncEngine.isLockedOpen(openFailed(sqlite('x', code: 6))), isTrue, reason: 'SQLITE_LOCKED');
      expect(FluentSyncEngine.isLockedOpen(openFailed(sqlite('x', code: 262))), isTrue, reason: 'SQLITE_LOCKED_SHAREDCACHE');
      expect(FluentSyncEngine.isLockedOpen(openFailed(sqlite('x', code: 517))), isTrue, reason: 'SQLITE_BUSY_SNAPSHOT');
      expect(FluentSyncEngine.isLockedOpen(openFailed(sqlite('database is locked', code: 19))), isFalse, reason: 'the code wins over the text');
    });

    test('code-only messages and SQLite texts without a code', () {
      expect(FluentSyncEngine.isLockedOpen(openFailed(sqlite('DatabaseException(error (code 5))'))), isTrue);
      expect(FluentSyncEngine.isLockedOpen(openFailed(sqlite('DatabaseException(error (code 6))'))), isTrue);
      expect(FluentSyncEngine.isLockedOpen(openFailed(sqlite('database is locked'))), isTrue);
      expect(FluentSyncEngine.isLockedOpen(openFailed(sqlite('database table is locked'))), isTrue);
      expect(FluentSyncEngine.isLockedOpen(openFailed(sqlite('no such table: x'))), isFalse);
    });

    test('the wording of the message does not matter; the type, the code and the cause do', () {
      expect(FluentSyncEngine.isLockedOpen(openFailed(sqlite('x', code: 5), message: 'anything')), isTrue);
      expect(FluentSyncEngine.isLockedOpen(openFailed(sqlite('x', code: 5), code: FluentErrorCode.databaseCorrupt)), isFalse);
      expect(FluentSyncEngine.isLockedOpen(FluentQueryException('busy', cause: sqlite('x', code: 5))), isFalse);
      expect(FluentSyncEngine.isLockedOpen(openFailed(StateError('database is locked'))), isFalse, reason: "an app's error never counts");
      expect(FluentSyncEngine.isLockedOpen(openFailed(FluentQueryException('wrapped', cause: sqlite('x', code: 6)))), isTrue, reason: 'causes are followed');
      expect(FluentSyncEngine.isLockedOpen(StateError('database is locked')), isFalse);
    });
  });

  group('server waits are kept within [0, fluentMaxRetryDelay]', () {
    test('Retry-After: negative, huge, a date far ahead or past, normal', () {
      Duration? of(String v) => FluentHttpResponse(429, headers: {'Retry-After': v}).retryAfter;
      expect(of('-5'), Duration.zero);
      expect(of('0'), Duration.zero);
      expect(of('30'), const Duration(seconds: 30));
      expect(of('${fluentMaxRetryDelay.inSeconds - 1}'), fluentMaxRetryDelay - const Duration(seconds: 1));
      expect(of('${fluentMaxRetryDelay.inSeconds}'), fluentMaxRetryDelay);
      expect(of('99999999999999'), fluentMaxRetryDelay, reason: 'no overflow of the microseconds');
      expect(of(HttpDate.format(FluentClock.now().add(const Duration(days: 400)))), fluentMaxRetryDelay);
      expect(of(HttpDate.format(FluentClock.now().subtract(const Duration(days: 1)))), Duration.zero);
    });

    late FluentTestDb db;
    late OrderProvider orders;
    FluentAutoSync? sync;
    final DateTime t0 = DateTime.utc(2026, 12, 1, 12);

    setUp(() async {
      db = FluentTestDb(persistent: true);
      db.clock.set(t0);
      orders = OrderProvider();
      await db.open([orders]);
    });

    tearDown(() async {
      await sync?.stop();
      sync = null;
      await db.close();
    });

    // Raw: no capture, no engine (it is stopped between the cases).
    Future<void> wipe() async {
      await orders.db.rawDelete('DELETE FROM __fluent_outbox');
      await orders.db.rawDelete('DELETE FROM orders');
    }

    Future<Duration> waitAfter(FluentSendResult answer) async {
      sync = await FluentDb.autoSync(
        () => FluentSyncSetup(
          groups: const [],
          stableFor: Duration.zero,
          routes: [FluentRoute.event<Order>('orders', when: (o, n) => n != null, window: const FluentWindow(quiet: Duration(hours: 9), maxWait: Duration(hours: 9), maxItems: 1000), send: FluentSend.one((e) async => answer))],
        ),
      );
      await orders.save(Order(id: 1, status: 'a'));
      await sync!.syncNow();
      final FluentOutboxEntry<Object?> e = (await sync!.entries()).single;
      expect(e.status, FluentOutboxStatus.failed);
      final Duration wait = e.nextAttemptAt!.difference(t0);
      await sync!.stop();
      sync = null;
      return wait;
    }

    test('retryLater(after:) of a send callback', () async {
      expect(await waitAfter(const FluentSendResult.retryLater(after: Duration(seconds: -30))), Duration.zero);
      await wipe();
      expect(await waitAfter(const FluentSendResult.retryLater(after: Duration(days: 400))), fluentMaxRetryDelay);
      await wipe();
      expect(await waitAfter(const FluentSendResult.retryLater(after: Duration(seconds: 10))), const Duration(seconds: 10));
    });

    test('a throttled answer (429 / 503) holds the route for at most fluentMaxRetryDelay', () async {
      expect(await waitAfter(const FluentThrottledResult(after: Duration(days: 400))), fluentMaxRetryDelay);
      final List<int> sent = [];
      sync = await FluentDb.autoSync(
        () => FluentSyncSetup(
          groups: const [],
          stableFor: Duration.zero,
          routes: [
            FluentRoute.event<Order>('orders', when: (o, n) => n != null, window: FluentWindow.immediate, send: FluentSend.one((e) async {
              if (sent.length < 3) {
                sent.add(-1);
                return const FluentThrottledResult(after: Duration(days: 400));
              }
              sent.add(e.model!.id!);
              return const FluentSendResult.sent();
            })),
          ],
        ),
      );
      await wipe();
      await orders.saveAll([Order(id: 1, status: 'a'), Order(id: 2, status: 'b'), Order(id: 3, status: 'c')]);
      await eventually(() => sent.length >= 3, 'three throttled answers');
      await quiet();
      final int tried = sent.length;
      db.clock.advance(fluentMaxRetryDelay + const Duration(seconds: 1));
      await eventually(() => sent.length > tried, 'tried again after fluentMaxRetryDelay, not after 400 days');
    });
  });

  group('stableFor waits in library time', () {
    late FluentTestDb db;
    late OrderProvider orders;
    FluentAutoSync? sync;

    setUp(() async {
      db = FluentTestDb(persistent: true);
      db.clock.set(DateTime.utc(2026, 12, 1, 12));
      orders = OrderProvider();
      await db.open([orders]);
    });

    tearDown(() async {
      await sync?.stop();
      sync = null;
      await db.close();
    });

    Future<List<bool>> startOffline(bool Function() up) async {
      final List<bool> probes = [];
      sync = await FluentDb.autoSync(
        () => FluentSyncSetup(
          groups: const [],
          stableFor: const Duration(seconds: 5),
          reachability: FluentReachability.check(() async {
            probes.add(up());
            return probes.last;
          }),
          routes: [FluentRoute.event<Order>('orders', when: (o, n) => n != null, window: const FluentWindow(quiet: Duration(hours: 9), maxWait: Duration(hours: 9), maxItems: 1000), send: FluentSend.one((e) async => const FluentSendResult.sent()))],
        ),
      );
      await sync!.syncNow(); // offline
      await orders.save(Order(id: 1, status: 'a'));
      await sync!.handleLifecycle(AppLifecycleState.paused);
      probes.clear();
      return probes;
    }

    test('the second probe comes when the clock passed stableFor, not before (no real wait)', () async {
      bool up = false;
      final List<bool> probes = await startOffline(() => up);
      up = true;
      await sync!.handleLifecycle(AppLifecycleState.resumed);
      await eventually(() => probes.isNotEmpty, 'first probe');
      await quiet();
      expect(probes, [true], reason: 'waits for the clock');
      db.clock.advance(const Duration(seconds: 4, milliseconds: 999));
      await quiet();
      expect(probes, [true]);
      db.clock.advance(const Duration(milliseconds: 1));
      await eventually(() => probes.length == 2, 'second probe at stableFor');
      await eventually(() => sync!.current.online == true, 'online');
    });

    test('stop() during the wait ends it at once; nothing probes after the stop', () async {
      bool up = false;
      final List<bool> probes = await startOffline(() => up);
      up = true;
      await sync!.handleLifecycle(AppLifecycleState.resumed);
      await eventually(() => probes.isNotEmpty, 'first probe');
      await sync!.stop().timeout(const Duration(seconds: 5)); // the clock stands still: without the fix this hangs
      sync = null;
      db.clock.advance(const Duration(minutes: 1));
      await quiet();
      expect(probes, [true]);
    });
  });

  group('a reachability stream is let go', () {
    late FluentTestDb db;
    FluentAutoSync? sync;

    setUp(() async {
      db = FluentTestDb(persistent: true);
      await db.open([OrderProvider()]);
    });

    tearDown(() async {
      await sync?.stop();
      sync = null;
      await db.close();
    });

    FluentSyncSetup setupOf(Stream<bool> online) => FluentSyncSetup(
      groups: const [],
      stableFor: Duration.zero,
      reachability: FluentReachability.stream(online),
      routes: [FluentRoute.event<Order>('orders', when: (o, n) => n != null, send: FluentSend.one((e) async => const FluentSendResult.sent()))],
    );

    test('stop cancels the subscription; a restart with the same setup listens again; repeated restarts leak nothing', () async {
      final StreamController<bool> online = StreamController<bool>.broadcast();
      addTearDown(online.close);
      final FluentSyncSetup setup = setupOf(online.stream);
      for (int i = 0; i < 3; i++) {
        sync = await FluentDb.autoSync(() => setup);
        expect(online.hasListener, isTrue, reason: 'listening while it runs ($i)');
        online.add(false);
        await quiet();
        expect(sync!.current.online, isFalse);
        await sync!.stop();
        sync = null;
        expect(online.hasListener, isFalse, reason: 'no subscription after stop ($i)');
      }
    });

    test('a single-subscription stream cannot be listened to again: a warning, reachable, nothing throws', () async {
      final StreamController<bool> online = StreamController<bool>();
      addTearDown(online.close);
      final FluentSyncSetup setup = setupOf(online.stream);
      sync = await FluentDb.autoSync(() => setup);
      online.add(false);
      await quiet();
      await sync!.stop();
      expect(online.hasListener, isFalse);
      sync = await FluentDb.autoSync(() => setup);
      expect(await setup.reachability!.probe(), isTrue, reason: 'unknown counts as reachable');
      await db.settle();
      expect(db.issues.where((i) => i.kind == FluentIssueKind.configFallback && i.subject == 'reachability'), hasLength(1));
      await sync!.stop();
      sync = null;
    });

    test('a worker run listens only for the length of the run', () async {
      final StreamController<bool> online = StreamController<bool>.broadcast();
      addTearDown(online.close);
      final FluentSyncRunReport r = await FluentDb.runSync(() => setupOf(online.stream));
      expect(r.errors, isEmpty);
      expect(online.hasListener, isFalse);
    });
  });

  group('deferred deletions', () {
    late FluentTestDb db;
    late TodoProvider todos;
    FluentAutoSync? sync;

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

    FluentSyncSetup appSetup() => FluentSyncSetup(
      groups: const [],
      stableFor: Duration.zero,
      routes: [FluentRoute.state<Todo>(onPush: (b) async => const FluentPushResult.accepted(), onPull: (q) async => const FluentPullResult(items: []))],
    );

    Future<List<String>> deferred() async => [for (final Map<String, Object?> r in await todos.db.rawQuery('SELECT key FROM __fluent_deferred_deletes ORDER BY key')) r['key']! as String];

    test('a key deferred after the read waits for the next run instead of being dropped', () async {
      await todos.saveAll([Todo(id: 1, title: 'a'), Todo(id: 2, title: 'b')]);
      sync = await FluentDb.autoSync(appSetup);
      await sync!.syncNow();
      await todos.db.rawInsert("INSERT INTO __fluent_deferred_deletes (tbl, key) VALUES ('todos', '1')");
      // While the app applies 1, a worker keeps the deletion of 2 (queued on the connection before the clean-up).
      bool added = false;
      final StreamSubscription<FluentChangeEvent<dynamic>> sub = FluentEngine().changeStream.where((e) => e.table == 'todos').listen((_) {
        if (added) return;
        added = true;
        unawaited(todos.db.rawInsert("INSERT INTO __fluent_deferred_deletes (tbl, key) VALUES ('todos', '2')"));
      });
      addTearDown(sub.cancel);
      await sync!.syncNow();
      expect(added, isTrue);
      expect(await todos.findById(1), isNull);
      expect(await deferred(), ['2'], reason: 'only the applied key left the list');
      await sync!.syncNow();
      expect(await todos.findById(2), isNull);
      expect(await deferred(), isEmpty);
    });

    test('many keys (over two chunks) are all applied and all taken off; none: nothing happens', () async {
      await todos.saveAll([for (int i = 1; i <= 1001; i++) Todo(id: i, title: '$i')]);
      sync = await FluentDb.autoSync(appSetup);
      await sync!.syncNow();
      expect(await deferred(), isEmpty);
      final Batch b = todos.db.batch();
      for (int i = 1; i <= 1001; i++) {
        b.rawInsert("INSERT INTO __fluent_deferred_deletes (tbl, key) VALUES ('todos', ?)", ['$i']);
      }
      await b.commit(noResult: true);
      await sync!.syncNow();
      expect(await todos.count(), 0);
      expect(await deferred(), isEmpty);
    });
  });
}
