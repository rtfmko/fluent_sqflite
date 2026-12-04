// Stress: the sync engine on a big queue (G1, G7, G12, G14 of the sync). scaled(500) orders with several changes
// each become event entries of two routes sent in parallel (concurrency 8, maxConcurrency 16, batches of 50 for the
// second), and scaled(2000) rows of a mirrored table are pushed, against a server with latency and 5 % failures. Then
// a worker with a small budget runs until the rest is sent; stats(), entries() and the retention purge run on the big
// outbox. Checked: everything reaches the server once accepted, the changes of each row in order, `after` holds, the
// mirror equals the server; times per entry are in the report.
//
// No cap: x1000 is 2 million entries and 2 million rows, x2000 twice that (the time limit of tool/mirror_test.sh grows
// with FLUENT_STRESS). The checks count and use bit sets, so the memory in the report is the library's.
// FLUENT_STRESS=50 bash tool/mirror_test.sh stress test/stress/sync_stress_test.dart
library;

import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/guarantees.dart';
import 'stress.dart';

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
  Order fromCacheJson(Map<String, dynamic> json) => Order(id: json['id'] as int?, status: json['status'] as String);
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
  Todo fromCacheJson(Map<String, dynamic> json) => Todo(id: json['id'] as int?, title: json['title'] as String);
}

final Random _r = Random(7);
bool healed = false;
int inFlight = 0, maxInFlight = 0;

// The fake server keeps only bit sets and one byte per order: at x2000 (4 million entries) lists or maps of strings
// would be what the stress measures, not the library.
const List<String> statuses = ['new', 'paid', 'done'];
final BitSet acceptedIds = BitSet();
int acceptedCount = 0;
Int8List statusAt = Int8List(0); // per order: the index of the last status taken, -1 none
final BitSet completed = BitSet();
final BitSet serverTodos = BitSet();
int serverTodoCount = 0;
final List<String> problems = [];

void problem(String text) {
  if (problems.length < 20) problems.add(text);
}

/// A growable bit set of non-negative ints.
class BitSet {
  Uint8List _b = Uint8List(1 << 16);

  /// Adds [i]; false when it was there.
  bool add(int i) {
    if (i >> 3 >= _b.length) _b = Uint8List(max(_b.length * 2, (i >> 3) + 1))..setAll(0, _b);
    final int m = 1 << (i & 7);
    if (_b[i >> 3] & m != 0) return false;
    _b[i >> 3] |= m;
    return true;
  }
}

/// What the server checks of every entry it takes (once per entry, delivery is at least once): the statuses of an
/// order arrive in the order they were made, `complete` only after a status of its order (`after`).
void take(FluentOutboxEntry<Order> e) {
  acceptedCount++;
  final Order o = e.model!;
  final int id = o.id!;
  if (e.route == 'status') {
    final int at = statuses.indexOf(o.status);
    if (at <= statusAt[id]) problem('status of order $id: ${o.status} after ${statuses[statusAt[id]]}');
    statusAt[id] = at;
  } else {
    if (o.status != 'done') problem('complete of order $id with status ${o.status}');
    if (statusAt[id] < 0) problem('complete of order $id before its status');
    if (!completed.add(id)) problem('complete of order $id taken twice');
  }
}

Future<FluentSendResult> send(FluentOutboxEntry<Order> e) async {
  inFlight++;
  maxInFlight = max(maxInFlight, inFlight);
  try {
    // Calls overlap and end out of order, without a timer: a Windows timer waits about 15 ms whatever it is given, and
    // the stress would measure the timer instead of the library.
    for (int i = _r.nextInt(4); i > 0; i--) {
      await Future<void>.delayed(Duration.zero);
    }
    if (!healed && _r.nextInt(100) < 5) throw const SocketException('fake network down');
    if (acceptedIds.add(e.id)) take(e);
    return const FluentSendResult.sent();
  } finally {
    inFlight--;
  }
}

FluentSyncSetup setup(String db) => FluentSyncSetup(
  groups: [FluentGroup(dbKey: FluentDbKey(db), providerList: [OrderProvider(), TodoProvider()])],
  maxConcurrency: 16,
  routes: [
    FluentRoute.state<Todo>(onPush: (b) async {
      if (!healed && _r.nextInt(100) < 5) throw const SocketException('fake network down');
      for (final Todo t in b.changed) {
        if (t.title != 't${t.id}') problem('todo ${t.id} pushed as ${t.title}');
        if (serverTodos.add(t.id!)) serverTodoCount++;
      }
      return const FluentPushResult.accepted();
    }, window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 1 << 30)),
    FluentRoute.event<Order>('status', when: (old, now) => now != null && old?.status != now.status, send: FluentSend.one(send), concurrency: 8, maxAttempts: 1000,
        window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 1 << 30)),
    FluentRoute.event<Order>('complete', when: (old, now) => now?.status == 'done' && old?.status != 'done', after: const ['status'], concurrency: 8, maxAttempts: 1000,
        send: FluentSend.batch((b) async => [for (final FluentOutboxEntry<Order> e in b) await send(e)], max: 50),
        window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 1 << 30)),
  ],
);

