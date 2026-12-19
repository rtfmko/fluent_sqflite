// Sync engine 2 (phase 6): a background worker (`FluentDb.runSync`) in a real second isolate on the same file. It does
// nothing while the app holds the claim; what it sent is not sent again by the app and is reported to it; it deletes
// nothing (the app applies the server's deletions); a worker killed during a call leaves its entry to the app, with
// the same idempotency key; two isolates starting at once on a new schema migrate it once.
@Timeout(Duration(seconds: 90))
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../helpers/platform.dart' show desktopOnly;
import '../../helpers/query_counter.dart';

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

/// The next app version's order: one more column (the worker must not add it).
class OrderV2 extends Order {
  OrderV2({super.id, required super.status, this.note = ''});

  final String note;

  @override
  Map<String, dynamic> buildJson() => {...super.buildJson(), 'note': note};
}

class OrderV2Provider extends FluentProvider<Order> {
  @override
  String get tableName => 'orders';

  @override
  Order get modelSample => OrderV2(status: '');

  @override
  Order fromJson(Map<String, dynamic> json) => OrderV2(id: json['id'] as int?, status: json['status'] as String, note: json['note'] as String? ?? '');
}

class TodoProvider extends FluentProvider<Todo> with FluentSyncable<Todo> {
  @override
  String get tableName => 'todos';

  @override
  Todo get modelSample => Todo(title: '');

  @override
  Todo fromJson(Map<String, dynamic> json) => Todo(id: json['id'] as int?, title: json['title'] as String);
}

/// The worker side: what the server answers, what it saw.
class WorkerArgs {
  WorkerArgs(this.dir, this.db, this.reply, {this.hang = false, this.deleteOnServer = const [], this.now, this.newerModels = false});

  final String dir;
  final String db;
  final SendPort reply;
  final bool hang;
  final List<int> deleteOnServer;
  final int? now;
  final bool newerModels;
}

late WorkerArgs _args;
final List<String> _workerSent = [];

FluentSyncSetup workerSetup() => FluentSyncSetup(
  groups: [FluentGroup(dbKey: FluentDbKey(_args.db), providerList: [if (_args.newerModels) OrderV2Provider() else OrderProvider(), TodoProvider()], resetOnSchemaError: true)],
  routes: [
    FluentRoute.state<Todo>(
      onPush: (b) async => const FluentPushResult.accepted(),
      onPull: (q) async => FluentPullResult(deletedKeys: [for (final int id in _args.deleteOnServer) id]),
    ),
    FluentRoute.event<Order>(
      'status',
      when: (old, now) => now != null && old?.status != now.status,
      send: FluentSend.one((e) async {
        if (_args.hang) {
          _args.reply.send(['taken', e.key]);
          await Completer<void>().future; // killed here
        }
        _workerSent.add(e.key);
        return const FluentSendResult.sent();
      }),
    ),
  ],
);

Future<void> _openFfi(String dir) async {
  sqfliteFfiInit();
  databaseFactoryOrNull = databaseFactoryFfi;
  await databaseFactory.setDatabasesPath(dir);
  FluentDb.setupLogging(enabled: false);
}

Future<void> workerMain(WorkerArgs a) async {
  _args = a;
  await _openFfi(a.dir);
  if (a.now != null) FluentClock.testNow = () => DateTime.fromMillisecondsSinceEpoch(a.now!);
  final FluentSyncRunReport r = await FluentDb.runSync(workerSetup);
  a.reply.send(['done', r.skipped?.name, r.sent, r.errors, _workerSent]);
}

