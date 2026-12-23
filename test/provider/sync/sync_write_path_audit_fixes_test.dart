// dev.8 audit, write path of synced tables: sync tables looked up once for reads, "any tombstone?" as one index probe,
// the answer to a push only lands on records of its own attempt, pulls and cache refreshes prepare their rows once
// and before the transaction.
@Timeout(Duration(seconds: 30))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/query_counter.dart';

class Item extends FluentStorable {
  Item({this.id, required this.name});

  final int? id;
  String name;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};
}

class ItemProvider extends FluentProvider<Item> with FluentSyncable<Item> {
  @override
  String get tableName => 'items';

  @override
  Item get modelSample => Item(name: '');

  @override
  Item fromJson(Map<String, dynamic> json) => Item(id: json['id'] as int?, name: json['name'] as String);
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late ItemProvider items;
  late QueryCounter counter;

  setUp(() async {
    counter = await QueryCounter.install();
    db = FluentTestDb();
    items = ItemProvider();
    await db.open([items]);
    counter.reset();
  });

  tearDown(() async {
    await db.close();
    counter.uninstall();
  });

  List<String> schemaLooks() => [for (final String s in counter.statements) if (s.contains('sqlite_master')) s];

  group('reads on the main connection look the sync tables up once', () {
    test('pendingSyncCount: the first call looks once, every later call costs no schema statement', () async {
      expect(await items.pendingSyncCount(), 0);
      expect(schemaLooks(), hasLength(1), reason: 'the first read checks the tables');
      counter.reset();
      for (int i = 0; i < 3; i++) {
        expect(await items.pendingSyncCount(), 0);
      }
      expect(schemaLooks(), isEmpty, reason: 'known tables: no look at sqlite_master');
    });

    test('a write that checked the tables already makes the first read free too; lastPull and pendingSyncBatch share it', () async {
      await items.save(Item(id: 1, name: 'a'));
      await items.delete(Item(id: 1, name: 'a')); // the tombstone path asks for the tables
      counter.reset();
      await items.pendingSyncCount();
      await items.lastPull();
      await items.pendingSyncBatch();
      expect(schemaLooks(), isEmpty);
    });

  });

