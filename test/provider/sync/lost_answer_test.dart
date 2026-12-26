// A push the server applied, but whose answer got lost, and another device that changes the row before the next push: the pull in
// between keeps the local change over the newer row, so the change is a decision of its own and needs a new idempotency key. With
// the old one the server took the next push for a repeat, and both sides stayed different for good.
@Timeout(Duration(seconds: 30))
library;

import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import 'sync_todo_models.dart';

/// The smallest server the contract allows: last write wins, a repeated key changes nothing, `accepted()` and nothing more.
class _Server {
  final Map<int, String> rows = {};
  final Set<int> deleted = {};
  final Set<String> applied = {};
  int repeats = 0;
  bool loseAnswer = false, startOver = false;

  Future<FluentPushResult<Todo>> push(FluentSyncBatch<Todo> b) async {
    void once(String key, void Function() apply) => applied.add(key) ? apply() : repeats++;
    for (final Todo t in b.changed) {
      once(b.idempotencyKey(t)!, () => write(t.id!, t.title));
    }
    for (int i = 0; i < b.deletedKeys.length; i++) {
      once(b.deletedIdempotencyKeys[i], () => remove(b.deletedKeys[i] as int));
    }
    if (loseAnswer) throw const SocketException('answer lost');
    return const FluentPushResult.accepted();
  }

  Future<FluentPullResult<Todo>> pull(FluentPullRequest q) async {
    if (startOver && q.since != null) return const FluentPullResult.startOver();
    return FluentPullResult(items: [for (final MapEntry<int, String> r in rows.entries) Todo(id: r.key, title: r.value)], deletedKeys: startOver ? const [] : [...deleted], serverTime: FluentClock.now());
  }

  void write(int id, String title) {
    rows[id] = title;
    deleted.remove(id);
  }

  void remove(int id) {
    rows.remove(id);
    deleted.add(id);
  }
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late TodoProvider todos;
  late _Server server;

  setUp(() async {
    db = FluentTestDb();
    todos = TodoProvider();
    server = _Server()
      ..write(1, 'a')
      ..write(2, 'b');
    await db.open([todos]);
    await todos.syncWithServer(strategy: FluentSyncStrategy.pull, onPull: server.pull);
  });
  tearDown(() => db.close());

  Future<Map<int, String>> rows() async => {for (final Todo t in await todos.findAll()) t.id!: t.title};
  Future<void> pushLost() async {
    server.loseAnswer = true;
    expect((await todos.syncWithServer(strategy: FluentSyncStrategy.push, onPush: server.push)).isSuccess, isFalse);
    server.loseAnswer = false;
  }

  Future<void> pull([FluentConflictPolicy<Todo> conflicts = const FluentConflictPolicy.keepLocal()]) async =>
      expect((await todos.syncWithServer(strategy: FluentSyncStrategy.pull, onPull: server.pull, conflicts: conflicts)).isSuccess, isTrue);
  Future<void> same(Map<int, String> expected) async {
    for (int i = 0; i < 2; i++) {
      expect((await todos.syncWithServer(onPush: server.push, onPull: server.pull)).isSuccess, isTrue);
    }
    expect(server.rows, expected);
    expect(await rows(), expected);
    expect(await todos.pendingSyncCount(), 0);
  }

  test('they wrote the row after our push: the kept change is sent over it', () async {
    await todos.updateById(1, {'title': 'mine'});
    await pushLost();
    server.write(1, 'theirs');
    await pull();
    await same({1: 'mine', 2: 'b'});
  });

  test('they deleted the row after our push: the kept change creates it again', () async {
    await todos.updateById(1, {'title': 'mine'});
    await pushLost();
    server.remove(1);
    await pull();
    await same({1: 'mine', 2: 'b'});
  });

  test('they wrote a row we deleted for good: the kept deletion is sent again', () async {
    await todos.deleteById(1);
    await pushLost();
    server.write(1, 'theirs');
    await pull();
    await same({2: 'b'});
  });

  test('they deleted it and the server forgot that: "start over" sends the unsent changes as new ones', () async {
    await todos.updateById(1, {'title': 'mine'});
    await todos.deleteById(2);
    await pushLost();
    server
      ..remove(1)
      ..write(2, 'theirs')
      ..startOver = true;
    await pull();
    server.startOver = false;
    await same({1: 'mine'});
  });

  test('our own change comes back: the key stays, so what they write after that pull is not overwritten', () async {
    await todos.updateById(1, {'title': 'mine'});
    await pushLost();
    await pull();
    server.write(1, 'theirs');
    await same({1: 'theirs', 2: 'b'});
    expect(server.repeats, 1);
  });

  test('keepServer and live data', () async {
    await todos.updateById(1, {'title': 'mine'});
    await todos.updateById(2, {'title': 'mine too'});
    await pushLost();
    server
      ..write(1, 'theirs')
      ..write(2, 'theirs too');
    await todos.applyLive(items: [Todo(id: 2, title: 'theirs too')]); // keeps the local change
    expect((await rows())[2], 'mine too');
    await todos.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (b) async {
      expect({for (final Todo t in b.changed) t.id: server.applied.contains(b.idempotencyKey(t))}, {1: true, 2: false});
      return const FluentPushResult.failed('later');
    });
    await pull(const FluentConflictPolicy.keepServer());
    await same({1: 'theirs', 2: 'theirs too'});
  });
}