Future<void> initMain(WorkerArgs a) async {
  await _openFfi(a.dir);
  try {
    await FluentDb.init([FluentGroup(dbKey: FluentDbKey(a.db), providerList: [OrderProvider(), TodoProvider()])]);
    await FluentDb.close();
    a.reply.send(['ok']);
  } catch (e) {
    a.reply.send(['error', '$e']);
  }
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late OrderProvider orders;
  late TodoProvider todos;
  late String dir;
  final List<String> appSent = [];
  FluentAutoSync? sync;
  final DateTime t0 = DateTime.utc(2026, 11, 21, 12);

  FluentSyncSetup appSetup() => FluentSyncSetup(
    groups: const [],
    routes: [
      FluentRoute.state<Todo>(onPush: (b) async => const FluentPushResult.accepted(), onPull: (q) async => const FluentPullResult(), window: FluentWindow.immediate),
      FluentRoute.event<Order>('status', when: (old, now) => now != null && old?.status != now.status, send: FluentSend.one((e) async {
        appSent.add(e.key);
        return const FluentSendResult.sent();
      }), window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 1000)),
    ],
  );

  setUp(() async {
    appSent.clear();
    db = FluentTestDb(persistent: true);
    db.clock.set(t0);
    orders = OrderProvider();
    todos = TodoProvider();
    await db.open([orders, todos]);
    dir = await databaseFactory.getDatabasesPath();
  });

  tearDown(() async {
    await sync?.stop();
    sync = null;
    await db.close();
  });

  Future<List<Object?>> worker({bool hang = false, List<int> deleteOnServer = const [], bool newerModels = false, void Function(List<Object?> msg, Isolate iso)? onMessage}) async {
    final ReceivePort port = ReceivePort();
    final Completer<List<Object?>> done = Completer<List<Object?>>();
    final Isolate iso = await Isolate.spawn(workerMain, WorkerArgs(dir, db.name, port.sendPort, hang: hang, deleteOnServer: deleteOnServer, now: FluentClock.millis, newerModels: newerModels));
    port.listen((Object? m) {
      final List<Object?> msg = m! as List<Object?>;
      if (msg.first == 'done') {
        if (!done.isCompleted) done.complete(msg);
      } else {
        onMessage?.call(msg, iso);
        if (msg.first == 'taken' && !done.isCompleted) done.complete(msg);
      }
    });
    try {
      return await done.future.timeout(const Duration(seconds: 30));
    } finally {
      port.close();
    }
  }

  Future<List<String>> schemaOf() async => [
    for (final Map<String, Object?> r in await orders.db.rawQuery("SELECT name, sql FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' ORDER BY name")) '${r['name']}: ${r['sql']}',
  ];

  test('a worker never migrates: newer models than the file are skipped (schemaOutdated), nothing changes, the file is never recreated', () async {
    sync = await FluentDb.autoSync(appSetup);
    await orders.save(Order(id: 1, status: 'a'));
    await sync!.stop();
    sync = null;
    final List<String> before = await schemaOf();
    final int rows = await orders.count();
    final List<Object?> r = await worker(newerModels: true);
    expect(r[1], 'schemaOutdated');
    expect(r[2], 0);
    expect(await schemaOf(), before, reason: 'no column, table or index was changed (resetOnSchemaError is never used by a worker)');
    expect(await orders.count(), rows);
  });

  test('a worker runs only the sync: no DDL, no telemetry, no clean-up, no optimize, one connection', () async {
    sync = await FluentDb.autoSync(appSetup);
    await orders.save(Order(id: 1, status: 'a'));
    await todos.save(Todo(id: 1, title: 't'));
    await sync!.stop();
    sync = null;
    await db.close(keepFile: true);
    final QueryCounter counter = await QueryCounter.install();
    try {
      _args = WorkerArgs(dir, db.name, ReceivePort().sendPort);
      final FluentSyncRunReport r = await FluentDb.runSync(workerSetup);
      expect(r.sent, greaterThan(0), reason: '$r');
      final List<String> all = [...counter.statements, ...counter.batchStatements];
      expect([for (final String s in all) if (RegExp(r'(CREATE|ALTER|DROP)', caseSensitive: false).hasMatch(s) && !s.contains('TEMP')) s], isEmpty, reason: 'no DDL');
      // One read of the schema snapshot is the whole check (a worker never writes rows of an older schema).
      expect([for (final String s in all) if (s.contains('__fluent_schema')) s], hasLength(1), reason: 'one read: does the schema match the models?');
      expect([for (final String s in all) if (s.contains('__fluent_stats') || s.contains('__fluent_schema_history') || s.toLowerCase().contains('optimize')) s], isEmpty, reason: 'no telemetry, schema sync or optimize');
      expect([for (final String s in all) if (RegExp(r'DELETE FROM "?(orders|todos)"?', caseSensitive: false).hasMatch(s)) s], isEmpty, reason: 'no clean-up of user tables');
      expect(counter.opened.toSet(), hasLength(1), reason: 'no read pool: ${counter.opened}');
    } finally {
      counter.uninstall();
      db = FluentTestDb(name: db.name, persistent: true);
      await db.open([orders, todos]);
    }
  });

  test('the app starts in full (telemetry, optimize on close), unlike a worker', () async {
    await db.close(keepFile: true);
    final QueryCounter counter = await QueryCounter.install();
    try {
      final FluentAutoSync app = await FluentDb.autoSync(() => FluentSyncSetup(groups: [FluentGroup(dbKey: FluentDbKey(db.name), providerList: [OrderProvider(), TodoProvider()])], routes: appSetup().routes));
      await app.syncNow();
      await app.stop();
      await FluentDb.close();
      final List<String> all = [...counter.statements, ...counter.batchStatements];
      expect(all.where((s) => s.contains('__fluent_stats')), isNotEmpty, reason: 'the cost model is loaded');
      expect(all.where((s) => s.toLowerCase().contains('optimize')), isNotEmpty, reason: 'PRAGMA optimize on close');
      expect(all.where((s) => s.contains('CREATE TABLE IF NOT EXISTS __fluent_sync_owner')), isNotEmpty, reason: 'the app creates the sync tables');
    } finally {
      counter.uninstall();
      db = FluentTestDb(name: db.name, persistent: true);
      await db.open([orders, todos]);
    }
  });

  test('the app applies the deletions a worker kept only under its claim (a worker that still pulls cannot bring a row back)', () async {
    await todos.saveAll([Todo(id: 1, title: 'a'), Todo(id: 2, title: 'b')]);
    sync = await FluentDb.autoSync(appSetup);
    await sync!.syncNow();
    await sync!.stop();
    sync = null;
    // A worker holds the claim (it is pulling) and kept the server's deletion of 2 for the app.
    await todos.db.rawUpdate("UPDATE __fluent_sync_owner SET owner = 'worker-x', kind = 'worker', alive_until = ? WHERE id = 1", [FluentClock.millis + 300000]);
    await todos.db.rawInsert("INSERT INTO __fluent_deferred_deletes (tbl, key) VALUES ('todos', '2')");
    sync = await FluentDb.autoSync(appSetup);
    await sync!.syncNow();
    expect(await todos.findById(2), isNotNull, reason: 'not while the worker holds the claim');
    await todos.db.rawUpdate('UPDATE __fluent_sync_owner SET alive_until = 0 WHERE id = 1'); // the worker is done
    await sync!.syncNow();
    expect(await todos.findById(2), isNull);
    expect((await todos.db.rawQuery('SELECT COUNT(*) AS n FROM __fluent_deferred_deletes')).single['n'], 0);
  });

  test('a worker yields while the app signals it waits for the write lock; then it sends', () async {
    sync = await FluentDb.autoSync(appSetup);
    await orders.save(Order(id: 1, status: 'a'));
    await sync!.stop();
    sync = null;
    final File signal = File(fluentAppWaitingSignal(orders.db.path))..writeAsStringSync('now');
    List<Object?> r = await worker();
    expect(r[2], 0, reason: 'the app comes first');
    signal.deleteSync();
    r = await worker();
    expect(r[2], 1);
  });

  test('a worker on a file the app never ran auto sync on creates nothing', () async {
    final List<String> before = await schemaOf();
    final List<Object?> r = await worker();
    expect(r[1], 'schemaOutdated');
    expect(await schemaOf(), before);
  });

  test('a worker does nothing while the app holds the claim', () async {
    sync = await FluentDb.autoSync(appSetup);
    await orders.save(Order(id: 1, status: 'a'));
    final List<Object?> r = await worker();
    expect(r[1], 'appActive');
    expect(r[2], 0);
    expect(appSent, isEmpty);
  });

  test('what the worker sent is not sent again by the app, and the app sees its report once', () async {
    sync = await FluentDb.autoSync(appSetup);
    await orders.save(Order(id: 1, status: 'a'));
    await orders.save(Order(id: 2, status: 'a'));
    await sync!.stop(); // the app goes away (its claim is given back)
    sync = null;
    final List<Object?> r = await worker();
    expect(r[1], isNull, reason: '${r[3]}');
    final List<Object?> workerKeys = r[4]! as List<Object?>;
    expect(workerKeys, hasLength(2));
    sync = await FluentDb.autoSync(appSetup);
    await sync!.syncNow();
    expect(appSent, isEmpty, reason: 'nothing is sent twice');
    final List<FluentSyncRunReport> runs = await sync!.backgroundRuns();
    expect(runs.single.runner, FluentSyncRunner.worker);
    expect(runs.single.sent, 2);
    expect(sync!.current.backgroundRuns, hasLength(1));
    // The next app start: the report was seen, it is gone.
    await sync!.stop();
    sync = await FluentDb.autoSync(appSetup);
    expect(await sync!.backgroundRuns(), isEmpty);
  });

  test('a worker deletes nothing: the server\'s deletions are applied by the app', () async {
    await todos.saveAll([Todo(id: 1, title: 'a'), Todo(id: 2, title: 'b')]);
    sync = await FluentDb.autoSync(appSetup);
    await sync!.syncNow(); // pushed: the server knows them
    await sync!.stop();
    sync = null;
    final List<Object?> r = await worker(deleteOnServer: [1]);
    expect(r[3], isEmpty);
    expect(await todos.count(), 2, reason: 'the worker kept every row');
    sync = await FluentDb.autoSync(appSetup);
    await sync!.syncNow(); // the first run (right after the start) applies them, under the claim
    expect(await todos.findById(1), isNull, reason: 'the app applied the deletion');
    expect(await todos.findById(2), isNotNull);
  });

  test('a worker killed during a call: after its claim runs out the app sends the entry with the same key', () async {
    sync = await FluentDb.autoSync(appSetup);
    await orders.save(Order(id: 1, status: 'a'));
    await sync!.stop();
    sync = null;
    String? key;
    final List<Object?> msg = await worker(
      hang: true,
      onMessage: (m, iso) {
        if (m.first == 'taken') {
          key = m[1]! as String;
          iso.kill(priority: Isolate.immediate);
        }
      },
    );
    expect(msg.first, 'taken');
    expect(key, isNotNull);
    sync = await FluentDb.autoSync(appSetup);
    await sync!.syncNow();
    expect(appSent, isEmpty, reason: 'the worker\'s lease still holds the entry');
    db.clock.advance(const Duration(minutes: 6));
    await sync!.syncNow();
    expect(appSent, [key], reason: 'at least once, with the same idempotency key');
  });

  test('two isolates starting at once on a new schema migrate it once (several rounds: the race is timing)', skip: desktopOnly('the isolates open the file with sqflite FFI, a second SQLite build next to the platform one: `database is locked` at the open, timing dependent (KNOWN_BUGS.md)'), () async {
    await db.close();
    for (int round = 0; round < 4; round++) {
      final String name = 'race_${round}_${DateTime.now().microsecondsSinceEpoch}';
      final List<ReceivePort> ports = [ReceivePort(), ReceivePort()];
      await Future.wait([for (final ReceivePort p in ports) Isolate.spawn(initMain, WorkerArgs(dir, name, p.sendPort))]);
      final List<List<Object?>> answers = await Future.wait([for (final ReceivePort p in ports) p.first.then((m) => m! as List<Object?>)]).timeout(const Duration(seconds: 30));
      // Before: "database is locked" from PRAGMA journal_mode = WAL in the second one.
      expect([for (final List<Object?> a in answers) a.first], ['ok', 'ok'], reason: 'round $round: $answers');
      final FluentTestDb other = FluentTestDb(name: name, persistent: true);
      await other.open([OrderProvider(), TodoProvider()]);
      final List<Map<String, Object?>> created = await FluentDb.providerOf<Order>(dbKey: other.key).db.rawQuery("SELECT COUNT(*) AS n FROM __fluent_schema_history WHERE table_name = 'orders' AND success = 1");
      expect(created.single['n'], 1, reason: 'round $round');
      await other.close();
    }
    await db.open([orders, todos]);
  });
}
