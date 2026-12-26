// Sync engine 2, phase 1: every row knows since when it waits to be sent (`sync_changed_at`, kept in the statement
// that raises `sync_version`: no extra statement per write), and every push leaves a record per row / deletion in
// `__fluent_outbox`: attempts, status, error, when it was sent and how long it waited.
@Timeout(Duration(seconds: 30))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/query_counter.dart';

class Item extends FluentStorable with FluentSoftDeletable {
  Item({this.id, required this.name});

  final int? id;
  final String name;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};
}

class ItemProvider extends FluentProvider<Item> with FluentSyncable<Item> {
  @override
  String get tableName => 'items';

  @override
  Item get modelSample => Item(name: '');

  @override
  Item fromJson(Map<String, dynamic> json) {
    expect(json.containsKey('sync_changed_at'), isFalse, reason: 'bookkeeping columns never reach fromJson');
    return Item(id: json['id'] as int?, name: json['name'] as String);
  }
}

class Note extends FluentStorable {
  Note({this.id, required this.text});

  final int? id;
  final String text;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'text': text};
}

class NoteProvider extends FluentProvider<Note> with FluentSyncable<Note> {
  @override
  String get tableName => 'notes';

  @override
  Note get modelSample => Note(text: '');

  @override
  Note fromJson(Map<String, dynamic> json) => Note(id: json['id'] as int?, text: json['text'] as String);
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late ItemProvider items;
  late NoteProvider notes;
  final DateTime t0 = DateTime.utc(2026, 11, 21, 10);

  setUp(() async {
    db = FluentTestDb();
    items = ItemProvider();
    notes = NoteProvider();
    db.clock.set(t0);
    await db.open([items, notes]);
  });

  tearDown(() => db.close());

  Future<int?> changedAt(FluentProvider p, int id) async =>
      (await p.db.rawQuery('SELECT "sync_changed_at" AS c FROM "${p.tableName}" WHERE "id" = ?', [id])).single['c'] as int?;

  Future<List<Map<String, Object?>>> records(FluentProvider p) async => p.outboxRecords();

  Future<FluentPushResult<T>> accept<T extends FluentStorable>(FluentSyncBatch<T> b) async => const FluentPushResult.accepted();

  group('pending since', () {
    test('a local insert waits since its write; a second edit before the push keeps the first time', () async {
      await items.save(Item(id: 1, name: 'a'));
      expect(await changedAt(items, 1), t0.millisecondsSinceEpoch);
      db.clock.advance(const Duration(minutes: 5));
      await items.updateById(1, {'name': 'b'});
      expect(await changedAt(items, 1), t0.millisecondsSinceEpoch, reason: 'still the same wait: the first change is not sent');
    });

    test('after a push, the next local edit starts a new wait', () async {
      await items.save(Item(id: 1, name: 'a'));
      db.clock.advance(const Duration(minutes: 1));
      expect((await items.syncWithServer(strategy: FluentSyncStrategy.push, onPush: accept)).isSuccess, isTrue);
      db.clock.advance(const Duration(minutes: 1));
      await items.save(Item(id: 1, name: 'b'));
      expect(await changedAt(items, 1), t0.add(const Duration(minutes: 2)).millisecondsSinceEpoch);
    });

    test('rows received from the server do not wait (synced writes leave the time alone)', () async {
      await items.syncWithServer(
        strategy: FluentSyncStrategy.pull,
        onPull: (_) async => FluentPullResult(items: [Item(id: 7, name: 'server')]),
      );
      expect(await changedAt(items, 7), 0);
      expect(await items.pendingChanges(), 0);
    });

    test('soft delete, restore, updateWhere and updateFields start the wait like a save', () async {
      await items.syncWithServer(strategy: FluentSyncStrategy.pull, onPull: (_) async => FluentPullResult(items: [for (int i = 1; i <= 4; i++) Item(id: i, name: 's$i')]));
      db.clock.advance(const Duration(seconds: 10));
      final int now = FluentClock.millis;
      await items.deleteById(1);
      await items.updateWhere(FluentFilter.eq('id', 2), {'name': 'x'});
      await items.updateById(3, {'name': 'y'});
      expect([for (final int id in [1, 2, 3, 4]) await changedAt(items, id)], [now, now, now, 0]);
      await items.trash.restoreById(1);
      expect(await changedAt(items, 1), now, reason: 'still waiting since the delete');
    });

    test('the column is the library\'s: an update of it is refused, reads never show it', () async {
      await items.save(Item(id: 1, name: 'a'));
      await expectLater(items.updateById(1, {'sync_changed_at': 5}), throwsA(isA<FluentArgumentException>()));
      final List<Map<String, Object?>> maps = await items.findMaps();
      expect(maps.single.containsKey('sync_changed_at'), isFalse);
      expect((await items.findById(1))?.name, 'a');
    });

    test('a local write costs no extra statement', () async {
      final QueryCounter counter = await QueryCounter.install();
      await db.open([items, notes]); // opened again through the counter
      try {
        await items.saveAll([for (int i = 1; i <= 50; i++) Item(id: i, name: 'n$i')]);
        counter.reset();
        await items.saveAll([for (int i = 1; i <= 50; i++) Item(id: i, name: 'm$i')]);
        await items.updateWhere(FluentFilter.lte('id', 10), {'name': 'z'});
        expect(counter.statements, isNotEmpty, reason: 'the counter sees the statements');
        expect(counter.statements.where((s) => s.contains('__fluent_outbox')), isEmpty, reason: counter.statements.join('\n'));
      } finally {
        counter.uninstall();
      }
    });
  });

