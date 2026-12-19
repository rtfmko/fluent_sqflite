// Engine fixes and the regression tests of the engine audits (dev.8: engine_audit2, engine_audit_fixes and engine_dev34_audit_fixes
// were merged in; each keeps its tests as a group of its own name).
@Timeout(Duration(seconds: 30))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';

import '../helpers/relation_models.dart';
import '../helpers/schema_models.dart';

/// Users whose reads remember the zone they ran in, the order of the rows they mapped and the engine's active reads.
class ProbeProvider extends DynamicProvider {
  ProbeProvider() : super('users', () => [FluentDbColumn.integer('id'), FluentDbColumn.text('email', isUnique: true), FluentDbColumn.text('name')]);

  Zone? readZone;
  final List<Object?> mapped = [];
  int? activeReadsSeen;

  /// Busy time per built row (a slow save).
  Duration slowBuild = Duration.zero;

  @override
  DynamicModel fromJson(Map<String, dynamic> json) {
    readZone ??= Zone.current;
    mapped.add(json['name']);
    activeReadsSeen = FluentEngine().stats.activeReads;
    return super.fromJson(json);
  }

  @override
  DynamicModel row(Map<String, dynamic> values) => _SlowModel(this, values);
}

class _SlowModel extends DynamicModel {
  _SlowModel(this.provider, Map<String, dynamic> values) : super(provider.spec, values: values);

  final ProbeProvider provider;

  @override
  Map<String, dynamic> buildJson() {
    if (provider.slowBuild > Duration.zero) {
      final Stopwatch sw = Stopwatch()..start();
      while (sw.elapsed < provider.slowBuild) {}
    }
    return super.buildJson();
  }
}

const Duration _limit = Duration(seconds: 5);

