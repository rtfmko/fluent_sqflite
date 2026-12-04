// A pause waits for what runs (only on its own databases), found missing by mutation testing, round 2.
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
    keyA = FluentDbKey('pd_a_$now');
    keyB = FluentDbKey('pd_b_$now');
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

  test('a database pause keeps waiting for its own transaction when a task of another database finishes meanwhile', () async {
    final (Completer<void> releaseA, Future<void> doneA) = await hold(keyA);
    final (Completer<void> releaseB, Future<void> doneB) = await hold(keyB);
    bool paused = false;
    final Future<void> pause = FluentDb.pauseQueue(dbKey: keyA).then((_) => paused = true);
    await pumpEventQueue(times: 30);
    releaseB.complete();
    await doneB.timeout(_limit);
    await pumpEventQueue(times: 30);
    expect(paused, isFalse, reason: 'the transaction of A still runs');
    releaseA.complete();
    await doneA.timeout(_limit);
    await pause.timeout(_limit);
  });

}
