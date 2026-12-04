// Pause / resume / idle / shutdown behaviour of the engine, found missing by mutation testing.
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/schema_models.dart';

const Duration _limit = Duration(seconds: 5);

List<FluentDbColumn> _cols() => [FluentDbColumn.integer('id'), FluentDbColumn.text('name')];

void main() {
  setUpFluentTests();

  late DynamicProvider a;
  late DynamicProvider b;
  late FluentDbKey keyA;
  late FluentDbKey keyB;

  setUp(() async {
    a = DynamicProvider('items', _cols);
    b = DynamicProvider('items', _cols);
    final int now = DateTime.now().microsecondsSinceEpoch;
    keyA = FluentDbKey('pm_a_$now');
    keyB = FluentDbKey('pm_b_$now');
    await FluentDb.init([
      FluentGroup(dbKey: keyA, providerList: [a], inMemory: true),
      FluentGroup(dbKey: keyB, providerList: [b], inMemory: true),
    ]);
  });

  tearDown(() async {
    FluentDb.resumeQueue();
    await FluentEngine().whenIdle(_limit);
    await FluentDb.close().timeout(_limit);
    FluentDbInternals.reset();
  });

  DynamicModel row(DynamicProvider p, int id) => p.row({'id': id, 'name': 'n$id'});

  /// Holds the write slot of [key] until the returned completer completes.
  Future<(Completer<void>, Future<void>)> hold(FluentDbKey key) async {
    final Completer<void> started = Completer<void>();
    final Completer<void> release = Completer<void>();
    final Future<void> done = FluentDb.transaction(() async {
      started.complete();
      await release.future;
    }, dbKey: key);
    await started.future;
    return (release, done);
  }

  test('resumeQueue of one database releases only the calls of that database', () async {
    await FluentDb.pauseQueue(dbKey: keyA);
    await FluentDb.pauseQueue(dbKey: keyB);
    bool aDone = false;
    bool bDone = false;
    final Future<void> fa = a.save(row(a, 1)).then((_) => aDone = true);
    final Future<void> fb = b.save(row(b, 1)).then((_) => bDone = true);
    await pumpEventQueue(times: 30);
    expect([aDone, bDone], [false, false]);
    FluentDb.resumeQueue(dbKey: keyA);
    await fa.timeout(_limit);
    await pumpEventQueue(times: 30);
    expect(aDone, isTrue);
    expect(bDone, isFalse, reason: 'the pause of B is not ended by resuming A');
    FluentDb.resumeQueue(dbKey: keyB);
    await fb.timeout(_limit);
    expect(await a.count(), 1);
    expect(await b.count(), 1);
  });

  test('a database pause waits for the running transaction again after an earlier pause was resumed', () async {
    final (Completer<void> release, Future<void> done) = await hold(keyA);
    final Future<void> first = FluentDb.pauseQueue(dbKey: keyA);
    await pumpEventQueue();
    FluentDb.resumeQueue(dbKey: keyA);
    await first.timeout(_limit);
    bool second = false;
    final Future<void> p2 = FluentDb.pauseQueue(dbKey: keyA).then((_) => second = true);
    await pumpEventQueue(times: 30);
    expect(second, isFalse, reason: 'the transaction still runs: the new pause must wait for it');
    release.complete();
    await done;
    await p2.timeout(_limit);
    expect(second, isTrue);
  });

  test('a database pause is reusable after a global resume ended it while waiting', () async {
    final (Completer<void> release, Future<void> done) = await hold(keyA);
    final Future<void> first = FluentDb.pauseQueue(dbKey: keyA);
    await pumpEventQueue();
    FluentDb.resumeQueue(); // a global resume ends the pause of A too
    await first.timeout(_limit);
    bool second = false;
    final Future<void> p2 = FluentDb.pauseQueue(dbKey: keyA).then((_) => second = true);
    await pumpEventQueue(times: 30);
    expect(second, isFalse);
    release.complete();
    await done;
    await p2.timeout(_limit);
  });

  test('a global pause waits for the running transaction again after an earlier global pause was resumed', () async {
    final (Completer<void> release, Future<void> done) = await hold(keyA);
    final Future<void> first = FluentDb.pauseQueue();
    await pumpEventQueue();
    FluentDb.resumeQueue();
    await first.timeout(_limit);
    bool second = false;
    final Future<void> p2 = FluentDb.pauseQueue().then((_) => second = true);
    await pumpEventQueue(times: 30);
    expect(second, isFalse, reason: 'the transaction still runs: the new pause must wait for it');
    release.complete();
    await done;
    await p2.timeout(_limit);
  });

  test('the engine is not idle while calls wait in a paused queue; it is once they ran', () async {
    await FluentDb.pauseQueue(dbKey: keyA);
    final Future<FluentSaveResult> queued = a.save(row(a, 1));
    expect(FluentEngine().isIdle, isFalse, reason: 'a call is queued');
    expect(await FluentEngine().whenIdle(const Duration(milliseconds: 30)), isFalse);
    bool idle = false;
    final Future<void> waiting = FluentEngine().whenIdle(_limit).then((v) => idle = v);
    await b.save(row(b, 1)).timeout(_limit); // finishing a call of B must not announce idleness
    await pumpEventQueue(times: 30);
    expect(idle, isFalse, reason: 'the call on A is still queued');
    FluentDb.resumeQueue(dbKey: keyA);
    await queued.timeout(_limit);
    await waiting;
    expect(idle, isTrue);
  });

  test('closing while the whole queue is paused fails the queued calls at once instead of waiting for the drain timeout', () async {
    await FluentDb.pauseQueue();
    final Future<Object> queued = a.save(row(a, 1)).then<Object>((r) => r, onError: (Object e) => e);
    final List<FluentIssue> issues = [];
    final StreamSubscription<FluentIssue> sub = FluentDb.onIssue().listen(issues.add);
    await FluentDb.close().timeout(const Duration(seconds: 2));
    await sub.cancel();
    expect(await queued, isA<FluentCancelledException>());
    expect(issues.where((i) => i.kind == FluentIssueKind.shutdownTimeout), isEmpty);
  });

  test('a rolled-back nested transaction undoes its model changes once; the outer rollback does not undo them again', () async {
    int undone = 0;
    await expectLater(
      FluentDb.transaction(() async {
        await expectLater(
          FluentDb.transaction(() async {
            FluentTransactionScope.whenRolledBack(a.dbName, () => undone++);
            throw StateError('inner');
          }, dbKey: keyA),
          throwsStateError,
        );
        expect(undone, 1);
        throw StateError('outer');
      }, dbKey: keyA),
      throwsStateError,
    );
    expect(undone, 1);
  });
}
