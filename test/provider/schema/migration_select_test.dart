// A `rawSql` migration step with a SELECT (dev.8 A2). Android's `execSQL` refuses statements that return rows
// ("Queries can be performed using SQLiteDatabase query or rawQuery methods only"), so the library runs SELECT / VALUES
// through `rawQuery`. The desktop tests make the platform's refusal with the fault factory.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/faults.dart';
import '../../helpers/schema_models.dart';

const String androidRefusal = 'Queries can be performed using SQLiteDatabase query or rawQuery methods only.';

List<FluentDbColumn> base() => [FluentDbColumn.primary(), FluentDbColumn.text('name')];

void main() {
  setUpFluentTests();

  late FaultyDatabaseFactory faults;
  late FluentTestDb db;

  setUp(() async {
    faults = await FaultyDatabaseFactory.install();
    db = FluentTestDb(name: 'migration_select', persistent: true);
    // The platform refuses a statement that returns rows when it is sent as `execute`.
    faults.failWhere((c) => c.method == 'execute' && RegExp(r'^\s*(SELECT|VALUES)\b', caseSensitive: false).hasMatch(c.sql ?? ''), message: androidRefusal);
  });

  tearDown(() async {
    faults.heal();
    await db.close();
    faults.uninstall();
  });

  DynamicProvider withSteps(List<String> sql, {String id = 's1'}) => DynamicProvider.spec('t', TableSpec(columns: base, migrations: [FluentDbMigration(id: id, rawSql: sql)]));

  Future<DynamicProvider> existing() async {
    final DynamicProvider v1 = DynamicProvider('t', base);
    await db.open([v1]);
    await v1.save(v1.row({'name': 'a'}));
    return v1;
  }

  test('a step with SELECT runs as a query and the step is applied', () async {
    await existing();
    final DynamicProvider v2 = withSteps(['SELECT 1', 'UPDATE t SET name = upper(name)']);
    await db.restart([v2]);
    expect((await v2.findAll()).single['name'], 'A', reason: 'the statements after the SELECT ran');
    expect(faults.calls.any((c) => c.method == 'query' && c.sql == 'SELECT 1'), isTrue, reason: 'the SELECT went through rawQuery');
    expect(faults.injected, isEmpty, reason: 'nothing was sent as execute');
    await db.restart([v2]);
    expect(faults.calls.where((c) => c.sql == 'SELECT 1'), hasLength(1), reason: 'an applied step does not run again');
  });

  test('VALUES, lower case, leading space and a WITH ... SELECT-free mix: only row-returning statements change', () async {
    await existing();
    final DynamicProvider v2 = withSteps(['  select 2', 'VALUES (3)', "INSERT INTO t (name) VALUES ('b')", "CREATE TABLE sel_log (x)"]);
    await db.restart([v2]);
    expect((await v2.findAll()).length, 2);
    expect(faults.calls.where((c) => c.method == 'query' && (c.sql == '  select 2' || c.sql == 'VALUES (3)')), hasLength(2));
  });

  test('a SELECT that fails still fails the step typed', () async {
    await existing();
    final DynamicProvider v2 = withSteps(['SELECT * FROM missing_table']);
    await expectLater(db.restart([v2]), throwsA(isA<FluentException>()));
  });

  test('a table name that merely starts with select is a statement, not a query', () async {
    await existing();
    final DynamicProvider v2 = withSteps(['CREATE TABLE selected_rows (x)']);
    await db.restart([v2]);
    expect(faults.calls.where((c) => c.method == 'execute' && (c.sql ?? '').contains('selected_rows')), isNotEmpty);
  });
}
