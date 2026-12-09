// Stress: the sync engine under chaos at size.
//
// 1. 10 000 entries (scaled up to x5) sent in parallel (random concurrency) against a server with 5 % failures, the
//    process killed at a few random write / commit statements (also in the middle of storing a group of answers);
//    every kill is recovered by the app with a healthy server: nothing lost, nothing sent with another key, rows in
//    order.
// 2. A background worker (a real isolate) syncs thousands of entries; meanwhile the app starts, asks for the claim,
//    writes 1 000 more changes at once and presses "sync now" several times. The server (in this isolate) checks
//    that two executors never send at once; everything arrives, each row in order.
//
// FLUENT_STRESS=5 bash tool/mirror_test.sh stress test/stress/sync_chaos_stress_test.dart
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../helpers/faults.dart';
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

bool statusWhen(Order? old, Order? now) => now != null && old?.status != now.status;

/// The server: keys it took in order, per key what it was, and executors sending at the same time.
class Server {
  Server(int seed, {this.failPercent = 5}) : r = Random(seed);

  final int failPercent;

  final Random r;
  bool healed = false;
  List<String> accepted = [];
  Map<String, String> what = {};
  final Map<String, int> inFlight = {};
  final List<String> violations = [];

  ({List<String> accepted, Map<String, String> what}) snapshot() => (accepted: [...accepted], what: {...what});

  void restore(({List<String> accepted, Map<String, String> what}) s) {
    accepted = [...s.accepted];
    what = {...s.what};
    healed = true;
  }

  Future<FluentSendResult> send(String by, String key, int row, String status) async {
    final List<String> others = [for (final MapEntry<String, int> e in inFlight.entries) if (e.key != by && e.value > 0) e.key];
    if (others.isNotEmpty) violations.add('$by sent while $others were sending');
    inFlight[by] = (inFlight[by] ?? 0) + 1;
    try {
      await Future<void>.delayed(Duration(microseconds: r.nextInt(1500)));
      if (!healed && r.nextInt(100) < failPercent) throw const SocketException('fake network down');
      final String w = 'status:$row:$status';
      final String? before = what[key];
      if (before != null && before != w) violations.add('key $key for $before and $w');
      if (before == null) accepted.add(key);
      what[key] = w;
      return const FluentSendResult.sent();
    } finally {
      inFlight[by] = inFlight[by]! - 1;
    }
  }
}

late Server server;
String dbName = '';
int concurrency = 4;

FluentSyncSetup appSetup() => FluentSyncSetup(
  groups: [FluentGroup(dbKey: FluentDbKey(dbName), providerList: [OrderProvider()])],
  maxConcurrency: 16,
  routes: [
    FluentRoute.event<Order>('status', when: statusWhen, send: FluentSend.one((e) => server.send('app', e.key, e.model!.id!, e.model!.status)), concurrency: concurrency, maxAttempts: 100000,
        window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 1 << 30)),
  ],
);

// --- the worker isolate ---------------------------------------------------------------------------------------------

class WorkerArgs {
  WorkerArgs(this.dir, this.db, this.server, this.done, this.now, this.concurrency);

  final String dir;
  final String db;
  final SendPort server;
  final SendPort done;
  final int now;
  final int concurrency;
}

late WorkerArgs _w;
bool _announced = false;

