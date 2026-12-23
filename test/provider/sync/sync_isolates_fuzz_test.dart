// Sync engine 2 across isolates, random scenarios: the app (auto sync) writes while background workers (`runSync` in
// real isolates, up to three at once) wake up, pull and send; the app goes to the background, comes back, stops and
// starts; a worker hangs in a call and is killed. The fake server runs in this isolate (workers reach it through a
// port) and records every call. Checked: two executors never send at the same time, every entry reaches the server
// once accepted (same idempotency key on a retry), entries of a row arrive in order, a worker deletes nothing (the
// server's deletions are applied by the app), the file stays intact.
@Timeout(Duration(minutes: 15))
library;

import 'dart:async';
import 'dart:isolate';
import 'dart:math';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../helpers/fuzz.dart';
import '../../helpers/platform.dart' show useFfiOnPlatform;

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

bool statusWhen(Order? old, Order? now) => now != null && old?.status != now.status;

/// Messages to the server: ['send', executor, key, row, status, SendPort reply], ['push', executor, n, reply],
/// ['pull', executor, reply].
class WorkerArgs {
  WorkerArgs({required this.dir, required this.db, required this.server, required this.done, required this.name, required this.now, this.hangAt = -1, this.concurrency = 1, this.budgetMs});

  final String dir;
  final String db;

  final SendPort server;
  final SendPort done;
  final String name;
  final int now;

  /// The call (counted from 0) that hangs until the worker is killed; -1: none. With [concurrency], calls before it may
  /// have ended and others may be in flight when it is killed.
  final int hangAt;
  final int concurrency;

  /// The worker's budget in real milliseconds (its clock runs from the app's time on): it may end mid-flight.
  final int? budgetMs;
}

int _calls = 0;

late WorkerArgs _w;

Future<Object?> _ask(List<Object?> message) async {
  final ReceivePort reply = ReceivePort();
  _w.server.send([...message, reply.sendPort]);
  final Object? answer = await reply.first;
  reply.close();
  return answer;
}

FluentSyncSetup workerSetup() => FluentSyncSetup(
  groups: [FluentGroup(dbKey: FluentDbKey(_w.db), providerList: [OrderProvider(), TodoProvider()])],
  maxConcurrency: 8,
  routes: [
    FluentRoute.state<Todo>(
      onPush: (b) async {
        await _ask(['push', _w.name, b.length]);
        return const FluentPushResult.accepted();
      },
      onPull: (q) async {
        final List<Object?> a = (await _ask(['pull', _w.name]))! as List<Object?>;
        return FluentPullResult(items: [for (final Object? id in a[0]! as List<Object?>) Todo(id: id! as int, title: 'server')], deletedKeys: [for (final Object? id in a[1]! as List<Object?>) id!]);
      },
    ),
    FluentRoute.event<Order>('status', when: statusWhen, concurrency: _w.concurrency, send: FluentSend.one((e) async {
      if (_calls++ == _w.hangAt) {
        _w.done.send(['hanging']);
        await Completer<void>().future;
      }
      await _ask(['send', _w.name, e.key, e.model!.id, e.model!.status]);
      return const FluentSendResult.sent();
    })),
  ],
);

Future<void> workerMain(WorkerArgs a) async {
  _w = a;
  sqfliteFfiInit();
  databaseFactoryOrNull = databaseFactoryFfi;
  await databaseFactory.setDatabasesPath(a.dir);
  FluentDb.setupLogging(enabled: false);
  // The worker's clock runs from the app's time (a budget must be able to end).
  final Stopwatch running = Stopwatch()..start();
  FluentClock.testNow = () => DateTime.fromMillisecondsSinceEpoch(a.now + running.elapsedMilliseconds);
  final FluentSyncRunReport r = await FluentDb.runSync(workerSetup, budget: a.budgetMs == null ? null : Duration(milliseconds: a.budgetMs!));
  a.done.send(['done', r.skipped?.name, r.sent, r.errors]);
}

/// The fake server: what it accepted, and whether two executors were ever inside a call at once.
class Server {
  Server(int seed) : _r = Random(seed);

  final Random _r;
  final Map<String, int> inFlight = {};
  final List<String> violations = [];
  final List<({String key, int row, String status, String by})> accepted = [];
  final Set<String> keys = {};
  final Set<int> serverTodos = {1, 2, 3};
  final Set<int> deletedOnServer = {};

