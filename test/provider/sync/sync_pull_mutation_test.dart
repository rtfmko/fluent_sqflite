// Mutation audit of the pull side of the state sync: what a pull never overwrites or deletes (local changes and local
// deletions that are not pushed yet), bookkeeping of several tables, and the shape of a pending batch.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

class Item extends FluentStorable {
  Item({this.id, required this.name});

  final int? id;
  final String name;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};
}

class ItemProvider extends FluentProvider<Item> with FluentSyncable<Item> {
  @override
  String get tableName => 'pm_items';

  @override
  Item get modelSample => Item(name: '');

  @override
  Item fromCacheJson(Map<String, dynamic> json) => Item(id: json['id'] as int?, name: json['name'] as String);
}

class Other extends FluentStorable {
  Other({this.id, required this.name});

  final int? id;
  final String name;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};
}

class OtherProvider extends FluentProvider<Other> with FluentSyncable<Other> {
  @override
  String get tableName => 'pm_others';

  @override
  Other get modelSample => Other(name: '');

  @override
  Other fromCacheJson(Map<String, dynamic> json) => Other(id: json['id'] as int?, name: json['name'] as String);
}

class Trashable extends FluentStorable with FluentSoftDeletable {
  Trashable({this.id, required this.name});

  final int? id;
  final String name;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};
}

class TrashableProvider extends FluentProvider<Trashable> with FluentSyncable<Trashable> {
  @override
  String get tableName => 'pm_trashables';

  @override
  Trashable get modelSample => Trashable(name: '');

  @override
  Trashable fromCacheJson(Map<String, dynamic> json) => Trashable(id: json['id'] as int?, name: json['name'] as String);
}

class Stamped extends FluentStorable with FluentTimestamps {
  Stamped({this.id, required this.name, DateTime? created, DateTime? updated}) {
    createdAt = created;
    updatedAt = updated;
  }

  final int? id;
  final String name;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};
}

class StampedProvider extends FluentProvider<Stamped> with FluentSyncable<Stamped> {
  @override
  String get tableName => 'pm_stamped';

  @override
  Stamped get modelSample => Stamped(name: '');

  @override
  Stamped fromCacheJson(Map<String, dynamic> json) => Stamped(id: json['id'] as int?, name: json['name'] as String);
}

/// With an owned list: the graph writer stores the pulled rows.
class Shelf extends FluentStorable with FluentTimestamps, FluentRelations {
  Shelf({this.id, required this.name, this.books, DateTime? created}) {
    createdAt = created;
  }

  final int? id;
  final String name;
  final List<Book>? books;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};

  @override
  List<FluentRelation> get relations => [FluentRelation.many<Shelf, Book>('books', (s) => s.books)];
}

class Book extends FluentStorable {
  Book({this.id, required this.title});

  final int? id;
  final String title;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title};
}

class ShelfProvider extends FluentProvider<Shelf> with FluentSyncable<Shelf> {
  @override
  String get tableName => 'pm_shelves';

  @override
  Shelf get modelSample => Shelf(name: '');

  @override
  Shelf fromCacheJson(Map<String, dynamic> json) => Shelf(id: json['id'] as int?, name: json['name'] as String, books: (json['books'] as List?)?.cast<Book>());
}

class BookProvider extends FluentProvider<Book> {
  @override
  String get tableName => 'pm_books';

  @override
  Book get modelSample => Book(title: '');

  @override
  Book fromCacheJson(Map<String, dynamic> json) => Book(id: json['id'] as int?, title: json['title'] as String);
}

/// A local id and the server's own id.
class Ticket extends FluentStorable {
  Ticket({this.id, this.serverId, required this.title});

  final int? id;
  final String? serverId;
  final String title;

  @override
  FluentTableConfig get tableConfig => const FluentTableConfig(serverKey: ['server_id']);

  @override
  List<FluentDbColumn> get tableSchema => [FluentDbColumn.integer('id'), FluentDbColumn.text('server_id', isUnique: true), FluentDbColumn.text('title')];

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'server_id': serverId, 'title': title};
}