void main() {
  setUpFluentTests();

  // Engine fixes: transaction scopes end with their transaction, tasks start from a clean zone, merged saves keep
  // separate calls on the same row apart, nested writes are atomic, pause / shutdown / tuner / stats edge cases.
  group('engine_fixes', () {
    late FluentTestDb db;
    late ProbeProvider users;

    Future<void> open({bool persistent = false, FluentConfig config = const FluentConfig()}) async {
      db = FluentTestDb(name: 'fix_${DateTime.now().microsecondsSinceEpoch}', persistent: persistent);
      users = ProbeProvider();
      await db.open([users], fluentConfig: config);
    }

    tearDown(() async {
      FluentEngine.clock = null;
      await db.close();
    });

    DynamicModel u(int id, String? email, String? name) => users.row({'id': id, 'email': email, 'name': name});

    /// Holds the database's write slot until the returned completer completes: calls made meanwhile queue up.
    Future<(Completer<void>, Future<void>)> hold() async {
      final Completer<void> started = Completer<void>();
      final Completer<void> release = Completer<void>();
      final Future<void> done = FluentDb.transaction(() async {
        started.complete();
        await release.future;
      });
      await started.future;
      return (release, done);
    }

    Future<String?> nameOf(int id) async => (await users.rawQuery('SELECT name FROM users WHERE id = ?', arguments: [id])).firstOrNull?['name'] as String?;

    group('E2 transaction scope ends with the transaction', () {
      test('a save started after the commit by code created inside the transaction runs on its own', () async {
        await open();
        final Completer<void> gate = Completer<void>();
        late Future<FluentSaveResult> later;
        await FluentDb.transaction(() async {
          await users.save(u(1, 'a@x', 'A'));
          later = gate.future.then((_) => users.save(u(2, 'b@x', 'B')));
        });
        gate.complete();
        expect((await later).saved, 1);
        expect(await users.count(), 2);
      });

      test('inside the transaction the scope is still seen; after it, pauseQueue is not refused', () async {
        await open();
        final Completer<void> gate = Completer<void>();
        late Future<void> paused;
        await FluentDb.transaction(() async {
          expect(FluentTransactionScope.of(users.dbName), isNotNull);
          paused = gate.future.then((_) {
            expect(FluentTransactionScope.of(users.dbName), isNull);
            return FluentDb.pauseQueue();
          });
        });
        gate.complete();
        await paused;
        FluentDb.resumeQueue();
        expect(db.issues.where((i) => i.kind == FluentIssueKind.ignoredCall), isEmpty);
      });
    });

    group('E3 tasks start from a clean zone', () {
      test('a write made by code continuing from a pooled read task uses the main connection', () async {
        await open(persistent: true);
        await users.save(u(1, 'a@x', 'A'));
        users.readZone = null;
        await users.findAll();
        final Zone zone = users.readZone!;
        expect(zone.run(() => FluentReadScope.of(users.dbName)), isNotNull, reason: 'the read ran on the pool');
        // execute runs on the task's executor (a save opens its own transaction on the main connection).
        expect(await zone.run(() => users.execute('UPDATE users SET name = ? WHERE id = 1', arguments: ['B'])), 1);
        final FluentSaveResult saved = await zone.run(() => users.save(u(2, 'b@x', 'B')));
        expect(saved.saved, 1);
        expect(await nameOf(1), 'B');
      });

      test('the tuner creates its automatic index from a read task with a read pool', () async {
        await open(persistent: true, config: const FluentConfig(diagnostics: FluentDiagnostics.auto));
        await users.save(u(1, 'a@x', 'A'));
        users.readZone = null;
        await users.findAll();
        final FluentTask task = FluentTask(table: 'users', dbName: users.dbName, action: FluentDbAction.find, helper: TableHelper(where: '"name" = ?', whereArgs: ['a'], shape: '"name" = ?'));
        users.readZone!.run(() => FluentTuner().proposeIndex(task, users, const ['name']));
        await db.settle();
        final List<String> indexes = [for (final r in await users.rawQuery("SELECT name FROM sqlite_master WHERE type = 'index'")) r['name']! as String];
        expect(indexes, contains('fluent_auto_users_name'));
        expect(db.issues.where((i) => i.kind == FluentIssueKind.tuningReverted), isEmpty);
      });
    });

    group('E4 / W10 merged saves', () {
      test('two patches of one row queued together both apply, each with its own outcome', () async {
        await open();
        await users.save(u(1, 'a@x', 'old'));
        final (Completer<void> release, Future<void> done) = await hold();
        final Future<FluentSaveResult> first = users.save(u(1, null, 'new'), strategy: FluentSaveStrategy.patch);
        final Future<FluentSaveResult> second = users.save(u(1, 'b@x', null), strategy: FluentSaveStrategy.patch);
        release.complete();
        await done;
        expect((await first).updated, 1);
        expect((await second).updated, 1);
        expect(await nameOf(1), 'new');
        expect((await users.rawQuery('SELECT email FROM users WHERE id = 1')).single['email'], 'b@x');
      });

      test('saves sharing a conflictOn value are not merged; other adjacent saves still are', () async {
        await open();
        final (Completer<void> release, Future<void> done) = await hold();
        final int merged = FluentDb.engineStats().mergedSaves;
        final Future<FluentSaveResult> a = users.save(u(5, 'z@x', 'first'), conflictOn: const ['email']);
        final Future<FluentSaveResult> b = users.save(u(6, 'z@x', 'second'), conflictOn: const ['email']);
        final Future<FluentSaveResult> c = users.save(u(7, 'y@x', 'third'), conflictOn: const ['email']);
        release.complete();
        await done;
        expect((await a).inserted, 1);
        expect((await b).updated, 1);
        expect((await c).inserted, 1);
        expect(await users.count(), 2);
        expect(FluentDb.engineStats().mergedSaves - merged, 2, reason: 'b and c are merged, a stays alone');
      });

      test('a merged batch shares its time by item count', () async {
        await open();
        users.slowBuild = const Duration(milliseconds: 10);
        FluentQueryCost saveCost() => FluentDb.queryStats(table: 'users').queries.firstWhere((FluentQueryCost c) => c.action == 'save');
        await users.saveAll([u(11, '11@x', 'a'), u(12, '12@x', 'b'), u(13, '13@x', 'c'), u(14, '14@x', 'd')]);
        final double perRow = saveCost().averageMs;
        FluentDb.forgetQueryStats();

        final (Completer<void> release, Future<void> done) = await hold();
        final List<Future<FluentSaveResult>> saves = [users.save(u(1, '1@x', 'a')), users.saveAll([u(2, '2@x', 'b'), u(3, '3@x', 'c'), u(4, '4@x', 'd')])];
        release.complete();
        await done;
        await Future.wait(saves);
        users.slowBuild = Duration.zero;
        // Every row costs the same; a share by call gives the one-row call twice the time, then a third (avg ~1.7x).
        expect(saveCost().averageMs, inInclusiveRange(perRow * 0.6, perRow * 1.4));
      });
    });

    group('W4 nested writes are atomic', () {
      test('a failing saveAll inside a transaction leaves none of its rows when the error is caught', () async {
        await open();
        await users.save(u(1, 'a@x', 'A'));
        await FluentDb.transaction(() async {
          try {
            await users.saveAll([u(10, 'ok@x', 'ok'), u(11, 'a@x', 'dup')]);
          } on FluentConstraintException {
            // handled by the app
          }
          await users.save(u(12, 'c@x', 'C'));
        });
        expect(await nameOf(10), isNull);
        expect(await nameOf(12), 'C');
        expect(await users.count(), 2);
      });

      test('nested savepoints roll back only their own part', () async {
        await open();
        await FluentDb.transaction(() async {
          await FluentTransactionScope.inTransaction(users.db, users.dbName, (txn) async {
            await txn.insert('users', {'id': 1, 'email': 'a@x', 'name': 'outer'});
            await expectLater(
              FluentTransactionScope.inTransaction(users.db, users.dbName, (txn) async {
                await txn.insert('users', {'id': 2, 'email': 'b@x', 'name': 'inner'});
                throw StateError('inner fails');
              }),
              throwsStateError,
            );
            await txn.insert('users', {'id': 3, 'email': 'c@x', 'name': 'after'});
          });
        });
        expect([await nameOf(1), await nameOf(2), await nameOf(3)], ['outer', null, 'after']);
      });
    });

    test('E5 a global resumeQueue also releases a waiting database pause', () async {
      await open();
      final (Completer<void> release, Future<void> done) = await hold();
      bool resumed = false;
      final Future<void> paused = FluentEngine().pauseQueue(dbName: users.dbName).then((_) => resumed = true);
      await pumpEventQueue();
      expect(resumed, isFalse, reason: 'the pause waits for the running transaction');
      FluentDb.resumeQueue();
      await paused.timeout(const Duration(seconds: 2));
      expect(resumed, isTrue);
      release.complete();
      await done;
      expect(await users.count(), 0, reason: 'the queue runs');
    });

    group('E6 shutdown', () {
      test('while globally paused it waits for the running transaction; queued calls fail, nothing written', () async {
        await open();
        final (Completer<void> release, Future<void> done) = await hold();
        final Future<void> paused = FluentDb.pauseQueue().catchError((Object _) {});
        final Future<Object> queued = users.save(u(1, 'a@x', 'A')).then<Object>((r) => r, onError: (Object e) => e);
        bool closed = false;
        final Future<void> closing = db.close().then((_) => closed = true);
        await pumpEventQueue();
        expect(closed, isFalse, reason: 'the running transaction is awaited');
        release.complete();
        await done; // committed, not cancelled
        await closing;
        await paused;
        expect(await queued, isA<FluentCancelledException>());
      });

      test('a paused database does not delay the close; its queued calls fail', () async {
        await open();
        await FluentDb.pauseQueue(dbKey: db.key);
        final Future<Object> queued = users.save(u(1, 'a@x', 'A')).then<Object>((r) => r, onError: (Object e) => e);
        final Stopwatch sw = Stopwatch()..start();
        await db.close();
        expect(sw.elapsed, lessThan(const Duration(seconds: 2)));
        expect(await queued, isA<FluentCancelledException>());
        expect(db.issues.where((i) => i.kind == FluentIssueKind.shutdownTimeout), isEmpty);
      });

      test('after the drain timeout running calls finish; only queued ones are cancelled', () async {
        await open();
        final (Completer<void> release, Future<void> done) = await hold();
        final Future<Object> queued = users.save(u(1, 'a@x', 'A')).then<Object>((r) => r, onError: (Object e) => e);
        final StreamSubscription<FluentIssue> sub = FluentDb.onIssue().listen((i) {
          if (i.kind == FluentIssueKind.shutdownTimeout && !release.isCompleted) release.complete();
        });
        await FluentEngine().shutdown(drainTimeout: const Duration(milliseconds: 50));
        await sub.cancel();
        await done; // the transaction was not failed
        final Object result = await queued;
        expect(result, isA<FluentCancelledException>());
        expect((result as FluentCancelledException).hint, contains('Nothing of this call was written'));
      });
    });

    test('E7 the page cache is restored once a busy database becomes idle', () async {
      await open(config: const FluentConfig(diagnostics: FluentDiagnostics.auto));
      await FluentTuner().handleMemoryPressure();
      final (Completer<void> release, Future<void> done) = await hold();
      await FluentTuner().handleLifecycle(AppLifecycleState.resumed);
      // (the connection is held by the transaction: the cache is checked after it)
      release.complete();
      await done;
      await db.settle();
      await pumpEventQueue();
      expect((await users.rawQuery('PRAGMA cache_size')).single.values.single, isNot(-FluentTuner.lowMemoryCacheKib));
    });

    group('E9 priorities', () {
      test('a read that collapses onto a queued background read raises its priority', () async {
        await open();
        await users.saveAll([u(1, 'a@x', 'slow'), u(2, 'b@x', 'normal')]);
        final (Completer<void> release, Future<void> done) = await hold();
        users.mapped.clear();
        final Future<List<DynamicModel>> background = users.find(where: FluentFilter.eq('id', 1), policy: ExecutionPolicy.background);
        final Future<List<DynamicModel>> normal = users.find(where: FluentFilter.eq('id', 2));
        final Future<List<DynamicModel>> urgent = users.find(where: FluentFilter.eq('id', 1), policy: ExecutionPolicy.fast);
        release.complete();
        await done;
        await Future.wait([background, normal, urgent]);
        expect(users.mapped, ['slow', 'normal']);
      });

      test('a background read that waited long is not starved by newer urgent reads', () async {
        await open();
        await users.saveAll([u(1, 'a@x', 'old'), u(2, 'b@x', 'new')]);
        int now = 0;
        FluentEngine.clock = () => now;
        final (Completer<void> release, Future<void> done) = await hold();
        users.mapped.clear();
        final Future<List<DynamicModel>> waiting = users.find(where: FluentFilter.eq('id', 1), policy: ExecutionPolicy.background);
        now += 30000;
        final Future<List<DynamicModel>> fresh = users.find(where: FluentFilter.eq('id', 2), policy: ExecutionPolicy.fast);
        release.complete();
        await done;
        await Future.wait([waiting, fresh]);
        expect(users.mapped, ['old', 'new']);
      });
    });

    test('E10 the flush on close waits for a running idle flush and writes what changed meanwhile', () async {
      await open(persistent: true, config: const FluentConfig(diagnostics: FluentDiagnostics.auto));
      await users.save(u(1, 'a@x', 'A'));
      await users.count();
      unawaited(FluentTuner().handleLifecycle(AppLifecycleState.paused)); // starts an idle flush
      final FluentTask late = FluentTask(table: 'users', dbName: users.dbName, action: FluentDbAction.find, helper: TableHelper(where: '"name" = ?', shape: '"name" = ? /* late */'));
      FluentTableStatsTracker().record(late, 5);
      await db.restart([ProbeProvider()]);
      final List<Map<String, Object?>> rows = await FluentDbInternals.lookupByTable('users', db.name)!.rawQuery('SELECT key FROM "${FluentTableStatsTracker.table}"');
      expect(rows.map((r) => r['key']), contains(contains('/* late */')));
    });

    test('E14 hints and warnings are reported once per key, also when the title changes', () async {
      await open();
      final List<FluentIssue> seen = [];
      final StreamSubscription<FluentIssue> sub = FluentDb.onIssue().listen(seen.add);
      FluentLog.publish(const FluentIssue(kind: FluentIssueKind.schemaFallback, table: 't', title: '3 rows', fix: 'f'));
      FluentLog.publish(const FluentIssue(kind: FluentIssueKind.schemaFallback, table: 't', title: '4 rows', fix: 'f'));
      FluentLog.publish(const FluentIssue(kind: FluentIssueKind.schemaFallback, table: 'other', title: '4 rows', fix: 'f'));
      await pumpEventQueue();
      expect(seen.map((i) => '${i.table}:${i.title}'), ['t:3 rows', 'other:4 rows']);
      await sub.cancel();
    });

    test('E15 reads adopted into a transaction count as running reads', () async {
      await open(config: const FluentConfig(transactionWatchdog: Duration(milliseconds: 30)));
      await users.save(u(1, 'a@x', 'A'));
      final Completer<Future<List<DynamicModel>>> outside = Completer<Future<List<DynamicModel>>>();
      Timer(const Duration(milliseconds: 10), () => outside.complete(Zone.root.run(() => users.findAll())));
      users.activeReadsSeen = null;
      await FluentDb.transaction(() async => await (await outside.future)).timeout(const Duration(seconds: 10));
      expect(users.activeReadsSeen, 1);
      expect(FluentEngine().stats.activeReads, 0);
    });
  });

  // Audit 2, engine and transactions (KNOWN_BUGS items 6-13): merged saves of one model / one row, keys of rolled-back
  // inserts, clear / purge / cleanOrphans inside transactions and tasks, transactions on two databases, a re-entrant
  // scheduler pass, and automatic indexes of an earlier run.
  group('engine_audit2', () {
    group('one database', () {
      late FluentTestDb db;
      late DynamicProvider users;

      DynamicProvider usersTable() =>
          DynamicProvider('users', () => [FluentDbColumn.integer('id'), FluentDbColumn.text('email', isUnique: true), FluentDbColumn.text('name'), FluentDbColumn.text('note')]);

      setUp(() async {
        db = FluentTestDb(name: 'engine_audit2_${DateTime.now().microsecondsSinceEpoch}');
        users = usersTable();
        await db.open([users]);
      });

      tearDown(() async {
        FluentEngine.observerProbe = null;
        await db.close().timeout(_limit);
      });

      /// Holds the queue with an open transaction until the returned completer completes, so the calls made meanwhile
      /// queue up behind it (and adjacent saves are merged).
      Future<Completer<void>> hold() async {
        final Completer<void> started = Completer<void>();
        final Completer<void> release = Completer<void>();
        unawaited(
          FluentDb.transaction(() async {
            started.complete();
            await release.future;
          }),
        );
        await started.future.timeout(_limit);
        return release;
      }

      int merged() => FluentDb.engineStats().mergedSaves;

      group('item 6: adjacent saves of the same new model', () {
        test('a double tap on a new model without a key stores one row', () async {
          final DynamicModel m = users.row({'id': null, 'email': null, 'name': 'tap'});
          final Completer<void> release = await hold();
          final Future<FluentSaveResult> f1 = users.save(m);
          final Future<FluentSaveResult> f2 = users.save(m);
          release.complete();
          await f1.timeout(_limit);
          await f2.timeout(_limit);
          final List<DynamicModel> rows = await users.findAll();
          expect(rows, hasLength(1), reason: 'the second save updates the row the first inserted');
          expect(m.primaryKeyValue, rows.single['id']);
        });

        test('edge: the model inside a saveAll list and then saved alone is stored once; other new models still merge', () async {
          final DynamicModel a = users.row({'id': null, 'email': 'a@x', 'name': 'a'});
          final DynamicModel b = users.row({'id': null, 'email': 'b@x', 'name': 'b'});
          final DynamicModel c = users.row({'id': null, 'email': 'c@x', 'name': 'c'});
          final int before = merged();
          final Completer<void> release = await hold();
          final Future<FluentSaveResult> f1 = users.saveAll([a, b]);
          final Future<FluentSaveResult> f2 = users.save(c); // another new model: merged with the first call
          final Future<FluentSaveResult> f3 = users.save(a); // the same instance again: a new batch
          release.complete();
          await Future.wait([f1, f2, f3]).timeout(_limit);
          expect(merged() - before, 2, reason: 'saveAll([a, b]) + save(c) merged, save(a) ran on its own');
          final List<DynamicModel> rows = await users.findAll(orderBy: 'id');
          expect(rows.map((r) => r['email']), ['a@x', 'b@x', 'c@x']);
        });
      });

      group('item 10: merged patch saves match the key the library keeps', () {
        test('two patch saves of one row (generated key kept in metadata) keep both patches', () async {
          final DynamicModel a = users.row({'id': null, 'email': 'a@x', 'name': 'A', 'note': 'n0'});
          await users.save(a);
          final Object? id = a.primaryKeyValue;
          expect(a.buildJson()['id'], isNull, reason: 'the key lives in metadata only');
          final DynamicModel b = users.row({'id': id, 'email': null, 'name': null, 'note': 'fromB'});
          final Completer<void> release = await hold();
          a.values['name'] = 'fromA';
          a.values['note'] = null;
          final Future<FluentSaveResult> f1 = users.save(a, strategy: FluentSaveStrategy.patch);
          final Future<FluentSaveResult> f2 = users.save(b, strategy: FluentSaveStrategy.patch);
          release.complete();
          await Future.wait([f1, f2]).timeout(_limit);
          final DynamicModel? row = await users.findById(id);
          expect(row?['note'], 'fromB');
          expect(row?['name'], 'fromA', reason: 'sequential patches: name from a, note from b');
        });

        test('edge: patch saves of two different rows with keys in metadata are still merged', () async {
          final DynamicModel a = users.row({'id': null, 'email': 'a@x', 'name': 'A'});
          final DynamicModel b = users.row({'id': null, 'email': 'b@x', 'name': 'B'});
          await users.saveAll([a, b]);
          final int before = merged();
          final Completer<void> release = await hold();
          a.values['name'] = 'A2';
          b.values['name'] = 'B2';
          final Future<FluentSaveResult> f1 = users.save(a, strategy: FluentSaveStrategy.patch);
          final Future<FluentSaveResult> f2 = users.save(b, strategy: FluentSaveStrategy.patch);
          release.complete();
          await Future.wait([f1, f2]).timeout(_limit);
          expect(merged() - before, 2);
          expect((await users.findAll(orderBy: 'id')).map((r) => r['name']), ['A2', 'B2']);
        });
      });

      group('item 7: keys of a rolled-back insert are taken back', () {
        test('a key generated in a rolled-back transaction is not reused for another row', () async {
          final DynamicModel a = users.row({'id': null, 'email': 'a@x', 'name': 'A'});
          Object? inside;
          await expectLater(
            FluentDb.transaction(() async {
              await users.save(a);
              inside = a.primaryKeyValue;
              throw StateError('roll back');
            }).timeout(_limit),
            throwsStateError,
          );
          expect(inside, isNotNull, reason: 'visible at once inside the transaction');
          expect(a.primaryKeyValue, isNull, reason: 'the row is gone, so is its key');
          final DynamicModel x = users.row({'id': null, 'email': 'x@x', 'name': 'X'});
          await users.save(x);
          a.values['name'] = 'A2';
          await users.save(a);
          final List<DynamicModel> rows = await users.findAll(orderBy: 'id');
          expect(rows.map((r) => r['email']).toSet(), {'a@x', 'x@x'}, reason: 'x must not be overwritten by a');
        });

        test('edge: a rolled-back savepoint takes back only its own keys; a committed transaction keeps them', () async {
          final DynamicModel kept = users.row({'id': null, 'email': 'k@x', 'name': 'K'});
          final DynamicModel dropped = users.row({'id': null, 'email': 'd@x', 'name': 'D'});
          await FluentDb.transaction(() async {
            await users.save(kept);
            try {
              await FluentDb.transaction(() async {
                await users.save(dropped);
                expect(dropped.primaryKeyValue, isNotNull);
                throw StateError('roll back the savepoint');
              });
            } on StateError {
              // the outer transaction goes on
            }
          }).timeout(_limit);
          expect(kept.primaryKeyValue, isNotNull);
          expect(dropped.primaryKeyValue, isNull);
          expect(await users.findById(kept.primaryKeyValue), isNotNull);
        });

        test('edge: a failing save inside a transaction (caught) takes back the keys it gave', () async {
          final DynamicModel first = users.row({'id': null, 'email': 'same@x', 'name': '1'});
          final DynamicModel fresh = users.row({'id': null, 'email': 'fresh@x', 'name': '2'});
          final DynamicModel clash = users.row({'id': null, 'email': 'same@x', 'name': '3'});
          await users.save(first);
          await FluentDb.transaction(() async {
            // One call, two rows: the second violates UNIQUE(email), the savepoint of the call rolls back both.
            await expectLater(users.saveAll([fresh, clash]), throwsA(isA<FluentException>()));
          }).timeout(_limit);
          expect(fresh.primaryKeyValue, isNull);
          expect(await users.count(), 1);
        });
      });

      group('item 8: clear and purgeArchivedColumns inside a transaction or task', () {
        test('clear inside a transaction runs in it; the event follows the commit', () async {
          await users.save(users.row({'id': 1, 'email': 'a@x', 'name': 'A'}));
          final List<FluentChangeEvent<dynamic>> events = [];
          final StreamSubscription<FluentChangeEvent<dynamic>> sub = FluentEngine().changeStream.listen(events.add);
          await FluentDb.transaction(() async {
            await FluentDb.clear().timeout(_limit);
            expect(await users.count(), 0, reason: 'the transaction sees the empty table');
            await pumpEventQueue();
            expect(events.where((e) => e.kind == FluentChangeKind.clear), isEmpty, reason: 'not before the commit');
          }).timeout(_limit);
          await db.settle();
          await sub.cancel();
          expect(await users.count(), 0);
          expect(events.where((e) => e.kind == FluentChangeKind.clear && e.table == 'users'), hasLength(1));
        });

        test('edge: a rolled-back transaction keeps the rows and publishes no clear', () async {
          await users.save(users.row({'id': 1, 'email': 'a@x', 'name': 'A'}));
          final List<FluentChangeEvent<dynamic>> events = [];
          final StreamSubscription<FluentChangeEvent<dynamic>> sub = FluentEngine().changeStream.listen(events.add);
          await expectLater(
            FluentDb.transaction(() async {
              await FluentDb.clear(dbKey: db.key);
              throw StateError('roll back');
            }).timeout(_limit),
            throwsStateError,
          );
          await db.settle();
          await sub.cancel();
          expect(await users.count(), 1);
          expect(events.where((e) => e.kind == FluentChangeKind.clear), isEmpty);
        });

        test('edge: clear inside another task of the database is skipped and reported, never hangs', () async {
          await users.save(users.row({'id': 1, 'email': 'a@x', 'name': 'A'}));
          await FluentEngine()
              .dispatch(
                FluentTask(
                  action: FluentDbAction.transaction,
                  dbName: db.name,
                  data: () async {
                    await FluentDb.clear().timeout(_limit);
                    return null;
                  },
                ),
              )
              .timeout(_limit);
          expect(await users.count(), 1);
          expect(db.issues.where((i) => i.kind == FluentIssueKind.ignoredCall && i.subject == 'clear'), hasLength(1));
        });

        test('purgeArchivedColumns inside a transaction completes at once and runs after the commit (nothing to report)', () async {
          await FluentDb.transaction(() async {
            await FluentDb.purgeArchivedColumns(olderThan: Duration.zero).timeout(_limit);
          }).timeout(_limit);
          await db.settle();
          expect(db.issues.where((i) => i.kind == FluentIssueKind.ignoredCall && i.subject == 'purgeArchivedColumns'), isEmpty);
        });

        test('purgeArchivedColumns inside another task of the database is still skipped and reported', () async {
          await FluentEngine()
              .dispatch(
                FluentTask(
                  action: FluentDbAction.transaction,
                  dbName: db.name,
                  data: () async {
                    await FluentDb.purgeArchivedColumns(olderThan: Duration.zero).timeout(_limit);
                    return null;
                  },
                ),
              )
              .timeout(_limit);
          await db.settle();
          expect(db.issues.where((i) => i.kind == FluentIssueKind.ignoredCall && i.subject == 'purgeArchivedColumns'), hasLength(1));
        });
      });

      group('item 12: cleanOrphans', () {
        test('edge: inside a transaction it joins it; inside another task it is skipped and reported', () async {
          await FluentDb.transaction(() => FluentDb.cleanOrphans().timeout(_limit)).timeout(_limit);
          await FluentEngine()
              .dispatch(
                FluentTask(
                  action: FluentDbAction.transaction,
                  dbName: db.name,
                  data: () async {
                    await FluentDb.cleanOrphans().timeout(_limit);
                    return null;
                  },
                ),
              )
              .timeout(_limit);
          await db.settle();
          expect(db.issues.where((i) => i.kind == FluentIssueKind.ignoredCall && i.subject == 'cleanOrphans'), hasLength(1));
        });
      });
    });

    group('purgeArchivedColumns with an archived column', () {
      test('item 8 / dev.8 A6: inside a transaction it runs after the commit, never on a rollback; outside it runs at once', () async {
        final FluentTestDb db = FluentTestDb(name: 'engine_audit2_purge_${DateTime.now().microsecondsSinceEpoch}', persistent: true);
        final DynamicProvider v1 = DynamicProvider('t', () => [FluentDbColumn.integer('id'), FluentDbColumn.text('name'), FluentDbColumn.text('note')]);
        await db.open([v1]);
        await v1.save(v1.row({'id': 1, 'name': 'a', 'note': 'n'}));
        final DynamicProvider v2 = DynamicProvider('t', () => [FluentDbColumn.integer('id'), FluentDbColumn.text('name')]);
        await db.restart([v2]);
        Future<int> columns() async => (await v2.rawQuery("PRAGMA table_info('t')")).length;
        final int archived = await columns();
        expect(archived, greaterThan(2), reason: 'the removed column is archived');
        db.clock.advance(const Duration(minutes: 1)); // older than Duration.zero
        await expectLater(
          FluentDb.transaction(() async {
            await FluentDb.purgeArchivedColumns(olderThan: Duration.zero).timeout(_limit);
            throw StateError('rolled back');
          }),
          throwsA(isA<Object>()),
        );
        await db.settle();
        expect(await columns(), archived, reason: 'a rolled-back transaction purges nothing');
        await FluentDb.transaction(() async {
          await FluentDb.purgeArchivedColumns(olderThan: Duration.zero).timeout(_limit);
          expect(await columns(), archived, reason: 'nothing is purged inside the transaction');
        }).timeout(_limit);
        await db.settle();
        expect(await columns(), archived - 1, reason: 'the archive is purged once the transaction committed');
        await FluentDb.purgeArchivedColumns(olderThan: Duration.zero).timeout(_limit);
        expect(await columns(), archived - 1, reason: 'a second purge finds nothing more');
        expect(await v2.count(), 1);
        await db.close().timeout(_limit);
      });
    });

    group('item 12: cleanOrphans is queued and publishes events', () {
      test('the cleaned table publishes a change event; earlier queued writes run first', () async {
        final FluentTestDb db = FluentTestDb(name: 'engine_audit2_orphans_${DateTime.now().microsecondsSinceEpoch}', persistent: true);
        final PersonProvider people = PersonProvider();
        await db.open([people, ProfileProvider()], config: const FluentDbConfig(enableForeignKeys: false));
        final List<String> fk = [for (final Map<String, Object?> r in await people.db.rawQuery("PRAGMA foreign_key_list('people')")) r['from']! as String];
        await people.db.execute('INSERT INTO people (name, ${fk.first.quotedIdentifier}) VALUES (?, ?)', ['orphan', 12345]);
        final List<FluentChangeEvent<dynamic>> events = [];
        final StreamSubscription<FluentChangeEvent<dynamic>> sub = FluentEngine().changeStream.listen(events.add);
        final Future<FluentSaveResult> before = people.save(Person(name: 'saved before'));
        await FluentDb.cleanOrphans().timeout(_limit);
        expect(await before.timeout(_limit), isNotNull);
        await db.settle();
        await sub.cancel();
        expect(events.where((e) => e.table == 'people' && e.kind == FluentChangeKind.update), isNotEmpty);
        final List<Map<String, Object?>> orphans = await people.db.rawQuery('SELECT * FROM people WHERE ${fk.first.quotedIdentifier} = 12345');
        expect(orphans, isEmpty);
        await db.close().timeout(_limit);
      });
    });

    group('item 9: transactions on two databases', () {
      late DynamicProvider a;
      late DynamicProvider b;
      late FluentDbKey keyA;
      late FluentDbKey keyB;

      setUp(() async {
        await FluentTestDb.closeCurrent();
        FluentDbInternals.reset();
        a = DynamicProvider('a_items', () => [FluentDbColumn.integer('id'), FluentDbColumn.text('name')]);
        b = DynamicProvider('b_items', () => [FluentDbColumn.integer('id'), FluentDbColumn.text('name')]);
        keyA = FluentDbKey('audit2_a_${DateTime.now().microsecondsSinceEpoch}');
        keyB = FluentDbKey('audit2_b_${DateTime.now().microsecondsSinceEpoch}');
        await FluentDb.init([
          FluentGroup(dbKey: keyA, providerList: [a], inMemory: true),
          FluentGroup(dbKey: keyB, providerList: [b], inMemory: true),
        ]);
      });

      tearDown(() async {
        FluentEngine.observerProbe = null;
        await FluentEngine().whenIdle(_limit);
        await FluentDb.close().timeout(_limit);
      });

      test('a write to B inside a transaction on A inside a transaction on B joins B', () async {
        await FluentDb.transaction(dbKey: keyB, () async {
          await b.save(b.row({'id': 1, 'name': 'b1'}));
          await FluentDb.transaction(dbKey: keyA, () async {
            await a.save(a.row({'id': 1, 'name': 'a1'}));
            await b.save(b.row({'id': 2, 'name': 'b2'})).timeout(_limit);
            expect(await b.count().timeout(_limit), 2);
          });
        }).timeout(_limit);
        expect(await b.count(), 2);
        expect(await a.count(), 1);
      });

      test('edge: the outer transaction on B rolls back the B write made inside A; A keeps its commit', () async {
        await expectLater(
          FluentDb.transaction(dbKey: keyB, () async {
            await FluentDb.transaction(dbKey: keyA, () async {
              await a.save(a.row({'id': 1, 'name': 'a1'}));
              await b.save(b.row({'id': 2, 'name': 'b2'})).timeout(_limit);
            });
            throw StateError('roll back B');
          }).timeout(_limit),
          throwsStateError,
        );
        expect(await b.count(), 0);
        expect(await a.count(), 1);
      });

      test('edge: a transaction on B inside A inside B is a savepoint of the outer B transaction', () async {
        await FluentDb.transaction(dbKey: keyB, () async {
          await FluentDb.transaction(dbKey: keyA, () async {
            try {
              await FluentDb.transaction(dbKey: keyB, () async {
                await b.save(b.row({'id': 3, 'name': 'b3'}));
                throw StateError('roll back the savepoint');
              }).timeout(_limit);
            } on StateError {
              // only the savepoint is rolled back
            }
            await b.save(b.row({'id': 4, 'name': 'b4'})).timeout(_limit);
          });
        }).timeout(_limit);
        expect((await b.findAll()).map((r) => r['id']), [4]);
      });

      test('item 8 edge: clear of B inside a transaction on A inside B runs in the B transaction', () async {
        await b.save(b.row({'id': 1, 'name': 'b1'}));
        await FluentDb.transaction(dbKey: keyB, () async {
          await FluentDb.transaction(dbKey: keyA, () async {
            await FluentDb.clear(dbKey: keyB).timeout(_limit);
            await FluentDb.clear(dbKey: keyA).timeout(_limit);
          });
        }).timeout(_limit);
        expect(await b.count(), 0);
      });

      test('item 11: a re-entrant pass started from a hook never starts a read before a write taken by the same pass', () async {
        await FluentEngine().pauseQueue();
        // Both databases: a write at the head and a read behind it. One pass takes both writes; the first one started
        // calls the database from its hook (a synchronous log sink, an observer), which schedules again.
        final Future<FluentSaveResult> wa = a.save(a.row({'id': 1, 'name': 'a1'}));
        final Future<int> ra = a.count();
        final Future<FluentSaveResult> wb = b.save(b.row({'id': 1, 'name': 'b1'}));
        final Future<int> rb = b.count();
        bool fired = false;
        Future<int>? reentrant;
        FluentEngine.observerProbe = (hook) {
          if (hook != 'onStart' || fired) return;
          fired = true;
          reentrant = a.count();
        };
        FluentEngine().resumeQueue();
        await Future.wait([wa, wb]).timeout(_limit);
        expect(fired, isTrue);
        expect(await ra.timeout(_limit), 1, reason: 'a read queued after a write sees it');
        expect(await rb.timeout(_limit), 1, reason: 'a read queued after a write sees it');
        expect(await reentrant!.timeout(_limit), 1);
      });
    });

    group('item 13: automatic indexes of an earlier run', () {
      test('a read proposing an index that exists from an earlier run is served by it, not counted again', () async {
        final DynamicProvider users = DynamicProvider('users', () => [FluentDbColumn.integer('id'), FluentDbColumn.text('status'), FluentDbColumn.integer('age')]);
        final FluentTestDb db = FluentTestDb(name: 'engine_audit2_tuner_${DateTime.now().microsecondsSinceEpoch}', persistent: true);
        final FluentConfig config = FluentConfig(diagnostics: FluentDiagnostics(tuning: FluentTuning.full.copyWith(maxIndexes: 2)));
        await db.open([users], fluentConfig: config);
        await users.execute('CREATE INDEX "fluent_auto_users_status" ON "users" ("status")');
        final DynamicProvider again = DynamicProvider('users', () => [FluentDbColumn.integer('id'), FluentDbColumn.text('status'), FluentDbColumn.integer('age')]);
        await db.restart([again], fluentConfig: config);
        FluentTask read(String column) => FluentTask(
          table: again.tableName,
          dbName: again.dbName,
          action: FluentDbAction.find,
          helper: TableHelper(where: '"$column" = ?', whereArgs: const ['a'], shape: '"$column" = ?'),
        );
        FluentTuner().proposeIndex(read('status'), again, const ['status']);
        FluentTuner().proposeIndex(read('age'), again, const ['age']);
        await db.settle();
        final Set<String> indexes = {for (final r in await again.rawQuery("SELECT name FROM sqlite_master WHERE type = 'index'")) r['name']! as String};
        expect(indexes, containsAll(['fluent_auto_users_status', 'fluent_auto_users_age']), reason: 'the cap of 2 holds both');
        expect(db.issues.where((i) => i.kind == FluentIssueKind.tuned && i.subject == 'status'), isEmpty, reason: 'not created again');
        await db.close().timeout(_limit);
      });

      test('edge: the earlier index still counts against the cap', () async {
        final DynamicProvider users = DynamicProvider('users', () => [FluentDbColumn.integer('id'), FluentDbColumn.text('status'), FluentDbColumn.integer('age')]);
        final FluentTestDb db = FluentTestDb(name: 'engine_audit2_tuner2_${DateTime.now().microsecondsSinceEpoch}', persistent: true);
        final FluentConfig config = FluentConfig(diagnostics: FluentDiagnostics(tuning: FluentTuning.full.copyWith(maxIndexes: 1)));
        await db.open([users], fluentConfig: config);
        await users.execute('CREATE INDEX "fluent_auto_users_status" ON "users" ("status")');
        final DynamicProvider again = DynamicProvider('users', () => [FluentDbColumn.integer('id'), FluentDbColumn.text('status'), FluentDbColumn.integer('age')]);
        await db.restart([again], fluentConfig: config);
        FluentTuner().proposeIndex(
          FluentTask(table: 'users', dbName: again.dbName, action: FluentDbAction.find, helper: TableHelper(where: '"age" = ?', whereArgs: const ['a'], shape: '"age" = ?')),
          again,
          const ['age'],
        );
        await db.settle();
        final Set<String> indexes = {for (final r in await again.rawQuery("SELECT name FROM sqlite_master WHERE type = 'index'")) r['name']! as String};
        expect(indexes, isNot(contains('fluent_auto_users_age')));
        await db.close().timeout(_limit);
      });
    });
  });

  // Regression tests of the engine / transaction audit (ENG-1 ... ENG-10, OBS-8, DB-7, DB-11).
  group('engine_audit_fixes', () {
    late FluentTestDb db;
    late DynamicProvider users;

    Future<void> openUsers({FluentConfig config = const FluentConfig()}) async {
      db = FluentTestDb(name: 'audit_fix_engine_${DateTime.now().microsecondsSinceEpoch}');
      users = DynamicProvider('users', () => [FluentDbColumn.integer('id'), FluentDbColumn.text('email', isUnique: true), FluentDbColumn.text('name')]);
      await db.open([users], fluentConfig: config);
    }

    DynamicModel u(int id, String email, String name) => users.row({'id': id, 'email': email, 'name': name});

    /// Holds the database's write slot until the returned completer completes.
    Future<Completer<void>> hold() async {
      final Completer<void> started = Completer<void>();
      final Completer<void> release = Completer<void>();
      unawaited(
        FluentDb.transaction(() async {
          started.complete();
          await release.future;
        }),
      );
      await started.future;
      return release;
    }

    group('with users', () {
      setUp(() => openUsers());
      tearDown(() => db.close());

      test('ENG-1: a failed nested transaction publishes no event of its writes and drops its whenCommitted changes', () async {
        final List<FluentChangeEvent<dynamic>> events = [];
        final StreamSubscription<FluentChangeEvent<dynamic>> sub = FluentEngine().changeStream.where((e) => e.table == 'users').listen(events.add);
        addTearDown(sub.cancel);
        bool committedChange = false;
        bool rethrown = false;
        await FluentDb.transaction(() async {
          await users.save(u(1, 'a@x', 'outer'));
          try {
            await FluentDb.transaction(() async {
              await users.save(u(2, 'b@x', 'inner'));
              FluentTransactionScope.whenCommitted(users.dbName, () => committedChange = true);
              throw StateError('inner failed');
            });
          } on StateError {
            rethrown = true; // the outer one goes on
          }
          await users.save(u(3, 'c@x', 'after'));
        });
        await db.settle();
        expect(rethrown, isTrue, reason: 'the nested transaction rethrows to its caller');
        expect(committedChange, isFalse);
        expect([for (final DynamicModel m in await users.findAll()) m.primaryKeyValue], [1, 3]);
        expect(events.expand((e) => e.items).length, 2, reason: 'only the saves that stayed publish');
      });

      test('ENG-1: a successful nested transaction keeps its writes', () async {
        await FluentDb.transaction(() async {
          await FluentDb.transaction(() async {
            await users.save(u(1, 'a@x', 'inner'));
          });
        });
        expect(await users.count(), 1);
      });

      test('ENG-2: clear() with a table that cannot be emptied throws a typed exception with cause and hint, and announces nothing', () async {
        await users.save(u(1, 'a@x', 'A'));
        await users.db.execute("CREATE TRIGGER audit_no_delete BEFORE DELETE ON users BEGIN SELECT RAISE(ABORT, 'locked'); END");
        await db.settle();
        final List<FluentChangeEvent<dynamic>> events = [];
        final StreamSubscription<FluentChangeEvent<dynamic>> sub = FluentEngine().changeStream.where((e) => e.table == 'users').listen(events.add);
        addTearDown(sub.cancel);

        Object? error;
        try {
          await FluentDb.clear(dbKey: db.key);
        } catch (e) {
          error = e;
        }
        expect(error, isA<FluentException>());
        expect((error! as FluentException).cause, isNotNull);
        expect((error as FluentException).hint, isNotEmpty);
        await db.settle();
        expect(events, isEmpty, reason: 'nothing was cleared, so nothing is broadcast');
        expect(await users.count(), 1);
      });

      test('ENG-7: clear() of a closed database fails with a typed error instead of reporting success', () async {
        await FluentDb.close();
        await expectLater(FluentDb.clear(), throwsA(isA<FluentConfigException>()));
        await expectLater(FluentDb.clear(dbKey: db.key), throwsA(isA<FluentConfigException>()));
      });

      test('DB-7: after close, FluentDb calls fail with notInitialized and a held provider with engineClosed', () async {
        await FluentDb.close();
        await expectLater(FluentDb.count<DynamicModel>(), throwsA(isA<FluentConfigException>().having((e) => e.code, 'code', FluentErrorCode.notInitialized)));
        await expectLater(users.count(), throwsA(isA<FluentCancelledException>().having((e) => e.code, 'code', FluentErrorCode.engineClosed)));
      });

      test('ENG-3: the engine shut down from inside a transaction does not hang, the transaction commits and the engine goes on', () async {
        Object? error;
        await FluentDb.transaction(() async {
          await users.save(u(1, 'a@x', 'A'));
          await FluentEngine().shutdown(drainTimeout: const Duration(seconds: 1)).timeout(const Duration(seconds: 5));
        }).timeout(const Duration(seconds: 10)).catchError((Object e) {
          error = e;
        });
        expect(error, isNull, reason: 'a shutdown asked for by a running transaction is refused, the transaction commits');
        expect(await users.count(), 1, reason: 'the write is there and the engine still takes calls');
      });

      test('ENG-6: collapsed findMaps callers get their own row maps', () async {
        await users.save(u(1, 'a@x', 'A'));
        final Completer<void> release = await hold();
        final int collapsedBefore = FluentDb.engineStats().collapsedReads;
        final Future<List<Map<String, dynamic>>> first = users.findMaps();
        final Future<List<Map<String, dynamic>>> second = users.findMaps();
        release.complete();
        final List<Map<String, dynamic>> a = await first;
        final List<Map<String, dynamic>> b = await second;
        expect(FluentDb.engineStats().collapsedReads, collapsedBefore + 1);
        a.first['name'] = 'changed by the first caller';
        expect(b.first['name'], 'A', reason: 'the second caller must not see the first caller\'s change');
        expect(identical(a.first, b.first), isFalse);
      });

      test('ENG-8: stats.completed counts finished tasks, not started ones', () async {
        await db.settle();
        final int before = FluentDb.engineStats().completed;
        final Completer<void> release = await hold();
        expect(FluentDb.engineStats().activeWrites, 1);
        expect(FluentDb.engineStats().completed, before, reason: 'the running transaction is not finished yet');
        release.complete();
        await db.settle();
        expect(FluentDb.engineStats().completed, before + 1);
      });

      test('ENG-10: a failing logging callback on the scheduling path never leaves callers waiting', () async {
        FluentDb.setupLogging(onRecord: (_) => throw StateError('broken log listener'), level: FluentLogLevel.debug, console: false, enabled: true);
        addTearDown(() => FluentDb.setupLogging(onRecord: (_) {}, enabled: false));
        final Completer<void> release = await hold();
        final List<Future<int>> calls = [for (var i = 0; i < 1100; i++) users.count()];
        release.complete();
        expect(await Future.wait(calls).timeout(const Duration(seconds: 30)), everyElement(0));
      });
    });

    group('transaction watchdog', () {
      late ArticleProvider articles;
      late CommentProvider comments;

      setUp(() async {
        db = FluentTestDb(name: 'audit_fix_adopt_${DateTime.now().microsecondsSinceEpoch}');
        final providers = relationProviders();
        await db.open(providers, fluentConfig: const FluentConfig(transactionWatchdog: Duration(milliseconds: 20)));
        articles = providers.whereType<ArticleProvider>().single;
        comments = providers.whereType<CommentProvider>().single;
      });
      tearDown(() => db.close());

      test('ENG-4: a read of several statements adopted by the watchdog finishes before the transaction commits', () async {
        await articles.save(Article(title: 'A', author: Person(name: 'Ann'), comments: [Comment(text: 'c1'), Comment(text: 'c2')], tags: [Tag(label: 't1')]));
        final int adoptedBefore = FluentDb.engineStats().adoptedReads;
        late Future<List<Article>> outside;
        await FluentDb.transaction(() async {
          outside = Zone.root.run(() => articles.find(relations: FluentLoad.eager));
          // The body ends the moment the watchdog took the read in: its later statements must not hit a closed transaction.
          while (FluentDb.engineStats().adoptedReads == adoptedBefore) {
            await Future<void>.delayed(const Duration(milliseconds: 1));
          }
        }).timeout(const Duration(seconds: 10));
        final List<Article> found = await outside.timeout(const Duration(seconds: 10));
        expect(found.single.author?.name, 'Ann');
        expect(found.single.comments, hasLength(2));
        expect(found.single.tags, hasLength(1));
      });

      test('ENG-5: an adopted read keeps the trash scope of its caller', () async {
        await articles.save(Article(title: 'A', comments: [Comment(text: 'live'), Comment(text: 'gone')]));
        final Comment gone = (await comments.find(where: FluentFilter.eq('text', 'gone'))).single;
        await comments.deleteById(gone.id);
        expect(await comments.count(), 1);
        final int adoptedBefore = FluentDb.engineStats().adoptedReads;
        late Future<List<Comment>> outside;
        await FluentDb.transaction(() async {
          outside = Zone.root.run(() => comments.withTrash.find());
          while (FluentDb.engineStats().adoptedReads == adoptedBefore) {
            await Future<void>.delayed(const Duration(milliseconds: 1));
          }
        }).timeout(const Duration(seconds: 10));
        expect((await outside).map((c) => c.text), unorderedEquals(['live', 'gone']));
      });
    });
  });

  // Fixes from the audit of the dev.3 / dev.4 engine (KNOWN_BUGS 4, 21, 22): a committed-only read never shares a run
  // with a regular one, long list conditions build their fingerprint once, a call of a write group is logged once
  // (by the engine once the group committed), and calls queued while a pause drains still run in order after the resume.
  group('engine_dev34_audit_fixes', () {
    late FluentTestDb db;
    late DynamicProvider users;
    final List<FluentLogRecord> logs = [];

    setUp(() async {
      logs.clear();
      db = FluentTestDb(name: 'dev34_engine_${DateTime.now().microsecondsSinceEpoch}', persistent: true);
      users = DynamicProvider('users', () => [FluentDbColumn.integer('id'), FluentDbColumn.text('name')]);
      await db.open([users]);
      FluentDb.setupLogging(onRecord: logs.add, level: FluentLogLevel.debug, console: false, enabled: true);
    });

    tearDown(() async {
      FluentDb.setupLogging(onRecord: (_) {}, enabled: false);
      await db.close();
    });

    DynamicModel u(int id, String name) => users.row({'id': id, 'name': name});

    List<FluentLogRecord> warnings(String text) => [for (final FluentLogRecord r in logs) if (r.level.index >= FluentLogLevel.warning.index && r.message.contains(text)) r];

    group('read collapsing (4)', () {
      Future<Object?> count({required bool committedOnly}) => FluentDbInternals.executeTask<DynamicModel, Object?>(
        provider: users,
        task: FluentTask(action: FluentDbAction.count, table: 'users', dbName: users.dbName, committedOnly: committedOnly),
      );

      test('an identical regular read joins a read in flight; a committed-only one never does', () async {
        await users.saveAll([u(1, 'a'), u(2, 'b')]);
        final int before = FluentEngine().stats.collapsedReads;
        final List<Object?> same = await Future.wait([count(committedOnly: false), count(committedOnly: false)]);
        expect(same, [2, 2]);
        expect(FluentEngine().stats.collapsedReads - before, 1, reason: 'control: two regular reads share one run');
        final int mixed = FluentEngine().stats.collapsedReads;
        final List<Object?> both = await Future.wait([count(committedOnly: false), count(committedOnly: true), count(committedOnly: true)]);
        expect(both, [2, 2, 2]);
        expect(FluentEngine().stats.collapsedReads - mixed, 1, reason: 'the two committed-only reads share a run, the regular one runs apart');
      });
    });

    group('fingerprints of long lists (21)', () {
      test('built once per condition, equal for equal lists', () {
        final FluentKeyCondition ids = FluentKeyCondition([for (int i = 0; i < 5000; i++) i]);
        expect(identical(ids.fingerprint, ids.fingerprint), isTrue);
        expect(ids.fingerprint, FluentKeyCondition([for (int i = 0; i < 5000; i++) i]).fingerprint);
        expect(ids.fingerprint == FluentKeyCondition([for (int i = 1; i <= 5000; i++) i]).fingerprint, isFalse);
        final FluentListCondition list = FluentListCondition('name', [for (int i = 0; i < 5000; i++) 'n$i']);
        expect(identical(list.fingerprint, list.fingerprint), isTrue);
        expect(list.fingerprint == FluentListCondition('name', [for (int i = 0; i < 5000; i++) 'n$i'], negated: true).fingerprint, isFalse);
      });
    });

    group('write groups log a failed call once (22)', () {
      test('the group commits: the failing call is logged once, the other one is written', () async {
        await users.db.execute("CREATE TRIGGER refuse BEFORE UPDATE ON users WHEN NEW.name = 'bad' BEGIN SELECT RAISE(ABORT, 'refused'); END");
        await users.save(u(1, 'a'));
        final Future<Object?> save = users.save(u(2, 'b'));
        final Future<int> update = users.updateWhere(FluentFilter.eq('id', 1), {'name': 'bad'});
        await save;
        await expectLater(update, throwsA(isA<FluentException>()));
        expect(warnings('Update on "users" failed'), hasLength(1), reason: logs.map((r) => r.message).join('\n'));
        expect(await users.count(), 2);
      });
    });

    group('calls queued while a pause drains (21)', () {
      test('2 000 reads queued during the drain all run after the resume, in order with the writes', () async {
        await users.saveAll([for (int i = 1; i <= 10; i++) u(i, 'n')]);
        final Completer<void> release = Completer<void>();
        final Completer<void> started = Completer<void>();
        final Future<void> tx = FluentDb.transaction(() async {
          started.complete();
          await release.future;
          await users.save(u(11, 'in tx'));
        });
        await started.future;
        final Future<void> pause = FluentEngine().pauseQueue(dbName: users.dbName);
        final List<Future<int>> reads = [for (int i = 0; i < 2000; i++) users.count()];
        final Future<Object?> write = users.save(u(12, 'after'));
        final Future<int> last = users.count();
        release.complete();
        await tx;
        await pause.timeout(const Duration(seconds: 10));
        FluentEngine().resumeQueue(dbName: users.dbName);
        final List<int> counts = await Future.wait(reads).timeout(const Duration(seconds: 10));
        expect(counts.toSet(), {11}, reason: 'queued after the transaction, before the write');
        await write;
        expect(await last, 12);
      });
    });
  });
}
