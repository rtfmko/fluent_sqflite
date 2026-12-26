// A day without a network, end to end: work before auto sync starts, edits offline, the app killed (at any write), started
// again without a network, lost answers, then the network is back. The server ends with exactly what the device has:
// every change applied once, in order, parents before children, and nothing of what was made and deleted offline.
@Timeout(Duration(minutes: 2))
library;

import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' show getDatabasesPath;

import '../../helpers/faults.dart';
import '../../helpers/guarantees.dart';
import 'offline_models.dart';
import 'sync_todo_models.dart';

/// Applies every key once, like a server with idempotency keys.
class _Server {
  final Map<String, String> applied = {}; // key → what
  final Map<int, String> baskets = {}, lines = {}, todos = {};
  final Map<int, String> todoKeys = {};
  final List<String> violations = [];

  void copyFrom(_Server o) {
    applied
      ..clear()
      ..addAll(o.applied);
    for (final (Map<int, String> to, Map<int, String> from) in [(baskets, o.baskets), (lines, o.lines), (todos, o.todos)]) {
      to
        ..clear()
        ..addAll(from);
    }
    violations.clear();
  }

  Future<FluentSendResult> basket(FluentOutboxEntry<Basket> e) => _apply(e, baskets, e.model!.name);

  Future<FluentSendResult> line(FluentOutboxEntry<Line> e) async {
    // The parent of line n is basket n ~/ 10.
    if (e.change == 'insert' && !baskets.containsKey((e.rowKey as int) ~/ 10) && !applied.containsKey(e.key)) violations.add('line ${e.rowKey} came before its basket');
    return _apply(e, lines, e.model!.title);
  }

  Future<FluentSendResult> _apply(FluentOutboxEntry<Object?> e, Map<int, String> table, String value) async {
    final int id = e.rowKey as int;
    final String what = '${e.table}:$id:${e.change}:$value';
    final String? before = applied[e.key];
    if (before != null) {
      if (before != what) violations.add('${e.key}: $before, then $what');
      return const FluentSendResult.sent();
    }
    if (applied.containsValue(what)) violations.add('$what came twice, with two keys');
    if (e.change == 'insert' && table.containsKey(id)) violations.add('$what: it exists');
    if (e.change != 'insert' && !table.containsKey(id)) violations.add('$what: unknown row');
    applied[e.key] = what;
    e.change == 'delete' ? table.remove(id) : table[id] = value;
    return const FluentSendResult.sent();
  }

  Future<FluentPushResult<Todo>> push(FluentSyncBatch<Todo> b) async {
    for (final Todo t in b.changed) {
      todos[t.id!] = t.title;
    }
    b.deletedKeys.forEach(todos.remove);
    return const FluentPushResult.accepted();
  }
}

