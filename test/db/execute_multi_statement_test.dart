// dev.8.2 audit M2: the Android and iOS plugins run only the first of several statements, FFI runs them all, so
// `execute` has to refuse them like `rawQuery` does.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/schema_models.dart';

void main() {
  setUpFluentTests();

  test('execute refuses several statements', () async {
    final FluentTestDb db = FluentTestDb(name: 'multi_${DateTime.now().microsecondsSinceEpoch}', persistent: true);
    final DynamicProvider p = DynamicProvider('t', () => [FluentDbColumn.text('a')]);
    await db.open([p]);
    addTearDown(db.close);

    Object? error;
    try {
      await p.execute('CREATE TABLE first_one (v INTEGER); CREATE TABLE second_one (v INTEGER)');
    } catch (e) {
      error = e;
    }
    final List<Map<String, Object?>> made = await p.db.rawQuery("SELECT name FROM sqlite_master WHERE name IN ('first_one', 'second_one') ORDER BY name");
    // ignore: avoid_print
    print('[dev82] execute of two statements: error=${error.runtimeType}, tables made: ${[for (final Map<String, Object?> r in made) r['name']]}');
    expect(error, isA<FluentArgumentException>(), reason: 'a phone would run only the first statement and say nothing');
    expect(made, isEmpty);
  });

  test('one statement with semicolons inside it or after it runs', () async {
    final FluentTestDb db = FluentTestDb(name: 'single_${DateTime.now().microsecondsSinceEpoch}', persistent: true);
    final DynamicProvider p = DynamicProvider('t', () => [FluentDbColumn.text('a')]);
    await db.open([p]);
    addTearDown(db.close);

    for (final String sql in [
      "INSERT INTO t (a) VALUES ('x;y');",
      "INSERT INTO t (a) VALUES ('z') ; -- done; really",
      'CREATE TRIGGER tr AFTER INSERT ON t BEGIN UPDATE t SET a = CASE WHEN a IS NULL THEN 1 ELSE a END; DELETE FROM t WHERE 0; END;',
      'CREATE TEMP TRIGGER IF NOT EXISTS tr2 AFTER DELETE ON t BEGIN SELECT 1; END',
    ]) {
      await p.execute(sql);
    }
    expect(await p.count(), 2);
    for (final String sql in [
      'CREATE TRIGGER tr3 AFTER INSERT ON t BEGIN SELECT 1; END; DELETE FROM t',
      'DELETE FROM t WHERE 0; DELETE FROM t',
    ]) {
      await expectLater(p.execute(sql), throwsA(isA<FluentArgumentException>()), reason: sql);
    }
    expect(await p.count(), 2);
  });

  test('a migration step with several statements in one string is refused and keeps the file', () async {
    final FluentDbKey key = FluentDbKey('multistep_${DateTime.now().microsecondsSinceEpoch}');
    addTearDown(FluentDb.close);
    Future<DynamicProvider> start(List<FluentDbMigration> steps) async {
      await FluentDb.close();
      final DynamicProvider p = DynamicProvider.spec('t', TableSpec(columns: () => [FluentDbColumn.text('a')], migrations: steps));
      await FluentDb.init([FluentGroup(dbKey: key, providerList: [p], resetOnSchemaError: true)]);
      return p;
    }

    final DynamicProvider old = await start(const []);
    await old.save(old.row({'a': 'keep'}));
    await expectLater(start(const [FluentDbMigration(id: 's', rawSql: ['UPDATE t SET a = a; DELETE FROM t'])]), throwsA(isA<FluentArgumentException>()));
    expect(await (await start(const [])).count(), 1);
  });

  test('a new install does not fail on an old step with several statements, which never runs there', () async {
    final FluentTestDb db = FluentTestDb(name: 'multistep_fresh_${DateTime.now().microsecondsSinceEpoch}', persistent: true);
    addTearDown(db.close);
    final DynamicProvider p = DynamicProvider.spec(
      't',
      TableSpec(columns: () => [FluentDbColumn.text('a')], migrations: const [FluentDbMigration(id: 's', rawSql: ['UPDATE t SET a = a; DELETE FROM t'])]),
    );
    await db.open([p]);
    await p.save(p.row({'a': 'x'}));
    await db.restart([p]);
    expect(await p.count(), 1, reason: 'the step was recorded as applied');
  });
}
