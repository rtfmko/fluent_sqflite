// Mutation audit of the event outbox: when a failed entry is tried again, what the purge keeps (exactly at the limit)
// and drops, and the try history of purged entries.
@Timeout(Duration(seconds: 30))
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

class Order extends FluentStorable {
  Order({this.id, required this.status});

  final int? id;
  final String status;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'status': status};
}

class OrderProvider extends FluentProvider<Order> {
  @override
  String get tableName => 'ob_orders';

  @override
  Order get modelSample => Order(status: '');

  @override
  Order fromJson(Map<String, dynamic> json) => Order(id: json['id'] as int?, status: json['status'] as String);
}

/// A synced table that also has an event route: its entries come from what its writes change.
class Doc extends FluentStorable {
  Doc({this.id, required this.title, this.data});

  final int? id;
  final String title;
  final Uint8List? data;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title, 'data': data};

  @override
  List<FluentDbColumn> get tableSchema => [FluentDbColumn.integer('id'), FluentDbColumn.text('title'), FluentDbColumn.blob('data')];
}

class DocProvider extends FluentProvider<Doc> with FluentSyncable<Doc> {
  @override
  String get tableName => 'ob_docs';

  @override
  Doc get modelSample => Doc(title: '');

  @override
  Doc fromJson(Map<String, dynamic> json) => Doc(id: json['id'] as int?, title: json['title'] as String, data: json['data'] as Uint8List?);
}

const FluentWindow hold = FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 1000000);

