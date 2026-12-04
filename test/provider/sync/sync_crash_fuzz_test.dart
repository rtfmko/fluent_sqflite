// Sync engine 2: random parallel sync scenarios, the process killed at a random moment. Each seed makes its own
// changes (several per row), picks `concurrency` 1–8 and `maxConcurrency`, random server answers (sent, retry later,
// refused, network errors thrown mid-batch), and the app's syncNow or a worker with a random budget.
// `captureCrashStates` copies the files before every write / commit statement (each copy is a kill at that moment: while
// the 7th answer arrives, while the 2nd is stored, after 6 of 8 ended, while entries are leased); a random sample of
// copies is recovered by the app with a healthy server. Checked: intact file, the changes' entries all there (a change
// and its entry commit together), everything sent, a repeat carries the same idempotency key as the lost call, the
// server took the entries of each row in order.
@Timeout(Duration(minutes: 10))
library;

import 'dart:io';
import 'dart:math';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../helpers/faults.dart';
import '../../helpers/fuzz.dart';
import '../../helpers/guarantees.dart';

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

/// The server: what it took (by idempotency key, in order) and any key repeated for another change.
class Server {
  Server(int seed) : r = Random(seed * 31 + 7);

  final Random r;
  bool healed = false;
  List<String> accepted = []; // keys in the order the server took them
  Map<String, String> what = {}; // key → "route:row:status"
  List<String> violations = [];

  ({List<String> accepted, Map<String, String> what}) snapshot() => (accepted: [...accepted], what: {...what});

  void restore(({List<String> accepted, Map<String, String> what}) s) {
    accepted = [...s.accepted];
    what = {...s.what};
    violations = [];
    healed = true;
  }

  Future<FluentSendResult> send(FluentOutboxEntry<Order> e) async {
    await Future<void>.delayed(Duration(microseconds: r.nextInt(2000)));
    final int x = healed ? 0 : r.nextInt(100);
    if (x >= 90) throw const SocketException('fake network down');
    if (x >= 85) return const FluentSendResult.rejected('refused');
    if (x >= 70) return const FluentSendResult.retryLater(after: Duration.zero);
    final String w = '${e.route}:${e.model!.id}:${e.model!.status}';
    final String? before = what[e.key];
    if (before != null && before != w) violations.add('key ${e.key} for $before and $w');
    if (before == null) accepted.add(e.key);
    what[e.key] = w;
    return const FluentSendResult.sent();
  }

  Future<List<FluentSendResult>> sendAll(List<FluentOutboxEntry<Order>> b) async => [for (final FluentOutboxEntry<Order> e in b) await send(e)];
}

late Server server;
String dbName = '';
int concurrency = 1;
int maxConcurrency = 4;
int batch = 1;

FluentSyncSetup setup() => FluentSyncSetup(
  groups: [FluentGroup(dbKey: FluentDbKey(dbName), providerList: [OrderProvider()])],
  maxConcurrency: maxConcurrency,
  routes: [
    FluentRoute.event<Order>('status', when: (old, now) => now != null && old?.status != now.status, send: FluentSend.one(server.send), window: FluentWindow.immediate, concurrency: concurrency, maxAttempts: 1000),
    FluentRoute.event<Order>('complete', when: (old, now) => now?.status == 'done' && old?.status != 'done', send: FluentSend.batch(server.sendAll, max: batch), after: const ['status'], window: FluentWindow.immediate, concurrency: concurrency, maxAttempts: 1000),
  ],
);