  group('push batches', () {
    test('each batch continues after the last key of the one before (a big push is linear, not quadratic)', () async {
      final QueryCounter counter = await QueryCounter.install();
      await db.open([items, notes]); // opened again through the counter
      await items.saveAll([for (int i = 1; i <= 1200; i++) Item(id: i, name: 'n$i')]);
      try {
        final List<int> sizes = [];
        await items.syncWithServer(strategy: FluentSyncStrategy.push, batchSize: 500, onPush: (b) async {
          sizes.add(b.changed.length);
          return const FluentPushResult.accepted();
        });
        expect(sizes, [500, 500, 200]);
        final List<String> reads = [for (final String s in counter.statements) if (s.contains('"sync_version" > "synced_version"') && s.contains('LIMIT')) s];
        expect(reads.length, greaterThanOrEqualTo(3), reason: counter.statements.where((s) => s.contains('sync_version')).take(6).join(' | '));
        expect(reads.skip(1).every((s) => s.contains('"id" > ?')), isTrue, reason: reads.join(' | '));
      } finally {
        counter.uninstall();
      }
      expect(await items.pendingChanges(), 0);
    });

    test('rows edited while a push runs wait for the next sync, refused rows for the app; nothing is lost', () async {
      await items.saveAll([for (int i = 1; i <= 30; i++) Item(id: i, name: 'n$i')]);
      int call = 0;
      await items.syncWithServer(strategy: FluentSyncStrategy.push, batchSize: 10, onPush: (b) async {
        if (call++ == 0) await items.save(Item(id: 2, name: 'edited during the push'));
        return FluentPushResult.accepted(rejected: [if (call == 2) 15]);
      });
      expect((await items.pendingChanges(), (await items.rejectedChanges()).single.model.id), (1, 15), reason: 'the edit of 2, and the refused 15');
      await items.retryRejected(keys: [15]);
      await items.syncWithServer(strategy: FluentSyncStrategy.push, batchSize: 10, onPush: (b) async => const FluentPushResult.accepted());
      expect(await items.pendingChanges(), 0);
    });
  });