/// The event entries of the outbox: (all, not sent), counted by SQL (the whole list would not fit at x2000).
Future<(int, int)> eventCounts() async {
  final List<Map<String, Object?>> r = await FluentDb.providerOf<Order>().db.rawQuery(
    "SELECT COUNT(*) AS n, COALESCE(SUM(status <> 'sent'), 0) AS open FROM __fluent_outbox WHERE kind = 'event'",
  );
  return (r.single['n']! as int, r.single['open']! as int);
}

void main() {
  setUpFluentTests();

  test('a big queue sent in parallel by the app and a worker reaches the server in order', timeout: Timeout(stressLimit(secondsPerScale: 120)), () async {
    final StressReport report = StressReport('sync engine, big queue');
    const String db = 'stress_sync';
    final int orders = scaled(500);
    final int todos = scaled(2000);
    final int expected = orders * 4; // three statuses and one complete per order
    statusAt = Int8List(orders + 1)..fillRange(0, orders + 1, -1);
    FluentAutoSync sync = await FluentDb.autoSync(() => setup(db));
    final FluentProvider<Order> op = FluentDb.providerOf<Order>();
    final FluentProvider<Todo> tp = FluentDb.providerOf<Todo>();
    try {
      await report.step('${orders * 3} changes of $orders orders (entries written with them)', () async {
        for (final String status in statuses) {
          for (int k = 1; k <= orders; k += 500) {
            await op.saveAll([for (int i = k; i < min(k + 500, orders + 1); i++) Order(id: i, status: status)]);
          }
        }
      }, detail: (_) => '$expected entries');
      await report.step('$todos rows of the mirrored table', () async {
        for (int k = 1; k <= todos; k += 1000) {
          await tp.saveAll([for (int i = k; i < min(k + 1000, todos + 1); i++) Todo(id: i, title: 't$i')]);
        }
      });
      final FluentSyncStats big = await report.step('stats() on the full outbox', () => sync.stats(), detail: (s) => 'pending ${s.pending}');
      expect(big.pending, expected + todos);
      await report.step('app: half the queue in parallel (5 % failures)', () async {
        for (int i = 0; i < 3; i++) {
          await sync.syncNow(routes: ['status']);
        }
      }, detail: (_) => 'sent $acceptedCount, max in flight $maxInFlight');
      await sync.stop();
      await FluentDb.close();
      int runs = 0;
      await report.step('worker: runs with a 2 s budget (at most 200)', () async {
        for (; runs < 200; runs++) {
          final FluentSyncRunReport r = await FluentDb.runSync(() => setup(db), budget: const Duration(seconds: 2));
          if (r.sent == 0 && r.failed == 0) break;
        }
      }, detail: (_) => '$runs runs, sent $acceptedCount');
      healed = true;
      sync = await FluentDb.autoSync(() => setup(db));
      await report.step('app: what is left (server healed)', () async {
        for (int i = 0; i < 5; i++) {
          await sync.retryFailed();
          await sync.syncNow();
        }
      }, detail: (_) => 'sent $acceptedCount');
      await report.step('entries() on the full outbox (the newest 200, as a screen asks)', () => sync.entries(), detail: (e) => '${e.length} entries');
      expect(problems, isEmpty);
      expect(acceptedCount, expected, reason: 'every entry taken by the server once');
      expect(await eventCounts(), (expected, 0), reason: 'every event entry is in the outbox and sent');
      expect(await (FluentDb.providerOf<Todo>() as FluentSyncable<Todo>).pendingChanges(), 0);
      expect(serverTodoCount, todos);
      await expectIntegrity(FluentDb.providerOf<Order>().db);
      report.note('max calls in flight: $maxInFlight (cap 16); $acceptedCount entries taken by the server');
      final FluentTestDb clock = FluentTestDb(name: db, persistent: true);
      clock.clock.advance(const Duration(days: 8));
      await report.step('retention purge of the sent entries (8 days later)', () async {
        await sync.stop();
        sync = await FluentDb.autoSync(() => setup(db));
        return (await eventCounts()).$1;
      }, detail: (n) => '$n entries left');
      clock.clock.reset();
    } finally {
      await sync.stop();
      await FluentDb.close();
      report.save();
    }
  });
}