void main() {
  setUpFluentTests();

  late FaultyDatabaseFactory faults;
  late Directory scratch;
  int copies = 0;

  setUp(() async {
    faults = await FaultyDatabaseFactory.install();
    scratch = await Directory.systemTemp.createTemp('fluent_sync_crash_fuzz_');
  });

  tearDown(() async {
    faults.heal();
    await FluentDb.close();
    faults.uninstall();
    try {
      await scratch.delete(recursive: true);
    } on FileSystemException {
      // Windows may still hold a file for a moment
    }
  });

  Future<void> run(int seed) async {
    final FluentFuzz f = FluentFuzz(seed);
    server = Server(seed);
    concurrency = f.pick(const [1, 2, 4, 6, 8]);
    maxConcurrency = f.pick(const [1, 4, 8, 16]);
    batch = f.intIn(1, 4);
    dbName = 'crash_fuzz_$seed';
    final bool worker = f.chance(0.4);
    final int? budgetMs = worker && f.chance(0.5) ? f.pick(const [1, 10, 50]) : null;
    final String label = 'seed $seed: concurrency $concurrency, max $maxConcurrency, batch $batch, ${worker ? 'worker${budgetMs == null ? '' : ' budget ${budgetMs}ms'}' : 'app'}';

    // The changes (before the sync: every copy has all their entries).
    final List<String> expected = [];
    final Map<int, String> current = {};
    final FluentAutoSync app = await FluentDb.autoSync(() {
      final FluentSyncSetup s = setup();
      return FluentSyncSetup(groups: s.groups, routes: [
        for (final FluentRoute r in s.routes) r is FluentEventRoute<Order> ? FluentRoute.event<Order>(r.name, when: r.when, send: r.send, after: r.after, window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 100000), concurrency: r.concurrency) : r,
      ]);
    });
    final FluentProvider<Order> orders = FluentDb.providerOf<Order>();
    for (int i = 0; i < f.intIn(6, 24); i++) {
      final int id = f.intIn(1, 10);
      final String status = f.pick(const ['new', 'paid', 'done']);
      await orders.save(Order(id: id, status: status));
      if (current[id] != status) expected.add('status:$id:$status');
      if (status == 'done' && current[id] != 'done') expected.add('complete:$id:done');
      current[id] = status;
    }
    await app.stop();
    await FluentDb.close();

    // The sync, killed anywhere: copies before every write / commit statement, with the server as it was then.
    final List<({List<String> accepted, Map<String, String> what})> servers = [];
    final List<Map<String, String>> states = await captureCrashStates(faults, scratch.path, () async {
      if (worker) {
        await FluentDb.runSync(setup, budget: budgetMs == null ? null : Duration(milliseconds: budgetMs));
      } else {
        final FluentAutoSync s = await FluentDb.autoSync(setup);
        for (int i = 0; i < 3; i++) {
          await s.syncNow();
        }
        await s.stop();
        await FluentDb.close();
      }
    }, at: (c) {
      final bool hit = c.isWrite || c.isCommit;
      if (hit) servers.add(server.snapshot());
      return hit;
    });
    servers.add(server.snapshot());
    expect(servers.length, states.length);

    // A random sample of the kill points (and the last state).
    final List<int> picks = {...[for (int i = 0; i < 6 && states.isNotEmpty; i++) f.intIn(0, states.length - 1)], states.length - 1}.toList()..sort();
    for (final int k in picks) {
      server.restore(servers[k]);
      final String main = states[k].values.firstWhere((p) => p.contains(dbName));
      final String name = 'crash_fuzz_copy_${copies++}';
      final String target = '${await getDatabasesPath()}/$name.db';
      for (final String suffix in const ['', '-wal', '-journal']) {
        final File file = File('$main$suffix');
        if (file.existsSync()) await file.copy('$target$suffix');
      }
      final String original = dbName;
      dbName = name;
      final String where = '$label, kill #$k of ${states.length}';
      final FluentAutoSync sync = await FluentDb.autoSync(setup).timeout(const Duration(seconds: 20));
      try {
        final FluentProvider<Order> o = FluentDb.providerOf<Order>(dbKey: FluentDbKey(name));
        // Time passed since the kill: the killed executor's claim and leases ran out.
        await o.db.rawUpdate("UPDATE __fluent_sync_owner SET alive_until = 0 WHERE kind = 'worker'");
        await o.db.rawUpdate('UPDATE __fluent_outbox SET lease_until = 0 WHERE lease_until IS NOT NULL');
        for (int i = 0; i < 6; i++) {
          await sync.retryFailed();
          await sync.syncNow();
        }
        await expectIntegrity(o.db, reason: where);
        final List<FluentOutboxEntry<Object?>> entries = (await sync.entries(limit: 10000)).where((e) => e.kind == FluentOutboxKind.event).toList()..sort((a, b) => a.id.compareTo(b.id));
        expect([for (final FluentOutboxEntry<Object?> e in entries) '${e.route}:${e.rowKey}:${(e.model! as Order).status}'], expected, reason: '$where: every change has its entry');
        expect([for (final FluentOutboxEntry<Object?> e in entries) if (e.status != FluentOutboxStatus.sent) '$e'], isEmpty, reason: where);
        expect(server.violations, isEmpty, reason: '$where: a repeat with another key');
        final Map<String, int> idOf = {for (final FluentOutboxEntry<Object?> e in entries) e.key: e.id};
        expect(server.what.keys.toSet(), idOf.keys.toSet(), reason: '$where: the server has every entry');
        final Map<String, int> lastOf = {};
        for (final String key in server.accepted) {
          final String lane = server.what[key]!.split(':').take(2).join(':');
          expect(idOf[key]!, greaterThan(lastOf[lane] ?? -1), reason: '$where: $lane out of order');
          lastOf[lane] = idOf[key]!;
        }
      } finally {
        await sync.stop();
        await FluentDb.close();
        dbName = original;
      }
    }
  }

  for (final int seed in fuzzSeeds(base: 720000, share: 5)) {
    test('sync engine: a random parallel sync killed at a random moment loses nothing (seed $seed)', () => run(seed));
  }
}