  Future<void> enter(String by, String what) async {
    final List<String> others = [for (final MapEntry<String, int> e in inFlight.entries) if (e.key != by && e.value > 0) e.key];
    if (others.isNotEmpty) violations.add('$by $what while $others were sending');
    inFlight[by] = (inFlight[by] ?? 0) + 1;
    await Future<void>.delayed(Duration(milliseconds: _r.nextInt(4)));
  }

  void leave(String by) => inFlight[by] = inFlight[by]! - 1;

  Future<void> send(String by, String key, int row, String status) async {
    await enter(by, 'sent $key');
    if (keys.add(key)) accepted.add((key: key, row: row, status: status, by: by));
    leave(by);
  }

  Future<void> push(String by) async {
    await enter(by, 'pushed');
    leave(by);
  }

  List<Object?> pull() {
    // Sometimes the server deleted a row of todos: a worker must keep the row, the app applies the deletion.
    if (_r.nextInt(4) == 0 && serverTodos.isNotEmpty) {
      final int gone = serverTodos.first;
      serverTodos.remove(gone);
      deletedOnServer.add(gone);
      return [serverTodos.toList(), [gone]];
    }
    return [serverTodos.toList(), const <int>[]];
  }

  void handle(Object? m) {
    final List<Object?> msg = m! as List<Object?>;
    final SendPort reply = msg.last! as SendPort;
    switch (msg.first) {
      case 'send':
        send(msg[1]! as String, msg[2]! as String, msg[3]! as int, msg[4]! as String).then((_) => reply.send(true));
      case 'push':
        push(msg[1]! as String).then((_) => reply.send(true));
      case 'pull':
        reply.send(pull());
    }
  }
}

// Counted over every seed of the run, checked by the last test.
int workersSent = 0, workersSkipped = 0, workersKilled = 0, workerEntries = 0, deferred = 0, workersOutOfBudget = 0;

