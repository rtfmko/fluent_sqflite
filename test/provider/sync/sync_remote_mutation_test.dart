// Mutation audit of watchRemote and the state sync bookkeeping: what a fetched answer never overwrites (local changes not
// pushed, local deletions not pushed), what `mirror` / `replace` remove, pages, tombstones of several tables, and the
// answer to a push for a row that went to the trash meanwhile.
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';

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
  String get tableName => 'rm_items';

  @override
  Item get modelSample => Item(name: '');

  @override
  Item fromCacheJson(Map<String, dynamic> json) => Item(id: json['id'] as int?, name: json['name'] as String);
}

/// A second synced table: its tombstones must never be touched by the first.
class Other extends FluentStorable {
  Other({this.id, required this.name});

  final int? id;
  final String name;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};
}

class OtherProvider extends FluentProvider<Other> with FluentSyncable<Other> {
  @override
  String get tableName => 'rm_others';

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
  String get tableName => 'rm_trashables';

  @override
  Trashable get modelSample => Trashable(name: '');

  @override
  Trashable fromCacheJson(Map<String, dynamic> json) => Trashable(id: json['id'] as int?, name: json['name'] as String);
}

/// Not synced: a plain cache table.
class Note extends FluentStorable {
  Note({this.id, required this.name});

  final int? id;
  final String name;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};
}

class NoteProvider extends FluentProvider<Note> {
  @override
  String get tableName => 'rm_notes';

  @override
  Note get modelSample => Note(name: '');

  @override
  Note fromCacheJson(Map<String, dynamic> json) => Note(id: json['id'] as int?, name: json['name'] as String);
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
  String get tableName => 'rm_tickets';

  @override
  Ticket get modelSample => Ticket(title: '');

  @override
  Ticket fromCacheJson(Map<String, dynamic> json) => Ticket(id: json['id'] as int?, serverId: json['server_id'] as String?, title: json['title'] as String);
}

/// An owner with owned children, both syncable: removing the owner removes the children through the foreign key.
class Folder extends FluentStorable with FluentRelations {
  Folder({this.id, required this.name, this.pages});

  final int? id;
  final String name;
  final List<Page>? pages;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};

  @override
  List<FluentRelation> get relations => [FluentRelation.many<Folder, Page>('pages', (f) => f.pages)];
}

class Page extends FluentStorable {
  Page({this.id, required this.text});

  final int? id;
  final String text;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'text': text};
}

class FolderProvider extends FluentProvider<Folder> with FluentSyncable<Folder> {
  @override
  String get tableName => 'rm_folders';

  @override
  Folder get modelSample => Folder(name: '');

  @override
  Folder fromCacheJson(Map<String, dynamic> json) => Folder(id: json['id'] as int?, name: json['name'] as String, pages: (json['pages'] as List?)?.cast<Page>());
}

class PageProvider extends FluentProvider<Page> with FluentSyncable<Page> {
  @override
  String get tableName => 'rm_pages';

  @override
  Page get modelSample => Page(text: '');

  @override
  Page fromCacheJson(Map<String, dynamic> json) => Page(id: json['id'] as int?, text: json['text'] as String);
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late ItemProvider items;
  late OtherProvider others;
  late TrashableProvider trashables;
  late NoteProvider notes;
  late TicketProvider tickets;
  late FolderProvider folders;
  late PageProvider pages;

  setUp(() async {
    db = FluentTestDb();
    items = ItemProvider();
    others = OtherProvider();
    trashables = TrashableProvider();
    notes = NoteProvider();
    tickets = TicketProvider();
    folders = FolderProvider();
    pages = PageProvider();
    await db.open([items, others, trashables, notes, tickets, folders, pages]);
  });

  tearDown(() => db.close());

  /// Pushes everything; returns what the server received.
  Future<({List<int> changed, List<Object> deleted})> pushItems() async {
    final List<int> changed = [];
    final List<Object> deleted = [];
    final FluentSyncResult<Item> r = await items.syncWithServer(
      strategy: FluentSyncStrategy.push,
      onPush: (b) async {
        changed.addAll([for (final Item i in b.changed) i.id!]);
        deleted.addAll(b.deletedKeys);
        return const FluentPushResult.accepted();
      },
    );
    expect(r.isSuccess, isTrue, reason: r.errorMessage);
    return (changed: changed..sort(), deleted: deleted);
  }

  Future<Map<int, String>> rows() async => {for (final Item i in await items.find()) i.id!: i.name};