class TicketProvider extends FluentProvider<Ticket> with FluentSyncable<Ticket> {
  @override
  String get tableName => 'pm_tickets';

  @override
  Ticket get modelSample => Ticket(title: '');

  @override
  Ticket fromCacheJson(Map<String, dynamic> json) => Ticket(id: json['id'] as int?, serverId: json['server_id'] as String?, title: json['title'] as String);
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late ItemProvider items;
  late OtherProvider others;
  late TrashableProvider trashables;
  late StampedProvider stamped;
  late ShelfProvider shelves;
  late TicketProvider tickets;

  setUp(() async {
    db = FluentTestDb();
    items = ItemProvider();
    others = OtherProvider();
    trashables = TrashableProvider();
    stamped = StampedProvider();
    shelves = ShelfProvider();
    tickets = TicketProvider();
    await db.open([items, others, trashables, stamped, shelves, BookProvider(), tickets]);
  });

  tearDown(() => db.close());

  Future<void> pushAll<T extends FluentStorable>(FluentSyncable<T> p) async {
    final FluentSyncResult<T> r = await p.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (b) async => const FluentPushResult.accepted());
    expect(r.isSuccess, isTrue, reason: r.errorMessage);
  }

  Future<FluentSyncResult<Item>> pull(
    List<Item> rows, {
    List<Object> deleted = const [],
    FluentConflictPolicy<Item> conflicts = const FluentConflictPolicy.keepLocal(),
    FluentRemoteDeleteBehavior remoteDeletes = FluentRemoteDeleteBehavior.auto,
  }) => items.syncWithServer(strategy: FluentSyncStrategy.pull, conflicts: conflicts, remoteDeletes: remoteDeletes, onPull: (q) async => FluentPullResult(items: rows, deletedKeys: deleted));

  Future<Map<int, String>> rows() async => {for (final Item i in await items.find()) i.id!: i.name};

  group('a big pull keeps local deletions and local edits', () {
    test('1000 server rows: rows deleted or edited locally (not pushed) keep their local state; a deletion of the same key in another table changes nothing', () async {
      await items.saveAll([for (int i = 1; i <= 1000; i++) Item(id: i, name: 'old$i')]);
      await others.save(Other(id: 5, name: 'o'));
      await pushAll(items);
      await pushAll(others);
      await items.deleteById(1);
      await items.deleteById(1000);
      await items.save(Item(id: 500, name: 'local500'));
      await others.deleteById(5); // a tombstone of key 5 in the other table
      final FluentSyncResult<Item> r = await pull([for (int i = 1; i <= 1000; i++) Item(id: i, name: 'srv$i')]);
      expect(r.isSuccess, isTrue, reason: r.errorMessage);
      final Map<int, String> now = await rows();
      expect(now.containsKey(1), isFalse, reason: 'the local deletion is newer');
      expect(now.containsKey(1000), isFalse);
      expect(now[500], 'local500');
      expect(now[5], 'srv5', reason: 'the deletion waiting in another table says nothing about this one');
      expect(now.length, 998);
      expect(r.pulled, 997);
      expect(r.conflicts, 3);
      expect(await items.pendingChanges(), 3, reason: 'two deletions and the edit still wait');
    });

  });

  group('a pending batch', () {
    test('limit counts rows first, then deletions; no limit sends everything; after continues past a key', () async {
      await items.saveAll([for (int i = 1; i <= 6; i++) Item(id: i, name: 'n$i')]);
      await pushAll(items);
      await items.deleteById(5);
      await items.deleteById(6);
      await items.save(Item(id: 1, name: 'e1'));
      await items.save(Item(id: 2, name: 'e2'));
      final FluentSyncBatch<Item> all = await items.pendingSyncBatch();
      expect([for (final Item i in all.changed) i.id], [1, 2]);
      expect(all.deletedKeys, [5, 6]);
      final FluentSyncBatch<Item> three = await items.pendingSyncBatch(limit: 3);
      expect([for (final Item i in three.changed) i.id], [1, 2]);
      expect(three.deletedKeys.length, 1);
      final FluentSyncBatch<Item> two = await items.pendingSyncBatch(limit: 2);
      expect([for (final Item i in two.changed) i.id], [1, 2]);
      expect(two.deletedKeys, isEmpty, reason: 'the rows used up the limit');
      final FluentSyncBatch<Item> one = await items.pendingSyncBatch(limit: 1);
      expect([for (final Item i in one.changed) i.id], [1]);
      expect(one.deletedKeys, isEmpty);
      final FluentSyncBatch<Item> skipped = await items.pendingSyncBatch(limit: 1, skip: [1]);
      expect([for (final Item i in skipped.changed) i.id], [2]);
      final FluentSyncBatch<Item> next = await items.pendingSyncBatch(after: 1);
      expect([for (final Item i in next.changed) i.id], [2]);
    });

  });

  group('rows in the trash', () {
    test('a pulled row replaces its copy in the trash once the deletion was pushed; a deletion not pushed yet wins unless the server wins', () async {
      await trashables.saveAll([Trashable(id: 1, name: 'a'), Trashable(id: 2, name: 'b')]);
      await pushAll(trashables);
      await trashables.deleteById(1);
      await pushAll(trashables); // the deletion of 1 is known to the server
      await trashables.deleteById(2); // not pushed
      Future<void> pullBoth(FluentConflictPolicy<Trashable> conflicts) => trashables.syncWithServer(
        strategy: FluentSyncStrategy.pull,
        conflicts: conflicts,
        onPull: (q) async => FluentPullResult(items: [Trashable(id: 1, name: 'srv1'), Trashable(id: 2, name: 'srv2')]),
      );
      await pullBoth(const FluentConflictPolicy.keepLocal());
      expect({for (final Trashable t in await trashables.find()) t.id!: t.name}, {1: 'srv1'}, reason: 'row 2 stays in the trash');
      expect(await trashables.trash.count(), 1);
      expect(await trashables.pendingChanges(), 1, reason: 'only the deletion of 2 waits');
      await pullBoth(const FluentConflictPolicy.keepServer());
      expect({for (final Trashable t in await trashables.find()) t.id!: t.name}, {1: 'srv1', 2: 'srv2'});
      expect(await trashables.trash.count(), 0);
      expect(await trashables.pendingChanges(), 0);
    });

  });

  group('times of the server', () {
    final DateTime created = DateTime.utc(2020, 1, 2, 3);
    final DateTime updated = DateTime.utc(2021, 4, 5, 6);

    test('a replaced cache (watchRemote store: replace) keeps the times of the answer', () async {
      await stamped
          .watchRemote(
            fetch: () async => FluentRemoteResponse([Stamped(id: 1, name: 'a', created: created, updated: updated)]),
            store: FluentRemoteStore.replace,
            keepWatching: false,
            source: FluentRemoteSource.remoteOnly,
          )
          .last;
      final Stamped one = (await stamped.findById(1))!;
      expect(one.createdAt!.toUtc(), created);
      expect(one.updatedAt!.toUtc(), updated);
      expect(await stamped.pendingChanges(), 0);
    });

    test('a pulled row with an owned list (graph writer) keeps the server creation time too', () async {
      await shelves.syncWithServer(
        strategy: FluentSyncStrategy.pull,
        onPull: (q) async => FluentPullResult(items: [Shelf(id: 1, name: 's', created: created, books: [Book(id: 1, title: 'b')])]),
      );
      expect((await shelves.findById(1))!.createdAt!.toUtc(), created);
      await shelves
          .watchRemote(
            fetch: () async => FluentRemoteResponse([Shelf(id: 2, name: 's2', created: created, books: [Book(id: 2, title: 'c')])]),
            store: FluentRemoteStore.replace,
            keepWatching: false,
            source: FluentRemoteSource.remoteOnly,
          )
          .last;
      expect((await shelves.findById(2))!.createdAt!.toUtc(), created);
      expect(await shelves.pendingChanges(), 0);
    });
  });

  group('push rounds', () {
    test('deletions go in rounds of batchSize until none is left, in one sync', () async {
      await items.saveAll([for (int i = 1; i <= 5; i++) Item(id: i, name: 'n$i')]);
      await pushAll(items);
      for (int i = 1; i <= 3; i++) {
        await items.deleteById(i);
      }
      final List<List<Object>> calls = [];
      final FluentSyncResult<Item> r = await items.syncWithServer(
        strategy: FluentSyncStrategy.push,
        batchSize: 1,
        onPush: (b) async {
          calls.add(b.deletedKeys);
          return const FluentPushResult.accepted();
        },
      );
      expect(r.isSuccess, isTrue, reason: r.errorMessage);
      expect([for (final List<Object> c in calls) ...c]..sort(), [1, 2, 3]);
      expect(r.pushed, 3);
      expect(await items.pendingChanges(), 0);
    });

    test('a row edited again while it is pushed is not sent twice, but a deletion made meanwhile still goes in the same sync', () async {
      await items.saveAll([for (int i = 1; i <= 3; i++) Item(id: i, name: 'n$i')]);
      await pushAll(items);
      await items.save(Item(id: 1, name: 'edit1'));
      await items.deleteById(2);
      final List<(List<int>, List<Object>)> calls = [];
      final FluentSyncResult<Item> r = await items.syncWithServer(
        strategy: FluentSyncStrategy.push,
        onPush: (b) async {
          calls.add(([for (final Item i in b.changed) i.id!], b.deletedKeys));
          if (calls.length == 1) {
            await items.save(Item(id: 1, name: 'edit1 again'));
            await items.deleteById(3);
          }
          return const FluentPushResult.accepted();
        },
      );
      expect(r.isSuccess, isTrue, reason: r.errorMessage);
      expect(calls.first.$1, [1]);
      expect(calls.first.$2, [2]);
      expect([for (final (List<int>, List<Object>) c in calls) ...c.$2], [2, 3], reason: 'the deletion made meanwhile is sent in the same sync');
      expect(await items.pendingChanges(), 1, reason: 'the row edited again waits for the next sync');
    });

    test('a missing callback and a failing callback tell different ways to fix it', () async {
      final FluentSyncResult<Item> missing = await items.syncWithServer(strategy: FluentSyncStrategy.pull);
      expect((missing.error! as FluentException).hint, contains('Pass the callbacks'));
      final FluentSyncResult<Item> failing = await items.syncWithServer(strategy: FluentSyncStrategy.pull, onPull: (q) async => throw StateError('server broke'));
      expect(failing.isSuccess, isFalse);
      expect((failing.error! as FluentException).hint, isNot(contains('Pass the callbacks')));
    });
  });

  group('the server key in the answer to a push', () {
    test('a row edited while it was pushed takes the server key of the answer and stays pending; an answer without a key erases nothing', () async {
      await tickets.saveAll([Ticket(id: 1, title: 'new'), Ticket(id: 2, serverId: 'S2', title: 'known')]);
      await tickets.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (b) async => const FluentPushResult.accepted());
      await tickets.save(Ticket(id: 1, title: 'edit1'));
      await tickets.save(Ticket(id: 2, serverId: 'S2', title: 'edit2'));
      final FluentSyncResult<Ticket> r = await tickets.syncWithServer(
        strategy: FluentSyncStrategy.push,
        onPush: (b) async {
          await tickets.save(Ticket(id: 1, title: 'edit1 again'));
          await tickets.save(Ticket(id: 2, serverId: 'S2', title: 'edit2 again'));
          return FluentPushResult.accepted(updated: [Ticket(id: 1, serverId: 'S1', title: 'answer1'), Ticket(id: 2, title: 'answer2')]);
        },
      );
      expect(r.isSuccess, isTrue, reason: r.errorMessage);
      final Map<int, Ticket> now = {for (final Ticket t in await tickets.find()) t.id!: t};
      expect((now[1]!.serverId, now[1]!.title), ('S1', 'edit1 again'));
      expect((now[2]!.serverId, now[2]!.title), ('S2', 'edit2 again'));
      expect(await tickets.pendingChanges(), 2);
    });
  });
}
