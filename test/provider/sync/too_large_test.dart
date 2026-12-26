// A server that finds a push too large (HTTP 413): the library sends it in smaller parts by itself, in the same order and with
// the same idempotency keys; a single row that is still too large is refused like any other, and the rest goes on.
@Timeout(Duration(seconds: 30))
library;

import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import 'offline_models.dart';
import 'sync_todo_models.dart';

/// Not a constant: exceptions of the library keep their stack.
FluentSyncException _tooLarge() => FluentSyncException('payload too large', statusCode: 413);

/// Takes at most [most] characters of titles per call (a deletion counts 1).
class _Server {
  _Server(this.most, {this.throws = false});

  int most;

  /// Whether 413 is thrown by the callback instead of returned.
  final bool throws;
  final Map<int, String> rows = {};
  final Set<String> applied = {};
  final List<String> keysTried = [];

  /// The changes of each call it took, and their order.
  final List<int> sizes = [];
  final List<Object> order = [];
  int tooLarge = 0;

  Future<FluentPushResult<Todo>> push(FluentSyncBatch<Todo> b) async {
    keysTried.addAll([for (final Todo t in b.changed) b.idempotencyKey(t)!, ...b.deletedIdempotencyKeys]);
    if (b.changed.fold(0, (n, t) => n + t.title.length) + b.deletedKeys.length > most) {
      tooLarge++;
      return throws ? throw _tooLarge() : FluentPushResult.failed(_tooLarge());
    }
    sizes.add(b.length);
    for (final Todo t in b.changed) {
      expect(applied.add(b.idempotencyKey(t)!), isTrue, reason: 'sent twice');
      rows[t.id!] = t.title;
      order.add(t.id!);
    }
    for (final Object id in b.deletedKeys) {
      rows.remove(id);
      order.add('-$id');
    }
    return const FluentPushResult.accepted();
  }
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late TodoProvider todos;
  late Leaves leaves;

  setUp(() async {
    db = FluentTestDb();
    todos = TodoProvider();
    leaves = Leaves();
    await db.open([todos, leaves]);
  });
  tearDown(() => db.close());

  Future<FluentSyncResult<Todo>> push(_Server s, {int? batchSize = 500, Future<FluentPushResult<Todo>> Function(FluentSyncBatch<Todo>)? onPush, FluentCancelToken? cancel}) =>
      todos.syncWithServer(strategy: FluentSyncStrategy.push, onPush: onPush ?? s.push, batchSize: batchSize, cancel: cancel);
  Future<void> fill(int n) => todos.saveAll([for (int i = 1; i <= n; i++) Todo(id: i, title: 'x')]);

  for (final bool throws in const [false, true]) {
    for (final int? batchSize in const [null, 500, 40]) {
      test('everything arrives once and in order (413 ${throws ? 'thrown' : 'returned'}, batchSize $batchSize)', () async {
        final _Server s = _Server(10, throws: throws);
        await fill(100);
        final FluentSyncResult<Todo> r = await push(s, batchSize: batchSize);
        expect((r.isSuccess, r.pushed, r.rejected), (true, 100, 0), reason: '${r.error}');
        expect(s.order, [for (int i = 1; i <= 100; i++) i]);
        expect(await todos.pendingSyncCount(), 0);
      });
    }
  }

  test('later batches of the sync start with the size that fitted', () async {
    final _Server s = _Server(10);
    await fill(200);
    await push(s, batchSize: 40);
    expect(s.tooLarge, 3, reason: 'only the first batch (40, 20, 20) was too large');
    expect(s.sizes, everyElement(10));
  });

  test('one row that is too large is refused with its reason, the rest goes; edited it goes again', () async {
    final _Server s = _Server(50);
    await fill(20);
    await todos.save(Todo(id: 7, title: 'y' * 51));
    final FluentSyncResult<Todo> r = await push(s);
    expect((r.isSuccess, r.pushed, r.rejected), (true, 19, 1));
    expect(s.rows.keys.toSet(), {for (int i = 1; i <= 20; i++) if (i != 7) i});
    final FluentRejectedChange<Todo> refused = (await todos.rejectedChanges()).single;
    expect((refused.model.id, refused.isNew), (7, true));
    expect(refused.reason, contains('too large'));
    await push(s);
    expect(s.tooLarge, lessThan(12), reason: 'not tried again');
    await todos.updateById(7, {'title': 'short'});
    expect((await push(s)).pushed, 1);
    expect(s.rows[7], 'short');
  });

