// The cost model's change bookkeeping and measured hints at their boundaries, found missing by mutation testing.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  setUpFluentTests();

  final FluentTableStatsTracker tracker = FluentTableStatsTracker();

  setUp(() {
    tracker.forget();
    tracker.dirtyDatabases.toList().forEach(tracker.takeChanges);
  });

  tearDown(() {
    tracker.forget();
    tracker.dirtyDatabases.toList().forEach(tracker.takeChanges);
  });

  FluentTask task(String db, String table, {FluentDbAction action = FluentDbAction.find, String where = '"a" = ?', Object? data}) => FluentTask(
    table: table,
    dbName: db,
    action: action,
    data: data,
    helper: TableHelper(where: where, whereArgs: const [1], shape: where),
  );

  group('changes waiting to be written', () {
    test('takeChanges gives the shapes of one database only; the others keep waiting', () {
      tracker.record(task('stats_a', 't1'), 5);
      tracker.record(task('stats_b', 't1'), 5);
      expect(tracker.hasChanges, isTrue);
      expect(tracker.dirtyDatabases, {'stats_a', 'stats_b'});
      final changes = tracker.takeChanges('stats_a');
      expect(changes.upserts, hasLength(1));
      expect(changes.upserts.single['tbl'], 't1');
      expect(tracker.dirtyDatabases, {'stats_b'});
      expect(tracker.takeChanges('stats_b').upserts, hasLength(1));
      expect(tracker.hasChanges, isFalse);
    });

    test('forgetting a shape removes it from the pending writes and queues its delete; a failed write puts both back', () {
      final FluentTask t = task('stats_a', 't1');
      tracker.record(t, 5);
      tracker.takeChanges('stats_a');
      expect(tracker.hasChanges, isFalse);
      tracker.forget(db: 'stats_a');
      expect(tracker.hasChanges, isTrue, reason: 'the delete is still to be written');
      final changes = tracker.takeChanges('stats_a');
      expect(changes.deletes, hasLength(1));
      expect(tracker.hasChanges, isFalse);
      tracker.restoreChanges('stats_a', changes);
      expect(tracker.takeChanges('stats_a').deletes, hasLength(1), reason: 'the next flush retries the delete');

      tracker.record(t, 5);
      final pending = tracker.takeChanges('stats_a');
      tracker.restoreChanges('stats_a', pending);
      expect(tracker.takeChanges('stats_a').upserts, hasLength(1), reason: 'the next flush retries the upsert');
    });

    test('forgetting one table of one database leaves the same table name of another database', () {
      tracker.record(task('stats_a', 't1'), 5);
      tracker.record(task('stats_b', 't1'), 5);
      tracker.record(task('stats_a', 't2'), 5);
      tracker.forget(db: 'stats_a', table: 't1');
      expect({for (final FluentQueryCost c in tracker.costs()) '${c.database}/${c.table}'}, {'stats_b/t1', 'stats_a/t2'});
      tracker.forget(table: 't1');
      expect({for (final FluentQueryCost c in tracker.costs()) '${c.database}/${c.table}'}, {'stats_a/t2'});
    });
  });

  group('measured hints', () {
    void measure(FluentTask t, int ms, [int times = FluentTableStatsTracker.minSamples]) {
      for (int i = 0; i < times; i++) {
        tracker.record(t, ms);
      }
    }

    Iterable<FluentIssueKind> kinds() => tracker.measuredHints().map((h) => h.kind);

    test('a read average at the slow limit counts, one under it does not', () {
      measure(task('stats_a', 't1'), FluentAnalyzer.slowReadMs - 1);
      expect(kinds(), isEmpty);
      tracker.forget();
      measure(task('stats_a', 't1'), FluentAnalyzer.slowReadMs);
      expect(kinds(), contains(FluentIssueKind.bigRead));
    });

    test('deep relation loading is its own hint; a lazy read at the normal depth is just a big read', () {
      final FluentTask deep = FluentTask(table: 't1', dbName: 'stats_a', action: FluentDbAction.find, maxDepth: 3, helper: TableHelper(where: '"a" = ?', whereArgs: const [1], shape: '"a" = ?'));
      final FluentTask lazy = FluentTask(table: 't2', dbName: 'stats_a', action: FluentDbAction.find, ignoreLazy: true, helper: TableHelper(where: '"a" = ?', whereArgs: const [1], shape: '"a" = ?'));
      measure(deep, FluentAnalyzer.slowReadMs + 50);
      measure(lazy, FluentAnalyzer.slowReadMs + 50);
      final Map<String, FluentIssueKind> byTable = {for (final FluentIssue h in tracker.measuredHints()) h.table!: h.kind};
      expect(byTable, {'t1': FluentIssueKind.relations, 't2': FluentIssueKind.bigRead});
    });

    test('single saves add up to the batching hint only from 200 measured saves of at least 2 ms, and only for saves', () {
      final FluentTask save = task('stats_a', 't1', action: FluentDbAction.save);
      measure(save, 3, 199);
      expect(kinds(), isNot(contains(FluentIssueKind.saveLoop)));
      measure(save, 3, 1);
      expect(kinds().where((k) => k == FluentIssueKind.saveLoop), hasLength(1));

      tracker.forget();
      measure(save, 2, 200);
      expect(kinds().where((k) => k == FluentIssueKind.saveLoop), hasLength(1), reason: '2 ms per save is the limit, and it counts');

      tracker.forget();
      measure(save, 1, 300);
      expect(kinds(), isNot(contains(FluentIssueKind.saveLoop)), reason: 'cheap saves are fine');

      tracker.forget();
      measure(task('stats_a', 't1', action: FluentDbAction.update), 3, 300);
      expect(kinds(), isNot(contains(FluentIssueKind.saveLoop)), reason: 'only saves');
    });
  });
}