Future<void> eventually(bool Function() ok, String reason) async {
  for (int i = 0; i < 300 && !ok(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(ok(), isTrue, reason: reason);
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late OrderProvider orders;
  late DocProvider docs;
  FluentAutoSync? sync;
  final DateTime t0 = DateTime.utc(2026, 11, 21, 12);

  setUp(() async {
    db = FluentTestDb(persistent: true);
    db.clock.set(t0);
    orders = OrderProvider();
    docs = DocProvider();
    await db.open([orders, docs]);
  });

  tearDown(() async {
    await sync?.stop();
    sync = null;
    await db.close();
  });

  FluentRoute orderRoute({FluentWindow window = FluentWindow.immediate, FutureOr<FluentSendResult> Function(FluentOutboxEntry<Order> e)? send}) => FluentRoute.event<Order>(
    'orders',
    when: (o, n) => n != null,
    window: window,
    send: FluentSend.one((e) async => await send?.call(e) ?? const FluentSendResult.sent()),
  );

  Future<FluentAutoSync> start(List<FluentRoute> routes, {int keepAttempts = 0, Duration keepSent = const Duration(days: 7), Duration keepDead = const Duration(days: 30)}) async {
    final FluentSyncSetup setup = FluentSyncSetup(groups: const [], stableFor: Duration.zero, routes: routes, keepAttempts: keepAttempts, keepSent: keepSent, keepDead: keepDead);
    sync = await FluentDb.autoSync(() => setup);
    await sync!.syncNow();
    return sync!;
  }

  group('retries', () {
    test('an automatic run does not try a failed entry again before its wait is over, a later one does', () async {
      final Map<Object?, int> calls = {};
      await start([
        orderRoute(
          send: (e) {
            calls[e.rowKey] = (calls[e.rowKey] ?? 0) + 1;
            return e.rowKey == 1 && calls[1] == 1 ? const FluentSendResult.retryLater(after: Duration(minutes: 5)) : const FluentSendResult.sent();
          },
        ),
      ]);
      await orders.save(Order(id: 1, status: 'a'));
      await eventually(() => calls[1] == 1, 'first try');
      await eventually(() => sync!.current.failed == 1, 'stored as failed');
      await orders.save(Order(id: 2, status: 'a'));
      await eventually(() => calls[2] == 1, 'the other row goes');
      await db.settle();
      expect(calls[1], 1, reason: 'row 1 waits for its time (a run for another row does not retry it)');
      db.clock.advance(const Duration(minutes: 6));
      await orders.save(Order(id: 3, status: 'a'));
      await eventually(() => calls[1] == 2, 'row 1 is tried again once its wait is over');
    });
  });

  group('purge', () {
    test('sent and dead entries are kept exactly up to their limit and dropped after it; the tries of a dropped entry go with it', () async {
      bool dead = false;
      await start(keepAttempts: 3, keepSent: const Duration(hours: 1), keepDead: const Duration(hours: 1), [orderRoute(window: hold, send: (e) => dead ? const FluentSendResult.rejected('no') : const FluentSendResult.sent())]);
      await orders.save(Order(id: 1, status: 'a'));
      await sync!.syncNow();
      dead = true;
      await orders.save(Order(id: 2, status: 'a'));
      await sync!.syncNow();
      final List<FluentOutboxEntry<Object?>> before = await sync!.entries();
      final FluentOutboxEntry<Object?> sentId = before.firstWhere((e) => e.status == FluentOutboxStatus.sent);
      final FluentOutboxEntry<Object?> deadId = before.firstWhere((e) => e.status == FluentOutboxStatus.dead);
      expect(await sync!.attempts(sentId), hasLength(1));
      db.clock.advance(const Duration(hours: 1));
      await sync!.syncNow(); // purge time: exactly at the limit, nothing is older
      expect((await sync!.entries()).length, 2, reason: 'an entry exactly at its limit is kept');
      db.clock.advance(const Duration(hours: 1, milliseconds: 1));
      await orders.save(Order(id: 3, status: 'a'));
      await sync!.syncNow();
      final List<FluentOutboxEntry<Object?>> after = await sync!.entries();
      expect([for (final FluentOutboxEntry<Object?> e in after) e.rowKey], [3], reason: 'both old entries are dropped');
      expect(await sync!.attempts(sentId), isEmpty);
      expect(await sync!.attempts(deadId), isEmpty);
      final FluentOutboxEntry<Object?> liveId = after.single;
      expect(await sync!.attempts(liveId), isNotEmpty, reason: 'the tries of an entry that is kept stay');
    });
  });

  group('what a write makes an entry of', () {
    FluentRoute docRoute(String name, bool Function(Doc? old, Doc? now) when) => FluentRoute.event<Doc>(name, when: when, collapse: false, window: hold, send: FluentSend.one((e) async => const FluentSendResult.sent()));

    Future<List<(Object, String?)>> pendingOps({String route = 'all'}) async => [
      for (final FluentOutboxEntry<Object?> e in (await sync!.entries(route: route)).reversed) (e.rowKey, e.change),
    ];

    test('inserts, updates and deletes by call order, per row for where-based writes and deleteAll; a save that changes nothing makes no entry', () async {
      await start([docRoute('all', (o, n) => true)]);
      await docs.saveAll([Doc(id: 1, title: 'a'), Doc(id: 2, title: 'b'), Doc(id: 3, title: 'c')]);
      await docs.save(Doc(id: 1, title: 'a')); // the same row again: nothing changed
      await docs.save(Doc(id: 2, title: 'b2'));
      await docs.updateWhere(FluentFilter.inList('id', [1, 3]), {'title': 'x'});
      await docs.deleteWhere(FluentFilter.eq('id', 1));
      await docs.deleteAll([Doc(id: 2, title: 'b2')]);
      expect(await pendingOps(), [
        (1, 'insert'),
        (2, 'insert'),
        (3, 'insert'),
        (2, 'update'),
        (1, 'update'),
        (3, 'update'),
        (1, 'delete'),
        (2, 'delete'),
      ]);
    });

    test('a write that matches nothing makes no entry; removing every row of the table makes one per row', () async {
      await start([docRoute('all', (o, n) => true)]);
      await docs.updateWhere(FluentFilter.eq('id', 99), {'title': 'x'});
      await docs.deleteWhere(FluentFilter.eq('id', 99));
      expect(await sync!.entries(), isEmpty);
      await docs.saveAll([Doc(id: 1, title: 'a'), Doc(id: 2, title: 'b')]);
      await docs.deleteWhere(FluentFilter.empty);
      expect((await pendingOps()).where((e) => e.$2 == 'delete').map((e) => e.$1).toSet(), {1, 2});
    });

    test('a test that throws makes no entry for its route only; the write itself and the other routes are not affected', () async {
      await start([docRoute('broken', (o, n) => throw StateError('bad test')), docRoute('fine', (o, n) => n != null)]);
      await docs.save(Doc(id: 1, title: 'a'));
      expect((await docs.findById(1))?.title, 'a');
      expect((await sync!.entries(route: 'broken')), isEmpty);
      expect((await sync!.entries(route: 'fine')).length, 1);
    });
  });
}
