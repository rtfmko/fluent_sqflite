// Sync engine 2: the app or a worker killed at any moment of a sync — during a local write, while an entry is taken,
// after the server answered but before the answer was stored, while a pull is applied, while a worker keeps a server
// deletion for the app. `captureCrashStates` copies the files before every write / commit statement: each copy is
// what a killed process leaves. Every copy is opened by the app again and synced with a healthy server. Checked: the
// file is intact, its entries are a prefix of the changes made (a change and its entry commit together), everything
// reaches the server, a repeated call carries the same idempotency key as the lost one, the mirror equals the server.
@Timeout(Duration(minutes: 5))
library;

import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../helpers/faults.dart';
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

/// The server, shared by the original run and every recovered copy: what it took, and any repeat with another key.
class Server {
  final Map<String, String> events = {}; // key → "route:row:status"
  final Map<String, String> pushKeys = {}; // "id:title" → idempotency key of that change
  final Map<int, String> todos = {};
  final Set<int> deleted = {};
  final List<String> violations = [];
  bool deleteOnPull = false;

  /// The server at this moment (taken with every crash copy: a copy is recovered against the server as it was then).
  ({Map<String, String> events, Map<String, String> pushKeys, Map<int, String> todos, Set<int> deleted, bool deleteOnPull}) snapshot() =>
      (events: {...events}, pushKeys: {...pushKeys}, todos: {...todos}, deleted: {...deleted}, deleteOnPull: deleteOnPull);

  void restore(({Map<String, String> events, Map<String, String> pushKeys, Map<int, String> todos, Set<int> deleted, bool deleteOnPull}) s) {
    reset();
    events.addAll(s.events);
    pushKeys.addAll(s.pushKeys);
    todos.addAll(s.todos);
    deleted.addAll(s.deleted);
    deleteOnPull = s.deleteOnPull;
  }

  void reset() {
    events.clear();
    pushKeys.clear();
    todos.clear();
    deleted.clear();
    violations.clear();
    deleteOnPull = false;
  }

  Future<FluentSendResult> send(FluentOutboxEntry<Order> e) async {
    final String what = '${e.route}:${e.model!.id}:${e.model!.status}';
    final String? before = events[e.key];
    if (before != null && before != what) violations.add('key ${e.key} sent for $before and $what');
    events[e.key] = what;
    return const FluentSendResult.sent();
  }

  Future<List<FluentSendResult>> sendAll(List<FluentOutboxEntry<Order>> b) async => [for (final FluentOutboxEntry<Order> e in b) await send(e)];

  Future<FluentPushResult<Todo>> push(FluentSyncBatch<Todo> b) async {
    for (final Todo t in b.changed) {
      final String change = '${t.id}:${t.title}';
      final String key = b.idempotencyKey(t)!;
      final String? before = pushKeys[change];
      if (before != null && before != key) violations.add('the push of $change was repeated with another key');
      pushKeys[change] = key;
      todos[t.id!] = t.title;
    }
    for (final Object k in b.deletedKeys) {
      todos.remove(k);
    }
    return const FluentPushResult.accepted();
  }

  Future<FluentPullResult<Todo>> pull(FluentPullRequest q) async {
    // Like a real server: its rows and every deletion it knows (a pull that did not commit is asked again).
    if (deleteOnPull && todos.containsKey(2)) {
      todos.remove(2);
      deleted.add(2);
    }
    todos[9] ??= 'from server';
    return FluentPullResult(items: [for (final MapEntry<int, String> e in todos.entries) Todo(id: e.key, title: e.value)], deletedKeys: [...deleted]);
  }
}

typedef ServerState = ({Map<String, String> events, Map<String, String> pushKeys, Map<int, String> todos, Set<int> deleted, bool deleteOnPull});

final Server server = Server();
int concurrency = 1;

/// [captureCrashStates] with the server state taken with every copy.
Future<(List<Map<String, String>>, List<ServerState>)> capture(FaultyDatabaseFactory faults, String dir, Future<void> Function() body) async {
  final List<ServerState> servers = [];
  final List<Map<String, String>> states = await captureCrashStates(faults, dir, body, at: (c) {
    final bool hit = c.isWrite || c.isCommit;
    if (hit) servers.add(server.snapshot());
    return hit;
  });
  servers.add(server.snapshot()); // the copy after the last commit
  return (states, servers);
}
String dbName = '';

