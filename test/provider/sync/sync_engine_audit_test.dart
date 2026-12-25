// Audit of the sync engine's tests (mutation testing): behaviour no other test noticed when it was broken. Coalescing,
// captures (long key lists, blobs, unchanged rows), reset, budget, claims, run reports, retention, status and progress,
// wake-ups and backoff, the app lifecycle (real observer), refresh after a worker, reachability.
@Timeout(Duration(seconds: 60))
library;

import 'dart:async';
import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter/foundation.dart' show Uint8List;
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common/sqflite.dart' show OpenDatabaseOptions, databaseFactory;

import '../../helpers/faults.dart';

class Order extends FluentStorable {
  Order({this.id, required this.status, this.photo});

  final int? id;
  final String status;
  final Uint8List? photo;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'status': status, 'photo': photo};

  @override
  List<FluentDbColumn> get tableSchema => [FluentDbColumn.integer('id'), FluentDbColumn.text('status'), FluentDbColumn.blob('photo')];
}

class OrderProvider extends FluentProvider<Order> {
  @override
  String get tableName => 'orders';

  @override
  Order get modelSample => Order(status: '');

  @override
  Order fromJson(Map<String, dynamic> json) => Order(id: json['id'] as int?, status: json['status'] as String, photo: json['photo'] as Uint8List?);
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

/// Long enough for a run that should not start to have started.
Future<void> quiet() => Future<void>.delayed(const Duration(milliseconds: 200));

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late OrderProvider orders;
  late TodoProvider todos;
  FluentAutoSync? sync;
  final List<String> calls = [];
  final DateTime t0 = DateTime.utc(2026, 11, 21, 12);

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

  FluentRoute orderRoute({String name = 'orders', FluentWindow window = hold, bool coalesce = false, FluentSendResult Function(FluentOutboxEntry<Order> e)? answer, List<String> after = const []}) =>
      FluentRoute.event<Order>(
        name,
        when: (o, n) => true,
        window: window,
        coalesce: coalesce,
        after: after,
        send: FluentSend.one((e) async {
          calls.add('$name:${e.rowKey}:${e.model?.status}');
          return answer?.call(e) ?? const FluentSendResult.sent();
        }),
      );

  FluentRoute todoRoute({FluentWindow window = hold, List<Todo> Function()? server, void Function(FluentSyncBatch<Todo> b)? onPush}) => FluentRoute.state<Todo>(
    window: window,
    onPush: (b) async {
      calls.add('push:${[for (final Todo t in b.changed) t.id].join(',')}');
      onPush?.call(b);
      return const FluentPushResult.accepted();
    },
    onPull: server == null
        ? null
        : (q) async {
            calls.add('pull');
            return FluentPullResult(items: server());
          },
  );

  Future<FluentAutoSync> start(FluentSyncSetup setup) async {
    sync = await FluentDb.autoSync(() => setup);
    await sync!.syncNow();
    calls.clear();
    return sync!;
  }

  FluentSyncSetup setupOf(List<FluentRoute> routes) => FluentSyncSetup(groups: const [], stableFor: Duration.zero, routes: routes);

  Future<List<String>> waiting([String? route]) async =>
      [for (final FluentOutboxEntry<Object?> e in (await sync!.entries(route: route, limit: 10000)).reversed) if (e.status == FluentOutboxStatus.pending || e.status == FluentOutboxStatus.failed) '${e.route}:${e.rowKey}:${(e.model! as Order).status}'];

