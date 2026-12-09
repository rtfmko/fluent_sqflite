// Fixes from the audit of the dev.3 / dev.4 outbox (KNOWN_BUGS 2, 10, 14): a coalesced entry keeps the operation the
// server has to do, rows the foreign-key cascade deletes become `delete` entries of their routes, and big batch writes
// get one entry per row.
@Timeout(Duration(seconds: 60))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/relation_models.dart';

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

const FluentWindow hold = FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 1000000);

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  FluentAutoSync? sync;
  final List<String> sent = [];

  setUp(() {
    sent.clear();
    db = FluentTestDb(persistent: true);
  });

  tearDown(() async {
    await sync?.stop();
    sync = null;
    await db.close();
  });

  FluentRoute route<T extends FluentStorable>(String name, {bool coalesce = false}) => FluentRoute.event<T>(
    name,
    when: (o, n) => true,
    window: hold,
    coalesce: coalesce,
    send: FluentSend.one((e) async {
      sent.add('$name:${e.rowKey}:${e.change}');
      return const FluentSendResult.sent();
    }),
  );

  Future<void> start(List<FluentRoute> routes) async {
    sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], stableFor: Duration.zero, routes: routes));
    await sync!.syncNow();
    sent.clear();
  }

  /// Waiting entries, oldest first: `route:key:change:status`.
  Future<List<String>> waiting() async => [
    for (final FluentOutboxEntry<Object?> e in (await sync!.entries(limit: 100000)).reversed)
      if (e.status == FluentOutboxStatus.pending) '${e.route}:${e.rowKey}:${e.change}:${(e.model! as Order).status}',
  ];

  group('coalesce keeps the operation (2)', () {
    late OrderProvider orders;

    setUp(() async {
      orders = OrderProvider();
      await db.open([orders]);
      await start([route<Order>('c', coalesce: true), route<Order>('all')]);
    });

    test('an insert edited before it is sent stays an insert (with the newest row)', () async {
      await orders.save(Order(id: 1, status: 'a'));
      await orders.save(Order(id: 1, status: 'b'));
      await orders.save(Order(id: 1, status: 'c'));
      expect(await waiting(), ['all:1:insert:a', 'all:1:update:b', 'c:1:insert:c', 'all:1:update:c']);
      await sync!.syncNow();
      expect(sent.where((s) => s.startsWith('c:')), ['c:1:insert']);
    });

    test('an insert deleted before it is sent leaves nothing to send', () async {
      await orders.save(Order(id: 1, status: 'a'));
      await orders.save(Order(id: 1, status: 'b'));
      await orders.deleteById(1);
      expect((await waiting()).where((s) => s.startsWith('c:')), isEmpty);
      await sync!.syncNow();
      expect(sent.where((s) => s.startsWith('c:')), isEmpty);
      expect(sent, ['all:1:insert', 'all:1:update', 'all:1:delete'], reason: 'a route without coalesce sends every change');
    });

    test('a sent row: update + update is one update, update + delete is a delete', () async {
      await orders.saveAll([Order(id: 1, status: 'a'), Order(id: 2, status: 'a')]);
      await sync!.syncNow();
      sent.clear();
      await orders.save(Order(id: 1, status: 'b'));
      await orders.save(Order(id: 1, status: 'c'));
      await orders.save(Order(id: 2, status: 'b'));
      await orders.deleteById(2);
      await sync!.syncNow();
      expect(sent.where((s) => s.startsWith('c:')), ['c:1:update', 'c:2:delete']);
    });

    test('a sent row deleted and written again is an update', () async {
      await orders.save(Order(id: 1, status: 'a'));
      await sync!.syncNow();
      sent.clear();
      await orders.deleteById(1);
      await orders.save(Order(id: 1, status: 'again'));
      await sync!.syncNow();
      expect(sent.where((s) => s.startsWith('c:')), ['c:1:update']);
    });

    test('an entry that was tried stays; the next change is a new entry with its own operation', () async {
      await orders.save(Order(id: 1, status: 'a'));
      await orders.db.rawUpdate("UPDATE __fluent_outbox SET attempts = 1, status = 'failed' WHERE route = 'c'");
      await orders.save(Order(id: 1, status: 'b'));
      final List<FluentOutboxEntry<Object?>> c = (await sync!.entries(route: 'c')).reversed.toList();
      expect([for (final FluentOutboxEntry<Object?> e in c) '${e.change}:${e.status.name}'], ['insert:failed', 'update:pending']);
    });

    test('rows of one batch write each keep their own operation', () async {
      await orders.saveAll([Order(id: 1, status: 'a'), Order(id: 2, status: 'a')]);
      await sync!.syncNow();
      await orders.saveAll([Order(id: 1, status: 'b'), Order(id: 3, status: 'a')]);
      await orders.saveAll([Order(id: 1, status: 'c'), Order(id: 3, status: 'b')]);
      expect((await waiting()).where((s) => s.startsWith('c:')), ['c:1:update:c', 'c:3:insert:b']);
    });
  });

  group('rows the cascade deletes are entries (10)', () {
    late PersonProvider people;
    late ProfileProvider profiles;

    setUp(() async {
      people = PersonProvider();
      profiles = ProfileProvider();
      await db.open([people, profiles]);
    });

    test('deleting an owner: its owned child becomes a delete entry of the child\'s route', () async {
      await start([route<Profile>('p')]);
      await people.save(Person(id: 1, name: 'a', profile: Profile(id: 10, bio: 'x')));
      await people.save(Person(id: 2, name: 'b', profile: Profile(id: 20, bio: 'y')));
      await sync!.syncNow();
      sent.clear();
      await people.deleteById(1);
      expect(await profiles.count(), 1, reason: 'the cascade deleted the profile');
      await sync!.syncNow();
      expect(sent, ['p:10:delete']);
    });

    test('many owners at once; a route on the owner and one on the child each see their rows', () async {
      await start([route<Person>('o'), route<Profile>('p')]);
      await people.saveAll([for (int i = 1; i <= 30; i++) Person(id: i, name: 'n$i', profile: Profile(id: 100 + i, bio: 'b'))]);
      await sync!.syncNow();
      sent.clear();
      await people.deleteWhere(FluentFilter.lte('id', 20));
      await sync!.syncNow();
      expect(sent.where((s) => s.startsWith('o:')).length, 20);
      expect(sent.where((s) => s.startsWith('p:')).toSet(), {for (int i = 1; i <= 20; i++) 'p:${100 + i}:delete'});
    });

    test('a rolled-back delete leaves no entry', () async {
      await start([route<Profile>('p')]);
      await people.save(Person(id: 1, name: 'a', profile: Profile(id: 10, bio: 'x')));
      await sync!.syncNow();
      sent.clear();
      await expectLater(
        FluentDb.transaction(() async {
          await people.deleteById(1);
          throw StateError('undo');
        }),
        throwsA(anything),
      );
      expect(await profiles.count(), 1);
      await sync!.syncNow();
      expect(sent, isEmpty);
    });

    test('no route on the child: deleting the owner adds no entry', () async {
      await start([route<Person>('o')]);
      await people.save(Person(id: 1, name: 'a', profile: Profile(id: 10, bio: 'x')));
      await sync!.syncNow();
      sent.clear();
      await people.deleteById(1);
      await sync!.syncNow();
      expect(sent, ['o:1:delete']);
    });
  });

  group('big batch writes (14)', () {
    test('3 000 rows in one saveAll: one entry each', () async {
      final OrderProvider orders = OrderProvider();
      await db.open([orders]);
      await start([route<Order>('all')]);
      final List<int> ids = [for (int i = 3000; i >= 1; i--) i]; // not in key order
      await orders.saveAll([for (final int i in ids) Order(id: i, status: 'a')]);
      final List<FluentOutboxEntry<Object?>> all = (await sync!.entries(limit: 100000)).reversed.toList();
      final List<Object?> keys = [for (final FluentOutboxEntry<Object?> e in all) e.rowKey];
      expect(keys.length, 3000);
      expect(keys.toSet(), ids.toSet(), reason: 'one entry per row (the order between rows of one write is free)');
    });
  });
}
