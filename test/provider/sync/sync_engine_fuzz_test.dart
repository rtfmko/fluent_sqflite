// Sync engine 2, random sequences in one isolate against a reference model: writes (also unawaited bursts and
// rolled-back transactions), syncNow, the clock moving (windows, backoff, claim), lifecycle, auto sync stopped and
// started, the server unreachable, and random server answers (sent, retry later, refused, network, 401, 500). After the
// server heals, checked: exactly the changes the routes accept became entries (none for rolled-back writes or while
// auto sync was stopped), every entry reached the server, entries of a row arrived in order, `after` held, the mirrored
// table equals the server's.
@Timeout(Duration(minutes: 10))
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/fuzz.dart';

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

bool statusWhen(Order? old, Order? now) => now != null && old?.status != now.status;
bool statusOrGoneWhen(Order? old, Order? now) => now == null || statusWhen(old, now);
bool completeWhen(Order? old, Order? now) => now?.status == 'done' && old?.status != 'done';

/// The fake server: answers at random until healed; records what it accepted, in order.
class Server {
  Server(int seed) : _r = Random(seed * 7 + 1);

  final Random _r;
  bool healed = false;
  final List<({String key, String route, int row, String status})> accepted = [];
  final Set<String> acceptedKeys = {};
  final Map<int, String> todos = {};
  int calls = 0;

  FluentSendResult? _answer() {
    if (healed) return const FluentSendResult.sent();
    final int x = _r.nextInt(100);
    if (x < 68) return const FluentSendResult.sent();
    if (x < 75) return FluentSendResult.retryLater(after: _r.nextBool() ? Duration.zero : null);
    if (x < 78) return const FluentSendResult.rejected('refused by the fake server');
    if (x < 84) throw const SocketException('fake network down');
    if (x < 87) throw FluentSyncException('fake auth', statusCode: _r.nextBool() ? 401 : 403);
    if (x < 93) {
      final int code = const [300, 302, 400, 404, 409, 422, 429, 500, 502, 503, 504][_r.nextInt(11)];
      throw FluentSyncException('fake HTTP $code', statusCode: code);
    }
    if (x < 96) {
      brokenAnswers++;
      throw const FormatException('fake broken answer'); // a body that does not parse
    }
    throw TimeoutException('fake slow server');
  }

  /// A change of the same row the app makes while its entry is being sent (a user editing during a sync).
  Future<void> Function(int row)? duringSend;

  Future<void> _maybe(int row) async {
    if (!healed && _r.nextInt(100) < 4) await Future<void>.delayed(const Duration(milliseconds: 20)); // a long answer
    final Future<void> Function(int row)? edit = duringSend;
    if (!healed && edit != null && _r.nextInt(100) < 8) await edit(row);
  }

  void _take(FluentOutboxEntry<Order> e) {
    if (acceptedKeys.add(e.key)) accepted.add((key: e.key, route: e.route, row: e.model!.id!, status: e.model!.status));
  }

  Future<FluentSendResult> status(FluentOutboxEntry<Order> e) async {
    calls++;
    // A random latency: parallel calls overlap and end in another order than they started.
    await Future<void>.delayed(Duration(microseconds: _r.nextInt(3000)));
    await _maybe(e.model!.id!);
    final FluentSendResult r = _answer()!;
    if (r.kind == FluentSendOutcome.sent) _take(e);
    return r;
  }

  Future<List<FluentSendResult>> complete(List<FluentOutboxEntry<Order>> b) async {
    calls++;
    await Future<void>.delayed(Duration(microseconds: _r.nextInt(3000)));
    final List<FluentSendResult> out = [];
    for (final FluentOutboxEntry<Order> e in b) {
      final FluentSendResult r = healed || _r.nextInt(100) < 85 ? const FluentSendResult.sent() : const FluentSendResult.retryLater(after: Duration.zero);
      if (r.kind == FluentSendOutcome.sent) _take(e);
      out.add(r);
    }
    if (!healed && _r.nextInt(100) < 5) throw const SocketException('fake network down after the batch');
    if (!healed && _r.nextInt(100) < 3) return [...out, const FluentSendResult.sent()]; // broken: one result too many
    return out;
  }