  group('captured changes', () {
    test('coalesce keeps only the latest waiting entry of its own row and route', () async {
      await start(setupOf([orderRoute(name: 'latest', coalesce: true), orderRoute(name: 'all')]));
      for (final String s in const ['a', 'b', 'c']) {
        await orders.save(Order(id: 1, status: s));
        await orders.save(Order(id: 2, status: s));
      }
      expect(await waiting('latest'), ['latest:1:c', 'latest:2:c']);
      expect(await waiting('all'), ['all:1:a', 'all:2:a', 'all:1:b', 'all:2:b', 'all:1:c', 'all:2:c'], reason: 'another route keeps every change');
      await sync!.syncNow();
      expect(calls.where((c) => c.startsWith('latest')), ['latest:1:c', 'latest:2:c']);
    });

    test('coalesce never removes an entry that was tried (the server may have it)', () async {
      bool later = true;
      await start(setupOf([orderRoute(name: 'latest', coalesce: true, answer: (e) => later ? const FluentSendResult.retryLater(after: Duration.zero) : const FluentSendResult.sent())]));
      await orders.save(Order(id: 1, status: 'a'));
      await sync!.syncNow();
      await orders.save(Order(id: 1, status: 'b'));
      await orders.save(Order(id: 1, status: 'c'));
      expect(await waiting(), ['latest:1:a', 'latest:1:c']);
      later = false;
      calls.clear();
      await sync!.syncNow();
      expect(calls, ['latest:1:a', 'latest:1:c']);
    });

    test('a write by a long key list is captured like any other', () async {
      const int n = 1500; // more than one statement takes: the keys go through a temporary table
      await orders.saveAll([for (int i = 1; i <= n; i++) Order(id: i, status: 'a')]);
      await start(setupOf([orderRoute()]));
      final List<Object> ids = [for (int i = 1; i < n; i++) i];
      expect(await orders.updateWhere(FluentFilter.ids(ids), {'status': 'b'}), n - 1);
      expect((await waiting()).length, n - 1);
      expect(await orders.deleteWhere(FluentFilter.inList('id', ids)), n - 1);
      final List<String> all = await waiting();
      expect(all.length, 2 * (n - 1));
      expect(all.where((e) => e.endsWith(':b')).length, 2 * (n - 1), reason: 'the update, then the deletion with the row as it was');
    });

    test('saving a row as it is makes no entry; a changed blob does', () async {
      await start(setupOf([orderRoute()]));
      await orders.save(Order(id: 1, status: 'a', photo: Uint8List.fromList([1, 2, 3])));
      expect(await waiting(), hasLength(1));
      await orders.save(Order(id: 1, status: 'a', photo: Uint8List.fromList([1, 2, 3])));
      expect(await waiting(), hasLength(1), reason: 'the same row');
      await orders.save(Order(id: 1, status: 'a', photo: Uint8List.fromList([1, 2, 4])));
      expect(await waiting(), hasLength(2), reason: 'other bytes');
    });

    test('entry keys are UUID v4', () async {
      await start(setupOf([orderRoute()]));
      await orders.saveAll([for (int i = 1; i <= 50; i++) Order(id: i, status: 'a')]);
      final RegExp v4 = RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$');
      final Set<String> keys = {for (final FluentOutboxEntry<Object?> e in await sync!.entries()) e.key};
      expect(keys, hasLength(50));
      expect(keys.where((k) => !v4.hasMatch(k)), isEmpty);
    });
  });

  group('reset, retry, entries', () {
    test('reset(keepPending: true) keeps unsent rows and deletions of state routes; it drops run reports and the pull state', () async {
      await start(setupOf([todoRoute(server: () => const [])]));
      await todos.saveAll([Todo(id: 1, title: 'a'), Todo(id: 2, title: 'b')]);
      await sync!.syncNow();
      await todos.save(Todo(id: 1, title: 'changed'));
      await todos.deleteById(2);
      expect(await todos.pendingChanges(), 2);
      expect(await orders.db.rawQuery('SELECT id FROM __fluent_sync_runs'), isNotEmpty);
      await sync!.reset(keepPending: true);
      expect(await todos.pendingChanges(), 2);
      expect(await orders.db.rawQuery('SELECT id FROM __fluent_sync_runs'), isEmpty);
      expect(await todos.lastPull(), isNull);
      expect(db.warnings.where((i) => i.kind == FluentIssueKind.unsentChangesDiscarded), isEmpty);
    });

    test('reset with nothing unsent reports nothing', () async {
      await start(setupOf([todoRoute()]));
      await todos.save(Todo(id: 1, title: 'a'));
      await sync!.syncNow();
      await sync!.reset();
      expect(db.warnings.where((i) => i.kind == FluentIssueKind.unsentChangesDiscarded), isEmpty);
    });

    test('retry(entry) and entries(status:) are about that entry and that status only', () async {
      await start(setupOf([orderRoute(answer: (e) => const FluentSendResult.rejected('no'))]));
      await orders.saveAll([Order(id: 1, status: 'a'), Order(id: 2, status: 'a')]);
      await sync!.syncNow();
      await orders.save(Order(id: 3, status: 'a'));
      final List<FluentOutboxEntry<Object?>> dead = await sync!.entries(status: FluentOutboxStatus.dead);
      expect([for (final FluentOutboxEntry<Object?> e in dead) e.rowKey], unorderedEquals(<int>[1, 2]));
      expect(await sync!.retry(dead.firstWhere((e) => e.rowKey == 1)), isTrue);
      final Map<Object?, FluentOutboxStatus> by = {for (final FluentOutboxEntry<Object?> e in await sync!.entries()) e.rowKey: e.status};
      expect(by, {1: FluentOutboxStatus.pending, 2: FluentOutboxStatus.dead, 3: FluentOutboxStatus.pending});
    });

    test('watchEntries shows the reset', () async {
      await start(setupOf([orderRoute()]));
      await orders.save(Order(id: 1, status: 'a'));
      final List<int> sizes = [];
      final StreamSubscription<List<FluentOutboxEntry<Object?>>> sub = sync!.watchEntries().listen((l) => sizes.add(l.length));
      await eventually(() => sizes.isNotEmpty && sizes.last == 1, '$sizes');
      await sync!.reset();
      await eventually(() => sizes.last == 0, '$sizes');
      await sub.cancel();
    });

    test('watchEntries reads again when the outbox changes while a read is out (the emitted list is never stale)', () async {
      await start(setupOf([orderRoute()]));
      final List<int> sizes = [];
      final Completer<void> held = Completer<void>(), release = Completer<void>();
      int reads = 0;
      FluentSyncEngine.afterWatchRead = () async {
        if (++reads == 1) {
          held.complete();
          await release.future; // the first read (no entries) is out, nobody has seen it yet
        }
      };
      addTearDown(() => FluentSyncEngine.afterWatchRead = null);
      final StreamSubscription<List<FluentOutboxEntry<Object?>>> sub = sync!.watchEntries().listen((l) => sizes.add(l.length));
      await held.future.timeout(const Duration(seconds: 10));
      await orders.save(Order(id: 1, status: 'a')); // changes the outbox while the first read waits
      release.complete();
      await eventually(() => sizes.isNotEmpty && sizes.last == 1, '$sizes');
      expect(reads, greaterThanOrEqualTo(2), reason: 'the change that came during the read caused a second read');
      await sub.cancel();
    });

    test('the attempt history says what happened and why', () async {
      int n = 0;
      sync = await FluentDb.autoSync(
        () => FluentSyncSetup(
          groups: const [],
          keepAttempts: 10,
          routes: [
            FluentRoute.event<Order>(
              'orders',
              when: (o, now) => true,
              window: hold,
              send: FluentSend.one((e) async => switch (++n) {
                1 => throw const SocketException('cable cut'),
                2 => throw FluentSyncException('sign in', statusCode: 401),
                3 => throw FluentSyncException('oops', statusCode: 500),
                4 => const FluentSendResult.retryLater(),
                _ => const FluentSendResult.rejected('bad row'),
              }),
            ),
          ],
        ),
      );
      await orders.save(Order(id: 1, status: 'a'));
      for (int i = 0; i < 5; i++) {
        await sync!.syncNow();
      }
      final List<FluentSyncAttempt> tries = await sync!.attempts((await sync!.entries()).single);
      expect([for (final FluentSyncAttempt t in tries.reversed) t.outcome], ['failed', 'paused', 'failed', 'retryLater', 'rejected']);
      expect([for (final FluentSyncAttempt t in tries.reversed) t.error], [contains('cable cut'), contains('sign in'), contains('oops'), isNull, 'bad row']);
    });
  });

