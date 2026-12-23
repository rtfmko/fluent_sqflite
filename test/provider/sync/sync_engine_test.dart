// Sync engine 2 (phases 2–5): event routes (entries written with the change, in its transaction), sending one by one
// or in batches, per-row order, `after`, windows, error classes (network / auth / client), the claim to sync, state
// routes on triggers, stats, entries, retry / discard, retention, run reports, stop on close.
@Timeout(Duration(seconds: 60))
library;

import 'dart:async';
import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/faults.dart';
import '../../helpers/old_sqlite.dart';
import '../../helpers/query_counter.dart';


class Order extends FluentStorable {
  Order({this.id, required this.status, this.note = ''});

  final int? id;
  final String status;
  final String note;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'status': status, 'note': note};
}

class OrderProvider extends FluentProvider<Order> {
  @override
  String get tableName => 'orders';

  @override
  Order get modelSample => Order(status: '');

  @override
  Order fromJson(Map<String, dynamic> json) => Order(id: json['id'] as int?, status: json['status'] as String, note: json['note'] as String? ?? '');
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

/// What a fake API received and how it answers.
class Api {
  final List<String> calls = []; // "<route>:<order id>:<status>"
  final List<String> keys = [];
  FutureOr<FluentSendResult> Function(FluentOutboxEntry<Order> e)? answer;
  Object? throwing;
  final List<Todo> pushed = [];
  List<Todo> serverTodos = [];
  int pulls = 0;

  Future<FluentSendResult> status(FluentOutboxEntry<Order> e) async {
    if (throwing != null) throw throwing!;
    calls.add('status:${e.model!.id}:${e.model!.status}');
    keys.add(e.key);
    return await answer?.call(e) ?? const FluentSendResult.sent();
  }

  Future<List<FluentSendResult>> complete(List<FluentOutboxEntry<Order>> b) async {
    if (throwing != null) throw throwing!;
    calls.addAll([for (final FluentOutboxEntry<Order> e in b) 'complete:${e.model!.id}']);
    return [for (final FluentOutboxEntry<Order> _ in b) const FluentSendResult.sent()];
  }

  Future<FluentPushResult<Todo>> pushTodos(FluentSyncBatch<Todo> b) async {
    pushed.addAll(b.changed);
    return const FluentPushResult.accepted();
  }

  Future<FluentPullResult<Todo>> pullTodos(FluentPullRequest q) async {
    pulls++;
    return FluentPullResult(items: serverTodos);
  }
}

/// A server that answers after a short pause and records what was in flight.
class Wire {
  int inFlight = 0, maxInFlight = 0;
  final Map<String, int> perRow = {};
  final List<String> order = [];
  final List<String> violations = [];
  Object? failOn;

  /// No call is answered until this many are in flight at once: the test waits for the calls themselves, not for a
  /// send that is long enough for all of them to start (15 ms is not on a phone). 0: nothing waits.
  int holdUntil = 0;
  final Completer<void> _all = Completer<void>();

