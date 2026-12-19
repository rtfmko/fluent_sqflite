// A state push records one attempt per row / deletion before it sends (`_recordAttempt`): one UPDATE per chunk of records
// (CASE lists carry each record's version and pending-since) instead of one per record. Every chunk size must leave the
// outbox exactly as the one-by-one form did, whatever the number of records, a retry or a change after a sent push.
@Timeout(Duration(seconds: 60))
library;

import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

class Item extends FluentStorable {
  Item({this.id, required this.status});
  final int? id;
  final String status;
  @override
  Map<String, dynamic> buildJson() => {'id': id, 'status': status};
}

class ItemProvider extends FluentProvider<Item> with FluentSyncable<Item> {
  @override
  String get tableName => 'items';
  @override
  Item get modelSample => Item(status: '');
  @override
  Item fromJson(Map<String, dynamic> json) => Item(id: json['id'] as int?, status: json['status'] as String);
}

void main() {
  setUpFluentTests();
  int counter = 0;

  /// The outbox after: [rows] saved, a push that fails, a second push that fails (an attempt more), a push that succeeds,
  /// an edit of the first two rows and a deletion of the third, and a push that fails again.
  Future<List<String>> scenario(int perUpdate, int rows) async {
    final FluentTestDb db = FluentTestDb(name: 'push_attempts_${counter++}', persistent: true);
    final ItemProvider p = ItemProvider();
    db.clock.set(DateTime.utc(2026)); // the same times in every run
    await db.open([p]);
    FluentProviderInternals.attemptsPerUpdate = perUpdate;
    addTearDown(() => FluentProviderInternals.attemptsPerUpdate = 0);
    Future<void> push({bool fail = false}) async {
      try {
        await p.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (b) async => fail ? throw const SocketException('down') : const FluentPushResult.accepted());
      } on Object {
        // the failure is the point
      }
    }

    await p.saveAll([for (int i = 1; i <= rows; i++) Item(id: i, status: 'a')]);
    await push(fail: true);
    db.clock.advance(const Duration(seconds: 5));
    await push(fail: true);
    await push();
    if (rows >= 3) {
      db.clock.advance(const Duration(seconds: 5));
      await p.save(Item(id: 1, status: 'b'));
      await p.save(Item(id: 2, status: 'b'));
      await p.delete(Item(id: 3, status: 'a'));
      await push(fail: true);
    }
    final List<Map<String, Object?>> out = await p.db.rawQuery('SELECT kind, row_key, route, status, attempts, created_at, version, last_error FROM __fluent_outbox ORDER BY kind, CAST(row_key AS INTEGER), row_key');
    await db.close();
    return [for (final Map<String, Object?> r in out) r.values.join('|')];
  }

  for (final int rows in [0, 1, 2, 3, 7]) {
    test('$rows row(s): the merged UPDATE leaves the outbox as the one-by-one form does (also in chunks of 2 and 3)', () async {
      final List<String> single = await scenario(1, rows);
      expect(await scenario(0, rows), single);
      expect(await scenario(2, rows), single);
      expect(await scenario(3, rows), single);
      if (rows == 3) {
        // Absolute values (the comparison above only proves the chunk sizes agree): the third row failed three times and was
        // sent, so its record stays; the two edited rows start a new count (attempts 1) with the time of their edit as
        // pending-since; the deletion has its own record, no version.
        final int base = DateTime.utc(2026).millisecondsSinceEpoch;
        expect(single, [
          'delete|3|state|failed|1|${base + 10000}|null|SocketException: down',
          'row|1|state|failed|1|${base + 10000}|2|SocketException: down',
          'row|2|state|failed|1|${base + 10000}|2|SocketException: down',
          'row|3|state|sent|3|$base|1|null',
        ]);
      }
      if (rows >= 3) {
        expect(single.where((r) => r.startsWith('delete|')), hasLength(1), reason: 'the deletion has its record: $single');
        expect(single.where((r) => r.startsWith('row|')).map((r) => r.split('|')[4]), contains('3'), reason: 'a row that failed three times counts three attempts: $single');
      }
    });
  }

  test('a full chunk and one more record: every record of the variable limit is updated, none twice', () async {
    final int perUpdate = FluentProviderInternals.attemptsPerUpdate == 0 ? (900 - 2) ~/ 5 : 0; // the default chunk (a full one is 179 records)
    for (final int rows in [perUpdate - 1, perUpdate, perUpdate + 1, perUpdate * 2 + 1]) {
      final FluentTestDb db = FluentTestDb(name: 'push_attempts_full_${counter++}', persistent: true);
      final ItemProvider p = ItemProvider();
      await db.open([p]);
      await p.saveAll([for (int i = 1; i <= rows; i++) Item(id: i, status: 'a')]);
      try {
        await p.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (b) async => throw const SocketException('down'));
      } on Object {
        // the failure is the point
      }
      final List<Map<String, Object?>> out = await p.db.rawQuery("SELECT attempts, COUNT(*) AS n FROM __fluent_outbox WHERE kind = 'row' GROUP BY attempts");
      expect(out.map((r) => (r['attempts'], r['n'])).toList(), [(1, rows)], reason: 'rows $rows');
      await db.close();
    }
  });
}