  group('runs', () {
    test('the window of a state route counts only unsent rows', () async {
      await start(setupOf([todoRoute(window: const FluentWindow(quiet: Duration(minutes: 1), maxWait: Duration(minutes: 5), maxItems: 3))]));
      await todos.saveAll([for (int i = 1; i <= 5; i++) Todo(id: i, title: 'a')]);
      await eventually(() => calls.length == 1 && !sync!.current.running, 'five changes: at once, and that run is over');
      calls.clear();
      await todos.save(Todo(id: 6, title: 'a'));
      await quiet();
      expect(calls, isEmpty, reason: 'one change waits for quiet, the sent rows do not count');
      db.clock.advance(const Duration(minutes: 1, seconds: 1));
      await eventually(() => calls.length == 1, 'after quiet');
    });

    test('a budget ends a run between two calls; the rest goes next time', () async {
      final String name = db.name;
      await start(setupOf([orderRoute()]));
      await orders.saveAll([for (int i = 1; i <= 10; i++) Order(id: i, status: 'a')]);
      await sync!.stop();
      await FluentDb.close();
      FluentSyncSetup worker() => FluentSyncSetup(
        groups: [FluentGroup(dbKey: FluentDbKey(name), providerList: [OrderProvider(), TodoProvider()])],
        routes: [
          orderRoute(
            answer: (e) {
              db.clock.advance(const Duration(seconds: 4)); // each call takes 4 s
              return const FluentSendResult.sent();
            },
          ),
        ],
      );
      final FluentSyncRunReport first = await FluentDb.runSync(worker, budget: const Duration(seconds: 10));
      expect(first.sent, 3, reason: 'the third call ends after 12 s');
      expect((await FluentDb.runSync(worker, budget: const Duration(hours: 1))).sent, 7);
      expect(calls, [for (int i = 1; i <= 10; i++) 'orders:$i:a']);
    });

    test('the report counts what was pulled; the status says running during the run', () async {
      await start(setupOf([todoRoute(server: () => [Todo(id: 1, title: 'a'), Todo(id: 2, title: 'b')])]));
      final List<bool> running = [];
      final StreamSubscription<FluentAutoSyncStatus> sub = sync!.status.listen((s) => running.add(s.running));
      final FluentSyncRunReport r = await sync!.syncNow();
      await quiet();
      await sub.cancel();
      expect(r.pulled, 2);
      expect(running, containsAllInOrder(<bool>[true, false]));
    });

    test('progress counts refused entries', () async {
      await start(setupOf([orderRoute(answer: (e) => e.rowKey == 1 ? const FluentSendResult.rejected() : const FluentSendResult.sent())]));
      await orders.saveAll([Order(id: 1, status: 'a'), Order(id: 2, status: 'a')]);
      final List<FluentSyncProgress> seen = [];
      final StreamSubscription<FluentSyncProgress> sub = sync!.progress.listen(seen.add);
      await sync!.syncNow();
      await quiet();
      await sub.cancel();
      expect((seen.last.sent, seen.last.dead, seen.last.running), (1, 1, false));
    });

    test('a retry of one route does not send another route before its window', () async {
      await start(setupOf([
        orderRoute(name: 'now', window: FluentWindow.immediate, answer: (e) => const FluentSendResult.retryLater(after: Duration(seconds: 1))),
        orderRoute(name: 'later'),
      ]));
      await orders.save(Order(id: 1, status: 'a'));
      await eventually(() => calls.contains('now:1:a'), 'sent at once');
      await quiet();
      db.clock.advance(const Duration(seconds: 2));
      await eventually(() => calls.where((c) => c.startsWith('now')).length >= 2, 'the retry');
      await quiet();
      expect(calls.where((c) => c.startsWith('later')), isEmpty);
    });

    test('a short window is kept when a longer one was armed first', () async {
      await start(setupOf([
        FluentRoute.event<Todo>('slow', when: (o, n) => true, window: hold, send: FluentSend.ok((e) async => calls.add('slow'))),
        orderRoute(name: 'fast', window: const FluentWindow(maxWait: Duration(minutes: 1), maxItems: 100)),
      ]));
      await todos.save(Todo(id: 1, title: 'a')); // arms a wake-up in one hour
      await quiet();
      await orders.save(Order(id: 1, status: 'a'));
      await quiet();
      db.clock.advance(const Duration(seconds: 11));
      await eventually(() => calls.contains('fast:1:a'), '$calls');
      expect(calls, ['fast:1:a']);
    });

    test('offline: the waits grow, and with nothing waiting the server is not asked', () async {
      int probes = 0;
      sync = await FluentDb.autoSync(
        () => FluentSyncSetup(
          groups: const [],
          stableFor: Duration.zero,
          reachability: FluentReachability.check(() async {
            probes++;
            return false;
          }),
          routes: [orderRoute(window: FluentWindow.immediate)],
        ),
      );
      await eventually(() => probes >= 1, 'the start');
      await quiet();
      probes = 0;
      db.clock.advance(const Duration(hours: 1));
      await quiet();
      expect(probes, 0, reason: 'nothing waits');
      await orders.save(Order(id: 1, status: 'a'));
      await quiet();
      // Minute by minute for 20 minutes: 5 s doubling up to 2 min.
      final List<int> at = [];
      for (int m = 1; m <= 20; m++) {
        final int before = probes;
        db.clock.advance(const Duration(minutes: 1));
        await Future<void>.delayed(const Duration(milliseconds: 60));
        if (probes > before) at.add(m);
      }
      expect(at.length, inInclusiveRange(8, 13), reason: 'probed at minutes $at');
      expect(at.last - at[at.length - 2], 2, reason: 'the wait grew: $at');
    });
  });