void main() {
  setUpFluentTests();
  useFfiOnPlatform();

  Future<void> run(int seed) async {
    final FluentFuzz f = FluentFuzz(seed);
    final FluentTestDb db = FluentTestDb(persistent: true);
    db.clock.set(DateTime.utc(2026, 11, 21, 12));
    final OrderProvider orders = OrderProvider();
    final TodoProvider todos = TodoProvider();
    await db.open([orders, todos]);
    final String dir = await databaseFactory.getDatabasesPath();
    final Server server = Server(seed);
    final ReceivePort serverPort = ReceivePort()..listen(server.handle);
    final List<String> log = [];
    final int appConcurrency = f.pick(const [1, 2, 4, 8]);
    FluentSyncSetup appSetup() => FluentSyncSetup(
      groups: const [],
      maxConcurrency: 8,
      routes: [
        FluentRoute.state<Todo>(
          onPush: (b) async {
            await server.push('app');
            return const FluentPushResult.accepted();
          },
          onPull: (q) async {
            final List<Object?> a = server.pull();
            return FluentPullResult(items: [for (final Object? id in a[0]! as List<Object?>) Todo(id: id! as int, title: 'server')], deletedKeys: [for (final Object? id in a[1]! as List<Object?>) id!]);
          },
          window: FluentWindow.immediate,
        ),
        FluentRoute.event<Order>('status', when: statusWhen, concurrency: appConcurrency, send: FluentSend.one((e) async {
          await server.send('app', e.key, e.model!.id!, e.model!.status);
          return const FluentSendResult.sent();
        }), window: f.chance(0.5) ? FluentWindow.immediate : const FluentWindow(maxWait: Duration(minutes: 1))),
      ],
    );

    final Map<int, String> current = {};
    final List<({int row, String status})> expected = [];
    bool capturing = true;
    final List<Future<List<Object?>>> workers = [];
    final List<Isolate> hung = [];
    int workerNo = 0;

    Future<List<Object?>> spawnWorker({bool hang = false}) async {
      // A worker that hangs in a call is killed with Isolate.kill, which (unlike the death of a process) leaves its
      // sqflite_ffi connection open: killed inside a transaction, the lock would stay forever. With one call at a time
      // nothing is stored while the hanging call waits. Kills during parallel stores: sync_crash_fuzz_test.dart.
      final int concurrency = hang ? 1 : f.pick(const [1, 2, 4, 6, 8]);
      final int hangAt = hang ? f.intIn(0, 3) : -1;
      final int? budget = f.chance(0.3) ? f.pick(const [1, 5, 20, 60]) : null;
      final ReceivePort done = ReceivePort();
      final String name = 'w${workerNo++}';
      final Completer<List<Object?>> result = Completer<List<Object?>>();
      final Isolate iso = await Isolate.spawn(workerMain, WorkerArgs(dir: dir, db: db.name, server: serverPort.sendPort, done: done.sendPort, name: name, now: FluentClock.millis, hangAt: hangAt, concurrency: concurrency, budgetMs: budget));
      done.listen((Object? m) {
        final List<Object?> msg = m! as List<Object?>;
        if (msg.first == 'done' && msg[1] == 'appActive') workersSkipped++;
        if (msg.first == 'done' && msg[1] == 'budget') workersOutOfBudget++;
        if (msg.first == 'done' && (msg[2]! as int) > 0) workersSent++;
        if (msg.first == 'hanging') {
          workersKilled++;
          hung.add(iso);
          iso.kill(priority: Isolate.immediate);
          if (!result.isCompleted) result.complete(['killed']);
        } else if (!result.isCompleted) {
          result.complete(msg);
        }
        done.close();
      });
      return result.future.timeout(const Duration(seconds: 60), onTimeout: () => ['timeout $name']);
    }

    FluentAutoSync? sync = await FluentDb.autoSync(appSetup);
    try {
      final int steps = f.intIn(8, 20);
      for (int step = 0; step < steps; step++) {
        final String op = f.weighted({'write': 8, 'worker': 5, 'workers': 3, 'hang': 3, 'pause': 3, 'resume': 3, 'stop': 2, 'start': 2, 'sync': 2, 'clock': 2});
        log.add('$step: $op');
        switch (op) {
          case 'write':
            for (int n = 0; n < f.intIn(1, 6); n++) {
              final int id = f.intIn(1, 12);
              final String status = f.pick(const ['new', 'paid', 'done']);
              await orders.save(Order(id: id, status: status));
              if (capturing && current[id] != status) expected.add((row: id, status: status));
              current[id] = status;
            }
            if (f.chance(0.3)) await todos.save(Todo(id: f.intIn(10, 12), title: 'local $step'));
          case 'worker':
            workers.add(spawnWorker());
          case 'workers':
            for (int i = 0; i < f.intIn(2, 3); i++) {
              workers.add(spawnWorker());
            }
          case 'hang':
            workers.add(spawnWorker(hang: true));
          case 'pause':
            await sync?.handleLifecycle(AppLifecycleState.paused);
            if (f.chance(0.6)) {
              // Long enough in the background for the app's claim to run out: workers sync from now on.
              final List<List<Object?>> r = await Future.wait(workers);
              log.add('   workers: $r');
              workers.clear();
              db.clock.advance(const Duration(minutes: 6));
              // The app writes in the background (a push handler, a widget), then workers wake up; sometimes the app
              // comes back while they run (it asks them to hand over).
              for (int i = 0; i < f.intIn(1, 10); i++) {
                final int id = f.intIn(1, 12);
                final String status = f.pick(const ['new', 'paid', 'done']);
                await orders.save(Order(id: id, status: status));
                if (capturing && current[id] != status) expected.add((row: id, status: status));
                current[id] = status;
              }
              for (int i = 0; i < f.intIn(1, 3); i++) {
                workers.add(spawnWorker(hang: f.chance(0.25)));
              }
              if (f.chance(0.4)) {
                await Future<void>.delayed(Duration(milliseconds: f.intIn(0, 40)));
                log.add('   resume while workers run');
                await sync?.handleLifecycle(AppLifecycleState.resumed);
              }
            }
          case 'resume':
            await sync?.handleLifecycle(AppLifecycleState.resumed);
          case 'stop':
            if (sync != null) {
              await sync.stop();
              sync = null;
              capturing = false;
            }
          case 'start':
            if (sync == null) {
              sync = await FluentDb.autoSync(appSetup);
              capturing = true;
            }
          case 'sync':
            await sync?.syncNow();
          case 'clock':
            // Never while workers run: their clock is the one they started with.
            final List<List<Object?>> r = await Future.wait(workers);
            log.add('   workers: $r');
            workers.clear();
            db.clock.advance(Duration(minutes: f.pick(const [1, 3, 6])));
        }
        if (f.chance(0.3)) await Future<void>.delayed(Duration(milliseconds: f.intIn(1, 30)));
      }
      final List<List<Object?>> results = await Future.wait(workers);
      log.add('workers: $results');
      // The end: the app comes back, every lease runs out, everything is sent.
      sync ??= await FluentDb.autoSync(appSetup);
      await sync.handleLifecycle(AppLifecycleState.paused);
      db.clock.advance(const Duration(minutes: 10));
      await sync.handleLifecycle(AppLifecycleState.resumed);
      for (int i = 0; i < 10; i++) {
        await sync.syncNow();
        final FluentSyncStats s = await sync.stats();
        if (s.pending == 0 && s.routes.every((r) => r.sending == 0)) break;
      }
      final String context = 'seed $seed\n${log.join('\n')}';
      expect(server.violations, isEmpty, reason: 'two executors sent at once\n$context');
      for (final List<Object?> r in results) {
        expect(r.first == 'done' || r.first == 'killed', isTrue, reason: 'worker: $r\n$context');
        if (r.first == 'done') expect(r[3], isEmpty, reason: 'worker errors: $r\n$context');
      }
      final List<FluentOutboxEntry<Object?>> entries = (await sync.entries(limit: 100000)).where((e) => e.kind == FluentOutboxKind.event).toList()..sort((a, b) => a.id.compareTo(b.id));
      expect([for (final FluentOutboxEntry<Object?> e in entries) (row: e.rowKey as int, status: (e.model! as Order).status)], expected, reason: context);
      expect([for (final FluentOutboxEntry<Object?> e in entries) if (e.status != FluentOutboxStatus.sent) e], isEmpty, reason: context);
      expect(server.keys, {for (final FluentOutboxEntry<Object?> e in entries) e.key}, reason: context);
      workerEntries += server.accepted.where((a) => a.by != 'app').length;
      deferred += server.deletedOnServer.length;
      final Map<String, int> idOf = {for (final FluentOutboxEntry<Object?> e in entries) e.key: e.id};
      final Map<int, int> last = {};
      for (final ({String key, int row, String status, String by}) a in server.accepted) {
        expect(idOf[a.key]!, greaterThan(last[a.row] ?? -1), reason: 'row ${a.row} out of order\n$context');
        last[a.row] = idOf[a.key]!;
      }
      // A worker deletes nothing: the server's deletions are applied by the app (here: after its resume).
      expect((await orders.db.rawQuery('SELECT COUNT(*) AS n FROM __fluent_deferred_deletes')).single['n'], 0, reason: context);
      for (final int gone in server.deletedOnServer) {
        expect(await todos.findById(gone), isNull, reason: 'server deletion of $gone applied\n$context');
      }
      expect((await orders.db.rawQuery('PRAGMA integrity_check')).single.values.first, 'ok');
    } finally {
      for (final List<Object?> _ in await Future.wait(workers)) {}
      await sync?.stop();
      serverPort.close();
      await db.close();
    }
  }

  for (final int seed in fuzzSeeds(base: 710000, share: 5)) {
    test('sync engine across isolates: app and background workers never send at once and lose nothing (seed $seed)', () => run(seed));
  }

  test('the generator really exercises workers (sending, skipped by the app, killed, entries sent by workers)', () {
    if (fuzzSeed() != null || fuzzRuns() < 250) return; // one replayed seed, or too few seeds (50 scenarios at least)
    // ignore: avoid_print
    print('isolates fuzz: workers sent $workersSent, skipped $workersSkipped, killed $workersKilled, out of budget $workersOutOfBudget; entries by workers $workerEntries; server deletions $deferred');
    expect(workersSent, greaterThan(0), reason: 'workers that sent');
    expect(workersSkipped, greaterThan(0), reason: 'workers that found the app active');
    expect(workersKilled, greaterThan(0), reason: 'workers killed in a call');
    expect(workerEntries, greaterThan(0), reason: 'entries the server took from workers');
    expect(deferred, greaterThan(0), reason: 'server deletions seen by pulls');
    expect(workersOutOfBudget, greaterThan(0), reason: 'workers whose budget ended mid-run');
  });
}
