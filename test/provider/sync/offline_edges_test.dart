// Offline core, the edges: files of earlier versions, workers, polymorphic parents, trashed rows, the cost of the waits,
// watchRemote on a broken network, and calls on other accounts and empty tables.
@Timeout(Duration(seconds: 30))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/query_counter.dart';
import 'offline_models.dart';
import 'sync_todo_models.dart';

class Bin extends FluentStorable with FluentSoftDeletable {
  Bin({this.id, required this.name});

  final int? id;
  final String name;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};
}

class Bins extends FluentProvider<Bin> with FluentSyncable<Bin> {
  @override
  String get tableName => 'bins';
  @override
  Bin get modelSample => Bin(name: '');
  @override
  Bin fromJson(Map<String, dynamic> json) => Bin(id: json['id'] as int?, name: json['name'] as String);
}

/// Hangs under a basket or a leaf (a polymorphic reference).
class Remark extends FluentStorable with FluentRelations {
  Remark({this.id, required this.text, this.target});

  final int? id;
  final String text;
  final FluentStorable? target;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'text': text};

  @override
  List<FluentRelation> get relations => [FluentRelation.oneOf<Remark>('target', (r) => r.target, types: [Basket, Leaf])];
}

class Remarks extends FluentProvider<Remark> with FluentSyncable<Remark> {
  @override
  String get tableName => 'remarks';
  @override
  Remark get modelSample => Remark(text: '');
  @override
  Remark fromJson(Map<String, dynamic> json) => Remark(id: json['id'] as int?, text: json['text'] as String);
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  FluentAutoSync? sync;
  final List<String> sent = [];
  setUp(() {
    db = FluentTestDb(persistent: true);
    sent.clear();
  });
  tearDown(() async {
    await sync?.stop();
    sync = null;
    await db.close();
  });