  test('a route whose server fails waits 2 min at most, and not at all once the user is back', () async {
    final FluentSyncSetup setup = setupOf([todoRoute(window: FluentWindow.immediate, onPush: (_) => throw FluentSyncException('down', statusCode: 500))]);
    await start(setup);
    await todos.save(Todo(id: 1, title: 'a'));
    await eventually(() => calls.isNotEmpty, 'the first try');
    await quiet();
    for (int i = 0; i < 9; i++) {
      final int before = calls.length;
      db.clock.advance(const Duration(minutes: 2, seconds: 1));
      await eventually(() => calls.length > before, 'try ${i + 2}');
      await quiet();
    }
    await sync!.handleLifecycle(AppLifecycleState.paused); // leaving tries once more, whatever the pause
    final int before = calls.length;
    await sync!.handleLifecycle(AppLifecycleState.resumed);
    await eventually(() => calls.length > before, 'back in front');
  });

  group('claim and starts', () {
    test('stopping the app never releases the claim of a worker', () async {
      await start(setupOf([orderRoute()]));
      final int until = db.clock.now.add(const Duration(minutes: 5)).millisecondsSinceEpoch;
      await orders.db.rawUpdate("UPDATE __fluent_sync_owner SET owner = 'worker-x', kind = 'worker', alive_until = ? WHERE id = 1", [until]);
      await sync!.stop();
      sync = null;
      expect((await orders.db.rawQuery('SELECT owner, alive_until FROM __fluent_sync_owner')).single, {'owner': 'worker-x', 'alive_until': until});
    });

    test('an app run that lost its claim mid-run (frozen longer than leaseFor, a worker took over) starts no further call', () async {
      // Fuzz seed 722236 (sync_isolates_fuzz_test): the app checked its claim only when a run started; a worker that
      // took the run-out claim sent while the app went on pushing.
      await start(setupOf([
        FluentRoute.event<Order>('orders', when: (o, n) => true, window: hold, send: FluentSend.one((e) async {
          calls.add('orders:${e.rowKey}:${e.model?.status}');
          if (calls.length == 1) {
            // The app was frozen for 6 minutes: its claim ran out and a worker took it (before the app's renewal).
            await orders.db.rawUpdate("UPDATE __fluent_sync_owner SET owner = 'worker-x', kind = 'worker', alive_until = ? WHERE id = 1", [db.clock.now.add(const Duration(minutes: 11)).millisecondsSinceEpoch]);
            db.clock.advance(const Duration(minutes: 6));
          }
          return const FluentSendResult.sent();
        })),
        todoRoute(),
      ]));
      await orders.save(Order(id: 1, status: 'a'));
      await orders.save(Order(id: 2, status: 'a'));
      await todos.save(Todo(id: 1, title: 't'));
      final Future<void> run = sync!.syncNow();
      await run;
      expect(calls, ['orders:1:a'], reason: 'no call after the claim was lost');
      expect((await orders.db.rawQuery('SELECT owner, wanted FROM __fluent_sync_owner')).single, {'owner': 'worker-x', 'wanted': 1}, reason: 'the app asks the worker to hand over');
    });

    test('a second autoSync replaces the first: its routes do nothing any more', () async {
      await start(setupOf([orderRoute(name: 'old', window: FluentWindow.immediate)]));
      sync = await FluentDb.autoSync(() => setupOf([orderRoute(name: 'new', window: FluentWindow.immediate)]));
      await orders.save(Order(id: 1, status: 'a'));
      await eventually(() => calls.isNotEmpty, 'sent');
      await quiet();
      expect(calls, ['new:1:a']);
    });

    Future<void> insertRun(String kind, int seen, int sent) => orders.db.rawInsert(
      "INSERT INTO __fluent_sync_runs (kind, started_at, ended_at, sent, failed, dead, pulled, seen) VALUES (?, 1, 2, ?, 0, 0, 0, ?)",
      [kind, sent, seen],
    );

    test('background runs: only unseen worker runs, once; seen ones are deleted at the next start', () async {
      await start(setupOf([orderRoute()]));
      await sync!.stop();
      await insertRun('worker', 0, 11);
      await insertRun('worker', 1, 12);
      await insertRun('app', 1, 13);
      sync = await FluentDb.autoSync(() => setupOf([orderRoute()]));
      expect([for (final FluentSyncRunReport r in sync!.current.backgroundRuns) r.sent], [11]);
      await sync!.stop();
      sync = await FluentDb.autoSync(() => setupOf([orderRoute()]));
      expect(sync!.current.backgroundRuns, isEmpty);
      expect([for (final Map<String, Object?> r in await orders.db.rawQuery('SELECT sent FROM __fluent_sync_runs')) r['sent']], isNot(contains(11)));
    });

    test('keepRuns: a duration keeps seen runs for that long', () async {
      FluentSyncSetup s() => FluentSyncSetup(groups: const [], routes: [orderRoute()], keepRuns: const FluentRunRetention.duration(Duration(days: 3)));
      sync = await FluentDb.autoSync(s);
      await sync!.stop();
      await orders.db.rawInsert(
        "INSERT INTO __fluent_sync_runs (kind, started_at, ended_at, sent, failed, dead, pulled, seen) VALUES ('worker', ?, ?, 5, 0, 0, 0, 1)",
        [db.clock.now.millisecondsSinceEpoch, db.clock.now.millisecondsSinceEpoch],
      );
      Future<int> left() async => (await orders.db.rawQuery('SELECT COUNT(*) AS n FROM __fluent_sync_runs WHERE sent = 5')).single['n']! as int;
      sync = await FluentDb.autoSync(s);
      expect(await left(), 1);
      await sync!.stop();
      db.clock.advance(const Duration(days: 4));
      sync = await FluentDb.autoSync(s);
      expect(await left(), 0);
    });
  });

