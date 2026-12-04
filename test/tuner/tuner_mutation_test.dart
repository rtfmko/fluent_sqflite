// Tuner switches and edges found missing by mutation testing.
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState, WidgetsBinding;
import 'package:flutter_test/flutter_test.dart';

import '../helpers/faults.dart';
import '../helpers/schema_models.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpFluentTests();

  late FluentTestDb db;
  late DynamicProvider users;
  final List<FluentLogRecord> records = [];

  Future<void> open(FluentTuning tuning, {FluentDbConfig config = const FluentDbConfig(), bool persistent = false}) async {
    records.clear();
    FluentDb.setupLogging(console: false, onRecord: records.add, level: FluentLogLevel.debug, enabled: true);
    db = FluentTestDb(name: 'tunermut_${DateTime.now().microsecondsSinceEpoch}', persistent: persistent);
    users = DynamicProvider('users', () => [FluentDbColumn.integer('id'), FluentDbColumn.text('status'), FluentDbColumn.integer('age')]);
    await db.open([users], config: config, fluentConfig: FluentConfig(diagnostics: FluentDiagnostics(tuning: tuning)));
    await pumpEventQueue();
  }

  tearDown(() async {
    FluentTuner.refreshRateProbe = null;
    FluentLog.reset();
    FluentDb.setupLogging(enabled: false);
    await db.close();
  });

  Iterable<FluentIssue> issues(FluentIssueKind kind) => db.issues.where((i) => i.kind == kind && i.subject != 'readConnections');

  Iterable<String> debug(String tag) => [for (final FluentLogRecord r in records) if (r.level == FluentLogLevel.debug && (r.tag ?? '').startsWith('FluentTuner:$tag')) r.message];

  Future<void> until(bool Function() done) async {
    for (int i = 0; i < 200 && !done(); i++) {
      await db.settle();
    }
    expect(done(), isTrue, reason: 'it never happened');
  }

  group('the app is observed when one lever needs it', () {
    test('only the memory lever: memory pressure from the binding is handled', () async {
      await open(const FluentTuning(memory: true));
      WidgetsBinding.instance.handleMemoryPressure();
      await until(() => issues(FluentIssueKind.tuned).any((i) => i.subject == 'memory'));
      expect(await users.rawQuery('PRAGMA cache_size'), [
        {'cache_size': -FluentTuner.lowMemoryCacheKib},
      ]);
    });

    test('only the background lever: the lifecycle from the binding defers the maintenance', () async {
      await open(const FluentTuning(background: true));
      WidgetsBinding.instance.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await until(() => FluentTuner().defersMaintenance(users.dbName));
      WidgetsBinding.instance.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await until(() => !FluentTuner().defersMaintenance(users.dbName));
    });

    test('only the checkpoint lever: going to the background merges the log', () async {
      await open(const FluentTuning(checkpoints: true));
      WidgetsBinding.instance.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await until(() => debug('checkpoints').isNotEmpty);
      expect(debug('checkpoints'), ['PRAGMA wal_checkpoint(TRUNCATE) on "${users.dbName}"']);
    });
  });

  group('lifecycle states', () {
    for (final AppLifecycleState state in [AppLifecycleState.paused, AppLifecycleState.hidden, AppLifecycleState.detached]) {
      test('${state.name} is the background', () async {
        await open(FluentTuning.full);
        await FluentTuner().handleLifecycle(state);
        await pumpEventQueue();
        expect(FluentTuner().defersMaintenance(users.dbName), isTrue);
        expect(debug('background'), hasLength(1));
      });
    }

    test('inactive is not the background and does not bring the page cache back; resumed does', () async {
      await open(FluentTuning.full);
      await FluentTuner().handleMemoryPressure();
      await pumpEventQueue();
      expect((await users.rawQuery('PRAGMA cache_size')).single.values.single, -FluentTuner.lowMemoryCacheKib);
      await FluentTuner().handleLifecycle(AppLifecycleState.inactive);
      await pumpEventQueue();
      expect(FluentTuner().defersMaintenance(users.dbName), isFalse);
      expect((await users.rawQuery('PRAGMA cache_size')).single.values.single, -FluentTuner.lowMemoryCacheKib, reason: 'the app may still be short of memory');
      await FluentTuner().handleLifecycle(AppLifecycleState.resumed);
      await pumpEventQueue();
      expect((await users.rawQuery('PRAGMA cache_size')).single.values.single, isNot(-FluentTuner.lowMemoryCacheKib));
    });

    test('the page cache comes back at the size the database was configured with', () async {
      await open(FluentTuning.full, config: FluentDbConfig(cacheSize: SQLiteCacheSize.kiloBytes(4096)));
      expect((await users.rawQuery('PRAGMA cache_size')).single.values.single, -4096);
      await FluentTuner().handleMemoryPressure();
      await pumpEventQueue();
      await FluentTuner().handleLifecycle(AppLifecycleState.resumed);
      await pumpEventQueue();
      expect((await users.rawQuery('PRAGMA cache_size')).single.values.single, -4096);
    });
  });

  group('checkpoints', () {
    test('the checkpointEveryWrites-th write of an idle database merges the log, the one before does not', () async {
      await open(FluentTuning.full);
      for (int i = 0; i < FluentTuner.checkpointEveryWrites - 1; i++) {
        FluentTuner().onWrite(users.dbName);
      }
      await pumpEventQueue();
      expect(debug('checkpoints'), isEmpty);
      FluentTuner().onWrite(users.dbName);
      await until(() => debug('checkpoints').isNotEmpty);
      expect(debug('checkpoints'), ['PRAGMA wal_checkpoint(PASSIVE) on "${users.dbName}"']);
    });
  });

  group('frame budget', () {
    test('a display of 60 Hz keeps the configured budget and reports nothing', () async {
      await open(FluentTuning.full);
      FluentTuner.refreshRateProbe = () => 60;
      expect(FluentTuner().frameBudget(FluentConfig(diagnostics: FluentDiagnostics(tuning: FluentTuning.full))), const FluentConfig().frameBudget);
      await pumpEventQueue();
      expect(issues(FluentIssueKind.tuned).where((i) => i.subject == 'frameBudget'), isEmpty);
    });
  });

  group('automatic indexes', () {
    test('the cost of the read is measured again once its index exists', () async {
      await open(FluentTuning.full);
      final FluentTask task = FluentTask(
        table: users.tableName,
        dbName: users.dbName,
        action: FluentDbAction.find,
        helper: TableHelper(where: '"status" = ?', whereArgs: const ['a'], shape: '"status" = ? /* forget */'),
      );
      FluentTableStatsTracker().record(task, 40);
      expect(FluentDb.queryStats(dbKey: db.key).queries.where((c) => c.shape.contains('forget')), isNotEmpty);
      FluentTuner().proposeIndex(task, users, const ['status']);
      await until(() => issues(FluentIssueKind.tuned).isNotEmpty);
      expect(FluentDb.queryStats(dbKey: db.key).queries.where((c) => c.shape.contains('forget')), isEmpty, reason: 'the old, slower measurements would judge the index');
    });

    test('an index that could not be created gives its slot back and does not block another read of the same columns', () async {
      final FaultyDatabaseFactory faults = await FaultyDatabaseFactory.install();
      try {
        await open(const FluentTuning(indexes: true, maxIndexes: 1));
        FluentTask read({String? orderBy}) => FluentTask(
          table: users.tableName,
          dbName: users.dbName,
          action: FluentDbAction.find,
          helper: TableHelper(where: '"status" = ?', whereArgs: const ['a'], shape: '"status" = ?', orderBy: orderBy),
        );
        faults.failWhere((c) => c.matches('CREATE INDEX'), times: 1);
        FluentTuner().proposeIndex(read(), users, const ['status']);
        await until(() => issues(FluentIssueKind.tuningReverted).isNotEmpty);
        expect(await users.rawQuery("SELECT name FROM sqlite_master WHERE type = 'index' AND name LIKE 'fluent_auto_%'"), isEmpty);

        FluentTuner().proposeIndex(read(orderBy: 'age'), users, const ['status']);
        await until(() => issues(FluentIssueKind.tuned).isNotEmpty);
        expect((await users.rawQuery("SELECT name FROM sqlite_master WHERE type = 'index' AND name LIKE 'fluent_auto_%'")).map((r) => r['name']), ['fluent_auto_users_status']);
      } finally {
        faults.heal();
        await db.close();
        faults.uninstall();
      }
    });
    test('a read with no column to index proposes nothing: no index, no failure report', () async {
      await open(FluentTuning.full);
      final FluentTask task = FluentTask(
        table: users.tableName,
        dbName: users.dbName,
        action: FluentDbAction.find,
        helper: TableHelper(where: '"status" = ?', whereArgs: const ['a'], shape: '"status" = ?'),
      );
      FluentTuner().proposeIndex(task, users, const []);
      await db.settle();
      expect(issues(FluentIssueKind.tuned), isEmpty);
      expect(issues(FluentIssueKind.tuningReverted), isEmpty);
      expect(await users.rawQuery("SELECT name FROM sqlite_master WHERE type = 'index' AND name LIKE 'fluent_auto_%'"), isEmpty);
    });
  });
}
