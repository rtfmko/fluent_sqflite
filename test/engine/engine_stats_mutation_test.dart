// The scheduler counters of the engine, found missing by mutation testing, round 2.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/schema_models.dart';

void main() {
  setUpFluentTests();

  // The counters belong to the engine of the process: other test files of the same process (a device run) leave calls
  // in them, so they are set back to zero first.
  test('statistics of an engine that started nothing report no wait (not NaN)', () {
    FluentEngine().resetCounters();
    final FluentEngineStats stats = FluentDb.engineStats();
    expect(stats.completed, 0);
    expect(stats.averageWaitMs, 0);
    expect(stats.maxWaitMs, 0);
  });

  test('the engine statistics report how long calls waited before they started', () async {
    int now = 0;
    FluentEngine.clock = () => now;
    final FluentTestDb db = FluentTestDb(name: 'es_${DateTime.now().microsecondsSinceEpoch}');
    final DynamicProvider items = DynamicProvider('es_items', () => [FluentDbColumn.primary(), FluentDbColumn.text('t')]);
    try {
      await db.open([items]);
      await FluentDb.pauseQueue(dbKey: db.key);
      final Future<bool> read = items.exists(1);
      now += 400;
      FluentDb.resumeQueue(dbKey: db.key);
      await read.timeout(const Duration(seconds: 5));
      final FluentEngineStats stats = FluentDb.engineStats();
      expect(stats.maxWaitMs, greaterThanOrEqualTo(400));
      expect(stats.averageWaitMs, greaterThan(0));
      expect(stats.averageWaitMs, lessThanOrEqualTo(stats.maxWaitMs));
    } finally {
      FluentEngine.clock = null;
      FluentDb.resumeQueue();
      await db.close();
    }
  });
}
