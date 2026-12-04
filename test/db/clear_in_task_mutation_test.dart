// FluentDb.clear called from inside a running task skips that database (and only that one), found missing by mutation testing.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/schema_models.dart';

void main() {
  setUpFluentTests();

  late FluentDbKey keyA;
  late FluentDbKey keyB;
  late DynamicProvider a;
  late DynamicProvider b;
  late List<FluentIssue> issues;

  setUp(() async {
    await FluentDb.close();
    FluentDbInternals.reset();
    FluentLog.forgetIssues();
    final int now = DateTime.now().microsecondsSinceEpoch;
    keyA = FluentDbKey('ct_a_$now');
    keyB = FluentDbKey('ct_b_$now');
    a = DynamicProvider('ct_items', () => [FluentDbColumn.primary(), FluentDbColumn.text('t')]);
    b = DynamicProvider('ct_items', () => [FluentDbColumn.primary(), FluentDbColumn.text('t')]);
    await FluentDb.init([
      FluentGroup(dbKey: keyA, providerList: [a], inMemory: true),
      FluentGroup(dbKey: keyB, providerList: [b], inMemory: true),
    ]);
    issues = [];
    FluentLog.issues.listen(issues.add);
    await a.save(a.row({'t': 'x'}));
    await b.save(b.row({'t': 'y'}));
  });

  tearDown(() async {
    await FluentDb.close();
    FluentDbInternals.reset();
  });

  test('clear() inside a transaction runs in that transaction and is not reported as ignored', () async {
    await FluentDb.transaction(() => FluentDb.clear(dbKey: keyA), dbKey: keyA);
    await pumpEventQueue();
    expect(await a.count(), 0);
    expect(await b.count(), 1);
    expect(issues.where((i) => i.kind == FluentIssueKind.ignoredCall), isEmpty);
  });
}