  group('app lifecycle', () {
    test('the app is followed by the engine itself; in the background nothing runs; back in the foreground it pulls', () async {
      final TestWidgetsFlutterBinding binding = TestWidgetsFlutterBinding.ensureInitialized();
      await start(setupOf([todoRoute(server: () => const [], window: FluentWindow.immediate), orderRoute(window: FluentWindow.immediate)]));
      const [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused].forEach(binding.handleAppLifecycleStateChanged);
      await quiet();
      calls.clear();
      await orders.save(Order(id: 1, status: 'a'));
      await quiet();
      db.clock.advance(const Duration(minutes: 10));
      await quiet();
      expect(calls, isEmpty, reason: 'in the background');
      const [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed].forEach(binding.handleAppLifecycleStateChanged);
      await eventually(() => calls.contains('orders:1:a') && calls.contains('pull'), 'resumed: $calls');
      await sync!.stop();
      sync = null;
      calls.clear();
      binding
        ..handleAppLifecycleStateChanged(AppLifecycleState.inactive)
        ..handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await quiet();
      expect(calls, isEmpty, reason: 'stopped: the app is not followed any more');
    });

    test('pullMinInterval: coming back soon does not pull again, coming back later does', () async {
      await start(setupOf([todoRoute(server: () => const [])]));
      Future<void> leaveFor(Duration d) async {
        await sync!.handleLifecycle(AppLifecycleState.paused);
        db.clock.advance(d);
        calls.clear();
        await sync!.handleLifecycle(AppLifecycleState.resumed);
        await quiet();
      }

      await leaveFor(const Duration(minutes: 2));
      expect(calls, ['pull']);
      await leaveFor(const Duration(seconds: 20));
      expect(calls, isEmpty);
      await leaveFor(const Duration(minutes: 2));
      expect(calls, ['pull']);
    });

    test('back in the foreground: screens show what another isolate stored meanwhile', () async {
      await start(setupOf([todoRoute()]));
      final List<int> shown = [];
      final StreamSubscription<List<Todo>> sub = todos.watch().listen((l) => shown.add(l.length));
      await eventually(() => shown.isNotEmpty && shown.last == 0, '$shown');
      await sync!.handleLifecycle(AppLifecycleState.paused);
      final other = await databaseFactory.openDatabase(todos.db.path, options: OpenDatabaseOptions(singleInstance: false));
      await other.insert('todos', {'id': 1, 'title': 'by a worker'});
      await other.close();
      await quiet();
      expect(shown.last, 0, reason: 'change events do not cross isolates');
      await sync!.handleLifecycle(AppLifecycleState.resumed);
      await eventually(() => shown.last == 1, '$shown');
      await sub.cancel();
    });
  });