FluentSyncSetup workerSetup() => FluentSyncSetup(
  groups: [FluentGroup(dbKey: FluentDbKey(_w.db), providerList: [OrderProvider()])],
  maxConcurrency: 16,
  routes: [
    FluentRoute.event<Order>('status', when: statusWhen, concurrency: _w.concurrency, maxAttempts: 100000, send: FluentSend.one((e) async {
      if (!_announced) {
        _announced = true;
        _w.done.send(['sending']);
      }
      final ReceivePort reply = ReceivePort();
      _w.server.send(['send', e.key, e.model!.id, e.model!.status, reply.sendPort]);
      final Object? ok = await reply.first;
      reply.close();
      if (ok != true) throw const SocketException('fake network down');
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
  final Stopwatch running = Stopwatch()..start();
  FluentClock.testNow = () => DateTime.fromMillisecondsSinceEpoch(a.now + running.elapsedMilliseconds);
  final FluentSyncRunReport r = await FluentDb.runSync(workerSetup);
  a.done.send(['done', r.sent, r.errors, r.skipped?.name]);
}

void main() {
  setUpFluentTests();

  test('10 000 entries sent in parallel, the process killed at random points: every kill recovers', timeout: Timeout(stressLimit(secondsPerScale: 300)), () async {
    final StressReport report = StressReport('sync chaos, big queue killed', scale: stressScale().clamp(1, 5));
    final FaultyDatabaseFactory faults = await FaultyDatabaseFactory.install();
    final Directory scratch = await Directory.systemTemp.createTemp('fluent_sync_chaos_');
    final Random rnd = Random(stressScale() * 13 + 1);
    server = Server(stressScale(), failPercent: 1);
    concurrency = const [2, 4, 6, 8][rnd.nextInt(4)];
    dbName = 'chaos_big';
    final int orders = 3400 * stressScale().clamp(1, 5);
    final List<String> expected = [];
    try {
      await report.step('${orders * 3} changes written (concurrency $concurrency)', () async {
        final FluentAutoSync app = await FluentDb.autoSync(appSetup);
        final FluentProvider<Order> op = FluentDb.providerOf<Order>();
        for (final String status in const ['new', 'paid', 'done']) {
          final List<Order> all = [for (int i = 1; i <= orders; i++) Order(id: i, status: status)];
          for (int k = 0; k < all.length; k += 1000) {
            await op.saveAll(all.sublist(k, min(k + 1000, all.length)));
          }
          for (int i = 1; i <= orders; i++) {
            expected.add('status:$i:$status');
          }
        }
        await app.stop();
        await FluentDb.close();
      });
      // Kill points: a few random write / commit statements of the sync.
      // Spread over the whole sync (about one statement per stored group of answers).
      final Set<int> targets = {for (int i = 0; i < 5; i++) rnd.nextInt(1500 * stressScale().clamp(1, 5))};
      int seen = 0;
      final List<({List<String> accepted, Map<String, String> what})> servers = [];
      final List<Map<String, String>> states = await report.step('the sync, copied at ${targets.length} random kill points', () {
        return captureCrashStates(faults, scratch.path, () async {
          final FluentAutoSync s = await FluentDb.autoSync(appSetup);
          for (int i = 0; i < 200; i++) {
            await s.syncNow();
            if ((await s.stats()).pending == 0) break;
          }
          await s.stop();
          await FluentDb.close();
        }, at: (c) {
          final bool hit = (c.isWrite || c.isCommit) && targets.contains(seen++);
          if (hit) servers.add(server.snapshot());
          return hit;
        });
      }, detail: (st) => '${st.length} copies, ${server.accepted.length} taken before the end');
      servers.add(server.snapshot());
      for (int k = 0; k < states.length; k++) {
        await report.step('recover kill #$k', () async {
          server.restore(servers[k]);
          final String main = states[k].values.firstWhere((p) => p.contains('chaos_big'));
          final String name = 'chaos_big_copy_$k';
          final String target = '${await getDatabasesPath()}/$name.db';
          for (final String suffix in const ['', '-wal', '-journal']) {
            final File file = File('$main$suffix');
            if (file.existsSync()) await file.copy('$target$suffix');
          }
          dbName = name;
          final FluentAutoSync s = await FluentDb.autoSync(appSetup);
          try {
            final FluentProvider<Order> o = FluentDb.providerOf<Order>();
            await o.db.rawUpdate('UPDATE __fluent_outbox SET lease_until = 0 WHERE lease_until IS NOT NULL'); // time passed
            for (int i = 0; i < 4; i++) {
              await s.retryFailed();
              await s.syncNow();
            }
            await expectIntegrity(o.db, reason: 'kill #$k');
            final List<FluentOutboxEntry<Object?>> entries = (await s.entries(limit: 1 << 30)).toList()..sort((a, b) => a.id.compareTo(b.id));
            expect([for (final FluentOutboxEntry<Object?> e in entries) '${e.route}:${e.rowKey}:${(e.model! as Order).status}'], expected, reason: 'kill #$k');
            expect(entries.where((e) => e.status != FluentOutboxStatus.sent), isEmpty, reason: 'kill #$k');
            expect(server.violations, isEmpty, reason: 'kill #$k');
            final Map<String, int> idOf = {for (final FluentOutboxEntry<Object?> e in entries) e.key: e.id};
            expect(server.what.keys.toSet(), idOf.keys.toSet(), reason: 'kill #$k');
            final Map<String, int> last = {};
            for (final String key in server.accepted) {
              final String lane = server.what[key]!.split(':').take(2).join(':');
              expect(idOf[key]!, greaterThan(last[lane] ?? -1), reason: 'kill #$k: $lane out of order');
              last[lane] = idOf[key]!;
            }
          } finally {
            await s.stop();
            await FluentDb.close();
            dbName = 'chaos_big';
          }
        });
      }
    } finally {
      faults.heal();
      await FluentDb.close();
      faults.uninstall();
      report.save();
      try {
        await scratch.delete(recursive: true);
      } on FileSystemException {
        // Windows may still hold a file for a moment
      }
    }
  });

  test('a worker syncs thousands while the app starts, writes 1 000 more and presses sync now: never two senders', timeout: Timeout(stressLimit(secondsPerScale: 300)), () async {
    final StressReport report = StressReport('sync chaos, worker and app at once', scale: stressScale().clamp(1, 10));
    server = Server(stressScale() + 100, failPercent: 0); // the chaos here is the app taking over (network failures: scenario 1)
    concurrency = 8;
    dbName = 'chaos_both';
    if (stressOnDevice) {
      // The worker isolate opens the file through FFI SQLite; two SQLite libraries in one process do not see each
      // other's locks (the file would be damaged), so on a device the app side uses FFI too.
      final String dir = await getDatabasesPath();
      final DatabaseFactory platform = databaseFactory;
      sqfliteFfiInit();
      databaseFactoryOrNull = databaseFactoryFfi;
      await databaseFactory.setDatabasesPath(dir);
      addTearDown(() => databaseFactoryOrNull = platform);
    }
    final int orders = 1700 * stressScale().clamp(1, 10);
    final int more = 1000;
    final List<String> expected = [];
    final Map<int, String> current = {};
    final FluentTestDb clock = FluentTestDb(name: dbName, persistent: true);
    clock.clock.set(DateTime.utc(2026, 11, 21, 12));
    final ReceivePort serverPort = ReceivePort();
    serverPort.listen((Object? m) {
      final List<Object?> msg = m! as List<Object?>;
      server.send('worker', msg[1]! as String, msg[2]! as int, msg[3]! as String).then((_) => (msg[4]! as SendPort).send(true), onError: (Object _) => (msg[4]! as SendPort).send(false));
    });
    FluentAutoSync? app;
    try {
      await report.step('${orders * 3} changes for the worker', () async {
        final FluentAutoSync s = await FluentDb.autoSync(appSetup);
        final FluentProvider<Order> op = FluentDb.providerOf<Order>();
        for (final String status in const ['new', 'paid', 'done']) {
          final List<Order> all = [for (int i = 1; i <= orders; i++) Order(id: i, status: status)];
          for (int k = 0; k < all.length; k += 1000) {
            await op.saveAll(all.sublist(k, min(k + 1000, all.length)));
          }
          for (int i = 1; i <= orders; i++) {
            expected.add('status:$i:$status');
            current[i] = status;
          }
        }
        await s.stop(); // the app goes away: its claim is given back
        await FluentDb.close();
      });
      final ReceivePort done = ReceivePort();
      final Completer<List<Object?>> sending = Completer<List<Object?>>();
      final Completer<List<Object?>> finished = Completer<List<Object?>>();
      done.listen((Object? m) {
        final List<Object?> msg = m! as List<Object?>;
        if (msg.first == 'sending' && !sending.isCompleted) sending.complete(msg);
        if (msg.first == 'done' && !finished.isCompleted) finished.complete(msg);
      });
      await Isolate.spawn(workerMain, WorkerArgs(await getDatabasesPath(), dbName, serverPort.sendPort, done.sendPort, FluentClock.millis, concurrency));
      await sending.future.timeout(const Duration(seconds: 60));
      await Future<void>.delayed(Duration(milliseconds: Random(stressScale()).nextInt(400))); // the worker sends for a while
      await report.step('the app starts while the worker sends, writes $more changes at once, presses sync now', () async {
        app = await FluentDb.autoSync(appSetup);
        final FluentProvider<Order> op = FluentDb.providerOf<Order>();
        final List<Future<Object?>> storm = [for (int i = 0; i < 3; i++) app!.syncNow()];
        await op.saveAll([for (int i = 1; i <= more; i++) Order(id: i, status: 'later')]);
        for (int i = 1; i <= more; i++) {
          expected.add('status:$i:later');
          current[i] = 'later';
        }
        storm.addAll([for (int i = 0; i < 3; i++) app!.syncNow()]);
        await Future.wait(storm);
      });
      final List<Object?> w = await report.step('the worker ends (it handed over)', () => finished.future.timeout(const Duration(minutes: 5)), detail: (m) => 'worker sent ${m[1]}, errors ${m[2]}');
      expect([for (final Object? e in w[2]! as List<Object?>) if (!'$e'.contains('fake network down')) e], isEmpty, reason: 'worker errors other than the network');
      server.healed = true;
      await report.step('the app sends the rest', () async {
        for (int i = 0; i < 20; i++) {
          await app!.retryFailed();
          await app!.syncNow();
          if ((await app!.stats()).pending == 0) break;
        }
      });
      final List<FluentOutboxEntry<Object?>> entries = (await app!.entries(limit: 1 << 30)).toList()..sort((a, b) => a.id.compareTo(b.id));
      expect(server.violations, isEmpty, reason: 'two executors sent at once');
      expect([for (final FluentOutboxEntry<Object?> e in entries) '${e.route}:${e.rowKey}:${(e.model! as Order).status}'], expected);
      expect(entries.where((e) => e.status != FluentOutboxStatus.sent), isEmpty);
      final Map<String, int> idOf = {for (final FluentOutboxEntry<Object?> e in entries) e.key: e.id};
      expect(server.what.keys.toSet(), idOf.keys.toSet());
      final Map<String, int> last = {};
      for (final String key in server.accepted) {
        final String lane = server.what[key]!.split(':').take(2).join(':');
        expect(idOf[key]!, greaterThan(last[lane] ?? -1), reason: '$lane out of order');
        last[lane] = idOf[key]!;
      }
      await expectIntegrity(FluentDb.providerOf<Order>().db);
      report.note('worker sent ${w[1]} before handing over; ${server.accepted.length} entries taken by the server');
      done.close();
    } finally {
      await app?.stop();
      await FluentDb.close();
      serverPort.close();
      clock.clock.reset();
      report.save();
    }
  });
}
