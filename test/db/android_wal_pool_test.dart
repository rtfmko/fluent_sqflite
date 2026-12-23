// dev.8.2 audit H2: with `androidWalEnabled` (what dev.8.1 sent) Android keeps a pool of native connections behind one
// Database, and a statement outside a transaction may run on another connection than the one the library configured:
// foreign keys were not switched off for a rebuild (child rows deleted), temporary tables were missing. The library keeps
// the pool off, also when the app's factory turns it on. Run on a phone or emulator (FLUENT_TEST_PLATFORM); on the
// desktop and iOS there is one connection anyway.
@Timeout(Duration(seconds: 60))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';

import '../helpers/schema_models.dart';

void main() {
  setUpFluentTests();


  DynamicProvider parents(FluentDbColumn Function() weight) => DynamicProvider.spec(
    'parents',
    TableSpec(columns: () => [FluentDbColumn.text('name'), weight()]),
  );

  DynamicProvider children() => DynamicProvider.spec(
    'children',
    TableSpec(
      columns: () => [
        FluentDbColumn(name: 'parent_id', type: FluentDbDataType.custom, customSql: 'INTEGER REFERENCES "parents"("id") ON DELETE CASCADE'),
      ],
    ),
  );

  for (final bool appPool in [false, true]) {
    group(appPool ? 'the app\'s factory turns the pool on:' : 'the plain factory:', () {
      setUp(() {
        if (!appPool) return;
        final DatabaseFactory previous = databaseFactory;
        databaseFactoryOrNull = previous.withDefaultOpenOptions(const DefaultOpenDatabaseOptionsSqflitePlugin(androidWalEnabled: true));
        addTearDown(() => databaseFactoryOrNull = previous);
      });

      Future<List<Object?>> values(Database db, String sql, {int times = 30}) async => [
        for (int i = 0; i < times; i++) (await db.rawQuery(sql)).first.values.first,
      ];

      test('PRAGMA foreign_keys read outside a transaction says what the library set', () async {
        final FluentTestDb db = FluentTestDb(name: 'pool_fk_${DateTime.now().microsecondsSinceEpoch}', persistent: true);
        final DynamicProvider p = parents(() => FluentDbColumn.integer('weight'));
        await db.open([p, children()]);
        addTearDown(db.close);

        expect(await values(p.db, 'PRAGMA foreign_keys'), everyElement(1));
      });

      test('a rebuild of a parent table keeps the child rows', () async {
        final FluentTestDb db = FluentTestDb(name: 'pool_cascade_${DateTime.now().microsecondsSinceEpoch}', persistent: true);
        final DynamicProvider p1 = parents(() => FluentDbColumn.integer('weight'));
        final DynamicProvider c1 = children();
        await db.open([p1, c1]);
        addTearDown(db.close);
        for (int i = 1; i <= 3; i++) {
          await p1.save(p1.row({'name': 'p$i', 'weight': i}));
          for (int j = 0; j < 3; j++) {
            await c1.save(c1.row({'parent_id': i}));
          }
        }
        expect(await c1.count(), 9);

        // A type change of a parent column rebuilds the table (create new, copy, DROP old, rename).
        final DynamicProvider c2 = children();
        await db.restart([parents(() => FluentDbColumn.real('weight')), c2]);

        expect(await c2.count(), 9, reason: 'DROP TABLE of the rebuild must not cascade');
      });

      // The same rebuild at runtime: by then the pool has read connections, so `PRAGMA foreign_keys` is answered by one of
      // them. SQLite below 3.35 (Android 11 and older) has no DROP COLUMN: the purge rebuilds the table.
      test('purging an archived parent column keeps the child rows', () async {
        final FluentTestDb db = FluentTestDb(name: 'pool_purge_${DateTime.now().microsecondsSinceEpoch}', persistent: true);
        final DynamicProvider p1 = DynamicProvider('parents', () => [FluentDbColumn.text('name'), FluentDbColumn.text('old')]);
        final DynamicProvider c1 = children();
        await db.open([p1, c1]);
        addTearDown(db.close);
        for (int i = 1; i <= 3; i++) {
          await p1.save(p1.row({'name': 'p$i', 'old': 'o'}));
          for (int j = 0; j < 3; j++) {
            await c1.save(c1.row({'parent_id': i}));
          }
        }
        final DynamicProvider p2 = DynamicProvider('parents', () => [FluentDbColumn.text('name')]);
        final DynamicProvider c2 = children();
        await db.restart([p2, c2]);
        db.clock.advance(const Duration(days: 1));
        expect(await c2.count(), 9);
        // A read on the main connection, as any app has made before it gets to a maintenance call.
        await p2.db.rawQuery('SELECT COUNT(*) FROM parents');

        await FluentDb.purgeArchivedColumns(olderThan: Duration.zero, dbKey: db.key);

        final List<Map<String, Object?>> columns = await p2.db.transaction((txn) => txn.rawQuery('PRAGMA table_info(parents)'));
        expect([for (final Map<String, Object?> c in columns) c['name']], isNot(contains(startsWith('old'))), reason: 'the purge ran');
        expect(await c2.count(), 9, reason: 'DROP TABLE of the rebuild must not cascade');
      });

      test('a long value list (temp table) can be read on the main connection', () async {
        final FluentTestDb db = FluentTestDb(name: 'pool_temp_${DateTime.now().microsecondsSinceEpoch}', persistent: true);
        final DynamicProvider p = parents(() => FluentDbColumn.integer('weight'));
        await db.open([p, children()], config: const FluentDbConfig(readConnections: 0));
        addTearDown(db.close);
        await p.save(p.row({'name': 'a', 'weight': 1}));

        final List<int> many = [for (int i = 1; i <= 1500; i++) i];
        final List<Object> errors = [];
        for (int i = 0; i < 20; i++) {
          try {
            expect(await p.find(where: FluentFilter.inList('weight', many)), hasLength(1));
          } catch (e) {
            errors.add(e);
          }
        }
        expect(errors, isEmpty);
      });

      test('a TEMP table created with execute is visible to the next rawQuery', () async {
        final FluentTestDb db = FluentTestDb(name: 'pool_temp_raw_${DateTime.now().microsecondsSinceEpoch}', persistent: true);
        final DynamicProvider p = parents(() => FluentDbColumn.integer('weight'));
        await db.open([p, children()]);
        addTearDown(db.close);

        await p.db.execute('CREATE TEMP TABLE probe_temp (v INTEGER)');
        final List<Object> errors = [];
        for (int i = 0; i < 20; i++) {
          try {
            await p.db.rawQuery('SELECT COUNT(*) FROM temp.probe_temp');
          } catch (e) {
            errors.add(e);
          }
        }
        await p.db.execute('DROP TABLE IF EXISTS temp.probe_temp');
        expect(errors, isEmpty);
      });

      test('connection settings are the same for every read outside a transaction', () async {
        final FluentTestDb db = FluentTestDb(name: 'pool_settings_${DateTime.now().microsecondsSinceEpoch}', persistent: true);
        final DynamicProvider p = parents(() => FluentDbColumn.integer('weight'));
        await db.open([p, children()]);
        addTearDown(db.close);

        final Map<String, Object?> outside = {};
        final Map<String, Object?> inside = {};
        for (final String pragma in ['cache_size', 'busy_timeout', 'synchronous', 'temp_store', 'foreign_keys', 'data_version', 'journal_mode']) {
          outside[pragma] = (await values(p.db, 'PRAGMA $pragma', times: 10)).toSet().toList();
          inside[pragma] = await p.db.transaction((txn) async => (await txn.rawQuery('PRAGMA $pragma')).first.values.first);
        }
        final Object? version = (await p.db.rawQuery('SELECT sqlite_version() AS v')).first['v'];
        // ignore: avoid_print
        print('[dev82] sqlite=$version\n[dev82] outside a transaction: $outside\n[dev82] inside: $inside');
        expect(outside['cache_size'], [inside['cache_size']]);
        expect(outside['foreign_keys'], [inside['foreign_keys']]);
      });
    });
  }
}
