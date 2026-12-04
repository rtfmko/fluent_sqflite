// The order in which waiting reads of one database start: priority, then weight, then arrival, all aged by waiting.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/schema_models.dart';

const Duration _limit = Duration(seconds: 5);

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late DynamicProvider items;
  int now = 0;

  setUp(() async {
    now = 0;
    FluentEngine.clock = () => now;
    db = FluentTestDb(name: 'ro_${DateTime.now().microsecondsSinceEpoch}');
    items = DynamicProvider('ro_items', () => [FluentDbColumn.primary(), FluentDbColumn.text('t')]);
    await db.open([items]);
    await items.saveAll([items.row({'t': 'a'}), items.row({'t': 'b'})]);
  });

  tearDown(() async {
    FluentEngine.clock = null;
    FluentDb.resumeQueue();
    await db.close();
  });

  /// Starts the calls (in this order) behind a paused queue and returns the order in which they completed.
  Future<List<String>> run(Map<String, Future<Object?> Function()> calls, {void Function(String name)? afterQueued}) async {
    final List<String> order = [];
    await FluentDb.pauseQueue(dbKey: db.key);
    final List<Future<void>> all = [];
    for (final MapEntry<String, Future<Object?> Function()> e in calls.entries) {
      all.add(e.value().then((_) => order.add(e.key)));
      afterQueued?.call(e.key);
    }
    FluentDb.resumeQueue(dbKey: db.key);
    await Future.wait(all).timeout(_limit);
    return order;
  }

  test('of two reads with the same priority the lighter one starts first, whatever the call order', () async {
    final List<String> order = await run({'count': () => items.count(), 'exists': () => items.exists(1)});
    expect(order, ['exists', 'count']);
  });
}