  group('streams', () {
    test('cancelling status and entries ends at once (no change needed)', () async {
      await start(setupOf([orderRoute()]));
      final StreamSubscription<Object?> entries = sync!.watchEntries().listen((_) {});
      final StreamSubscription<Object?> status = sync!.status.listen((_) {});
      await quiet();
      await entries.cancel().timeout(const Duration(seconds: 2));
      await status.cancel().timeout(const Duration(seconds: 2));
    });

    test('a change while the first entries are read is shown', () async {
      await start(setupOf([orderRoute()]));
      final List<int> sizes = [];
      final StreamSubscription<List<FluentOutboxEntry<Object?>>> sub = sync!.watchEntries().listen((l) => sizes.add(l.length));
      final Future<void> save = orders.save(Order(id: 1, status: 'a')).then((_) {}); // queued behind the first read
      await save;
      await eventually(() => sizes.isNotEmpty && sizes.last == 1, '$sizes');
      await sub.cancel();
    });
  });

  group('state records and busy rows', () {
    test('a failed push ends only the records of its own table', () async {
      await todos.save(Todo(id: 1, title: 'a'));
      await start(setupOf([orderRoute()])); // creates the bookkeeping
      await orders.db.rawInsert("INSERT INTO __fluent_outbox (tbl, kind, row_key, route, status, attempts, created_at) VALUES ('other', 'row', '9', 'state', 'sending', 1, 0)");
      await todos.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (_) async => throw const SocketException('down'));
      final Map<Object?, Object?> by = {for (final Map<String, Object?> r in await orders.db.rawQuery("SELECT tbl, status FROM __fluent_outbox WHERE kind = 'row'")) r['tbl']: r['status']};
      expect(by, {'other': 'sending', 'todos': 'failed'});
    });

    test('a local row the server turns out to have is known from then on: deleting it tells the server', () async {
      await todos.save(Todo(id: 1, title: 'local'));
      await todos.applyPull(FluentPullResult(items: [Todo(id: 1, title: 'server')]), remote: [Todo(id: 1, title: 'server')]);
      expect((await todos.findById(1))!.title, 'local', reason: 'the unsent change wins');
      await todos.deleteById(1);
      expect(await todos.pendingChanges(), 1, reason: 'the deletion is sent');
    });

    test('a worker that cannot get the write lock gives way (skipped: appActive), nothing is lost', () async {
      final String name = db.name;
      await start(setupOf([orderRoute()]));
      await orders.save(Order(id: 1, status: 'a'));
      final String path = orders.db.path;
      await sync!.stop();
      await FluentDb.close();
      final other = await databaseFactory.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
      FluentSyncSetup worker() => FluentSyncSetup(
        groups: [FluentGroup(dbKey: FluentDbKey(name), providerList: [OrderProvider(), TodoProvider()], config: const FluentDbConfig(busyTimeout: Duration(milliseconds: 100)))],
        routes: [orderRoute()],
      );
      await other.execute('BEGIN IMMEDIATE');
      final FluentSyncRunReport r = await FluentDb.runSync(worker, budget: const Duration(seconds: 20));
      await other.execute('COMMIT');
      await other.close();
      expect((r.skipped, r.sent), (FluentSyncSkip.appActive, 0), reason: '${r.errors}');
      expect(calls, isEmpty);
      expect((await FluentDb.runSync(worker, budget: const Duration(seconds: 20))).sent, 1);
    });

    for (final (String label, bool pull) in [('a push', false), ('a pull', true)]) {
      test('a worker whose state route finds the file held when it stores $label gives way too: appActive, no error, no warning, nothing is lost', () async {
        final String name = db.name;
        final List<FluentIssue> issues = [];
        final StreamSubscription<FluentIssue> listening = FluentDb.onIssue().listen(issues.add);
        addTearDown(listening.cancel);
        await start(setupOf([todoRoute()]));
        if (!pull) await todos.save(Todo(id: 1, title: 'a'));
        await sync!.stop();
        await FluentDb.close();
        final FaultyDatabaseFactory faults = await FaultyDatabaseFactory.install();
        addTearDown(faults.uninstall);
        bool held = false;
        FluentSyncSetup worker() => FluentSyncSetup(
          groups: [FluentGroup(dbKey: FluentDbKey(name), providerList: [OrderProvider(), TodoProvider()], config: const FluentDbConfig(busyTimeout: Duration(milliseconds: 50)))],
          routes: [
            FluentRoute.state<Todo>(
              onPush: (b) async {
                calls.add('push');
                held = true; // the app takes the file while the call runs
                return const FluentPushResult.accepted();
              },
              onPull: !pull ? null : (q) async {
                calls.add('pull');
                held = true;
                return FluentPullResult(items: [Todo(id: 7, title: 'server')]);
              },
            ),
          ],
        );
        faults.failWhere((c) => held && c.method == 'execute' && (c.sql ?? '').startsWith('BEGIN'), kind: FaultKind.busy);
        final FluentSyncRunReport r = await FluentDb.runSync(worker, budget: const Duration(seconds: 20));
        expect(faults.injected, isNotEmpty);
        expect((r.skipped, r.failed, r.retryLater), (FluentSyncSkip.appActive, 0, false), reason: '${r.errors}');
        expect(r.errors, isEmpty);
        expect(issues.where((i) => i.kind == FluentIssueKind.syncFailed), isEmpty);
        faults.heal();
        held = false;
        calls.clear();
        db.clock.advance(const Duration(minutes: 10)); // the claim could not be given back: it runs out
        final FluentSyncRunReport after = await FluentDb.runSync(worker, budget: const Duration(seconds: 20));
        expect(after.skipped, isNull);
        expect(after.errors, isEmpty);
        expect(calls, [pull ? 'pull' : 'push'], reason: 'the next run does it again');
        expect(pull ? after.pulled : after.sent, 1);
      });
    }

    /// A worker whose open of the database fails with [kind] (the first openDatabase call of the file fails), then works.
    Future<({FluentSyncRunReport failed, FluentSyncRunReport after})> workerWithFailedOpen(FaultKind kind) async {
      final String name = db.name;
      await start(setupOf([orderRoute()]));
      await orders.save(Order(id: 1, status: 'a'));
      await sync!.stop();
      await FluentDb.close();
      final FaultyDatabaseFactory faults = await FaultyDatabaseFactory.install();
      addTearDown(faults.uninstall);
      FluentSyncSetup worker() => FluentSyncSetup(groups: [FluentGroup(dbKey: FluentDbKey(name), providerList: [OrderProvider(), TodoProvider()])], routes: [orderRoute()]);
      FluentLifecycleHooks.platformDeletesDamaged = false; // the fault is for the writable open, not for Android's check before it
      addTearDown(() => FluentLifecycleHooks.platformDeletesDamaged = null);
      faults.failNth(0, where: (c) => c.method == 'openDatabase', kind: kind);
      final FluentSyncRunReport failed = await FluentDb.runSync(worker, budget: const Duration(seconds: 20));
      expect(faults.injected, hasLength(1), reason: 'the open failed once');
      expect(FluentDb.isOpen(), isFalse, reason: 'the worker closed what it opened');
      final FluentSyncRunReport after = await FluentDb.runSync(worker, budget: const Duration(seconds: 20));
      return (failed: failed, after: after);
    }

    test('a database busy for a moment when the worker opens it is waited for (the native open is tried again): the run sends', () async {
      final String name = db.name;
      await start(setupOf([orderRoute()]));
      await orders.save(Order(id: 1, status: 'a'));
      await sync!.stop();
      await FluentDb.close();
      final FaultyDatabaseFactory faults = await FaultyDatabaseFactory.install();
      addTearDown(faults.uninstall);
      faults.failNth(0, where: (c) => c.method == 'openDatabase', kind: FaultKind.busy);
      final FluentSyncRunReport r = await FluentDb.runSync(() => FluentSyncSetup(groups: [FluentGroup(dbKey: FluentDbKey(name), providerList: [OrderProvider(), TodoProvider()])], routes: [orderRoute()]), budget: const Duration(seconds: 20));
      expect(faults.injected, hasLength(1));
      expect((r.skipped, r.sent), (null, 1), reason: '${r.errors}');
      expect(calls, ['orders:1:a']);
    });

    test('a database that stays locked when the worker opens it gives way (skipped: appActive) within the worker limit, no error, nothing is lost', () async {
      final String name = db.name;
      await start(setupOf([orderRoute()]));
      await orders.save(Order(id: 1, status: 'a'));
      await sync!.stop();
      await FluentDb.close();
      final FaultyDatabaseFactory faults = await FaultyDatabaseFactory.install();
      addTearDown(faults.uninstall);
      FluentSyncSetup worker() => FluentSyncSetup(groups: [FluentGroup(dbKey: FluentDbKey(name), providerList: [OrderProvider(), TodoProvider()])], routes: [orderRoute()]);
      faults.failWhere((c) => c.method == 'openDatabase', kind: FaultKind.busy);
      final FluentSyncRunReport failed = await FluentDb.runSync(worker, budget: const Duration(seconds: 20));
      expect((failed.skipped, failed.sent, failed.retryLater), (FluentSyncSkip.appActive, 0, false), reason: '${failed.errors}');
      expect(failed.errors, isEmpty);
      expect(FluentDb.isOpen(), isFalse, reason: 'the worker closed what it opened');
      faults.heal();
      expect((await FluentDb.runSync(worker, budget: const Duration(seconds: 20))).sent, 1, reason: 'the next run sends the change');
      expect(calls, ['orders:1:a'], reason: 'sent once, by the run after the lock: nothing was lost or sent twice');
    });

    /// A worker whose open meets a lock in the first PRAGMA of the open (as on Android while another connection switches the file to WAL):
    /// [times] busy answers (null: always), with the open's busy_timeout shortened to 100 ms.
    Future<FluentSyncRunReport> workerWithBusyPragma({int? times}) async {
      final String name = db.name;
      await start(setupOf([orderRoute()]));
      await orders.save(Order(id: 1, status: 'a'));
      await sync!.stop();
      await FluentDb.close();
      final FaultyDatabaseFactory faults = await FaultyDatabaseFactory.install();
      addTearDown(faults.uninstall);
      FluentSyncSetup worker() => FluentSyncSetup(
        groups: [FluentGroup(dbKey: FluentDbKey(name), providerList: [OrderProvider(), TodoProvider()], config: const FluentDbConfig(busyTimeout: Duration(milliseconds: 100)))],
        routes: [orderRoute()],
      );
      faults.failWhere((c) => (c.sql ?? '').contains('PRAGMA synchronous'), times: times, kind: FaultKind.busy);
      return FluentDb.runSync(worker, budget: const Duration(seconds: 20));
    }

    test('a lock that is gone within busy_timeout is waited for: the worker opens and sends', () async {
      final FluentSyncRunReport r = await workerWithBusyPragma(times: 2);
      expect((r.skipped, r.sent), (null, 1), reason: '${r.errors}');
      expect(r.errors, isEmpty);
    });

    test('a lock that stays past busy_timeout still gives way (skipped: appActive), no error', () async {
      final FluentSyncRunReport r = await workerWithBusyPragma();
      expect((r.skipped, r.sent, r.retryLater), (FluentSyncSkip.appActive, 0, false), reason: '${r.errors}');
      expect(r.errors, isEmpty);
    });

    for (final FaultKind kind in [FaultKind.ioError, FaultKind.full, FaultKind.readOnly]) {
      test('a worker open that fails with ${kind.name} stays an error (not appActive) and the run is retried later', () async {
        final r = await workerWithFailedOpen(kind);
        expect(r.failed.skipped, isNull);
        expect(r.failed.errors, isNotEmpty);
        expect(r.failed.retryLater, isTrue);
        expect(r.after.sent, 1, reason: 'the next run works');
      });
    }
  });

  group('reachability', () {
    test('host: an open port is reachable, a closed one is not', () async {
      final ServerSocket server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final int port = server.port;
      final FluentReachability r = FluentReachability.host('127.0.0.1', port: port, timeout: const Duration(seconds: 2));
      expect(await r.probe(), isTrue);
      await server.close();
      expect(await r.probe(), isFalse);
    });

    test('check: the answer counts, an error means unreachable', () async {
      expect(await FluentReachability.check(() async => true).probe(), isTrue);
      expect(await FluentReachability.check(() async => false).probe(), isFalse);
      expect(await FluentReachability.check(() async => throw StateError('x')).probe(), isFalse);
    });

    test('stream: true before the first value, then the last one (while the engine listens)', () async {
      final StreamController<bool> c = StreamController<bool>();
      addTearDown(c.close);
      final FluentReachability r = FluentReachability.stream(c.stream);
      final StreamSubscription<bool> engine = fluentReachabilityChanges(r)!.listen((_) {}); // as the engine does
      expect(await r.probe(), isTrue);
      c.add(false);
      await quiet();
      expect(await r.probe(), isFalse);
      c.add(true);
      await quiet();
      expect(await r.probe(), isTrue);
      await engine.cancel();
      expect(c.hasListener, isFalse, reason: 'let go with the last listener');
    });
  });
}