  FluentRoute event<T extends FluentStorable>(String name) => FluentRoute.event<T>(name, when: (o, n) => true, window: hold, send: FluentSend.one((e) async {
    sent.add('$name:${e.rowKey}:${e.change}');
    return const FluentSendResult.sent();
  }));
  Future<void> start(List<FluentRoute> routes) async => sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], stableFor: Duration.zero, routes: routes));

  Future<List<Object>> push<T extends FluentStorable>(FluentSyncable<T> p, {List<Object> rejected = const [], int? batchSize}) async {
    final List<Object> got = [];
    await p.syncWithServer(strategy: FluentSyncStrategy.push, batchSize: batchSize, onPush: (b) async {
      got.addAll([for (final T m in [...b.changed, ...b.deleted]) m.buildJson()['id'] as Object, ...b.deletedKeys.map((k) => 'key $k')]);
      return FluentPushResult.accepted(rejected: rejected);
    });
    return got;
  }

  group('a worker', () {
    FluentSyncSetup worker(FluentTestDb of) => FluentSyncSetup(groups: [FluentGroup(dbKey: FluentDbKey(of.name), providerList: [OrderProvider()])], routes: [event<Order>('r')]);

    test('sends what the app recorded before its auto sync started', () async {
      final OrderProvider orders = OrderProvider();
      await db.open([orders]);
      await start([event<Order>('r')]);
      await sync!.stop();
      await orders.saveAll([Order(id: 1, status: 'a'), Order(id: 2, status: 'a')]);
      await FluentDb.close();
      final FluentSyncRunReport r = await FluentDb.runSync(() => worker(db));
      expect((r.sent, r.errors.length), (2, 0));
      expect(sent, unorderedEquals(['r:1:insert', 'r:2:insert']));
    });

    test('skips a file whose sync tables are of an earlier version; the app makes the missing one', () async {
      final OrderProvider orders = OrderProvider();
      await db.open([orders]);
      await start([event<Order>('r')]);
      await sync!.stop();
      await orders.db.execute('DROP TABLE __fluent_outbox_waits');
      await FluentDb.close();
      expect((await FluentDb.runSync(() => worker(db))).skipped, FluentSyncSkip.schemaOutdated);
      final OrderProvider again = OrderProvider();
      await db.restart([again]);
      await again.save(Order(id: 1, status: 'a')); // a write before auto sync makes it too
      await start([event<Order>('r')]);
      await sync!.syncNow();
      expect(sent, ['r:1:insert']);
    });
  });

  group('soft delete', () {
    late Bins bins;
    setUp(() async {
      bins = Bins();
      await db.open([bins]);
    });

    test('a new row in the trash is not sent; restored it is; emptied it leaves no deletion', () async {
      await bins.saveAll([Bin(id: 1, name: 'a'), Bin(id: 2, name: 'b'), Bin(id: 3, name: 'c')]);
      await bins.deleteById(1);
      await bins.deleteById(2);
      expect(await bins.pendingChanges(), 1);
      expect(await push(bins), [3]);
      await bins.trash.restoreById(1);
      expect(await push(bins), [1]);
      await bins.trash.deleteForeverById(2);
      expect(((await push(bins)).length, await bins.pendingChanges()), (0, 0));
    });

    test('a refused deletion is listed too and stays out of later pushes', () async {
      await bins.save(Bin(id: 1, name: 'a'));
      await push(bins);
      await bins.deleteById(1);
      expect(await push(bins, rejected: [1]), [1]);
      final FluentRejectedChange<Bin> r = (await bins.rejectedChanges()).single;
      expect((r.model.id, r.isNew), (1, false));
      expect(await push(bins), isEmpty);
      await bins.trash.restoreById(1);
      expect(await push(bins), [1]);
    });
  });

  test('empty tables, unknown keys and an empty list: nothing happens', () async {
    final TodoProvider todos = TodoProvider();
    await db.open([todos]);
    expect(await todos.rejectedChanges(), isEmpty);
    expect(await todos.retryRejected(), 0);
    expect(await todos.retryRejected(keys: []), 0);
    expect(await todos.dropRejected(1), isFalse);
    await todos.save(Todo(id: 1, title: 'a'));
    expect(await todos.dropRejected(1), isFalse, reason: 'waiting, not refused');
    expect(await todos.pendingChanges(), 1);
  });

  test('more refused rows than one statement takes: listed, sent again, counted', () async {
    final TodoProvider todos = TodoProvider();
    await db.open([todos]);
    await todos.saveAll([for (int i = 1; i <= 2500; i++) Todo(id: i, title: 't$i')]);
    await push(todos, rejected: [for (int i = 1; i <= 2500; i++) i]);
    expect(await todos.rejectedChanges(), hasLength(2500));
    expect(await todos.retryRejected(keys: [for (int i = 1; i <= 2500; i++) i]), 2500);
    expect(await push(todos), hasLength(2500));
  });

  test('the parent check looks parents up by their key, and a table without parents has none', () async {
    final SyncedBaskets baskets = SyncedBaskets();
    final SyncedLines lines = SyncedLines();
    await db.open([baskets, lines]);
    await baskets.saveAll([for (int i = 1; i <= 50; i++) Basket(id: i, name: 'b$i', lines: [Line(id: i, title: 'l')])]);
    final QueryCounter counter = await QueryCounter.install();
    try {
      await db.restart([SyncedBaskets(), SyncedLines()]);
      counter.reset();
      await FluentDb.providerOf<Basket>().pendingWindow();
      expect(counter.statements.where((s) => s.contains('__p0')), isEmpty);
      await FluentDb.providerOf<Line>().pendingWindow();
    } finally {
      counter.uninstall();
    }
    final String sql = counter.statements.lastWhere((s) => s.contains('__p0')).replaceFirst(RegExp(r'^\w+: '), '');
    final List<Map<String, Object?>> plan = await FluentDb.providerOf<Line>().db.rawQuery('EXPLAIN QUERY PLAN $sql');
    final String text = plan.map((r) => r['detail']).join(' | ');
    // SQLite before 3.36 (Android 8.0) writes `SEARCH TABLE baskets AS __p0 USING ...`.
    expect(text, matches(RegExp(r'SEARCH (TABLE \w+ AS )?__p0 USING INTEGER PRIMARY KEY')), reason: text);
  });

  group('a polymorphic parent (oneOf): only the parent of the right type counts, also with the same id', () {
    Future<void> write() async {
      final Basket basket = Basket(id: 1, name: 'b');
      final Leaf leaf = Leaf(id: 1, name: 'l');
      await FluentDb.save<Basket>(basket);
      await FluentDb.save<Leaf>(leaf);
      await FluentDb.saveAll<Remark>([Remark(id: 1, text: 'on b', target: basket), Remark(id: 2, text: 'on l', target: leaf), Remark(id: 3, text: 'free')]);
    }

    test('syncWithServer', () async {
      final SyncedBaskets baskets = SyncedBaskets();
      final Leaves leaves = Leaves();
      final Remarks remarks = Remarks();
      await db.open([baskets, SyncedLines(), leaves, remarks]);
      await write();
      await push(baskets, rejected: [1]);
      await push(leaves);
      expect(await push(remarks), [2, 3]);
      await baskets.retryRejected();
      await push(baskets);
      expect(await push(remarks), [1]);
    });

    test('event routes', () async {
      await db.open([Baskets(), Lines(), EventLeaves(), Remarks()]);
      final Set<String> refuse = {'baskets'};
      FluentRoute route<T extends FluentStorable>(String name) => FluentRoute.event<T>(name, when: (o, n) => true, window: hold, send: FluentSend.one((e) async {
        if (refuse.contains(e.table)) return const FluentSendResult.rejected('no');
        sent.add('$name:${e.rowKey}');
        return const FluentSendResult.sent();
      }));
      await start([route<Remark>('r'), route<Basket>('b'), route<Leaf>('l')]);
      await write();
      await sync!.syncNow();
      expect(sent, unorderedEquals(['l:1', 'r:2', 'r:3']));
      refuse.clear();
      sent.clear();
      await sync!.retryFailed();
      await sync!.syncNow();
      expect(sent, ['b:1', 'r:1']);
    });
  });

  test('watchRemote on a broken network keeps the cache and tells the error', () async {
    final TodoProvider todos = TodoProvider();
    await db.open([todos]);
    await todos.save(Todo(id: 1, title: 'cached'));
    db.network.offline();
    int fetched = 0;
    final FluentRemoteEvent<Todo> last = await todos.watchRemote(fetch: () async {
      fetched++;
      return FluentRemoteResponse<Todo>([Todo(id: 2, title: 'server')]);
    }, keepWatching: false).last;
    expect((fetched, last.items.map((t) => t.id).join(',')), (0, '1'));
    expect(last.error, isNotNull);
  });
}
