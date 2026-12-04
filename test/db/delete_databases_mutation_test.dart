// deleteDatabases details (which groups stay open, what is forgotten) found missing by mutation testing, round 2.
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../helpers/schema_models.dart';

DynamicProvider items(String table) => DynamicProvider(table, () => [FluentDbColumn.primary(), FluentDbColumn.text('t')]);

void main() {
  setUpFluentTests();

  late List<FluentIssue> issues;
  late StreamSubscription<FluentIssue> listener;
  int counter = 0;
  String name(String base) => 'dd_${base}_${counter++}';

  setUp(() async {
    await FluentDb.close();
    FluentDbInternals.reset();
    FluentLog.forgetIssues();
    issues = [];
    listener = FluentLog.issues.listen(issues.add);
  });

  tearDown(() async {
    FluentLifecycleHooks.deleteFile = (String path) => databaseFactory.deleteDatabase(path);
    await listener.cancel();
    await FluentDb.close();
    FluentDbInternals.reset();
    FluentLog.reset();
  });

  test('the measured costs of a deleted database are forgotten, not written into the new file', () async {
    final String n = name('stats');
    final DynamicProvider p = items('dd_stats');
    await FluentDb.init([FluentGroup(dbKey: FluentDbKey(n), providerList: [p])]);
    await p.save(p.row({'t': 'x'}));
    await p.find(where: FluentFilter.eq('t', 'x'));
    expect(FluentTableStatsTracker().costs(db: n), isNotEmpty, reason: 'the cost model measures it');
    await FluentDb.deleteDatabases(reopen: false);
    expect(FluentTableStatsTracker().costs(db: n), isEmpty);
  });
}
