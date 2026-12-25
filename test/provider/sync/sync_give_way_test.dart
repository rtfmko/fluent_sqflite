// dev.8.4 (audit L1, M5): a background worker gives way to the app. `syncWithServer` of the app takes the database it
// syncs (the worker ends its call, stores the answer, goes on with its other databases); a worker that hangs holds the
// app up for a moment only. A worker the system stops starts nothing more, gives its claim and entries back and closes.
@Timeout(Duration(seconds: 60))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common/sqflite.dart' show Database, OpenDatabaseOptions, databaseFactory;

import '../../helpers/query_counter.dart';
import 'sync_todo_models.dart';

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late OrderProvider orders;
  late TodoProvider todos;
  late OtherProvider others;
  late String path;
  final DateTime t0 = DateTime.utc(2026, 12, 9, 12);

  setUp(() async {
    db = FluentTestDb(persistent: true);
    db.clock.set(t0);
    orders = OrderProvider();
    todos = TodoProvider();
    others = OtherProvider();
    await db.open([orders, todos, others]);
    path = orders.db.path;
  });

  tearDown(() => db.close());

  Future<R> outside<R>(Future<R> Function(Database raw) body) async {
    final Database raw = await databaseFactory.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
    try {
      return await body(raw);
    } finally {
      await raw.close();
    }
  }

  Future<Map<String, Object?>> claim() => outside((raw) async => (await raw.rawQuery('SELECT * FROM __fluent_sync_owner')).single);

  FluentRoute event([Future<FluentSendResult> Function(FluentOutboxEntry<Order> e)? answer, int concurrency = 1]) =>
      FluentRoute.event<Order>('orders', when: (o, n) => true, window: hold, concurrency: concurrency, send: FluentSend.one(answer ?? (e) async => const FluentSendResult.sent()));

  /// The app ran auto sync once: the file has the sync tables.
  Future<void> autoSyncOnce([List<FluentRoute>? routes]) async {
    final FluentAutoSync sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], routes: routes ?? [event()], stableFor: Duration.zero));
    await sync.syncNow();
    await sync.stop();
  }

  Future<void> workerHolds() => todos.db.rawUpdate("UPDATE __fluent_sync_owner SET owner = 'worker-x', kind = 'worker', alive_until = ?, wanted = 0 WHERE id = 1", [FluentClock.millis + 60000]);

  Future<FluentSyncResult<Todo>> push(Future<FluentPushResult<Todo>> Function(FluentSyncBatch<Todo> b) onPush, {FluentCancelToken? cancel}) => todos.syncWithServer(strategy: FluentSyncStrategy.push, onPush: onPush, cancel: cancel);

  group('syncWithServer of the app next to a worker (L1)', () {
    test('it asks the worker to hand over, waits for it, holds the claim while it sends and gives it back', () async {
      await autoSyncOnce();
      await todos.save(Todo(id: 1, title: 'a'));
      await workerHolds();
      final List<Map<String, Object?>> during = [];
      bool released = false;
      final Future<FluentSyncResult<Todo>> run = push((b) async {
        expect(released, isTrue, reason: 'not next to the worker');
        during.add(await claim());
        return const FluentPushResult.accepted();
      });
      while ((await claim())['wanted'] != 1) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(during, isEmpty);
      released = true;
      await todos.db.rawUpdate("UPDATE __fluent_sync_owner SET alive_until = 0, wanted = 0 WHERE owner = 'worker-x'");
      expect((await run).pushed, 1);
      expect(during.single['kind'], 'app');
      expect(during.single['alive_until'], greaterThan(FluentClock.millis));
      expect((await claim())['alive_until'], 0);
    });

    test('a worker that hangs: the app waits a moment only, then sends itself, with the same idempotency key', () async {
      await autoSyncOnce();
      await todos.save(Todo(id: 1, title: 'a'));
      final String key = (await todos.pendingSyncBatch()).rowKeys.values.single;
      await workerHolds();
      final Stopwatch watch = Stopwatch()..start();
      String? sent;
      final FluentSyncResult<Todo> r = await push((b) async {
        sent = b.rowKeys.values.single;
        return const FluentPushResult.accepted();
      });
      expect(r.pushed, 1);
      expect(sent, key);
      expect(watch.elapsed, allOf(greaterThan(const Duration(milliseconds: 2500)), lessThan(const Duration(seconds: 8))));
      expect((await claim())['owner'], isNot('worker-x'), reason: 'the worker finds its claim gone and stops');
    });

    test('a cancel ends the wait for the worker', () async {
      await autoSyncOnce();
      await todos.save(Todo(id: 1, title: 'a'));
      await workerHolds();
      final FluentCancelToken cancel = FluentCancelToken();
      final Stopwatch watch = Stopwatch()..start();
      Timer(const Duration(milliseconds: 100), cancel.cancel);
      final FluentSyncResult<Todo> r = await push((b) => fail('cancelled before'), cancel: cancel);
      expect(r.isCancelled, isTrue);
      expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
    });

    test('a dead worker (its claim ran out) is not waited for', () async {
      await autoSyncOnce();
      await todos.save(Todo(id: 1, title: 'a'));
      await workerHolds();
      db.clock.advance(const Duration(seconds: 61));
      final Stopwatch watch = Stopwatch()..start();
      expect((await push((b) async => const FluentPushResult.accepted())).pushed, 1);
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
    });

    test('calls on two tables at once share the claim: it is given back after the last one', () async {
      await autoSyncOnce();
      await todos.save(Todo(id: 1, title: 'a'));
      await others.save(Other(id: 1, title: 'a'));
      final Completer<void> slow = Completer<void>();
      final Completer<void> started = Completer<void>();
      final Future<Object?> second = others.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (b) async {
        started.complete();
        await slow.future;
        return const FluentPushResult.accepted();
      });
      await started.future;
      await push((b) async => const FluentPushResult.accepted());
      expect((await claim())['alive_until'], greaterThan(FluentClock.millis), reason: 'the other call still sends');
      slow.complete();
      await second;
      expect((await claim())['alive_until'], 0);
    });

    test('auto sync in front holds the claim already: it stays with auto sync; without auto sync ever run nothing is written', () async {
      await todos.save(Todo(id: 1, title: 'a'));
      expect((await push((b) async => const FluentPushResult.accepted())).pushed, 1);
      expect(await outside((raw) => raw.rawQuery("SELECT 1 FROM sqlite_master WHERE name = '__fluent_sync_owner'")), isEmpty);
      final FluentAutoSync sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], routes: [event()], stableFor: Duration.zero));
      await sync.syncNow();
      final Map<String, Object?> before = await claim();
      await todos.save(Todo(id: 2, title: 'a'));
      expect((await push((b) async => const FluentPushResult.accepted())).pushed, 1);
      expect(await claim(), before);
      await sync.stop();
    });

    test('a call that fails or throws gives the claim back too', () async {
      await autoSyncOnce();
      await todos.save(Todo(id: 1, title: 'a'));
      expect((await push((b) => throw StateError('bug'))).isSuccess, isFalse);
      expect((await claim())['alive_until'], 0);
    });

    test('a real worker: it ends its call, stores the answer and stops with this database; nothing is sent twice', () async {
      await autoSyncOnce([event(), FluentRoute.state<Todo>(onPush: (b) async => const FluentPushResult.accepted(), window: hold)]);
      await todos.saveAll([for (int i = 1; i <= 6; i++) Todo(id: i, title: 'a')]);
      final List<String> sent = [];
      final Completer<void> inCall = Completer<void>();
      // The worker runs in the app's isolate on the app's open database; its claim is a worker's all the same.
      final Future<FluentSyncRunReport> worker = FluentDb.runSync(
        () => FluentSyncSetup(groups: const [], routes: [
          FluentRoute.state<Todo>(
            batchSize: 2,
            onPush: (b) async {
              sent.add('worker ${b.changed.map((t) => t.id)}');
              if (!inCall.isCompleted) inCall.complete();
              await Future<void>.delayed(const Duration(milliseconds: 300));
              return const FluentPushResult.accepted();
            },
          ),
        ]),
      );
      await inCall.future;
      final OtherConnection app = await OtherConnection.open(path);
      await app.ask();
      final FluentSyncRunReport r = await worker;
      await app.close();
      expect(sent, ['worker (1, 2)']);
      expect((r.sent, r.failed, r.errors.length), (2, 0, 0));
      expect((await push((b) async {
        sent.add('app ${b.changed.map((t) => t.id)}');
        return const FluentPushResult.accepted();
      })).pushed, 4);
      expect(sent.last, 'app (3, 4, 5, 6)');
    });

    test('the claim costs a manual sync two write transactions, no more', () async {
      await db.close();
      final QueryCounter counter = await QueryCounter.install();
      addTearDown(counter.uninstall);
      db = FluentTestDb(persistent: true)..clock.set(t0);
      await db.open([orders, todos, others]);
      await autoSyncOnce();
      await push((b) async => const FluentPushResult.accepted());
      counter.reset();
      await push((b) async => const FluentPushResult.accepted());
      final List<String> owner = [for (final String s in counter.statements) if (s.contains('__fluent_sync_owner') && !s.contains('sqlite_master')) s]; // the look for the table: once per connection
      expect(owner, hasLength(4), reason: owner.join('\n')); // insert-or-ignore, look, take; give back
    });
  });

  group('the system stops the worker (M5)', () {
    late FluentDbKey key;

    Future<void> appWrites(int n, List<FluentRoute> routes) async {
      key = FluentDbKey(db.name);
      final FluentAutoSync sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], routes: routes, stableFor: Duration.zero));
      await sync.syncNow();
      await orders.saveAll([for (int i = 1; i <= n; i++) Order(id: i, status: 'a')]);
      await todos.saveAll([for (int i = 1; i <= n; i++) Todo(id: i, title: 'a')]);
      await sync.stop();
      await FluentDb.close();
    }

    Future<FluentSyncRunReport> work(List<FluentRoute> routes, FluentCancelToken cancel) =>
        FluentDb.runSync(() => FluentSyncSetup(groups: [FluentGroup(dbKey: key, providerList: [OrderProvider(), TodoProvider(), OtherProvider()])], routes: routes), cancel: cancel);

    Future<List<Map<String, Object?>>> outbox() => outside((raw) => raw.rawQuery("SELECT status, attempts, lease_owner FROM __fluent_outbox WHERE kind = 'event' ORDER BY id"));

    test('a call that answers soon is stored; no other one starts; the claim is free and the files are closed', () async {
      await appWrites(3, [event()]);
      final FluentCancelToken cancel = FluentCancelToken();
      int calls = 0;
      final FluentSyncRunReport r = await work([
        event((e) async {
          calls++;
          cancel.cancel();
          await Future<void>.delayed(const Duration(milliseconds: 100));
          return const FluentSendResult.sent();
        }),
      ], cancel);
      expect((calls, r.sent, r.failed), (1, 1, 0));
      expect((await claim())['alive_until'], 0);
      expect(FluentDb.isOpen(), isFalse);
      expect([for (final m in await outbox()) m['status']], ['sent', 'pending', 'pending']);
    });

    test('calls that hang are dropped after 2 s: their entries wait again, due at once, the try does not count', () async {
      await appWrites(2, [event()]);
      final FluentCancelToken cancel = FluentCancelToken();
      final Completer<FluentSendResult> never = Completer<FluentSendResult>();
      final Stopwatch watch = Stopwatch();
      final FluentSyncRunReport r = await work([
        event((e) {
          cancel.cancel();
          watch.start();
          return never.future;
        }, 2),
      ], cancel);
      expect(watch.elapsed, allOf(greaterThan(const Duration(milliseconds: 1900)), lessThan(const Duration(seconds: 4))));
      expect((r.sent, r.failed, r.errors.length), (0, 0, 0));
      expect((await claim())['alive_until'], 0);
      expect(FluentDb.isOpen(), isFalse);
      for (final Map<String, Object?> e in await outbox()) {
        expect((e['status'], e['attempts'], e['lease_owner']), ('failed', 0, null));
      }
      never.complete(const FluentSendResult.sent()); // too late: ignored, nothing throws
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final FluentSyncRunReport next = await work([event()], FluentCancelToken());
      expect(next.sent, 2, reason: 'no wait for a lease or a backoff');
    });

    test('a state route: a hanging push is dropped, its rows stay waiting', () async {
      FluentRoute state(Future<FluentPushResult<Todo>> Function() answer) => FluentRoute.state<Todo>(onPush: (b) => answer(), window: hold);
      await appWrites(2, [state(() async => const FluentPushResult.accepted())]);
      final FluentCancelToken cancel = FluentCancelToken();
      final FluentSyncRunReport r = await work([
        state(() {
          cancel.cancel();
          return Completer<FluentPushResult<Todo>>().future;
        }),
      ], cancel);
      expect((r.sent, r.failed, r.errors.length), (0, 0, 0));
      expect((await claim())['alive_until'], 0);
      expect((await work([state(() async => const FluentPushResult.accepted())], FluentCancelToken())).sent, 2);
    });

    test('stopped before it starts, while it asks ready, after it ended', () async {
      await appWrites(1, [event()]);
      final FluentCancelToken early = FluentCancelToken()..cancel();
      expect((await work([event((e) => fail('stopped before'))], early)).sent, 0);
      expect(FluentDb.isOpen(), isFalse);
      final FluentCancelToken asking = FluentCancelToken();
      final FluentSyncRunReport r = await FluentDb.runSync(
        () => FluentSyncSetup(
          groups: [FluentGroup(dbKey: key, providerList: [OrderProvider(), TodoProvider(), OtherProvider()])],
          routes: [event((e) => fail('never asked to'))],
          ready: () {
            asking.cancel();
            return Completer<bool>().future;
          },
        ),
        cancel: asking,
      );
      expect((r.sent, r.errors.length), (0, 0));
      expect(FluentDb.isOpen(), isFalse);
      final FluentCancelToken late = FluentCancelToken();
      expect((await work([event()], late)).sent, 1);
      late.cancel();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect((await work([event()], FluentCancelToken())).errors, isEmpty);
    });
  });
}

class Other extends Todo {
  Other({super.id, required super.title});
}

class OtherProvider extends FluentProvider<Other> with FluentSyncable<Other> {
  @override
  String get tableName => 'others';

  @override
  Other get modelSample => Other(title: '');

  @override
  Other fromJson(Map<String, dynamic> json) => Other(id: json['id'] as int?, title: json['title'] as String);
}

/// What `syncWithServer` of the app writes, from a connection of its own (this isolate plays the worker).
class OtherConnection {
  OtherConnection._(this._raw);

  final Database _raw;

  static Future<OtherConnection> open(String path) async => OtherConnection._(await databaseFactory.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false)));

  Future<void> ask() => _raw.rawUpdate("UPDATE __fluent_sync_owner SET wanted = 1 WHERE kind = 'worker'");

  Future<void> close() => _raw.close();
}
