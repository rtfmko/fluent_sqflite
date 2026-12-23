// dev.8.2 audit H2: a schema change rebuilds a parent table with foreign keys off. A factory that keeps a pool of
// connections behind one Database can switch them off on another connection than the one the transaction runs on: the
// rebuild must be refused then, not delete the child rows.
// ignore_for_file: implementation_imports, depend_on_referenced_packages
@Timeout(Duration(seconds: 30))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common/src/factory.dart' show SqfliteDatabaseFactory;
import 'package:sqflite_common/src/mixin/import_mixin.dart' show SqfliteInvokeHandler, buildDatabaseFactory;

import '../helpers/schema_models.dart';

void main() {
  setUpFluentTests();

  /// A factory whose `PRAGMA foreign_keys = OFF` does not reach the connection that runs the transactions.
  Future<void> installPooled() async {
    final DatabaseFactory inner = databaseFactory;
    final DatabaseFactory pooled = buildDatabaseFactory(
      tag: 'pooled',
      invokeMethod: (String method, [Object? arguments]) => (inner as SqfliteDatabaseFactory).wrapDatabaseException<Object?>(() async {
        if (arguments is Map && '${arguments['sql']}'.contains('foreign_keys = OFF')) return null;
        return (inner as SqfliteInvokeHandler).invokeMethod<Object?>(method, arguments);
      }),
    );
    await pooled.setDatabasesPath(await inner.getDatabasesPath());
    databaseFactoryOrNull = pooled;
    addTearDown(() => databaseFactoryOrNull = inner);
  }

  DynamicProvider parents(FluentDbColumn weight) => DynamicProvider('parents', () => [FluentDbColumn.text('name'), weight]);
  DynamicProvider children() => DynamicProvider(
    'children',
    () => [FluentDbColumn(name: 'parent_id', type: FluentDbDataType.custom, customSql: 'INTEGER REFERENCES "parents"("id") ON DELETE CASCADE')],
  );

  Future<FluentTestDb> filled() async {
    final FluentTestDb db = FluentTestDb(name: 'fk_guard_${DateTime.now().microsecondsSinceEpoch}', persistent: true);
    final DynamicProvider p = parents(FluentDbColumn.integer('weight'));
    final DynamicProvider c = children();
    await db.open([p, c]);
    addTearDown(db.close);
    await p.save(p.row({'name': 'a', 'weight': 1}));
    await c.saveAll([for (int i = 0; i < 3; i++) c.row({'parent_id': 1})]);
    return db;
  }

  for (final bool reset in [false, true]) {
    test('the rebuild is refused and every row stays${reset ? ', also with resetOnSchemaError' : ''}', () async {
      final FluentTestDb db = await filled();
      final DatabaseFactory plain = databaseFactory;
      await installPooled();
      await expectLater(
        db.restart([parents(FluentDbColumn.real('weight')), children()], resetOnSchemaError: reset),
        throwsA(isA<FluentSchemaException>().having((e) => e.code, 'code', FluentErrorCode.migrationRefused).having((e) => e.hint, 'hint', contains('androidWalEnabled'))),
      );
      databaseFactoryOrNull = plain;
      final DynamicProvider p = parents(FluentDbColumn.real('weight'));
      final DynamicProvider c = children();
      await db.restart([p, c]);
      expect((await p.count(), await c.count()), (1, 3));
    });
  }

  test('a start without a schema change is not affected', () async {
    final FluentTestDb db = await filled();
    await installPooled();
    final DynamicProvider c = children();
    await db.restart([parents(FluentDbColumn.integer('weight')), c]);
    expect(await c.count(), 3);
  });
}