  test('updating a push record searches the record index (a big push is linear)', () async {
    await db.close();
    final QueryCounter counter = await QueryCounter.install();
    await db.open([items, notes]); // opened again through the counter
    addTearDown(counter.uninstall);
    await items.saveAll([Item(id: 1, name: 'a'), Item(id: 2, name: 'b')]);
    await items.deleteById(2);
    counter.reset();
    await items.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (_) async => throw StateError('down'));
    await items.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (b) async => const FluentPushResult.accepted());
    final Set<String> updates = {for (final String s in counter.batchStatements) if (s.startsWith('UPDATE __fluent_outbox')) s};
    expect(updates, hasLength(greaterThanOrEqualTo(3)), reason: 'attempt, failure and success of a record');
    for (final String sql in updates) {
      final List<Object?> args = List<Object?>.filled('?'.allMatches(sql).length, 'x'); // a bound kind cannot use the partial index
      final String plan = (await items.db.rawQuery('EXPLAIN QUERY PLAN $sql', args)).map((r) => r['detail']).join(' | ');
      expect(plan, contains('__fluent_outbox_row'), reason: '$sql: $plan');
    }
  });

  group('push records', () {
    test('a successful push records each row as sent: one attempt, the wait, no error', () async {
      await items.saveAll([Item(id: 1, name: 'a'), Item(id: 2, name: 'b')]);
      db.clock.advance(const Duration(minutes: 3));
      expect((await items.syncWithServer(strategy: FluentSyncStrategy.push, onPush: accept)).pushed, 2);
      final List<Map<String, Object?>> r = await records(items);
      expect(r, hasLength(2));
      for (final Map<String, Object?> e in r) {
        expect(e['status'], 'sent');
        expect(e['attempts'], 1);
        expect(e['kind'], 'row');
        expect(e['created_at'], t0.millisecondsSinceEpoch);
        expect(e['sent_at'], t0.add(const Duration(minutes: 3)).millisecondsSinceEpoch);
        expect(e['waited_ms'], const Duration(minutes: 3).inMilliseconds);
        expect(e['last_error'], isNull);
      }
    });

    test('a failed push counts the attempt and keeps the error; the next success sends it with 2 attempts', () async {
      await items.save(Item(id: 1, name: 'a'));
      expect((await items.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (_) async => const FluentPushResult.failed('down'))).isSuccess, isFalse);
      Map<String, Object?> e = (await records(items)).single;
      expect(e['status'], 'failed');
      expect(e['attempts'], 1);
      expect('${e['last_error']}', contains('down'));
      expect(e['sent_at'], isNull);
      db.clock.advance(const Duration(seconds: 30));
      expect((await items.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (_) async => throw StateError('network'))).isSuccess, isFalse);
      e = (await records(items)).single;
      expect(e['attempts'], 2);
      expect('${e['last_error']}', contains('network'));
      db.clock.advance(const Duration(seconds: 30));
      expect((await items.syncWithServer(strategy: FluentSyncStrategy.push, onPush: accept)).isSuccess, isTrue);
      e = (await records(items)).single;
      expect(e['status'], 'sent');
      expect(e['attempts'], 3);
      expect(e['last_error'], isNull);
      expect(e['waited_ms'], const Duration(minutes: 1).inMilliseconds);
    });

    test('a row refused by the server is recorded as dead (rejected), the others as sent', () async {
      await items.saveAll([Item(id: 1, name: 'a'), Item(id: 2, name: 'b')]);
      await items.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (_) async => const FluentPushResult.accepted(rejected: [2]));
      final Map<Object?, Map<String, Object?>> byKey = {for (final Map<String, Object?> e in await records(items)) e['row_key']: e};
      expect(byKey['1']!['status'], 'sent');
      expect(byKey['2']!['status'], 'dead');
      expect('${byKey['2']!['last_error']}', contains('rejected'));
    });

    test('a new change after a sent record starts a new attempt count', () async {
      await items.save(Item(id: 1, name: 'a'));
      await items.syncWithServer(strategy: FluentSyncStrategy.push, onPush: accept);
      await items.save(Item(id: 1, name: 'b'));
      await items.syncWithServer(strategy: FluentSyncStrategy.push, onPush: accept);
      final Map<String, Object?> e = (await records(items)).single;
      expect(e['status'], 'sent');
      expect(e['attempts'], 1, reason: 'the second change is a new send');
    });

    test('a permanent delete is recorded as a deletion with its wait', () async {
      await notes.save(Note(id: 1, text: 'a'));
      await notes.syncWithServer(strategy: FluentSyncStrategy.push, onPush: accept);
      db.clock.advance(const Duration(minutes: 1));
      await notes.deleteById(1);
      db.clock.advance(const Duration(minutes: 2));
      await notes.syncWithServer(strategy: FluentSyncStrategy.push, onPush: accept);
      final Map<String, Object?> e = (await records(notes)).singleWhere((r) => r['kind'] == 'delete');
      expect(e['status'], 'sent');
      expect(e['waited_ms'], const Duration(minutes: 2).inMilliseconds);
    });

    test('a cancelled push leaves the records as they were before the call (counted, not failed)', () async {
      await items.save(Item(id: 1, name: 'a'));
      final FluentCancelToken token = FluentCancelToken();
      final FluentSyncResult<Item> result = await items.syncWithServer(
        strategy: FluentSyncStrategy.push,
        cancel: token,
        onPush: (_) async {
          token.cancel();
          return const FluentPushResult.accepted();
        },
      );
      expect(result.isCancelled, isTrue);
      final Map<String, Object?> e = (await records(items)).single;
      expect(e['status'], 'pending');
      expect(e['attempts'], 1);
      expect(await items.pendingChanges(), 1);
    });

    test('clearTable drops the records of the table', () async {
      await items.save(Item(id: 1, name: 'a'));
      await items.syncWithServer(strategy: FluentSyncStrategy.push, onPush: accept);
      expect(await records(items), isNotEmpty);
      await items.clearTable();
      expect(await records(items), isEmpty);
    });
  });
}