  Future<FluentPushResult<Todo>> push(FluentSyncBatch<Todo> b) async {
    await Future<void>.delayed(Duration.zero);
    if (!healed && _r.nextInt(100) < 15) return const FluentPushResult.failed('fake push failure');
    for (final Todo t in b.changed) {
      todos[t.id!] = t.title;
    }
    b.deletedKeys.forEach(todos.remove);
    return const FluentPushResult.accepted();
  }

  /// The server's rows back: the same data the app just pushed (it must not be pushed again).
  Future<FluentPullResult<Todo>> pull(FluentPullRequest q) async => FluentPullResult(items: [for (final MapEntry<int, String> e in todos.entries) Todo(id: e.key, title: e.value)]);
}

// Counted over every seed of the run, checked by the last test.
int collapsedEntries = 0, editsDuringSend = 0, mashes = 0, storms = 0, brokenAnswers = 0;

void main() {
  setUpFluentTests();

  Future<void> run(int seed) async {
    final FluentFuzz f = FluentFuzz(seed);
    final FluentTestDb db = FluentTestDb(persistent: true);
    db.clock.set(DateTime.utc(2026, 11, 21, 12));
    final OrderProvider orders = OrderProvider();
    final TodoProvider todos = TodoProvider();
    await db.open([orders, todos]);
    final Server server = Server(seed);
    bool up = true;
    final FluentWindow window = f.pick(const [
      FluentWindow.immediate,
      FluentWindow(maxItems: 3, maxWait: Duration(minutes: 1)),
      FluentWindow(maxItems: 100, quiet: Duration(minutes: 5), maxWait: Duration(minutes: 10)),
    ]);
    final int batch = f.intIn(1, 5);
    final bool deletes = f.chance(0.6); // whether the server is told about deletions
    final int concurrency = f.pick(const [1, 2, 4, 6, 8]);
    FluentSyncSetup setup() => FluentSyncSetup(
      groups: const [],
      routes: [
        FluentRoute.state<Todo>(onPush: server.push, onPull: server.pull, window: window),
        FluentRoute.event<Order>('status', when: deletes ? statusOrGoneWhen : statusWhen, send: FluentSend.one(server.status), window: window, maxAttempts: 4, concurrency: concurrency),
        FluentRoute.event<Order>('complete', when: completeWhen, send: FluentSend.batch(server.complete, max: batch), after: const ['status'], window: window, maxAttempts: 4, concurrency: concurrency),
      ],
      reachability: f.chance(0.5) ? FluentReachability.check(() async => up) : null,
      maxConcurrency: f.pick(const [1, 2, 4, 8, 16]),
      stableFor: Duration.zero,
    );

    // Reference: the committed status of each order, and the entries the routes must have, in commit order.
    final Map<int, String> current = {};
    final Map<int, String> localTodos = {};
    final List<({String route, int row, String status})> expected = [];
    final Map<int, int> bornAt = {}; // row → how many entries it had when it was created (again)
    final List<String> log = [];
    void committed(int id, String? status) {
      final String? old = current[id];
      if (old == null && status != null) bornAt[id] = expected.where((e) => e.row == id).length;
      if (status == null) {
        current.remove(id);
        return;
      }
      if (old != status) expected.add((route: 'status', row: id, status: status));
      if (status == 'done' && old != 'done') expected.add((route: 'complete', row: id, status: status));
      current[id] = status;
    }

    // The app edits a row while its entry is being sent.
    server.duringSend = (int row) async {
      final String s = f.pick(const ['new', 'paid', 'done']);
      await orders.save(Order(id: row, status: s));
      log.add('   edit during send: $row $s');
      editsDuringSend++;
      committed(row, s);
    };
    FluentAutoSync? sync = await FluentDb.autoSync(setup);
    final List<Future<Object?>> background = [];
    try {
      final int steps = f.intIn(10, 40);
      for (int step = 0; step < steps; step++) {
        final String op = f.weighted({'save': 10, 'update': 5, 'delete': 3, 'burst': 3, 'rollback': 2, 'commit': 2, 'todo': 4, 'syncNow': 4, 'clock': 5, 'pause': 2, 'restart': 1, 'net': 2, 'retry': 1, 'mash': 3, 'storm': 2, 'writeDuringSync': 2});
        final int id = f.intIn(1, 12);
        final String status = f.pick(const ['new', 'paid', 'done']);
        log.add('$step: $op id=$id status=$status');
        switch (op) {
          case 'save':
            await orders.save(Order(id: id, status: status, note: f.pick(const ['', 'x'])));
            committed(id, status);
          case 'update':
            if (current.containsKey(id)) {
              await orders.updateById(id, {'status': status});
              committed(id, status);
            }
          case 'delete':
            // The entries of a row the server never heard of go away with it (at the next start when no sync runs).
            final List<Map<String, Object?>> stored = await FluentDb.transaction(() async {
              final List<Map<String, Object?>> rows = await orders.executor.rawQuery(
                "SELECT status, version FROM __fluent_outbox WHERE kind = 'event' AND row_key = ? AND route <> '' AND status <> 'discarded' ORDER BY id",
                ['$id'],
              );
              await orders.deleteById(id);
              return rows;
            }, dbKey: db.key);
            final int? born = bornAt.remove(id);
            final String? was = current[id];
            committed(id, null);
            if (deletes && born != null && stored.skip(born).every((e) => e['version'] == null && !const {'sent', 'sending'}.contains(e['status']))) {
              for (int n = expected.where((e) => e.row == id).length; n > born; n--) {
                expected.removeAt(expected.lastIndexWhere((e) => e.row == id));
                collapsedEntries++;
              }
            } else if (deletes && was != null) {
              expected.add((route: 'status', row: id, status: was));
            }
          case 'burst':
            // Unawaited calls run in call order (merged / grouped by the engine).
            final List<(int, String)> calls = [for (int i = 0; i < f.intIn(2, 10); i++) (f.intIn(1, 12), f.pick(const ['new', 'paid', 'done']))];
            log.add('   burst $calls');
            await Future.wait([for (final (int i, String s) in calls) orders.save(Order(id: i, status: s))]);
            for (final (int i, String s) in calls) {
              committed(i, s);
            }
          case 'rollback':
            try {
              await FluentDb.transaction<void>(() async {
                await orders.save(Order(id: id, status: status));
                await todos.save(Todo(id: id, title: 'rolled back'));
                throw StateError('rollback');
              }, dbKey: db.key);
            } on StateError {
              // nothing committed
            }
          case 'commit':
            await FluentDb.transaction<void>(() async {
              await orders.save(Order(id: id, status: status));
              await orders.save(Order(id: id % 4 + 1, status: 'done'));
            }, dbKey: db.key);
            committed(id, status);
            committed(id % 4 + 1, 'done');
          case 'todo':
            if (f.chance(0.3)) {
              await todos.deleteById(id);
              localTodos.remove(id);
            } else {
              await todos.save(Todo(id: id, title: 't$step'));
              localTodos[id] = 't$step';
            }
          case 'syncNow':
            if (sync != null) {
              if (f.chance(0.5)) {
                background.add(sync.syncNow());
              } else {
                await sync.syncNow();
              }
            }
          case 'clock':
            db.clock.advance(Duration(seconds: f.pick(const [1, 5, 11, 61, 400])));
            await Future<void>.delayed(const Duration(milliseconds: 5));
          case 'pause':
            if (sync != null) {
              await sync.handleLifecycle(AppLifecycleState.paused);
              db.clock.advance(Duration(seconds: f.pick(const [1, 30, 400])));
              await sync.handleLifecycle(AppLifecycleState.resumed);
            }
          case 'restart':
            if (sync != null) {
              await sync.stop();
              sync = null;
            } else {
              sync = await FluentDb.autoSync(setup);
            }
          case 'mash':
            // The same button pressed 2–4 times: the same object (or a changed one) saved without waiting.
            final bool same = f.chance(0.6);
            final List<String> statuses = [for (int i = 0; i < f.intIn(2, 4); i++) same ? status : f.pick(const ['new', 'paid', 'done'])];
            log.add('   mash $id $statuses');
            mashes++;
            await Future.wait([for (final String s in statuses) orders.save(Order(id: id, status: s))]);
            for (final String s in statuses) {
              committed(id, s);
            }
          case 'storm':
            // syncNow pressed several times, while a trigger (the clock) fires too.
            if (sync != null) {
              final FluentAutoSync s = sync;
              final int n = f.intIn(2, 4);
              log.add('   storm x$n');
              storms++;
              background.addAll([for (int i = 0; i < n; i++) s.syncNow()]);
              db.clock.advance(Duration(seconds: f.pick(const [3, 11, 61])));
            }
          case 'writeDuringSync':
            // A sync starts, and writes happen while it runs.
            if (sync != null) background.add(sync.syncNow());
            for (int i = 0; i < f.intIn(1, 4); i++) {
              final int w = f.intIn(1, 12);
              final String s = f.pick(const ['new', 'paid', 'done']);
              await orders.save(Order(id: w, status: s));
              committed(w, s);
            }
          case 'net':
            up = !up;
          case 'retry':
            if (sync != null) await sync.retryFailed();
        }
      }
      await Future.wait(background);
      // Heal: the server accepts everything, the network is up; send until nothing waits.
      server.healed = true;
      up = true;
      sync ??= await FluentDb.autoSync(setup);
      for (int i = 0; i < 30; i++) {
        await sync.retryFailed();
        await sync.syncNow();
        final FluentSyncStats s = await sync.stats();
        if (s.pending == 0 && s.dead == 0 && s.routes.every((r) => r.sending == 0)) break;
      }
      final List<FluentOutboxEntry<Object?>> entries = (await sync.entries(limit: 100000)).where((e) => e.kind == FluentOutboxKind.event && e.status != FluentOutboxStatus.discarded).toList()..sort((a, b) => a.id.compareTo(b.id));
      final String context = 'seed $seed\n${log.join('\n')}';
      expect([for (final FluentOutboxEntry<Object?> e in entries) (route: e.route, row: e.rowKey as int, status: (e.model! as Order).status)], expected, reason: 'exactly the accepted changes became entries, in commit order\n$context');
      expect([for (final FluentOutboxEntry<Object?> e in entries) if (e.status != FluentOutboxStatus.sent) '${e.route} #${e.id} ${e.status.name} ${e.lastError}'], isEmpty, reason: 'every entry reached the server\n$context');
      expect(server.acceptedKeys, {for (final FluentOutboxEntry<Object?> e in entries) e.key}, reason: context);
      // Per row and route: the server took the entries in the order they were made; `after` held.
      final Map<String, int> idOfKey = {for (final FluentOutboxEntry<Object?> e in entries) e.key: e.id};
      final Map<String, int> lastIdOf = {};
      final Map<int, int> statusSentUpTo = {}; // row → highest status entry id accepted so far
      for (final ({String key, String route, int row, String status}) a in server.accepted) {
        final int eid = idOfKey[a.key]!;
        final String lane = '${a.route}:${a.row}';
        expect(eid, greaterThan(lastIdOf[lane] ?? -1), reason: 'entries of $lane out of order\n$context');
        lastIdOf[lane] = eid;
        if (a.route == 'status') statusSentUpTo[a.row] = max(statusSentUpTo[a.row] ?? -1, eid);
        if (a.route == 'complete') {
          final List<int> earlierStatus = [for (final FluentOutboxEntry<Object?> e in entries) if (e.route == 'status' && e.rowKey == a.row && e.id < eid) e.id];
          if (earlierStatus.isNotEmpty) expect(statusSentUpTo[a.row] ?? -1, greaterThanOrEqualTo(earlierStatus.reduce(max)), reason: 'complete of ${a.row} before its status\n$context');
        }
      }
      expect(await todos.pendingChanges(), 0, reason: context);
      expect(server.todos, localTodos, reason: 'the mirrored table equals the server\n$context');
      expect(await orders.count(), current.length, reason: context);
    } finally {
      await sync?.stop();
      await db.close();
    }
  }

  for (final int seed in fuzzSeeds(base: 700000)) {
    test('sync engine: random calls, lifecycle and server answers end with every accepted change delivered in order (seed $seed)', () => run(seed));
  }
  test('the generator really exercises the chaos (edits during a send, repeated saves, sync storms, broken answers)', () {
    if (fuzzSeed() != null || fuzzRuns() < 200) return;
    // ignore: avoid_print
    print('engine fuzz: edits during send $editsDuringSend, mashes $mashes, storms $storms, broken answers $brokenAnswers');
    expect(editsDuringSend, greaterThan(0));
    expect(mashes, greaterThan(0));
    expect(storms, greaterThan(0));
    expect(brokenAnswers, greaterThan(0));
    expect(collapsedEntries, greaterThan(0));
  });

}