  group('a fetched answer never undoes local changes that were not pushed', () {
    for (final (FluentRemoteStore, bool) c in [(FluentRemoteStore.merge, false), (FluentRemoteStore.mirror, true), (FluentRemoteStore.replace, true)]) {
      test('${c.$1.name}: local edits and deletions win; unpushed rows stay; only the server rows that are gone are removed (${c.$2})', () async {
        await items.saveAll([for (int i = 1; i <= 3; i++) Item(id: i, name: 'old$i'), Item(id: 6, name: 'gone on server')]);
        await pushItems(); // 1, 2, 3 and 6 are known to the server
        await items.save(Item(id: 2, name: 'local edit'));
        await items.deleteById(3);
        await items.save(Item(id: 4, name: 'never pushed'));
        final FluentRemoteEvent<Item> last = await items
            .watchRemote(fetch: () async => FluentRemoteResponse([Item(id: 1, name: 'srv1'), Item(id: 2, name: 'srv2'), Item(id: 3, name: 'srv3'), Item(id: 4, name: 'srv4'), Item(id: 5, name: 'srv5')]), store: c.$1, keepWatching: false, source: FluentRemoteSource.remoteOnly)
            .last;
        expect(last.hasError, isFalse, reason: '${last.error}');
        expect(await rows(), {1: 'srv1', 2: 'local edit', 4: 'never pushed', 5: 'srv5', if (!c.$2) 6: 'gone on server'});
        // The local changes are still waiting; the server counts rows 1 and 2 as known (deleting one later tells it).
        final FluentSyncBatch<Item> waiting = await items.pendingSyncBatch();
        expect([for (final Item i in waiting.changed) i.id], [2, 4]);
        expect(waiting.deletedKeys, [3]);
        await items.deleteById(2);
        await items.deleteById(4);
        expect((await pushItems()).deleted.toSet(), {2, 3, 4}, reason: 'the server has 2 and 4 (it sent them): deleting them tells it');
      });
    }

    test('with a limit mirror and replace only add what the page holds: nothing else is removed', () async {
      await items.saveAll([for (int i = 1; i <= 4; i++) Item(id: i, name: 'old$i')]);
      await pushItems();
      for (final FluentRemoteStore store in [FluentRemoteStore.mirror, FluentRemoteStore.replace]) {
        await items.watchRemote(fetch: () async => FluentRemoteResponse([Item(id: 1, name: 'page-${store.name}')]), store: store, limit: 1, keepWatching: false, source: FluentRemoteSource.remoteOnly).last;
        expect((await rows()).keys.toList()..sort(), [1, 2, 3, 4], reason: store.name);
        expect((await rows())[1], 'page-${store.name}');
      }
    });

    test('mirror without a limit removes the rows the answer lacks, and a fetched row without a key removes nothing', () async {
      await items.saveAll([for (int i = 1; i <= 3; i++) Item(id: i, name: 'old$i')]);
      await pushItems();
      await items.watchRemote(fetch: () async => FluentRemoteResponse([Item(id: 1, name: 'srv1')]), store: FluentRemoteStore.mirror, keepWatching: false, source: FluentRemoteSource.remoteOnly).last;
      expect(await rows(), {1: 'srv1'});
      await items.save(Item(id: 7, name: 'x'));
      await pushItems();
      await items.watchRemote(fetch: () async => FluentRemoteResponse([Item(id: null, name: 'no key')]), store: FluentRemoteStore.mirror, keepWatching: false, source: FluentRemoteSource.remoteOnly).last;
      expect((await rows()).keys, containsAll([1, 7]), reason: 'nothing is deleted when a fetched row has no key');
    });
  });

  group('tombstones', () {
    test('pushing one table never touches the deletions waiting in another', () async {
      await items.save(Item(id: 1, name: 'a'));
      await others.save(Other(id: 1, name: 'a'));
      await items.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (b) async => const FluentPushResult.accepted());
      await others.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (b) async => const FluentPushResult.accepted());
      await items.deleteById(1);
      await others.deleteById(1);
      expect(await others.pendingChanges(), 1);
      expect((await pushItems()).deleted, [1]);
      expect(await items.pendingChanges(), 0);
      expect(await others.pendingChanges(), 1, reason: 'the deletion of the other table is still waiting');
    });

    test('a pull where the server wins drops only the tombstone of its own table', () async {
      await items.save(Item(id: 1, name: 'a'));
      await others.save(Other(id: 1, name: 'a'));
      await items.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (b) async => const FluentPushResult.accepted());
      await others.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (b) async => const FluentPushResult.accepted());
      await items.deleteById(1);
      await others.deleteById(1);
      final FluentSyncResult<Item> r = await items.syncWithServer(
        strategy: FluentSyncStrategy.pull,
        conflicts: const FluentConflictPolicy.keepServer(),
        onPull: (q) async => FluentPullResult(items: [Item(id: 1, name: 'server wins')]),
      );
      expect(r.isSuccess, isTrue, reason: r.errorMessage);
      expect((await items.findById(1))?.name, 'server wins');
      expect(await items.pendingChanges(), 0, reason: 'the tombstone of the table is gone');
      expect(await others.pendingChanges(), 1, reason: 'the other table keeps its deletion');
    });

    test('deleting a new row while another deletion waits writes no tombstone for the new row; a row written over a deleted key is known', () async {
      await items.saveAll([Item(id: 1, name: 'a'), Item(id: 3, name: 'c')]);
      await pushItems();
      await items.deleteById(1); // a tombstone is waiting
      await items.save(Item(id: 2, name: 'new')); // never pushed
      await items.save(Item(id: 1, name: 'again')); // the server still has key 1
      await items.deleteById(2);
      await items.deleteById(1);
      expect((await pushItems()).deleted.toSet(), {1}, reason: 'the server knows 1 (deleting it again must tell), not 2');
    });
  });

  group('watchSyncStatus', () {
    test('starts with the last sync, and repeats a state only when it changes', () async {
      final DateTime serverTime = DateTime.utc(2026, 3, 4, 5, 6, 7);
      await items.syncWithServer(strategy: FluentSyncStrategy.pull, onPull: (q) async => FluentPullResult(serverTime: serverTime));
      final List<FluentSyncStatus> seen = [];
      final StreamSubscription<FluentSyncStatus> sub = items.watchSyncStatus(coalesce: const Duration(milliseconds: 5)).listen(seen.add);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(seen.single.pending, 0);
      expect(seen.single.lastSyncedAt, isNotNull, reason: 'the sync that just ran');
      await items.save(Item(id: 1, name: 'a'));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(seen.last.pending, 1);
      final int before = seen.length;
      await items.save(Item(id: 1, name: 'b')); // still one change waiting: the same state
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(seen.length, before, reason: 'equal states are not repeated');
      await sub.cancel();
    });
  });
}