FluentSyncSetup setup() => FluentSyncSetup(
  groups: [FluentGroup(dbKey: FluentDbKey(dbName), providerList: [OrderProvider(), TodoProvider()])],
  routes: [
    FluentRoute.state<Todo>(onPush: server.push, onPull: server.pull, window: FluentWindow.immediate),
    FluentRoute.event<Order>('status', when: (old, now) => now != null && old?.status != now.status, send: FluentSend.one(server.send), window: FluentWindow.immediate, concurrency: concurrency),
    FluentRoute.event<Order>('complete', when: (old, now) => now?.status == 'done' && old?.status != 'done', send: FluentSend.batch(server.sendAll), after: const ['status'], window: FluentWindow.immediate, concurrency: concurrency),
  ],
);

void main() {
  setUpFluentTests();

  late FaultyDatabaseFactory faults;
  late Directory scratch;
  int copies = 0;

  setUp(() async {
    faults = await FaultyDatabaseFactory.install();
    scratch = await Directory.systemTemp.createTemp('fluent_sync_crash_');
    server.reset();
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

  /// Opens every crash copy as the app again, syncs it with the healed server and checks it.
  Future<void> verify(List<Map<String, String>> states, List<ServerState> servers, String original, List<String> expected, String label) async {
    expect(servers.length, states.length);
    expect(states.length, greaterThan(5), reason: 'the scenario sends writes');
    // Every copy when there are few; else an even sample (the verification is the slow part).
    // FLUENT_CRASH_ALL=1 checks every copy.
    final int step = Platform.environment['FLUENT_CRASH_ALL'] == '1' || states.length <= 120 ? 1 : (states.length / 120).ceil();
    for (int k = 0; k < states.length; k += step) {
      server.restore(servers[k]);
      final String main = states[k].values.firstWhere((p) => p.contains(original));
      final String name = 'sync_crash_${copies++}';
      final String target = '${await getDatabasesPath()}/$name.db';
      for (final String suffix in const ['', '-wal', '-journal']) {
        final File f = File('$main$suffix');
        if (f.existsSync()) await f.copy('$target$suffix');
      }
      dbName = name;
      final String where = '$label, crash #$k of ${states.length}';
      final FluentAutoSync sync = await FluentDb.autoSync(setup).timeout(const Duration(seconds: 20));
      try {
        // Time passed since the crash: the killed executor's claim and leases ran out.
        final FluentProvider<Order> o = FluentDb.providerOf<Order>(dbKey: FluentDbKey(name));
        await o.db.rawUpdate("UPDATE __fluent_sync_owner SET alive_until = 0 WHERE kind = 'worker'");
        await o.db.rawUpdate('UPDATE __fluent_outbox SET lease_until = 0 WHERE lease_until IS NOT NULL');
        final List<FluentSyncRunReport> runs = [];
        for (int i = 0; i < 5; i++) {
          runs.add(await sync.syncNow());
        }
        final FluentProvider<Order> orders = FluentDb.providerOf<Order>(dbKey: FluentDbKey(name));
        final FluentProvider<Todo> todos = FluentDb.providerOf<Todo>(dbKey: FluentDbKey(name));
        await expectIntegrity(orders.db, reason: where);
        final List<FluentOutboxEntry<Object?>> entries = (await sync.entries(limit: 10000)).where((e) => e.kind == FluentOutboxKind.event).toList()..sort((a, b) => a.id.compareTo(b.id));
        final List<String> seen = [for (final FluentOutboxEntry<Object?> e in entries) '${e.route}:${e.rowKey}:${(e.model! as Order).status}'];
        expect(seen, expected.take(seen.length).toList(), reason: '$where: the entries are a prefix of the changes (a change and its entry commit together)');
        final List<Map<String, Object?>> owner = await orders.db.rawQuery('SELECT * FROM __fluent_sync_owner');
        expect([for (final FluentOutboxEntry<Object?> e in entries) if (e.status != FluentOutboxStatus.sent) '$e'], isEmpty, reason: '$where runs: $runs claim: $owner now: ${FluentClock.millis}');
        for (final FluentOutboxEntry<Object?> e in entries) {
          expect(server.events[e.key], '${e.route}:${e.rowKey}:${(e.model! as Order).status}', reason: '$where: ${e.key} reached the server');
        }
        expect(server.violations, isEmpty, reason: where);
        expect(await (todos as FluentSyncable<Todo>).pendingChanges(), 0, reason: where);
        final Map<int, String> local = {for (final Todo t in await todos.findAll()) t.id!: t.title};
        for (final int gone in server.deleted) {
          expect(local.containsKey(gone), isFalse, reason: '$where: the server deletion of $gone was applied');
        }
        expect(local, server.todos, reason: '$where: the mirror equals the server');
        expect((await orders.db.rawQuery('SELECT COUNT(*) AS n FROM __fluent_deferred_deletes')).single['n'], 0, reason: where);
      } finally {
        await sync.stop();
        await FluentDb.close();
      }
    }
  }

  test('the app killed at any point of writes and syncs', () async {
    dbName = 'sync_crash_app';
    final (List<Map<String, String>> states, List<ServerState> servers) = await capture(faults, scratch.path, () async {
      final FluentAutoSync sync = await FluentDb.autoSync(setup);
      final FluentProvider<Order> orders = FluentDb.providerOf<Order>();
      final FluentProvider<Todo> todos = FluentDb.providerOf<Todo>();
      await orders.saveAll([Order(id: 1, status: 'new'), Order(id: 2, status: 'paid')]);
      await todos.saveAll([Todo(id: 1, title: 'a'), Todo(id: 2, title: 'b'), Todo(id: 3, title: 'c')]);
      await sync.syncNow();
      server.deleteOnPull = true;
      await orders.save(Order(id: 3, status: 'new'));
      await orders.updateById(1, {'status': 'done'});
      await todos.save(Todo(id: 1, title: 'a2'));
      await todos.deleteById(3);
      await sync.syncNow();
      await sync.stop();
      await FluentDb.close();
    });
    final List<String> expected = ['status:1:new', 'status:2:paid', 'status:3:new', 'status:1:done', 'complete:1:done'];
    await verify(states, servers, 'sync_crash_app', expected, 'app');
  });

  test('the app killed at any point of parallel sends (concurrency 4)', () async {
    dbName = 'sync_crash_par';
    concurrency = 4;
    addTearDown(() => concurrency = 1);
    final (List<Map<String, String>> states, List<ServerState> servers) = await capture(faults, scratch.path, () async {
      final FluentAutoSync sync = await FluentDb.autoSync(setup);
      final FluentProvider<Order> orders = FluentDb.providerOf<Order>();
      final FluentProvider<Todo> todos = FluentDb.providerOf<Todo>();
      await orders.saveAll([Order(id: 1, status: 'new'), Order(id: 2, status: 'paid')]);
      await todos.saveAll([Todo(id: 1, title: 'a'), Todo(id: 2, title: 'b'), Todo(id: 3, title: 'c')]);
      await sync.syncNow();
      server.deleteOnPull = true;
      await orders.save(Order(id: 3, status: 'new'));
      await orders.updateById(1, {'status': 'done'});
      await todos.save(Todo(id: 1, title: 'a2'));
      await todos.deleteById(3);
      await sync.syncNow();
      await sync.stop();
      await FluentDb.close();
    });
    final List<String> expected = ['status:1:new', 'status:2:paid', 'status:3:new', 'status:1:done', 'complete:1:done'];
    await verify(states, servers, 'sync_crash_par', expected, 'parallel');
  });

  test('a worker killed at any point of its run (the app recovers it)', () async {
    dbName = 'sync_crash_worker';
    // The app writes and goes away; nothing of it is sent yet.
    final FluentAutoSync app = await FluentDb.autoSync(() => FluentSyncSetup(groups: setup().groups, routes: [
      FluentRoute.state<Todo>(onPush: server.push, onPull: server.pull, window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 1000)),
      FluentRoute.event<Order>('status', when: (old, now) => now != null && old?.status != now.status, send: FluentSend.one(server.send), window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 1000)),
      FluentRoute.event<Order>('complete', when: (old, now) => now?.status == 'done' && old?.status != 'done', send: FluentSend.batch(server.sendAll), after: const ['status'], window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 1000)),
    ]));
    final FluentProvider<Order> orders = FluentDb.providerOf<Order>();
    final FluentProvider<Todo> todos = FluentDb.providerOf<Todo>();
    await orders.saveAll([Order(id: 1, status: 'new'), Order(id: 2, status: 'done')]);
    await todos.saveAll([Todo(id: 1, title: 'a'), Todo(id: 2, title: 'b')]);
    server.todos[2] = 'b'; // the server knows row 2 of todos and deletes it at the worker's pull
    server.deleteOnPull = true;
    await app.stop();
    await FluentDb.close();
    final (List<Map<String, String>> states, List<ServerState> servers) = await capture(faults, scratch.path, () async {
      final FluentSyncRunReport r = await FluentDb.runSync(setup);
      expect(r.errors, isEmpty, reason: '$r');
      expect(r.skipped, isNull, reason: '$r');
    });
    final List<String> expected = ['status:1:new', 'status:2:done', 'complete:2:done'];
    await verify(states, servers, 'sync_crash_worker', expected, 'worker');
  });
}
