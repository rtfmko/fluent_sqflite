// The cap of automatic indexes and what a dropped one gives back, found missing by mutation testing, round 2.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/schema_models.dart';

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late DynamicProvider users;

  Future<void> open(FluentTuning tuning) async {
    db = FluentTestDb(name: 'tidx_${DateTime.now().microsecondsSinceEpoch}');
    users = DynamicProvider('users', () => [FluentDbColumn.integer('id'), FluentDbColumn.text('status'), FluentDbColumn.integer('age')]);
    await db.open([users], fluentConfig: FluentConfig(diagnostics: FluentDiagnostics(tuning: tuning)));
    await pumpEventQueue();
  }

  tearDown(() => db.close());

  FluentTask read(String column, {String? orderBy}) => FluentTask(
    table: users.tableName,
    dbName: users.dbName,
    action: FluentDbAction.find,
    helper: TableHelper(where: '"$column" = ?', whereArgs: const ['a'], shape: '"$column" = ?', orderBy: orderBy),
  );

  Future<List<String>> autoIndexes() async => [for (final Map<String, Object?> r in await users.rawQuery("SELECT name FROM sqlite_master WHERE type = 'index' AND name LIKE 'fluent_auto_%' ORDER BY name")) r['name']! as String];

  Future<void> until(bool Function() done) async {
    for (int i = 0; i < 200 && !done(); i++) {
      await db.settle();
    }
    expect(done(), isTrue, reason: 'it never happened');
  }

  int count(FluentIssueKind kind) => db.issues.where((i) => i.kind == kind && i.subject != 'readConnections').length;

  test('at most maxIndexes automatic indexes are made; the cap counts the ones that exist', () async {
    await open(const FluentTuning(indexes: true, maxIndexes: 2));
    FluentTuner().proposeIndex(read('status'), users, const ['status']);
    await until(() => count(FluentIssueKind.tuned) == 1);
    FluentTuner().proposeIndex(read('age'), users, const ['age']);
    await until(() => count(FluentIssueKind.tuned) == 2);
    FluentTuner().proposeIndex(read('id'), users, const ['id']);
    await db.settle();
    expect(await autoIndexes(), ['fluent_auto_users_age', 'fluent_auto_users_status'], reason: 'the cap is reached');
  });

  test('an index that does not help is dropped, gives its slot back, and can be made again for another read', () async {
    await open(const FluentTuning(indexes: true, maxIndexes: 1));
    final FluentTask first = read('status');
    FluentTuner().proposeIndex(first, users, const ['status']);
    await until(() => count(FluentIssueKind.tuned) == 1);
    expect(await autoIndexes(), ['fluent_auto_users_status']);
    FluentTuner().onMeasured(first.costKey, 500);
    await until(() => count(FluentIssueKind.tuningReverted) == 1);
    expect(await autoIndexes(), isEmpty);

    FluentTuner().proposeIndex(read('status', orderBy: 'age'), users, const ['status']);
    await until(() => count(FluentIssueKind.tuned) == 2);
    expect(await autoIndexes(), ['fluent_auto_users_status'], reason: 'the slot and the name are free again');
  });
}