  Future<FluentSendResult> send(String route, Object row, String what) async {
    final String lane = '$route:$row';
    if ((perRow[lane] ?? 0) > 0) violations.add('$lane twice in flight');
    perRow[lane] = (perRow[lane] ?? 0) + 1;
    inFlight++;
    maxInFlight = inFlight > maxInFlight ? inFlight : maxInFlight;
    if (holdUntil > 0) {
      if (inFlight >= holdUntil && !_all.isCompleted) _all.complete();
      // Fewer calls at once than expected: they go on after the limit and the test fails on maxInFlight.
      await _all.future.timeout(const Duration(seconds: 5), onTimeout: () {});
    }
    await Future<void>.delayed(const Duration(milliseconds: 15));
    inFlight--;
    perRow[lane] = perRow[lane]! - 1;
    if (failOn != null && what == failOn) throw const SocketException('down');
    order.add('$lane:$what');
    return const FluentSendResult.sent();
  }
}

Future<void> eventually(bool Function() ok, {String reason = ''}) async {
  for (int i = 0; i < 300 && !ok(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(ok(), isTrue, reason: reason);
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late OrderProvider orders;
  late TodoProvider todos;
  late Api api;
  FluentAutoSync? sync;
  final DateTime t0 = DateTime.utc(2026, 11, 21, 12);

  FluentSyncSetup setupWith({FluentWindow window = FluentWindow.immediate, FluentWindow? stateWindow, Duration? pullEvery, FluentReachability? reachability, FutureOr<bool> Function()? ready, int maxAttempts = 10}) => FluentSyncSetup(
    groups: const [],
    routes: [
      FluentRoute.state<Todo>(onPush: api.pushTodos, onPull: api.pullTodos, window: stateWindow ?? FluentWindow.immediate),
      FluentRoute.event<Order>('status', when: (old, now) => now != null && old?.status != now.status, send: FluentSend.one(api.status), window: window, maxAttempts: maxAttempts),
      FluentRoute.event<Order>('complete', when: (old, now) => now?.status == 'done' && old?.status != 'done', send: FluentSend.batch(api.complete, max: 10), after: const ['status'], window: window),
    ],
    reachability: reachability,
    ready: ready,
    pullEvery: pullEvery,
    stableFor: Duration.zero,
  );

  setUp(() async {
    db = FluentTestDb(persistent: true);
    db.clock.set(t0);
    orders = OrderProvider();
    todos = TodoProvider();
    api = Api();
    await db.open([orders, todos]);
  });

  tearDown(() async {
    await sync?.stop();
    sync = null;
    await db.close();
  });

  Future<FluentAutoSync> start([FluentSyncSetup? s]) async {
    final FluentSyncSetup setup = s ?? setupWith();
    sync = await FluentDb.autoSync(() => setup);
    await sync!.syncNow(); // the start run (pull) is done before the test goes on
    return sync!;
  }

  Future<List<Map<String, Object?>>> outbox() => orders.db.rawQuery("SELECT * FROM __fluent_outbox WHERE kind = 'event' ORDER BY id");

  group('event entries are written with the change', () {
    test('an insert and a matching update become entries; a change the test rejects does not', () async {
      await start(setupWith(window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 100)));
      await orders.save(Order(id: 1, status: 'new'));
      await orders.updateById(1, {'note': 'x'}); // status unchanged: no entry
      await orders.updateById(1, {'status': 'paid'});
      final List<Map<String, Object?>> e = await outbox();
      expect([for (final Map<String, Object?> r in e) '${r['route']}:${r['op']}'], ['status:insert', 'status:update']);
      expect(e.every((r) => (r['entry_key'] as String).length == 36), isTrue);
    });

    test('a rolled-back transaction leaves no entry (same transaction as the change)', () async {
      await start(setupWith(window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 100)));
      await expectLater(
        FluentDb.transaction<void>(() async {
          await orders.save(Order(id: 1, status: 'new'));
          throw StateError('rollback');
        }, dbKey: db.key),
        throwsStateError,
      );
      expect(await outbox(), isEmpty);
      expect(await orders.findById(1), isNull);
    });

    test('a deletion is an entry with the row as it was', () async {
      final List<String> deleted = [];
      sync = await FluentDb.autoSync(
        () => FluentSyncSetup(
          groups: const [],
          routes: [
            FluentRoute.event<Order>('gone', when: (old, now) => now == null, send: FluentSend.one((e) async {
              deleted.add('${e.change}:${e.model!.status}');
              return const FluentSendResult.sent();
            }), window: FluentWindow.immediate),
          ],
        ),
      );
      await orders.save(Order(id: 1, status: 'paid'));
      await orders.deleteById(1);
      await sync!.syncNow();
      expect(deleted, ['delete:paid']);
    });
  });

  group('sending', () {
    test('one by one, in order per row; a failing entry holds only its own row', () async {
      await start();
      api.answer = (e) => e.model!.id == 1 && e.model!.status == 'a' ? const FluentSendResult.retryLater() : const FluentSendResult.sent();
      await orders.save(Order(id: 1, status: 'a'));
      await orders.save(Order(id: 1, status: 'b'));
      await orders.save(Order(id: 2, status: 'a'));
      await sync!.syncNow();
      expect(api.calls, ['status:1:a', 'status:2:a'], reason: '1:b waits for 1:a');
      api.answer = null;
      await sync!.syncNow();
      expect(api.calls.skip(2), ['status:1:a', 'status:1:b']);
      final Set<String> keys = api.keys.toSet();
      expect(keys.length, 3, reason: 'a retried entry keeps its idempotency key');
    });

    test('batch answers per entry; refused entries are dead; maxAttempts makes failures dead', () async {
      await start(setupWith(maxAttempts: 2));
      api.answer = (e) => e.model!.id == 3 ? const FluentSendResult.rejected('bad') : (e.model!.id == 4 ? const FluentSendResult.retryLater(after: Duration.zero) : const FluentSendResult.sent());
      await orders.saveAll([Order(id: 3, status: 'x'), Order(id: 4, status: 'x'), Order(id: 5, status: 'x')]);
      await sync!.syncNow();
      await sync!.syncNow();
      final Map<int, String> byId = {for (final FluentOutboxEntry<Object?> e in await sync!.entries(route: 'status')) e.rowKey as int: e.status.name};
      expect(byId, {3: 'dead', 4: 'dead', 5: 'sent'});
      final FluentOutboxEntry<Object?> refused = (await sync!.entries(status: FluentOutboxStatus.dead)).firstWhere((e) => e.rowKey == 3);
      expect(refused.lastError, 'bad');
      api.answer = null;
      expect(await sync!.retry(refused), isTrue);
      await sync!.syncNow();
      expect((await sync!.entries(route: 'status')).firstWhere((e) => e.rowKey == 3).status, FluentOutboxStatus.sent);
    });

    test('401 pauses the route without counting the try; syncNow tries again', () async {
      await start();
      api.throwing = FluentSyncException('unauthorized', statusCode: 401);
      await orders.save(Order(id: 1, status: 'a'));
      await sync!.syncNow();
      expect(sync!.current.needsAttention, {'status'});
      FluentOutboxEntry<Object?> e = (await sync!.entries(route: 'status')).single;
      expect(e.status, FluentOutboxStatus.pending);
      expect(e.attempts, 0);
      api.throwing = null;
      await sync!.syncNow();
      e = (await sync!.entries(route: 'status')).single;
      expect(e.status, FluentOutboxStatus.sent);
      expect(sync!.current.needsAttention, isEmpty);
    });

    test('a client error (400) makes the entries dead; a network error keeps them for later', () async {
      await start();
      api.throwing = FluentSyncException('bad request', statusCode: 400);
      await orders.save(Order(id: 1, status: 'a'));
      await sync!.syncNow();
      expect((await sync!.entries(route: 'status')).single.status, FluentOutboxStatus.dead);
      api.throwing = const SocketException('no route');
      await orders.save(Order(id: 2, status: 'a'));
      await sync!.syncNow();
      final FluentOutboxEntry<Object?> e = (await sync!.entries(route: 'status')).firstWhere((x) => x.rowKey == 2);
      expect(e.status, FluentOutboxStatus.failed);
      expect(e.nextAttemptAt, isNotNull);
      expect(e.attempts, 0, reason: 'no answer is not the fault of the entry');
      expect(sync!.current.online, isTrue, reason: 'the pull of this run was answered');
    });

    test('after: "complete" waits until "status" has nothing earlier for the same row', () async {
      await start();
      api.answer = (e) => const FluentSendResult.retryLater(after: Duration.zero);
      await orders.save(Order(id: 1, status: 'done'));
      await sync!.syncNow();
      expect(api.calls.where((c) => c.startsWith('complete')), isEmpty);
      api.answer = null;
      await sync!.syncNow();
      expect(api.calls.last, 'complete:1');
    });
  });

  group('windows and triggers', () {
    test('a window holds entries until quiet passes; the clock moving sends them', () async {
      await start(setupWith(window: const FluentWindow(maxItems: 5, maxWait: Duration(minutes: 1))));
      await orders.save(Order(id: 1, status: 'a'));
      await db.settle();
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(api.calls, isEmpty);
      db.clock.advance(const Duration(seconds: 11));
      await eventually(() => api.calls.length == 1, reason: 'sent after quiet');
    });

    test('maxItems sends at once', () async {
      await start(setupWith(window: const FluentWindow(maxItems: 3, quiet: Duration(hours: 1), maxWait: Duration(hours: 1))));
      await orders.saveAll([for (int i = 1; i <= 3; i++) Order(id: i, status: 'a')]);
      await eventually(() => api.calls.length == 3);
    });

    test('writes while the next run is armed do not count the queue again after every write (stress x1000: COUNT over 1.5M entries per write)', () async {
      final QueryCounter counter = await QueryCounter.install();
      try {
        await db.open([orders, todos]); // opened again through the counter
        const FluentWindow hour = FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 1 << 30);
        await start(setupWith(window: hour, stateWindow: hour));
        await orders.save(Order(id: 1, status: 'a'));
        await todos.save(Todo(id: 1, title: 'a'));
        await db.settle(frame: const Duration(milliseconds: 120)); // the first change arms the wake-up
        counter.reset();
        for (int i = 2; i <= 21; i++) {
          await orders.save(Order(id: i, status: 'a'));
          await todos.save(Todo(id: i, title: 'a'));
          await db.settle(frame: const Duration(milliseconds: 80)); // longer than the trigger's pause
        }
        final int counts = counter.statements.where((s) => s.contains("COUNT(*) FROM __fluent_outbox WHERE tbl = ? AND route = ? AND kind = 'event' AND status = 'pending'") || s.contains('WHERE "sync_version" > "synced_version"')).length;
        expect(counts, lessThan(5), reason: 'queue counts for 20 writes while the wake-up was armed: $counts');
        expect(api.calls, isEmpty);
      } finally {
        counter.uninstall();
      }
    });

    test('maxItems is still reached by writes that come one by one after the wake-up was armed', () async {
      await start(setupWith(window: const FluentWindow(maxItems: 5, quiet: Duration(hours: 1), maxWait: Duration(hours: 1))));
      for (int i = 1; i <= 4; i++) {
        await orders.save(Order(id: i, status: 'a'));
        await db.settle(frame: const Duration(milliseconds: 80));
      }
      expect(api.calls, isEmpty);
      await orders.save(Order(id: 5, status: 'a'));
      await eventually(() => api.calls.length == 5, reason: 'the fifth entry reaches maxItems');
    });

    test('state route: a local write is pushed after its window; the start pulls', () async {
      api.serverTodos = [Todo(id: 100, title: 'from server')];
      await start(setupWith(stateWindow: const FluentWindow(maxItems: 100, quiet: Duration(seconds: 2))));
      expect((await todos.findById(100))?.title, 'from server');
      await todos.save(Todo(id: 1, title: 'local'));
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(api.pushed, isEmpty);
      db.clock.advance(const Duration(seconds: 3));
      await eventually(() => api.pushed.length == 1);
      expect(await todos.pendingChanges(), 0);
    });

    test('ready = false sends nothing (the changes are kept)', () async {
      bool signedIn = false;
      await start(setupWith(ready: () => signedIn));
      await orders.save(Order(id: 1, status: 'a'));
      final FluentSyncRunReport r = await sync!.syncNow();
      expect(r.skipped, FluentSyncSkip.notReady);
      expect(api.calls, isEmpty);
      signedIn = true;
      await sync!.syncNow();
      expect(api.calls, ['status:1:a']);
    });

    test('unreachable server: nothing is tried; back online sends', () async {
      bool up = false;
      await start(setupWith(reachability: FluentReachability.check(() async => up)));
      await orders.save(Order(id: 1, status: 'a'));
      expect((await sync!.syncNow()).skipped, FluentSyncSkip.offline);
      expect((await sync!.entries()).single.attempts, 0);
      up = true;
      await sync!.syncNow();
      expect(api.calls, hasLength(1));
    });

    test('going to the background sends what waits at once', () async {
      await start(setupWith(window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 100)));
      await orders.save(Order(id: 1, status: 'a'));
      await sync!.handleLifecycle(AppLifecycleState.paused);
      expect(api.calls, hasLength(1));
      await sync!.handleLifecycle(AppLifecycleState.resumed);
    });
  });

  group('claim to sync', () {
    test('a live claim of another executor makes the app skip and ask for a handover', () async {
      await start();
      await orders.db.rawUpdate("UPDATE __fluent_sync_owner SET owner = 'worker-x', kind = 'worker', alive_until = ? WHERE id = 1", [db.clock.now.add(const Duration(minutes: 5)).millisecondsSinceEpoch]);
      await orders.save(Order(id: 1, status: 'a'));
      expect((await sync!.syncNow()).skipped, FluentSyncSkip.appActive);
      expect((await orders.db.rawQuery('SELECT wanted FROM __fluent_sync_owner')).single['wanted'], 1);
      db.clock.advance(const Duration(minutes: 6)); // the worker's claim runs out (it was killed)
      await sync!.syncNow();
      expect(api.calls, ['status:1:a']);
    });

    test('an app started again takes the claim of its killed run at once (no wait for it to run out)', () async {
      await start();
      await orders.db.rawUpdate("UPDATE __fluent_sync_owner SET owner = 'app-killed', kind = 'app', alive_until = ? WHERE id = 1", [db.clock.now.add(const Duration(minutes: 5)).millisecondsSinceEpoch]);
      await orders.save(Order(id: 1, status: 'a'));
      final FluentSyncRunReport r = await sync!.syncNow();
      expect(r.skipped, isNull);
      expect(api.calls, ['status:1:a']);
    });

    test('the claim is renewed while auto sync runs; stop gives it back', () async {
      await start();
      final int first = (await orders.db.rawQuery('SELECT alive_until FROM __fluent_sync_owner')).single['alive_until']! as int;
      db.clock.advance(const Duration(minutes: 2, seconds: 1));
      int renewed = first;
      for (int i = 0; i < 300 && renewed == first; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10)); // the renewal runs on the engine's own turn
        renewed = (await orders.db.rawQuery('SELECT alive_until FROM __fluent_sync_owner')).single['alive_until']! as int;
      }
      expect(renewed, inInclusiveRange(first + 119000, first + 121000), reason: 'a full lease from the renewal on');
      await sync!.stop();
      sync = null;
      expect((await orders.db.rawQuery('SELECT alive_until FROM __fluent_sync_owner')).single['alive_until'], 0, reason: 'stop gives the claim back');
    });
  });

  group('answers, errors and run callbacks', () {
    test('FluentSend.ok: a server that answers "200" sends the entry; a thrown error tries again', () async {
      int calls = 0;
      bool down = true;
      sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], routes: [
        FluentRoute.event<Order>('plain', when: (old, now) => now != null, send: FluentSend.ok((e) async {
          calls++;
          if (down) throw FluentSyncException('HTTP 503', statusCode: 503);
        }), window: FluentWindow.immediate),
      ]));
      await orders.save(Order(id: 1, status: 'a'));
      await sync!.syncNow();
      expect((await sync!.entries()).single.status, FluentOutboxStatus.failed);
      down = false;
      await sync!.syncNow();
      expect((await sync!.entries()).single.status, FluentOutboxStatus.sent);
      expect(calls, greaterThanOrEqualTo(2), reason: 'the write itself and syncNow may both try');
    });

    test('FluentSend.okBatch: one "200" sends the whole batch', () async {
      final List<int> sizes = [];
      sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], routes: [
        FluentRoute.event<Order>('bulk', when: (old, now) => now != null, send: FluentSend.okBatch((b) async => sizes.add(b.length), max: 3), window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 1000)),
      ]));
      await orders.saveAll([for (int i = 1; i <= 5; i++) Order(id: i, status: 'a')]);
      await sync!.syncNow();
      expect(sizes, [3, 2]);
      expect((await sync!.entries()).every((e) => e.status == FluentOutboxStatus.sent), isTrue);
    });

    test('a push answered with the same objects (or nothing) leaves nothing pending and pushes nothing again', () async {
      final List<int> pushed = [];
      sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], routes: [
        FluentRoute.state<Todo>(onPush: (b) async {
          pushed.addAll([for (final Todo t in b.changed) t.id!]);
          return FluentPushResult.accepted(updated: [for (final Todo t in b.changed) Todo(id: t.id, title: t.title)]); // the echo
        }, window: FluentWindow.immediate),
      ]));
      await todos.saveAll([Todo(id: 1, title: 'a'), Todo(id: 2, title: 'b')]);
      await sync!.syncNow();
      await sync!.syncNow();
      expect(pushed, [1, 2]);
      expect(await todos.pendingChanges(), 0);
      expect((await todos.findById(1))?.title, 'a');
    });

    test('onError gets the original error, its stack and the entries; refusals too; a throwing onError changes nothing', () async {
      final List<FluentSyncError> errors = [];
      final StateError boom = StateError('boom');
      int n = 0;
      sync = await FluentDb.autoSync(() => FluentSyncSetup(
        groups: const [],
        routes: [
          FluentRoute.event<Order>('status', when: (old, now) => now != null, send: FluentSend.one((e) async {
            if (n++ == 0) throw boom;
            return const FluentSendResult.rejected('invalid status');
          }), window: FluentWindow.immediate),
        ],
        onError: (e) {
          errors.add(e);
          throw StateError('onError itself fails');
        },
      ));
      await orders.save(Order(id: 1, status: 'a'));
      await sync!.syncNow();
      await sync!.syncNow();
      expect(errors, hasLength(2));
      expect(identical(errors[0].error, boom), isTrue, reason: 'not redacted, not wrapped');
      expect(errors[0].stackTrace, isNotNull);
      expect(errors[0].entries.single.rowKey, 1);
      expect(errors[0].runner, FluentSyncRunner.app);
      expect('${errors[1].error}', contains('invalid status'));
      expect((await sync!.entries()).single.status, FluentOutboxStatus.dead);
    });

    test('onSyncStarted / onSyncFinished: only for runs with work; the report counts and times it', () async {
      final List<String> events = [];
      FluentSyncRunReport? last;
      sync = await FluentDb.autoSync(() => FluentSyncSetup(
        groups: const [],
        routes: [FluentRoute.event<Order>('status', when: (old, now) => now != null, send: FluentSend.ok((e) async {}), window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 1000))],
        onSyncStarted: (runner, waiting) => events.add('start ${runner.name} $waiting'),
        onSyncFinished: (r) {
          events.add('end ${r.runner.name} ${r.sent}');
          last = r;
        },
      ));
      await sync!.syncNow();
      expect(events, isEmpty, reason: 'nothing to do: no callbacks');
      await orders.saveAll([Order(id: 1, status: 'a'), Order(id: 2, status: 'a')]);
      await sync!.syncNow();
      expect(events, ['start app 2', 'end app 2']);
      expect(last!.waiting, 2);
      expect(last!.duration, greaterThanOrEqualTo(Duration.zero));
    });

    test('logEntries logs the outcome of every entry', () async {
      final List<String> logs = [];
      FluentDb.setupLogging(enabled: true, level: FluentLogLevel.debug, console: false, onRecord: (FluentLogRecord r) => logs.add(r.message));
      sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], routes: [
        FluentRoute.event<Order>('status', when: (old, now) => now != null, send: FluentSend.ok((e) async {}), window: FluentWindow.immediate),
      ], logEntries: true));
      await orders.save(Order(id: 7, status: 'a'));
      await sync!.syncNow();
      expect(logs.where((m) => m.contains('route "status"') && m.contains('sent')), isNotEmpty, reason: logs.join('\n'));
    });
  });

  group('http answers, reset, status counts, attempt history', () {
    test('FluentHttpResponse: Retry-After in seconds or as a date; ensureSuccess throws with the status', () {
      expect(const FluentHttpResponse(429, headers: {'Retry-After': '30'}).retryAfter, const Duration(seconds: 30));
      final String date = HttpDate.format(db.clock.now.add(const Duration(minutes: 2)));
      expect(FluentHttpResponse(503, headers: {'retry-after': date}).retryAfter!.inSeconds, inInclusiveRange(118, 120));
      expect(const FluentHttpResponse(200).retryAfter, isNull);
      expect(() => const FluentHttpResponse(500).ensureSuccess(), throwsA(isA<FluentSyncException>().having((e) => e.statusCode, 'statusCode', 500)));
      const FluentHttpResponse(201).ensureSuccess({200, 201});
    });

    test('FluentSend.http: success codes send, 409 refuses, 429 waits for Retry-After, 401 pauses', () async {
      final Map<int, int> codeOf = {1: 201, 2: 409, 3: 429, 4: 401};
      sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], routes: [
        FluentRoute.event<Order>('http', when: (old, now) => now != null, send: FluentSend.http((e) async => FluentHttpResponse(codeOf[e.model!.id]!, headers: const {'Retry-After': '30'}), success: {200, 201}), window: FluentWindow.immediate),
      ]));
      await orders.save(Order(id: 1, status: 'a'));
      await sync!.syncNow();
      await orders.save(Order(id: 2, status: 'a'));
      await sync!.syncNow();
      await orders.save(Order(id: 3, status: 'a'));
      await sync!.syncNow();
      final Map<int, FluentOutboxEntry<Object?>> by = {for (final FluentOutboxEntry<Object?> e in await sync!.entries()) e.rowKey as int: e};
      expect(by[1]!.status, FluentOutboxStatus.sent);
      expect(by[2]!.status, FluentOutboxStatus.dead);
      expect(by[3]!.status, FluentOutboxStatus.failed);
      expect(by[3]!.nextAttemptAt!.difference(db.clock.now).inSeconds, inInclusiveRange(29, 30));
      await orders.save(Order(id: 4, status: 'a'));
      await sync!.syncNow();
      expect(sync!.current.needsAttention, {'http'});
    });

    test('reset: forgets entries, unsent changes and the pull state; later changes sync as usual', () async {
      int pulls = 0;
      final List<String> sent = [];
      FluentSyncSetup s() => FluentSyncSetup(groups: const [], routes: [
        FluentRoute.state<Todo>(onPush: (b) async {
          sent.addAll([for (final Todo t in b.changed) 'todo ${t.id}']);
          return const FluentPushResult.accepted();
        }, onPull: (q) async {
          pulls++;
          expect(q.since, isNull, reason: 'after a reset the pull asks for everything');
          return const FluentPullResult();
        }, window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 1000)),
        FluentRoute.event<Order>('status', when: (old, now) => now != null, send: FluentSend.ok((e) async => sent.add('order ${e.model!.id}')), window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 1000)),
      ]);
      sync = await FluentDb.autoSync(s);
      await sync!.syncNow();
      await orders.save(Order(id: 1, status: 'old user'));
      await todos.save(Todo(id: 1, title: 'old user'));
      await sync!.reset();
      expect(await sync!.entries(), isEmpty);
      expect(await todos.pendingChanges(), 0);
      expect(db.warnings.where((i) => i.kind == FluentIssueKind.unsentChangesDiscarded), isNotEmpty);
      expect(await todos.findById(1), isNotNull, reason: 'the rows stay (clearTable removes them)');
      await orders.save(Order(id: 2, status: 'new user'));
      await sync!.syncNow();
      expect(sent, ['order 2'], reason: 'nothing of the old user is sent');
      expect(pulls, greaterThanOrEqualTo(2));
    });

    test('reset(keepPending: true) keeps what waits', () async {
      sync = await FluentDb.autoSync(() => setupWith(window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 1000)));
      await orders.save(Order(id: 1, status: 'a'));
      await sync!.reset(keepPending: true);
      expect((await sync!.entries()).single.status, FluentOutboxStatus.pending);
      await sync!.syncNow();
      expect(api.calls, ['status:1:a']);
    });

    test('status counts waiting, failed and dead entries', () async {
      await start(setupWith(window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 1000)));
      api.answer = (e) => e.model!.id == 1 ? const FluentSendResult.rejected('no') : (e.model!.id == 2 ? const FluentSendResult.retryLater() : const FluentSendResult.sent());
      await orders.saveAll([Order(id: 1, status: 'a'), Order(id: 2, status: 'a')]);
      await sync!.syncNow();
      api.answer = (e) => const FluentSendResult.retryLater();
      await orders.save(Order(id: 3, status: 'a')); // waits (window)
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await sync!.syncNow(routes: ['complete']); // publishes the status without sending 3
      final FluentAutoSyncStatus st = sync!.current;
      expect(st.dead, 1);
      expect(st.failed, 1);
      expect(st.waiting, 1);
      expect(st.pending, 2);
    });

    test('keepAttempts keeps the last tries of an entry, newest first; without it none are kept', () async {
      int n = 0;
      sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], keepAttempts: 2, routes: [
        FluentRoute.event<Order>('status', when: (old, now) => now != null, send: FluentSend.one((e) async {
          n++;
          if (n == 1) throw const SocketException('down');
          return n == 2 ? const FluentSendResult.retryLater() : const FluentSendResult.sent();
        }), window: FluentWindow.immediate),
      ]));
      await orders.save(Order(id: 1, status: 'a'));
      for (int i = 0; i < 3; i++) {
        await sync!.syncNow();
      }
      final List<FluentSyncAttempt> tries = await sync!.attempts((await sync!.entries()).single);
      expect([for (final FluentSyncAttempt t in tries) t.outcome], ['sent', 'retryLater'], reason: 'the last 2, newest first');
      expect(tries.every((t) => t.runner == FluentSyncRunner.app), isTrue);
    });
  });

  group('parallel sending and progress', () {
    const FluentWindow hold = FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 100000);

    test('12 entries of two tables go at once (concurrency), each stored as it arrives', () async {
      final Wire w = Wire()..holdUntil = 12;
      sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], maxConcurrency: 12, routes: [
        FluentRoute.event<Order>('orders', when: (o, n) => n != null, send: FluentSend.one((e) => w.send('orders', e.rowKey, e.model!.status)), window: hold, concurrency: 10),
        FluentRoute.event<Todo>('todos', when: (o, n) => n != null, send: FluentSend.one((e) => w.send('todos', e.rowKey, e.model!.title)), window: hold, concurrency: 2),
      ]));
      await orders.saveAll([for (int i = 1; i <= 10; i++) Order(id: i, status: 'a')]);
      await todos.saveAll([Todo(id: 1, title: 'x'), Todo(id: 2, title: 'y')]);
      final FluentSyncRunReport r = await sync!.syncNow();
      expect(r.sent, 12);
      expect(w.maxInFlight, 12, reason: 'all twelve in flight together');
      expect(w.violations, isEmpty);
    });

    test('one row never has two calls in flight; its changes arrive in order', () async {
      final Wire w = Wire();
      sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], routes: [
        FluentRoute.event<Order>('orders', when: (o, n) => n != null && o?.status != n.status, send: FluentSend.one((e) => w.send('orders', e.rowKey, e.model!.status)), window: hold, concurrency: 4),
      ]));
      for (final String s in ['a', 'b', 'c']) {
        await orders.save(Order(id: 1, status: s));
      }
      await orders.saveAll([Order(id: 2, status: 'a'), Order(id: 3, status: 'a')]);
      await sync!.syncNow();
      expect(w.violations, isEmpty);
      expect([for (final String o in w.order) if (o.startsWith('orders:1:')) o], ['orders:1:a', 'orders:1:b', 'orders:1:c']);
      expect(w.order, hasLength(5));
    });

    test('maxConcurrency caps the calls of all routes together', () async {
      final Wire w = Wire()..holdUntil = 3;
      sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], maxConcurrency: 3, routes: [
        FluentRoute.event<Order>('orders', when: (o, n) => n != null, send: FluentSend.one((e) => w.send('orders', e.rowKey, e.model!.status)), window: hold, concurrency: 10),
        FluentRoute.event<Todo>('todos', when: (o, n) => n != null, send: FluentSend.one((e) => w.send('todos', e.rowKey, e.model!.title)), window: hold, concurrency: 10),
      ]));
      await orders.saveAll([for (int i = 1; i <= 8; i++) Order(id: i, status: 'a')]);
      await todos.saveAll([for (int i = 1; i <= 8; i++) Todo(id: i, title: 't')]);
      expect((await sync!.syncNow()).sent, 16);
      expect(w.maxInFlight, 3);
    });

    test('after holds in parallel: "complete" goes in the same run, after the status of its row', () async {
      final Wire w = Wire();
      sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], routes: [
        FluentRoute.event<Order>('status', when: (o, n) => n != null, send: FluentSend.one((e) => w.send('status', e.rowKey, e.model!.status)), window: hold, concurrency: 4),
        FluentRoute.event<Order>('complete', when: (o, n) => n?.status == 'done', send: FluentSend.one((e) => w.send('complete', e.rowKey, 'done')), window: hold, concurrency: 4, after: const ['status']),
      ]));
      await orders.saveAll([for (int i = 1; i <= 4; i++) Order(id: i, status: 'done')]);
      expect((await sync!.syncNow()).sent, 8);
      for (int i = 1; i <= 4; i++) {
        expect(w.order.indexOf('status:$i:done'), lessThan(w.order.indexOf('complete:$i:done')), reason: 'row $i');
      }
    });

    test('network errors in a row start no new call; calls in flight end and are stored', () async {
      final Wire w = Wire()..failOn = 'boom';
      sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], routes: [
        FluentRoute.event<Order>('orders', when: (o, n) => n != null, send: FluentSend.one((e) => w.send('orders', e.rowKey, e.model!.status)), window: hold, concurrency: 4),
      ]));
      await orders.saveAll([for (int i = 1; i <= 3; i++) Order(id: i, status: 'boom'), for (int i = 4; i <= 20; i++) Order(id: i, status: 'a')]);
      final FluentSyncRunReport r = await sync!.syncNow();
      expect((r.sent, r.failed), (1, 3), reason: 'the one in flight beside the three failing ones');
      final Map<String, int> by = {};
      for (final FluentOutboxEntry<Object?> e in await sync!.entries()) {
        by[e.status.name] = (by[e.status.name] ?? 0) + 1;
      }
      expect(by, {'sent': 1, 'failed': 3, 'pending': 16});
    });

    test('after a failed call no entry is left "sending" and untried entries keep their count (invariant; the race itself: engine fuzz seed 700056)', () async {
      sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], maxConcurrency: 8, routes: [
        FluentRoute.event<Order>('down', when: (o, n) => n != null, send: FluentSend.ok((e) async => throw const SocketException('down')), window: hold),
        FluentRoute.event<Todo>('todos', when: (o, n) => n != null, send: FluentSend.ok((e) async => Future<void>.delayed(const Duration(milliseconds: 5))), window: hold, concurrency: 5),
      ]));
      await orders.save(Order(id: 1, status: 'a'));
      await todos.saveAll([for (int i = 1; i <= 10; i++) Todo(id: i, title: 't')]);
      await sync!.syncNow();
      final List<FluentOutboxEntry<Object?>> all = await sync!.entries();
      expect([for (final FluentOutboxEntry<Object?> e in all) if (e.status == FluentOutboxStatus.sending) e], isEmpty);
      expect(all.where((e) => e.route == 'todos' && e.status == FluentOutboxStatus.pending).every((e) => e.attempts == 0), isTrue, reason: 'an untried entry keeps its count');
    });

    test('a route that waits for another (after) is not looked over after every call of that route (stress: 12 ms x 3 210)', () async {
      final QueryCounter counter = await QueryCounter.install();
      try {
        await db.open([orders, todos]); // opened again through the counter
        sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], routes: [
          // One call at a time: the status route needs many rounds, the waiting route would be looked over in each.
          FluentRoute.event<Order>('status', when: (o, n) => n != null && o?.status != n.status, send: FluentSend.ok((e) async {}), window: hold),
          FluentRoute.event<Order>('complete', when: (o, n) => n?.status == 'done' && o?.status != 'done', send: FluentSend.okBatch((b) async {}), window: hold, concurrency: 4, after: const ['status']),
        ]));
        for (final String st in const ['new', 'done']) {
          await orders.saveAll([for (int i = 1; i <= 200; i++) Order(id: i, status: st)]);
        }
        counter.reset();
        expect((await sync!.syncNow()).sent, 600);
        final int takes = counter.statements.where((s) => s.contains('a.route IN')).length;
        expect(takes, lessThan(20), reason: 'takes of the waiting route while 400 status calls ran: $takes');
      } finally {
        counter.uninstall();
      }
    });

    test('progress: a call answered by the server leaves inFlight at once, also while its outcome is still being stored (slow phone)', () async {
      final FaultyDatabaseFactory faults = await FaultyDatabaseFactory.install();
      try {
        await db.open([orders, todos]); // opened again through the faults
        // The outcomes are stored in one batch per round: slow it down, as a busy phone does.
        faults.beforeEach = (c) => c.method == 'batch' && c.matches('__fluent_outbox') ? Future<void>.delayed(const Duration(milliseconds: 40)) : null;
        sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], routes: [
          // Calls of different length: one ends while the outcome of the other is being stored.
          FluentRoute.event<Order>('orders', when: (o, n) => n != null, send: FluentSend.ok((e) async => Future<void>.delayed(Duration(milliseconds: e.model!.id!.isOdd ? 5 : 20))), window: hold, concurrency: 2),
        ]));
        await sync!.syncNow();
        await orders.saveAll([for (int i = 1; i <= 8; i++) Order(id: i, status: 'a')]);
        final List<FluentSyncProgress> seen = [];
        final StreamSubscription<FluentSyncProgress> sub = sync!.progress.listen(seen.add);
        expect((await sync!.syncNow()).sent, 8);
        await eventually(() => seen.isNotEmpty && seen.last.sent == 8 && !seen.last.running, reason: 'the last progress event: ${seen.join(' | ')}');
        await sub.cancel();
        final String dump = seen.join(' | ');
        expect(seen.map((p) => p.inFlight).reduce((a, b) => a > b ? a : b), lessThanOrEqualTo(2), reason: 'concurrency 2: $dump');
        expect(seen.last.sent, 8, reason: dump);
        expect(seen.last.inFlight, 0, reason: dump);
      } finally {
        faults.uninstall();
      }
    });

    test('progress: answers stored together are counted in one step, not one event per answer', () async {
      sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], routes: [
        FluentRoute.event<Order>('orders', when: (o, n) => n != null, send: FluentSend.ok((e) async => Future<void>.delayed(const Duration(milliseconds: 5))), window: hold, concurrency: 8),
      ]));
      await sync!.syncNow();
      await orders.saveAll([for (int i = 1; i <= 8; i++) Order(id: i, status: 'a')]);
      final List<FluentSyncProgress> seen = [];
      final StreamSubscription<FluentSyncProgress> sub = sync!.progress.listen(seen.add);
      expect((await sync!.syncNow()).sent, 8);
      await eventually(() => seen.isNotEmpty && seen.last.sent == 8 && !seen.last.running, reason: 'the last progress event: ${seen.join(' | ')}');
      await sub.cancel();
      final String dump = seen.join(' | ');
      final List<int> sentSteps = [for (int i = 1; i < seen.length; i++) if (seen[i].sent != seen[i - 1].sent) seen[i].sent];
      expect(sentSteps.last, 8, reason: dump);
      expect(sentSteps.length, lessThan(8), reason: 'eight answers stored in one or two batches: $dump');
    });

    test('progress: made only while listened to; shows the run call by call', () async {
      sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], routes: [
        FluentRoute.event<Order>('orders', when: (o, n) => n != null, send: FluentSend.ok((e) async => Future<void>.delayed(const Duration(milliseconds: 5))), window: hold, concurrency: 2),
      ]));
      await sync!.syncNow(); // the start run is over: the stream begins idle (it could still run under load)
      await orders.saveAll([for (int i = 1; i <= 4; i++) Order(id: i, status: 'a')]);
      final List<FluentSyncProgress> seen = [];
      final StreamSubscription<FluentSyncProgress> sub = sync!.progress.listen(seen.add);
      await sync!.syncNow();
      await eventually(() => seen.any((p) => p.running) && !seen.last.running, reason: 'a run was announced and ended: ${seen.join(' | ')}');
      await sub.cancel();
      final String dump = seen.join(' | ');
      expect(seen.first.running, isFalse, reason: 'the current state first: $dump');
      expect(seen.where((p) => p.running && p.total == 4), isNotEmpty, reason: dump);
      expect(seen.map((p) => p.inFlight).reduce((a, b) => a > b ? a : b), 2, reason: dump);
      expect(seen.last.running, isFalse, reason: dump);
      expect(seen.last.sent, 4, reason: dump);
      expect(seen.last.remaining, 0, reason: dump);
      // Listened to again later: a new stream, the last state first.
      final FluentSyncProgress again = await sync!.progress.first;
      expect(again.sent, 4);
    });
  });

  group('one failure does not stop the rest', () {
    const FluentWindow hold = FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 100000);
    final FluentException e500 = FluentSyncException('boom', statusCode: 500);

    FluentSyncSetup two({required void Function(FluentOutboxEntry<Order> e) order, void Function(FluentOutboxEntry<Todo> e)? todo, int concurrency = 1, int maxAttempts = 10, FluentWindow window = hold, List<FluentGroup> groups = const []}) => FluentSyncSetup(
      groups: groups,
      stableFor: Duration.zero,
      routes: [
        FluentRoute.event<Order>('orders', when: (o, n) => n != null, send: FluentSend.ok((e) async => order(e)), window: window, concurrency: concurrency, maxAttempts: maxAttempts),
        if (todo != null) FluentRoute.event<Todo>('todos', when: (o, n) => n != null, send: FluentSend.ok((e) async => todo(e)), window: window, concurrency: concurrency, maxAttempts: maxAttempts),
      ],
    );

    for (final (String what, Object error) in [
      ('500', e500),
      ('429', FluentSyncException('slow down', statusCode: 429)),
      ('408', FluentSyncException('timeout', statusCode: 408)),
      ('a lost connection', const SocketException('reset')),
    ]) {
      for (final int concurrency in const [1, 4]) {
        test('$what for one entry: the entry waits, the rest of the queue is sent in the same run (concurrency $concurrency)', () async {
          sync = await FluentDb.autoSync(
            () => two(
              concurrency: concurrency,
              order: (e) {
                if (e.rowKey == 2) throw error;
              },
            ),
          );
          await orders.saveAll([for (int i = 1; i <= 30; i++) Order(id: i, status: 'a')]);
          final FluentSyncRunReport r = await sync!.syncNow();
          expect((r.sent, r.failed), (29, 1));
          final FluentOutboxEntry<Object?> e = (await sync!.entries()).singleWhere((e) => e.rowKey == 2);
          expect(e.status, FluentOutboxStatus.failed);
          expect(e.nextAttemptAt!.isAfter(db.clock.now), isTrue);
          expect(sync!.current.online, isTrue, reason: 'the server answered the others');
        });
      }
    }

    test('a worker: every tenth call fails (500), one run sends the rest of the queue', () async {
      int n = 0;
      sync = await FluentDb.autoSync(() => two(order: (e) {}));
      await orders.saveAll([for (int i = 1; i <= 200; i++) Order(id: i, status: 'a')]);
      await sync!.stop();
      await FluentDb.close();
      final FluentSyncRunReport r = await FluentDb.runSync(
        () => two(
          groups: [FluentGroup(dbKey: FluentDbKey(db.name), providerList: [OrderProvider(), TodoProvider()])],
          order: (e) {
            if (++n % 10 == 0) throw e500;
          },
        ),
        budget: const Duration(seconds: 30),
      );
      expect((r.sent, r.failed), (180, 20));
    });

    test('a server that fails for one route: it stops after 3 in a row and backs off; the other routes are sent', () async {
      int tried = 0;
      final List<Object?> sentTodos = [];
      sync = await FluentDb.autoSync(
        () => two(
          window: FluentWindow.immediate,
          order: (e) {
            tried++;
            throw e500;
          },
          todo: (e) => sentTodos.add(e.rowKey),
        ),
      );
      await orders.saveAll([for (int i = 1; i <= 20; i++) Order(id: i, status: 'a')]);
      await todos.saveAll([for (int i = 1; i <= 20; i++) Todo(id: i, title: 't')]);
      await eventually(() => sentTodos.length == 20, reason: 'the healthy route is sent');
      await eventually(() => tried >= 3);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(tried, 3, reason: 'stopped after 3 in a row, and no run loops while it backs off');
      expect(sync!.current.online, isTrue);
      db.clock.advance(const Duration(seconds: 9)); // 5 s +- 50 %
      await eventually(() => tried >= 6, reason: 'tried again after the backoff: $tried');
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(tried, 6);
    });

    test('rate limited (429 + Retry-After): the route stops after 3 and waits as asked, the other route is sent', () async {
      int tried = 0;
      final List<Object?> sentTodos = [];
      sync = await FluentDb.autoSync(
        () => FluentSyncSetup(
          groups: const [],
          stableFor: Duration.zero,
          routes: [
            FluentRoute.event<Order>(
              'orders',
              when: (o, n) => n != null,
              window: FluentWindow.immediate,
              send: FluentSend.http((e) async {
                tried++;
                return const FluentHttpResponse(429, headers: {'Retry-After': '60'});
              }),
            ),
            FluentRoute.event<Todo>('todos', when: (o, n) => n != null, window: FluentWindow.immediate, send: FluentSend.ok((e) async => sentTodos.add(e.rowKey))),
          ],
        ),
      );
      await orders.saveAll([for (int i = 1; i <= 20; i++) Order(id: i, status: 'a')]);
      await todos.saveAll([for (int i = 1; i <= 5; i++) Todo(id: i, title: 't')]);
      await eventually(() => sentTodos.length == 5);
      await eventually(() => tried >= 3);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(tried, 3);
      db.clock.advance(const Duration(seconds: 50));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(tried, 3, reason: 'Retry-After is kept');
      db.clock.advance(const Duration(seconds: 15));
      await eventually(() => tried >= 6, reason: 'tried again after Retry-After: $tried');
    });

    test("the app's own retryLater is about its entry only: the route goes on", () async {
      int tried = 0;
      sync = await FluentDb.autoSync(
        () => FluentSyncSetup(
          groups: const [],
          routes: [
            FluentRoute.event<Order>(
              'orders',
              when: (o, n) => n != null,
              window: hold,
              send: FluentSend.one((e) async {
                tried++;
                return (e.rowKey as int) <= 10 ? const FluentSendResult.retryLater() : const FluentSendResult.sent();
              }),
            ),
          ],
        ),
      );
      await orders.saveAll([for (int i = 1; i <= 20; i++) Order(id: i, status: 'a')]);
      final FluentSyncRunReport r = await sync!.syncNow();
      expect((tried, r.sent, r.failed), (20, 10, 10));
    });

    test('no network at all: few calls per run over all routes, offline, nothing dead however long it lasts', () async {
      int tried = 0;
      bool down = true;
      void call() {
        tried++;
        if (down) throw const SocketException('no route');
      }

      sync = await FluentDb.autoSync(() => two(order: (e) => call(), todo: (e) => call(), maxAttempts: 2));
      await orders.saveAll([for (int i = 1; i <= 20; i++) Order(id: i, status: 'a')]);
      await todos.saveAll([for (int i = 1; i <= 20; i++) Todo(id: i, title: 't')]);
      for (int i = 0; i < 12; i++) {
        tried = 0;
        final FluentSyncRunReport r = await sync!.syncNow();
        expect(tried, inInclusiveRange(1, 4), reason: 'run $i');
        expect(r.dead, 0, reason: 'run $i');
        expect(sync!.current.online, isFalse);
      }
      down = false;
      final FluentSyncRunReport r = await sync!.syncNow();
      expect(r.sent, 40);
      expect(sync!.current.online, isTrue);
    });

    test('a server failing for an entry (500) still makes it dead after maxAttempts', () async {
      sync = await FluentDb.autoSync(() => two(order: (e) => throw e500, maxAttempts: 2));
      await orders.save(Order(id: 1, status: 'a'));
      await sync!.syncNow();
      await sync!.syncNow();
      expect((await sync!.entries()).single.status, FluentOutboxStatus.dead);
    });

    test('a state route whose server fails (500) does not stop the routes after it, and backs off', () async {
      int pushes = 0;
      final List<Object?> sent = [];
      sync = await FluentDb.autoSync(
        () => FluentSyncSetup(
          groups: const [],
          stableFor: Duration.zero,
          routes: [
            FluentRoute.state<Todo>(
              onPush: (b) async {
                pushes++;
                throw e500;
              },
              window: FluentWindow.immediate,
            ),
            FluentRoute.event<Order>('orders', when: (o, n) => n != null, window: FluentWindow.immediate, send: FluentSend.ok((e) async => sent.add(e.rowKey))),
          ],
        ),
      );
      await todos.save(Todo(id: 1, title: 't'));
      await eventually(() => pushes > 0);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      final int before = pushes;
      await orders.save(Order(id: 1, status: 'a'));
      await eventually(() => sent.length == 1, reason: 'sent while the state route backs off');
      expect(pushes, before, reason: 'the state route waits for its backoff');
    });

    test('back online: a route that lost its connection is tried at once, not after its backoff', () async {
      final StreamController<bool> net = StreamController<bool>();
      addTearDown(net.close);
      bool down = true;
      int pushed = 0;
      sync = await FluentDb.autoSync(
        () => FluentSyncSetup(
          groups: const [],
          stableFor: Duration.zero,
          reachability: FluentReachability.stream(net.stream),
          routes: [
            FluentRoute.event<Order>('orders', when: (o, n) => n != null, window: FluentWindow.immediate, send: FluentSend.ok((e) async {})),
            FluentRoute.state<Todo>(
              onPush: (b) async {
                if (down) throw const SocketException('down');
                pushed += b.changed.length;
                return const FluentPushResult.accepted();
              },
              window: FluentWindow.immediate,
            ),
          ],
        ),
      );
      net.add(true);
      await todos.save(Todo(id: 1, title: 't'));
      for (int i = 0; i < 4; i++) {
        await orders.save(Order(id: i + 1, status: 'a')); // another host answers: the run is not offline
        await sync!.syncNow();
      }
      expect(pushed, 0);
      net.add(false);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      down = false;
      net.add(true);
      await eventually(() => pushed == 1);
    });
  });

  group('observability', () {
    test('stats count per route; entries show the wait; retention drops old sent entries', () async {
      await start();
      await orders.save(Order(id: 1, status: 'a'));
      db.clock.advance(const Duration(seconds: 5));
      await sync!.syncNow();
      await todos.save(Todo(id: 1, title: 't'));
      final FluentSyncStats s = await sync!.stats();
      final FluentRouteStats status = s.routes.firstWhere((r) => r.route == 'status');
      expect(status.sent, 1);
      expect(status.longestWait, const Duration(seconds: 5));
      expect(s.routes.firstWhere((r) => r.route.startsWith('state')).waitingRows, 1);
      db.clock.advance(const Duration(days: 8));
      await sync!.stop();
      sync = null;
      sync = await FluentDb.autoSync(() => setupWith());
      await sync!.syncNow();
      expect((await sync!.entries(route: 'status')).where((e) => e.status == FluentOutboxStatus.sent && e.rowKey == 1), isEmpty, reason: 'keepSent 7 days');
    });

    test('discard: the entry is never sent', () async {
      await start(setupWith(window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 100)));
      await orders.save(Order(id: 1, status: 'a'));
      final FluentOutboxEntry<Object?> e = (await sync!.entries()).single;
      expect(e.model, isA<Order>());
      expect(await sync!.discard(e), isTrue);
      await sync!.syncNow();
      expect(api.calls, isEmpty);
    });

    test('runs that did something are reported; empty runs write nothing', () async {
      await start();
      final int before = (await orders.db.rawQuery('SELECT COUNT(*) AS n FROM __fluent_sync_runs')).single['n']! as int;
      await sync!.syncNow(); // nothing to do
      expect((await orders.db.rawQuery('SELECT COUNT(*) AS n FROM __fluent_sync_runs')).single['n'], before);
      await orders.save(Order(id: 1, status: 'a'));
      final FluentSyncRunReport r = await sync!.syncNow();
      expect(r.sent, 1);
      expect(r.routes, {'status': 1});
      expect((await orders.db.rawQuery('SELECT COUNT(*) AS n FROM __fluent_sync_runs')).single['n'], before + 1);
    });

    test('sending many entries searches the outbox index (no scan per entry)', () async {
      await start(setupWith(window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 100000)));
      await orders.saveAll([for (int i = 1; i <= 2000; i++) Order(id: i, status: 'a')]);
      final List<Map<String, Object?>> plan = await orders.db.rawQuery(
        "EXPLAIN QUERY PLAN SELECT id FROM __fluent_outbox o WHERE o.tbl = 'orders' AND o.kind = 'event' AND o.route = 'status' AND o.status IN ('pending', 'failed') "
        "AND NOT EXISTS (SELECT 1 FROM __fluent_outbox p WHERE p.tbl = o.tbl AND p.kind = 'event' AND p.route = o.route AND p.row_key = o.row_key AND p.id < o.id "
        "AND p.status IN ('pending', 'sending', 'failed', 'dead')) ORDER BY o.id LIMIT 1",
      );
      final String text = plan.map((r) => r['detail']).join(' | ');
      expect(text, isNot(contains('SCAN p')), reason: text);
      expect(text, contains('__fluent_outbox_event'), reason: text);
      await sync!.syncNow();
      expect(api.calls, hasLength(2000));
    });

    test('taking and counting entries never scans the outbox: each query uses the partial index of its state', () async {
      await start(setupWith(window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 100000)));
      await orders.saveAll([for (int i = 1; i <= 300; i++) Order(id: i, status: 'a')]);
      Future<String> plan(String sql) async => (await orders.db.rawQuery('EXPLAIN QUERY PLAN $sql')).map((r) => r['detail']).join(' | ');
      final Map<String, String> queries = {
        '__fluent_outbox_pending': "SELECT id FROM __fluent_outbox o WHERE o.tbl = 'orders' AND o.kind = 'event' AND o.route = 'status' AND o.status = 'pending' ORDER BY o.id LIMIT 8",
        '__fluent_outbox_retry': "SELECT id FROM __fluent_outbox o WHERE o.tbl = 'orders' AND o.kind = 'event' AND o.route = 'status' AND o.status IN ('failed', 'sending') AND ((o.status = 'failed' AND (o.next_attempt_at IS NULL OR o.next_attempt_at <= 5)) OR (o.status = 'sending' AND o.lease_until < 5)) ORDER BY o.id LIMIT 8",
        '__fluent_outbox_dead': "SELECT COUNT(*) FROM __fluent_outbox WHERE tbl = 'orders' AND route = 'status' AND kind = 'event' AND status = 'dead'",
      };
      for (final MapEntry<String, String> q in queries.entries) {
        final String p = await plan(q.value);
        expect(p, contains(q.key), reason: p);
        expect(p, isNot(contains('SCAN __fluent_outbox')), reason: p);
      }
    });

    test('sending writes no schema statements and does not look for the outbox once it was found (nine statements per write transaction before)', () async {
      final QueryCounter counter = await QueryCounter.install();
      try {
        await db.open([orders, todos]); // opened again through the counter
        await start(setupWith(window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 100000)));
        await orders.saveAll([for (int i = 1; i <= 40; i++) Order(id: i, status: 'a')]);
        counter.reset();
        await sync!.syncNow();
        expect(api.calls, hasLength(40));
        final List<String> ddl = [for (final String s in counter.statements) if (s.contains('__fluent_outbox') && RegExp('(CREATE|DROP) ').hasMatch(s)) s];
        expect(ddl, isEmpty, reason: ddl.take(3).join(' | '));
        // The outbox and the tombstone / sync-state tables are looked for once per database (the latter at the first write
        // that needs them), never per write.
        expect(counter.statements.where((s) => s.contains('sqlite_master')), hasLength(lessThanOrEqualTo(1)), reason: 'looked for once per database, not per write');
      } finally {
        counter.uninstall();
      }
    });

    test('the waiting rows of a mirrored table are found through their own index, not by passing every row', () async {
      if (!await sqliteAtLeast(18)) return markTestSkipped('the planner of SQLite before 3.18 (Android 7) does not use this partial index');
      await todos.saveAll([for (int i = 1; i <= 300; i++) Todo(id: i, title: 't')]);
      Future<String> plan(String sql) async => (await todos.db.rawQuery('EXPLAIN QUERY PLAN $sql')).map((r) => r['detail']).join(' | ');
      for (final String sql in const [
        'SELECT COUNT(*) AS n, MIN("sync_changed_at") AS o, MAX("sync_changed_at") AS m FROM "todos" WHERE "sync_version" > "synced_version"', // the window
        'SELECT "id", "sync_version", "sync_changed_at" FROM "todos" WHERE "sync_version" > "synced_version" AND "id" > 5 ORDER BY "id" LIMIT 100', // a push batch
      ]) {
        final String p = await plan(sql);
        expect(p, contains('idx_todos_unsynced'), reason: p);
        expect(p, isNot(contains('TEMP B-TREE')), reason: p);
      }
    });

    test('FluentDb.close stops auto sync (no timer survives)', () async {
      await start(setupWith(window: const FluentWindow(maxWait: Duration(minutes: 1))));
      await orders.save(Order(id: 1, status: 'a'));
      await db.close();
      db.clock.advance(const Duration(minutes: 5));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(api.calls, isEmpty);
      sync = null;
      await db.open([orders, todos]);
    });
  });
}