void main() {
  setUpFluentTests();

  late FaultyDatabaseFactory faults;
  late Directory scratch;
  final _Server server = _Server();

  setUp(() async {
    faults = await FaultyDatabaseFactory.install();
    scratch = await Directory.systemTemp.createTemp('fluent_offline_');
  });
  tearDown(() async {
    faults.heal();
    await FluentTestDb.closeCurrent();
    faults.uninstall();
    try {
      await scratch.delete(recursive: true);
    } on FileSystemException {
      // Windows may still hold a file for a moment
    }
  });

  FluentSyncSetup setup() => FluentSyncSetup(
    groups: const [],
    stableFor: Duration.zero,
    routes: [
      FluentRoute.event<Line>('lines', when: (o, n) => o?.title != n?.title, window: hold, send: FluentSend.one(server.line)),
      FluentRoute.event<Basket>('baskets', when: (o, n) => o?.name != n?.name, window: hold, concurrency: 3, send: FluentSend.one(server.basket)),
      FluentRoute.state<Todo>(window: hold, onPush: server.push),
    ],
  );

  List<FluentProvider> providers() => [Baskets(), Lines(), TodoProvider()];

  /// The server and the device hold the same.
  Future<void> same(String where) async {
    expect(server.violations, isEmpty, reason: where);
    expect(server.baskets, {for (final Basket b in await FluentDb.find<Basket>()) b.id: b.name}, reason: where);
    expect(server.lines, {for (final Line l in await FluentDb.find<Line>()) l.id: l.title}, reason: where);
    expect(server.todos, {for (final Todo t in await FluentDb.find<Todo>()) t.id: t.title}, reason: where);
    await expectIntegrity(FluentDb.providerOf<Basket>().db, reason: where);
  }

  Future<void> edit(int n) async {
    await FluentDb.save<Basket>(Basket(id: n, name: 'basket $n', lines: [Line(id: n * 10 + 1, title: 'one'), Line(id: n * 10 + 2, title: 'two')]));
    await FluentDb.save<Basket>(Basket(id: n + 1, name: 'a mistake', lines: [Line(id: n * 10 + 11, title: 'gone')]));
    await FluentDb.deleteById<Basket>(n + 1);
    await FluentDb.updateById<Line>(n * 10 + 1, {'title': 'one, edited'});
    await FluentDb.deleteById<Line>(n * 10 + 2);
    await FluentDb.saveAll<Todo>([Todo(id: n, title: 'todo $n'), Todo(id: n + 1, title: 'a mistake')]);
    await FluentDb.deleteById<Todo>(n + 1);
  }

  test('no network, edits, a kill at any write, a restart, lost answers, the network again: everything arrives exactly once', () async {
    final FluentTestDb db = FluentTestDb(name: 'offline_day', persistent: true);
    // The first day: the app was online once.
    await db.open(providers());
    FluentAutoSync sync = await FluentDb.autoSync(setup);
    await FluentDb.save<Basket>(Basket(id: 1, name: 'known', lines: [Line(id: 11, title: 'known')]));
    await sync.syncNow();
    await sync.stop();
    await db.restart(providers());

    final List<_Server> servers = [];
    final List<Map<String, String>> states = await captureCrashStates(
      faults,
      scratch.path,
      () async {
        db.network.offline();
        await edit(2); // before auto sync
        sync = await FluentDb.autoSync(setup);
        await edit(4); // offline
        await sync.syncNow();
        await FluentDb.updateById<Basket>(1, {'name': 'known, renamed'});
        db.network.loseAnswers(calls: 2);
        await sync.syncNow();
        db.network.online();
        await sync.syncNow();
        await sync.stop();
      },
      at: (c) {
        final bool hit = c.isWrite || c.isCommit;
        if (hit) servers.add(_Server()..copyFrom(server));
        return hit;
      },
    );
    servers.add(_Server()..copyFrom(server));
    // The original run arrived.
    await same('without a kill');
    expect(server.baskets, {1: 'known, renamed', 2: 'basket 2', 4: 'basket 4'});
    expect(server.applied.values.where((w) => w.contains('mistake') || w.contains('gone')), isEmpty);
    await db.close();

    expect(states.length, greaterThan(40));
    final int step = Platform.environment['FLUENT_CRASH_ALL'] == '1' ? 1 : (states.length / 60).ceil();
    for (int k = 0; k < states.length; k += step) {
      server.copyFrom(servers[k]);
      final FluentTestDb copy = FluentTestDb(name: 'offline_copy_$k', persistent: true);
      final String target = '${await getDatabasesPath()}/${copy.name}.db';
      final String main = states[k].values.firstWhere((p) => p.contains('offline_day'));
      for (final String suffix in const ['', '-wal', '-journal']) {
        final File f = File('$main$suffix');
        if (f.existsSync()) await f.copy('$target$suffix');
      }
      // The app starts again, still offline, and the user goes on before auto sync runs.
      await copy.open(providers());
      copy.network.offline();
      await edit(6);
      sync = await FluentDb.autoSync(setup);
      await FluentDb.providerOf<Basket>().db.rawUpdate('UPDATE __fluent_outbox SET lease_until = 0 WHERE lease_until IS NOT NULL');
      await sync.syncNow();
      copy.network.loseAnswers(calls: 1);
      await sync.syncNow();
      copy.network.online();
      for (int i = 0; i < 4; i++) {
        await sync.syncNow();
      }
      final String where = 'killed at write #$k of ${states.length}';
      final FluentSyncStats s = await sync.stats();
      expect((s.pending, s.dead, s.waitingForParent), (0, 0, 0), reason: where);
      await same(where);
      await sync.stop();
      await copy.close();
    }
  });
}