  test('a refused new row the server never had: deleting it tells nobody', () async {
    final _Server s = _Server(5);
    await todos.save(Todo(id: 1, title: 'too long'));
    expect((await push(s)).rejected, 1);
    await todos.deleteById(1);
    expect((await todos.pendingSyncBatch()).isEmpty, isTrue);
  });

  test('edits and deletions together; the keys are the same in every try', () async {
    final _Server s = _Server(1000);
    await fill(12);
    await push(s);
    s
      ..most = 3
      ..order.clear()
      ..keysTried.clear();
    await todos.updateWhere(const FluentFilter('id <= 6'), {'title': 'z'});
    await todos.deleteWhere(const FluentFilter('id > 6'));
    final FluentSyncBatch<Todo> before = await todos.pendingSyncBatch();
    final FluentSyncResult<Todo> r = await push(s);
    expect((r.isSuccess, r.pushed), (true, 12));
    expect(s.order, [1, 2, 3, 4, 5, 6, '-10', '-11', '-12', '-7', '-8', '-9'], reason: 'deletions of one moment go by the text of their key');
    expect(s.keysTried.toSet(), {...before.rowKeys.values, ...before.deletedIdempotencyKeys});
    expect(await todos.pendingSyncCount(), 0);
  });

  test('a deletion alone that is too large fails the sync and waits, nothing is lost', () async {
    final _Server s = _Server(10);
    await fill(1);
    await push(s);
    await todos.deleteById(1);
    s.most = 0;
    final FluentSyncResult<Todo> r = await push(s);
    expect(r.isSuccess, isFalse);
    expect(await todos.pendingSyncCount(), 1);
    s.most = 10;
    expect((await push(s)).isSuccess, isTrue);
    expect(s.rows, isEmpty);
  });

  test('the connection breaks in the middle: what was taken stays taken, the rest goes next time', () async {
    final _Server s = _Server(10);
    await fill(40);
    int calls = 0;
    final FluentSyncResult<Todo> r = await push(s, onPush: (b) async => ++calls == 4 ? throw const SocketException('gone') : s.push(b));
    expect((r.isSuccess, r.pushed), (false, 10));
    expect(await todos.pendingSyncCount(), 30);
    expect((await push(s)).pushed, 30);
    expect(s.order, [for (int i = 1; i <= 40; i++) i]);
  });

  test('a cancel between the parts', () async {
    final _Server s = _Server(10);
    await fill(40);
    final FluentCancelToken token = FluentCancelToken();
    final FluentSyncResult<Todo> r = await push(s, cancel: token, onPush: (b) async {
      final FluentPushResult<Todo> a = await s.push(b);
      if (!a.isAccepted) token.cancel();
      return a;
    });
    expect((r.isCancelled, r.pushed), (true, 0));
    expect(await todos.pendingSyncCount(), 40);
  });

  test('a row edited while a part before it went is sent once, with the new value, by the next sync', () async {
    final _Server s = _Server(10);
    await fill(20);
    bool edited = false;
    await push(s, onPush: (b) async {
      final FluentPushResult<Todo> a = await s.push(b);
      if (a.isAccepted && !edited) {
        edited = true;
        await todos.updateById(20, {'title': 'new'});
      }
      return a;
    });
    expect(await todos.pendingSyncCount(), 1);
    await push(s);
    expect(s.rows[20], 'new');
  });

  test('rows below a refused new row of the same table wait with it', () async {
    final Leaf big = Leaf(id: 1, name: 'b' * 30);
    await leaves.saveAll([big, Leaf(id: 2, name: 'x', parent: big), Leaf(id: 3, name: 'x'), Leaf(id: 4, name: 'x', parent: big)]);
    final List<int> took = [];
    final FluentSyncResult<Leaf> r = await leaves.syncWithServer(
      strategy: FluentSyncStrategy.push,
      onPush: (b) async {
        if (b.changed.fold(0, (n, l) => n + l.name.length) > 20) return FluentPushResult.failed(_tooLarge());
        took.addAll([for (final Leaf l in b.changed) l.id!]);
        return const FluentPushResult.accepted();
      },
    );
    expect((r.isSuccess, r.rejected), (true, 1));
    expect(took, [3]);
  });

  test('other client errors are not split', () async {
    await fill(10);
    int calls = 0;
    final FluentSyncResult<Todo> r = await push(_Server(1), onPush: (b) async {
      calls++;
      throw FluentSyncException('bad', statusCode: 400);
    });
    expect((r.isSuccess, calls), (false, 1));
    expect(await todos.pendingSyncCount(), 10);
  });
}