  group('"any tombstone?" is one index probe, not a count', () {
    test('saves of a table without tombstones probe with LIMIT 1 and never count the tombstones', () async {
      await items.saveAll([for (int i = 1; i <= 5; i++) Item(id: i, name: 'n$i')]);
      final List<String> tombstoneReads = [for (final String s in counter.statements) if (s.contains('__fluent_tombstones')) s];
      expect(tombstoneReads, isNotEmpty);
      expect(tombstoneReads, everyElement(contains('LIMIT 1')));
      expect(tombstoneReads.where((s) => s.contains('COUNT(*)')), isEmpty);
    });

    test('with tombstones: a row written again still drops its tombstone (the probe answers yes)', () async {
      await items.save(Item(id: 7, name: 'x'));
      await items.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (b) async => const FluentPushResult<Item>.accepted());
      await items.delete(Item(id: 7, name: 'x'));
      expect((await items.pendingSyncBatch()).tombstones, hasLength(1));
      await items.save(Item(id: 7, name: 'back'));
      expect((await items.pendingSyncBatch()).tombstones, isEmpty);
    });

    test('clearTable still reports the exact number of unsent deletions (it needs the count)', () async {
      await items.saveAll([Item(id: 1, name: 'a'), Item(id: 2, name: 'b')]);
      await items.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (b) async => const FluentPushResult<Item>.accepted());
      await items.deleteAll([Item(id: 1, name: 'a'), Item(id: 2, name: 'b')]);
      await items.clearTable();
      final FluentIssue issue = db.issues.firstWhere((i) => i.kind == FluentIssueKind.unsentChangesDiscarded);
      expect(issue.title, contains('2 local change(s)'));
    });
  });

  group('the answer to a push lands only on the records of its own attempt', () {
    Future<Map<String, Object?>> record() async => (await items.outboxRecords()).single;

    test('a record whose attempt already ended (back to pending after a cancel) is not marked by a late answer', () async {
      await items.save(Item(id: 1, name: 'v1'));
      final FluentSyncBatch<Item> batch = await items.pendingSyncBatch();
      await items.markSent(batch);
      expect((await record())['status'], 'sending');
      await items.recordPushFailed(batch, null); // the attempt ended: cancelled, the row waits again
      expect((await record())['status'], 'pending');
      await items.markPushed(batch); // its answer arrives anyway
      expect((await record())['status'], 'pending', reason: 'only records in flight take an answer');
    });

    test('a failed record is not turned into sent or rejected by an answer of an ended attempt', () async {
      await items.save(Item(id: 1, name: 'v1'));
      final FluentSyncBatch<Item> batch = await items.pendingSyncBatch();
      await items.markSent(batch);
      await items.recordPushFailed(batch, 'offline');
      await items.markPushed(batch, rejected: const [1]);
      final Map<String, Object?> r = await record();
      expect(r['status'], 'failed');
      expect(r['last_error'], 'offline');
    });

    test('a row edited while the push ran: its pushed version is recorded as sent', () async {
      await items.save(Item(id: 1, name: 'v1'));
      await items.syncWithServer(
        strategy: FluentSyncStrategy.push,
        onPush: (batch) async {
          await items.save(Item(id: 1, name: 'v2'));
          return const FluentPushResult<Item>.accepted();
        },
      );
      final Map<String, Object?> r = await record();
      expect(r['status'], 'sent');
      expect(await items.pendingSyncCount(), 1, reason: 'the edit waits for the next push');
    });

    test('refused rows of the attempt are failed, accepted ones sent; many rows stay one statement per chunk', () async {
      await items.saveAll([for (int i = 1; i <= 600; i++) Item(id: i, name: 'n$i')]);
      counter.reset();
      await items.syncWithServer(strategy: FluentSyncStrategy.push, batchSize: null, onPush: (b) async => const FluentPushResult<Item>.accepted(rejected: [3]));
      final List<Map<String, Object?>> records = await items.outboxRecords();
      expect(records.where((r) => r['status'] == 'sent'), hasLength(599));
      expect(records.where((r) => r['status'] == 'failed').single['last_error'], 'rejected by the server');
      final int recordUpdates = counter.batchStatements.where((s) => s.startsWith('UPDATE __fluent_outbox SET status = ')).length;
      expect(recordUpdates, lessThanOrEqualTo(4), reason: 'chunks of keys, not one statement per row');
    });
  });

  group('pulls and cache refreshes prepare their rows once, before the transaction', () {
    bool inTransaction() {
      int open = -1;
      int closed = -1;
      for (int i = 0; i < counter.statements.length; i++) {
        final String s = counter.statements[i];
        if (s.contains('BEGIN')) open = i;
        if (s.contains('COMMIT') || s.contains('ROLLBACK')) closed = i;
      }
      return open > closed;
    }

    test('applyPull builds each server row once (it was twice) and outside the transaction', () async {
      final List<Item> remote = [for (int i = 1; i <= 50; i++) Item(id: i, name: 'r$i')];
      int outside = 0;
      final List<Item> watched = [
        for (final Item r in remote) _Watched(r, () => inTransaction() ? null : outside++),
      ];
      await items.applyPull(const FluentPullResult<Item>(), remote: watched);
      // Prepared once before the transaction; inside, only the key hand-back reads buildJson (it prepared all rows twice).
      expect(outside, 50);
      expect(await items.count(), 50);
      expect(await items.pendingSyncCount(), 0, reason: 'stored as synced');
    });

    test('replaceLocally builds each row once and outside the transaction; busy rows are still kept', () async {
      await items.save(Item(id: 1, name: 'local change'));
      int outside = 0;
      int inside = 0;
      await items.replaceLocally(FluentFilter.empty, [
        for (int i = 1; i <= 20; i++) _Watched(Item(id: i, name: 'server $i'), () => inTransaction() ? inside++ : outside++),
      ]);
      expect(outside, 20, reason: 'prepared once, before the transaction');
      expect(inside, 19, reason: 'only the key hand-back of the 19 written rows');
      expect((await items.findById(1))!.name, 'local change', reason: 'a row with an unsent change keeps it');
      expect((await items.findById(2))!.name, 'server 2');
    });

    test('a pull of nothing and a refresh with no rows still work', () async {
      expect((await items.applyPull(const FluentPullResult<Item>(), remote: const [])).pulled, 0);
      await items.replaceLocally(FluentFilter.empty, const []);
      expect(await items.count(), 0);
    });
  });
}

/// [inner] whose `buildJson` calls [onBuild] first (to see whether a transaction is open at that moment).
class _Watched extends Item {
  _Watched(Item inner, this.onBuild) : super(id: inner.id, name: inner.name);

  final void Function() onBuild;

  @override
  Map<String, dynamic> buildJson() {
    onBuild();
    return super.buildJson();
  }
}
