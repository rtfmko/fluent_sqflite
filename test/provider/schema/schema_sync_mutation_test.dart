// Schema sync guarantees found by mutation testing: archive retention (in place and with a rebuild), rows the new
// schema rejects, steps that drop columns, adopted tables, affinity of declared types, DDL kept on rebuilds.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../helpers/old_sqlite.dart';
import '../../helpers/schema_models.dart';

List<FluentDbColumn> Function() cols(List<FluentDbColumn> Function() extra) => () => [FluentDbColumn.primary(), ...extra()];

Future<List<String>> columnNames(Database db, String table) async => [for (final r in await db.rawQuery("PRAGMA table_info('$table')")) r['name']! as String];

Future<List<String>> archivesOf(Database db, String table) async => [for (final String c in await columnNames(db, table)) if (c.startsWith('__fluent_removed_')) c];

Future<List<String>> sqlNames(Database db, String type) async => [for (final r in await db.rawQuery('SELECT name FROM sqlite_master WHERE type = ? ORDER BY name', [type])) r['name']! as String];

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late DynamicProvider last;
  Future<void> reopen(List<DynamicProvider> ps, {FluentColumnRemoval removedColumns = FluentColumnRemoval.archive}) async {
    last = ps.first;
    await db.restart(ps, removedColumns: removedColumns);
  }
  int counter = 0;
  setUp(() {
    db = FluentTestDb(name: 'ssm_${counter++}', persistent: true);
    db.clock.set(DateTime.utc(2026));
  });
  tearDown(() async {
    FluentLog.reset();
    FluentDb.setupLogging(enabled: false);
    await db.close();
  });

  group('archive retention', () {
    DynamicProvider keep() => DynamicProvider('t', cols(() => [FluentDbColumn.text('name')]));

    test('an archive is kept up to exactly the retention and purged after it (unchanged model)', () async {
      final v1 = DynamicProvider('t', cols(() => [FluentDbColumn.text('name'), FluentDbColumn.text('note')]));
      await db.open([v1]);
      await v1.db.insert('t', {'name': 'a', 'note': 'secret'});
      await reopen([keep()]);
      expect(await archivesOf(last.db, 't'), hasLength(1));

      db.clock.advance(const Duration(days: 30));
      await reopen([keep()]);
      expect(await archivesOf(last.db, 't'), hasLength(1), reason: 'exactly the retention is not older than the retention');

      db.clock.advance(const Duration(seconds: 1));
      await reopen([keep()]);
      final Database raw = last.db;
      expect(await archivesOf(raw, 't'), isEmpty);
      expect((await raw.query('t')).single['name'], 'a', reason: 'live data survives the purge');
      expect((await FluentDb.schemaReport()).single.history.any((h) => h.changes.any((c) => c.contains('purged archived column'))), isTrue);
    });

    test('with a rebuild, an archive within the retention is carried over with its data and an expired one is purged', () async {
      final v1 = DynamicProvider('t', cols(() => [FluentDbColumn.text('name'), FluentDbColumn.text('note'), FluentDbColumn.text('old')]));
      await db.open([v1]);
      await v1.db.insert('t', {'name': 'a', 'note': 'n', 'old': 'o'});
      await reopen([DynamicProvider('t', cols(() => [FluentDbColumn.text('name'), FluentDbColumn.text('old')]))]); // note archived (r2)
      db.clock.advance(const Duration(days: 20));
      // "old" goes later: its archive is younger.
      await reopen([keep()]);
      expect(await archivesOf(last.db, 't'), hasLength(2));

      // A change that needs a rebuild (a new CHECK) at day 40: the first archive is expired, the second is not.
      db.clock.advance(const Duration(days: 20));
      final checked = DynamicProvider.spec('t', TableSpec(columns: cols(() => [FluentDbColumn.text('name')]), checks: const [FluentCheck('length(name) > 0')]));
      await reopen([checked]);
      final Database raw = last.db;
      final List<String> archives = await archivesOf(raw, 't');
      expect(archives, hasLength(1));
      expect(archives.single, contains('old'));
      expect((await raw.rawQuery('SELECT "${archives.single}" AS v FROM t')).single['v'], 'o', reason: 'the younger archive keeps its data through the rebuild');
    });

    test('an expired archive is purged together with other changes that do not need a rebuild', () async {
      final v1 = DynamicProvider('t', cols(() => [FluentDbColumn.text('name'), FluentDbColumn.text('note')]));
      await db.open([v1]);
      await reopen([keep()]);
      db.clock.advance(const Duration(days: 31));
      await reopen([DynamicProvider('t', cols(() => [FluentDbColumn.text('name'), FluentDbColumn.text('extra')]))]);
      final Database raw = last.db;
      expect(await archivesOf(raw, 't'), isEmpty);
      expect(await columnNames(raw, 't'), contains('extra'));
    });
  });

  group('removal in place', () {
    test('a column with a UNIQUE rule is archived through a rebuild so the archive stays free of rules', () async {
      final v1 = DynamicProvider('t', cols(() => [FluentDbColumn.text('name'), FluentDbColumn.text('code', isUnique: true)]));
      await db.open([v1]);
      await v1.db.insert('t', {'name': 'a', 'code': 'x'});
      await reopen([DynamicProvider('t', cols(() => [FluentDbColumn.text('name')]))]);
      final Database raw = last.db;
      final String sql = (await raw.rawQuery("SELECT sql FROM sqlite_master WHERE name = 't'")).single['sql']! as String;
      expect(sql.toUpperCase().contains('UNIQUE'), isFalse, reason: 'archives act on data when they keep rules');
      await raw.insert('t', {'name': 'b'});
      await raw.insert('t', {'name': 'c'});
      expect(await raw.query('t'), hasLength(3));
    });

    test('FluentColumnRemoval.drop removes the column and its data, an in-place drop keeps the other rows', () async {
      final v1 = DynamicProvider('t', cols(() => [FluentDbColumn.text('name'), FluentDbColumn.text('note')]));
      await db.open([v1]);
      await v1.db.insert('t', {'name': 'a', 'note': 'x'});
      await reopen([DynamicProvider('t', cols(() => [FluentDbColumn.text('name')]))], removedColumns: FluentColumnRemoval.drop);
      final Database raw = last.db;
      expect(await columnNames(raw, 't'), isNot(contains('note')));
      expect((await columnNames(raw, 't')).where((c) => c.startsWith('__fluent_removed_')), isEmpty);
      expect((await raw.query('t')).single['name'], 'a');
      expect((await FluentDb.schemaReport()).single.history.expand((h) => h.changes).join(' '), contains('dropped column "note"'));
    });
  });

  group('declared type affinity (restoreColumns from a table made outside the library)', () {
    FluentDbColumn custom(String name, String sql) => FluentDbColumn(name: name, type: FluentDbDataType.custom, customSql: sql);

    // An outside table has "src" declared as [srcType]; the library archives it, then a step restores it into "dst".
    Future<Object?> restore(String srcType, FluentDbColumn Function() dst) async {
      db = FluentTestDb(name: 'aff_${counter++}', persistent: true);
      db.clock.set(DateTime.utc(2026));
      await db.open([DynamicProvider('other', cols(() => []))]);
      await FluentTestDb.closeCurrent();
      final Database raw = await openDatabase('${await getDatabasesPath()}/${db.name}.db');
      await raw.execute('CREATE TABLE "t" ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "keep" TEXT, "src" $srcType)');
      await raw.insert('t', {'keep': 'k', 'src': 1});
      await raw.close();
      await db.open([DynamicProvider('t', cols(() => [FluentDbColumn.text('keep')]))]);
      final v3 = DynamicProvider.spec(
        't',
        TableSpec(columns: cols(() => [FluentDbColumn.text('keep'), dst()]), migrations: const [FluentDbMigration(id: 'r', restoreColumns: {'src': 'dst'})]),
      );
      Object? error;
      try {
        await db.restart([v3]);
      } catch (e) {
        error = e;
      }
      await db.close();
      return error;
    }

    final Map<String, (String, FluentDbColumn Function())> same = {
      'VARCHAR into text': ('VARCHAR(20)', () => FluentDbColumn.text('dst')),
      'CLOB into text': ('CLOB', () => FluentDbColumn.text('dst')),
      'DOUBLE into real': ('DOUBLE', () => FluentDbColumn.real('dst')),
      'FLOAT into real': ('FLOAT', () => FluentDbColumn.real('dst')),
      'BIGINT into integer': ('BIGINT', () => FluentDbColumn.integer('dst')),
      'DECIMAL into NUMERIC': ('DECIMAL(5,2)', () => custom('dst', 'NUMERIC')),
      'BLOB into blob': ('BLOB', () => FluentDbColumn.blob('dst')),
      'no declared type into blob': ('', () => FluentDbColumn.blob('dst')),
    };
    final Map<String, (String, FluentDbColumn Function())> different = {
      'VARCHAR into integer': ('VARCHAR(20)', () => FluentDbColumn.integer('dst')),
      'VARCHAR into NUMERIC': ('VARCHAR(20)', () => custom('dst', 'NUMERIC')),
      'VARCHAR into blob': ('VARCHAR(20)', () => FluentDbColumn.blob('dst')),
      'VARCHAR into real': ('VARCHAR(20)', () => FluentDbColumn.real('dst')),
      'CLOB into integer': ('CLOB', () => FluentDbColumn.integer('dst')),
      'DOUBLE into integer': ('DOUBLE', () => FluentDbColumn.integer('dst')),
      'DOUBLE into text': ('DOUBLE', () => FluentDbColumn.text('dst')),
      'DOUBLE into NUMERIC': ('DOUBLE', () => custom('dst', 'NUMERIC')),
      'FLOAT into text': ('FLOAT', () => FluentDbColumn.text('dst')),
      'FLOAT into NUMERIC': ('FLOAT', () => custom('dst', 'NUMERIC')),
      'BIGINT into text': ('BIGINT', () => FluentDbColumn.text('dst')),
      'BIGINT into NUMERIC': ('BIGINT', () => custom('dst', 'NUMERIC')),
      'DECIMAL into integer': ('DECIMAL(5,2)', () => FluentDbColumn.integer('dst')),
      'BLOB into text': ('BLOB', () => FluentDbColumn.text('dst')),
      'BLOB into NUMERIC': ('BLOB', () => custom('dst', 'NUMERIC')),
      'no declared type into text': ('', () => FluentDbColumn.text('dst')),
      'no declared type into NUMERIC': ('', () => custom('dst', 'NUMERIC')),
    };

    for (final MapEntry<String, (String, FluentDbColumn Function())> e in same.entries) {
      test('restoring ${e.key} is allowed (same SQLite affinity)', () async {
        expect(await restore(e.value.$1, e.value.$2), isNull);
      });
    }
    for (final MapEntry<String, (String, FluentDbColumn Function())> e in different.entries) {
      test('restoring ${e.key} is refused (other affinity), nothing is changed', () async {
        expect(await restore(e.value.$1, e.value.$2), isA<FluentException>());
      });
    }
  });

  group('tables made outside the library (adopted snapshot)', () {
    Future<Database> outside(List<String> statements) async {
      await db.open([DynamicProvider('other', cols(() => []))]);
      await FluentTestDb.closeCurrent();
      final Database raw = await openDatabase('${await getDatabasesPath()}/${db.name}.db');
      for (final String sql in statements) {
        await raw.execute(sql);
      }
      return raw;
    }

    test('a table that already matches the model (spelled differently) is adopted without a rebuild', () async {
      final Database raw = await outside([
        'CREATE TABLE "t" ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "name"  text   NOT NULL, "n" integer, "amount" NUMERIC(10,2), "we""ird" TEXT, "_fs_metadata" TEXT, "expiry_date" INTEGER, check ( n  >  0 ))',
        'CREATE INDEX idx_t_name ON t (name)',
        'CREATE INDEX app_own ON t (n)',
      ]);
      await raw.insert('t', {'name': 'a', 'n': 1});
      await raw.close();
      final p = DynamicProvider.spec(
        't',
        TableSpec(columns: cols(() => [FluentDbColumn.text('name', isNotNull: true, indexed: true), FluentDbColumn.integer('n'), FluentDbColumn(name: 'amount', type: FluentDbDataType.custom, customSql: 'NUMERIC(10,2)'), FluentDbColumn.text('we"ird')]), checks: const [FluentCheck('N > 0')]),
      );
      final FluentMigrationPlan plan = await db.plan([p]);
      expect(plan.rebuilds, isFalse, reason: 'same rules, only spelled differently: nothing to rebuild');
      await db.restart([p]);
      expect((await p.db.query('t')).single['name'], 'a');
      expect(await sqlNames(p.db, 'index'), containsAll(['app_own', 'idx_t_name']), reason: 'the 1.x style index is adopted, the app index is kept');
      expect(await sqlNames(p.db, 'table'), isNot(contains('__fluent_rejected_t_r1')));

      // The adopted index belongs to the model: it goes when the model drops it; the app's own index stays.
      final again = DynamicProvider.spec(
        't',
        TableSpec(columns: cols(() => [FluentDbColumn.text('name', isNotNull: true), FluentDbColumn.integer('n'), FluentDbColumn(name: 'amount', type: FluentDbDataType.custom, customSql: 'NUMERIC(10,2)'), FluentDbColumn.text('we"ird')]), checks: const [FluentCheck('N > 0')]),
      );
      await db.restart([again]);
      expect(await sqlNames(again.db, 'index'), contains('app_own'));
      expect(await sqlNames(again.db, 'index'), isNot(contains('idx_t_name')));
    });

    test('a CHECK that differs only inside a string literal is another rule (the literal is case sensitive)', () async {
      final Database raw = await outside([
        '''CREATE TABLE "t" ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "name" TEXT, "_fs_metadata" TEXT, "expiry_date" INTEGER, CHECK (name <> 'abc'))''',
        'CREATE INDEX "idx_t_expiry_date" ON "t" ("expiry_date")',
      ]);
      await raw.close();
      final same = DynamicProvider.spec('t', TableSpec(columns: cols(() => [FluentDbColumn.text('name')]), checks: const [FluentCheck("NAME  <>  'abc'")]));
      expect((await db.plan([same])).isEmpty, isTrue, reason: 'only spelling differs');
      final other = DynamicProvider.spec('t', TableSpec(columns: cols(() => [FluentDbColumn.text('name')]), checks: const [FluentCheck("name <> 'ABC'")]));
      final FluentMigrationPlan plan = await db.plan([other]);
      expect(plan.changes.map((c) => c.kind), contains(FluentSchemaChangeKind.constraints));
    });

    test('archive columns of an earlier library version are adopted with their numbers; the next archive takes a higher revision', () async {
      final Database raw = await outside([
        'CREATE TABLE "t" ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "name" TEXT, "gone" TEXT, "__fluent_removed_old_r4" TEXT, "_fs_metadata" TEXT, "expiry_date" INTEGER)',
      ]);
      await raw.insert('t', {'name': 'a', 'gone': 'g', '__fluent_removed_old_r4': 'o'});
      await raw.close();
      final p = DynamicProvider('t', cols(() => [FluentDbColumn.text('name')]));
      await db.restart([p]);
      final List<String> archives = await archivesOf(p.db, 't');
      expect(archives, containsAll(['__fluent_removed_old_r4', '__fluent_removed_gone_r5']), reason: 'a new archive never takes a name of an older one');
      final row = (await p.db.rawQuery('SELECT "__fluent_removed_old_r4" AS o, "__fluent_removed_gone_r5" AS g FROM t')).single;
      expect(row, {'o': 'o', 'g': 'g'});
    });

    test('a table with a primary key of several columns is adopted as it is (the key is not a CHECK)', () async {
      final Database raw = await outside([
        'CREATE TABLE "t" ("a" INTEGER NOT NULL, "b" INTEGER NOT NULL, "v" TEXT, "_fs_metadata" TEXT, "expiry_date" INTEGER, PRIMARY KEY ("a", "b"))',
        'CREATE INDEX "idx_t_expiry_date" ON "t" ("expiry_date")',
      ]);
      await raw.insert('t', {'a': 1, 'b': 2, 'v': 'x'});
      await raw.close();
      final p = DynamicProvider.spec(
        't',
        TableSpec(
          columns: () => [FluentDbColumn.integer('a'), FluentDbColumn.integer('b'), FluentDbColumn.text('v')],
          keys: () => [FluentDbColumn(name: 'a', type: FluentDbDataType.integer, isPrimaryKey: true), FluentDbColumn(name: 'b', type: FluentDbDataType.integer, isPrimaryKey: true)],
        ),
      );
      final plan = await db.plan([p]);
      expect(plan.changes.map((c) => c.description), isEmpty);
    });
  });

  group('one-time steps', () {
    List<FluentDbColumn> base() => [FluentDbColumn.primary(), FluentDbColumn.text('name')];

    test('a failing step rolls the whole start back; the error keeps the original cause and hint, the corrected step runs next start', () async {
      final v1 = DynamicProvider('t', base);
      await db.open([v1]);
      await v1.db.insert('t', {'name': 'a'});
      final Object inner = StateError('inner');
      final bad = DynamicProvider.spec(
        't',
        TableSpec(
          columns: () => [...base(), FluentDbColumn.text('extra')],
          migrations: [
            FluentDbMigration(id: 's1', onMigrate: (txn) async => throw FluentSchemaException('step says no', hint: 'try yes', cause: inner)),
          ],
        ),
      );
      Object? error;
      try {
        await db.restart([bad]);
      } catch (e) {
        error = e;
      }
      expect(error, isA<FluentSchemaException>());
      final FluentSchemaException e = error! as FluentSchemaException;
      expect(e.code, FluentErrorCode.migrationFailed);
      expect(e.message, contains('step says no'), reason: 'what failed is told');
      expect(e.hint, contains('try yes'), reason: 'the hint of the step error is kept');
      expect(e.cause, same(inner), reason: 'the original error stays the cause');
      FluentDbInternals.reset();

      // Nothing was changed: the column of the failed start is not there.
      final Database raw = await openDatabase('${await getDatabasesPath()}/${db.name}.db');
      expect(await columnNames(raw, 't'), isNot(contains('extra')));
      await raw.close();

      final ran = <String>[];
      final fixed = DynamicProvider.spec(
        't',
        TableSpec(columns: () => [...base(), FluentDbColumn.text('extra')], migrations: [FluentDbMigration(id: 's1', onMigrate: (txn) async => ran.add('s1'))]),
      );
      await db.restart([fixed]);
      expect(ran, ['s1']);
      expect(await columnNames(fixed.db, 't'), contains('extra'));
    });

    test('a step on a table that was just created is only marked applied; inserting steps are reported, others are not', () async {
      final inserting = DynamicProvider.spec(
        't',
        TableSpec(columns: base, migrations: const [FluentDbMigration(id: 'seed', rawSql: ["insert into t (name) values ('x')"])]),
      );
      await db.open([inserting]);
      expect(await inserting.db.query('t'), isEmpty, reason: 'steps never run on a new table');
      expect(db.issues.where((i) => i.kind == FluentIssueKind.stepOnNewTable), hasLength(1));

      final updating = DynamicProvider.spec(
        'u',
        TableSpec(columns: base, migrations: const [FluentDbMigration(id: 'fix', rawSql: ["UPDATE u SET name = 'x'"])]),
      );
      final int before = db.issues.where((i) => i.kind == FluentIssueKind.stepOnNewTable).length;
      await db.restart([inserting, updating]);
      expect(db.issues.where((i) => i.kind == FluentIssueKind.stepOnNewTable).length, before, reason: 'an UPDATE step on a new table is not an insert');
    });

    test('dropColumns of a step deletes a live column and its archive; a column the model still has is kept with a hint', () async {
      final v1 = DynamicProvider('t', () => [...base(), FluentDbColumn.text('legacy'), FluentDbColumn.text('keepme')]);
      await db.open([v1]);
      await v1.db.insert('t', {'name': 'a', 'legacy': 'l', 'keepme': 'k'});
      final v2 = DynamicProvider.spec(
        't',
        TableSpec(columns: () => [...base(), FluentDbColumn.text('keepme')], migrations: const [FluentDbMigration(id: 'drop', dropColumns: ['legacy', 'keepme'])]),
      );
      await db.restart([v2]);
      final Database raw = v2.db;
      final List<String> names = await columnNames(raw, 't');
      expect(names, isNot(contains('legacy')));
      expect(await archivesOf(raw, 't'), isEmpty, reason: 'a column dropped by a step is not archived');
      expect((await raw.query('t')).single['keepme'], 'k', reason: 'a column of the model is never dropped by a step');
      expect(db.issues.where((i) => i.kind == FluentIssueKind.migrationSkipped && i.title.contains('keepme')), hasLength(1));
      expect((await FluentDb.schemaReport()).single.history.expand((h) => h.changes).join(' '), contains('step "drop": dropped column "legacy"'));

      // The step is applied: when the model has the column again and drops it later, it is archived like any removed column.
      List<FluentDbColumn> withLegacy() => [...base(), FluentDbColumn.text('keepme'), FluentDbColumn.text('legacy')];
      const FluentDbMigration drop = FluentDbMigration(id: 'drop', dropColumns: ['legacy', 'keepme']);
      final v3 = DynamicProvider.spec('t', TableSpec(columns: withLegacy, migrations: const [drop]));
      await db.restart([v3]);
      await v3.db.update('t', {'legacy': 'second life'});
      final v4 = DynamicProvider.spec('t', TableSpec(columns: () => [...base(), FluentDbColumn.text('keepme')], migrations: const [drop]));
      await db.restart([v4]);
      final List<String> archives = await archivesOf(v4.db, 't');
      expect(archives, hasLength(1), reason: 'an applied step drops nothing any more: the removed column is archived with its data');
      expect((await v4.db.rawQuery('SELECT "${archives.single}" AS v FROM t')).single['v'], 'second life');
      expect(await columnNames(v4.db, 't'), isNot(contains('legacy')));
    });

    test('restoreColumns copies archived data back, skips NULLs of the archive, and the archive is gone afterwards', () async {
      final v1 = DynamicProvider('t', () => [...base(), FluentDbColumn.text('nick')]);
      await db.open([v1]);
      await v1.db.insert('t', {'name': 'a', 'nick': 'aa'});
      await v1.db.insert('t', {'name': 'b'});
      await db.restart([DynamicProvider('t', base)]);
      final v3 = DynamicProvider.spec(
        't',
        TableSpec(columns: () => [...base(), FluentDbColumn.text('display')], migrations: const [FluentDbMigration(id: 'restore', restoreColumns: {'nick': 'display'})]),
      );
      await db.restart([v3]);
      expect([for (final r in await v3.db.query('t', orderBy: 'id')) r['display']], ['aa', null]);
      expect(await archivesOf(v3.db, 't'), isEmpty);
      expect((await FluentDb.schemaReport()).single.history.expand((h) => h.changes).join(' '), contains('restored "nick" into "display"'));
    });
  });

  group('rebuild keeps what depends on the table', () {
    List<FluentDbColumn> base() => [FluentDbColumn.primary(), FluentDbColumn.text('name'), FluentDbColumn.text('note')];

    test('views, triggers (also of other tables), the app indexes and the id counter survive a rebuild', () async {
      final v1 = DynamicProvider('items', base);
      await db.open([v1]);
      final Database raw = v1.db;
      await raw.execute('CREATE TABLE app_log (msg TEXT)');
      await raw.execute('CREATE VIEW items_names AS SELECT name FROM items');
      await raw.execute('CREATE TRIGGER trg_items AFTER INSERT ON items BEGIN INSERT INTO app_log (msg) VALUES (NEW.name); END');
      await raw.execute('CREATE TRIGGER trg_log AFTER INSERT ON app_log BEGIN UPDATE items SET note = NEW.msg WHERE name = NEW.msg; END');
      await raw.execute('CREATE INDEX app_items_note ON items (note)');
      for (final String n in ['a', 'b', 'c']) {
        await raw.insert('items', {'name': n});
      }
      await raw.delete('items', where: 'name = ?', whereArgs: ['c']);

      // A CHECK makes the sync rebuild the table.
      final v2 = DynamicProvider.spec('items', TableSpec(columns: base, checks: const [FluentCheck('length(name) > 0')]));
      await db.restart([v2]);
      final Database after = v2.db;
      expect(await sqlNames(after, 'view'), ['items_names']);
      expect(await sqlNames(after, 'trigger'), containsAll(['trg_items', 'trg_log']));
      expect(await sqlNames(after, 'index'), contains('app_items_note'));
      expect([for (final r in await after.query('items', orderBy: 'id')) r['name']], ['a', 'b']);
      expect([for (final r in await after.query('items_names')) r['name']], ['a', 'b'], reason: 'the view works');

      await after.insert('items', {'name': 'd'});
      expect((await after.query('items', where: 'name = ?', whereArgs: ['d'])).single['id'], 4, reason: 'an id that was handed out is not used again');
      expect((await after.query('app_log')).map((r) => r['msg']), contains('d'), reason: 'the trigger of the table fires after the rebuild');
      expect((await after.query('items', where: 'name = ?', whereArgs: ['d'])).single['note'], 'd', reason: 'the trigger of another table that changes this one works');
      expect(db.issues.where((i) => i.kind == FluentIssueKind.viewOrTrigger || i.kind == FluentIssueKind.brokenTrigger), isEmpty);
    });

    test('a view or trigger the new schema breaks is reported by name, the view is dropped, the trigger is kept', () async {
      final v1 = DynamicProvider('items', base);
      await db.open([v1]);
      final Database raw = v1.db;
      await raw.execute('CREATE VIEW items_notes AS SELECT note FROM items');
      await raw.execute("CREATE TRIGGER trg_note AFTER INSERT ON items BEGIN UPDATE items SET note = 'x' WHERE id = NEW.id; END");
      await raw.execute('CREATE TRIGGER trg_fine AFTER INSERT ON items BEGIN SELECT 1; END');
      final v2 = DynamicProvider.spec('items', TableSpec(columns: () => [FluentDbColumn.primary(), FluentDbColumn.text('name')], checks: const [FluentCheck('length(name) > 0')]));
      await db.restart([v2], removedColumns: FluentColumnRemoval.drop);

      final Database after = v2.db;
      expect(await sqlNames(after, 'view'), isEmpty);
      expect(await sqlNames(after, 'trigger'), containsAll(['trg_note', 'trg_fine']));
      final broken = db.issues.where((i) => i.kind == FluentIssueKind.brokenTrigger).toList();
      expect(broken.map((i) => i.subject), ['trg_note'], reason: 'only the trigger that no longer fits is reported');
      expect(db.issues.where((i) => i.kind == FluentIssueKind.viewOrTrigger).map((i) => i.title).join(), contains('items_notes'));
      expect((await FluentDb.schemaReport()).single.history.expand((h) => h.changes).join(' '), contains('could not recreate view "items_notes"'));
    });
  });

  group('indexes', () {
    List<FluentDbColumn> base() => [FluentDbColumn.primary(), FluentDbColumn.text('name'), FluentDbColumn.text('code')];

    test('a changed index definition is recreated, a removed one dropped, an unchanged one untouched; the app index of the same name is left alone', () async {
      final v1 = DynamicProvider.spec('t', TableSpec(columns: base, indexes: [const FluentIndex(['name'], name: 'by_name'), const FluentIndex(['code'], name: 'by_code')]));
      await db.open([v1]);
      await v1.db.execute('CREATE INDEX app_mine ON t (name, code)');
      for (final String n in ['a', 'a']) {
        await v1.db.insert('t', {'name': n, 'code': n});
      }
      final v2 = DynamicProvider.spec('t', TableSpec(columns: base, indexes: [const FluentIndex(['name', 'code'], name: 'by_name'), const FluentIndex(['name'], name: 'app_mine')]));
      await db.restart([v2]);
      final Database raw = v2.db;
      final List<String> indexNames = await sqlNames(raw, 'index');
      expect(indexNames, containsAll(['app_mine', 'by_name']));
      expect(indexNames, isNot(contains('by_code')));
      final String byName = (await raw.rawQuery("SELECT sql FROM sqlite_master WHERE name = 'by_name'")).single['sql']! as String;
      expect(byName, contains('"code"'), reason: 'the index of the library was recreated with the new columns');
      final String mine = (await raw.rawQuery("SELECT sql FROM sqlite_master WHERE name = 'app_mine'")).single['sql']! as String;
      expect(mine, contains('code'), reason: 'an index the app made is not replaced by the model one of the same name');
      final skipped = db.issues.where((i) => i.kind == FluentIssueKind.indexSkipped).toList();
      expect(skipped, hasLength(1));
      expect(skipped.single.subject, 'app_mine');
      final String changes = (await FluentDb.schemaReport()).single.history.expand((h) => h.changes).join(' | ');
      expect(changes, contains('recreated index "by_name"'));
      expect(changes, contains('dropped index "by_code"'));
    });

    test('an index of the model that is already in the database as the same definition (made by hand) is taken over without a change', () async {
      final v1 = DynamicProvider('t', base);
      await db.open([v1]);
      await v1.db.execute('CREATE INDEX by_name ON t (name)');
      final v2 = DynamicProvider.spec('t', TableSpec(columns: base, indexes: [const FluentIndex(['name'], name: 'by_name')]));
      await db.restart([v2]);
      expect(db.issues.where((i) => i.kind == FluentIssueKind.indexSkipped), isEmpty);
      // It is the model's now: removing it from the model drops it.
      final v3 = DynamicProvider('t', base);
      await db.restart([v3]);
      expect(await sqlNames(v3.db, 'index'), isNot(contains('by_name')));
    });
  });

  group('warnings about changes that keep the data but probably not as meant', () {
    Iterable<FluentIssue> issuesOf(FluentIssueKind kind) => db.issues.where((i) => i.kind == kind);

    test('a changed column type is reported only when rows exist and the affinity changes', () async {
      final v1 = DynamicProvider('t', cols(() => [FluentDbColumn.text('a'), FluentDbColumn.text('b'), FluentDbColumn.integer('c')]));
      await db.open([v1]);
      final v2 = DynamicProvider('t', cols(() => [FluentDbColumn.integer('a'), FluentDbColumn.text('b'), FluentDbColumn.integer('c')]));
      await db.restart([v2]);
      expect(issuesOf(FluentIssueKind.columnTypeChanged), isEmpty, reason: 'no rows, nothing can be misread');

      await v2.db.insert('t', {'a': 1, 'b': 'x', 'c': 1});
      final v3 = DynamicProvider('t', cols(() => [FluentDbColumn.text('a'), FluentDbColumn.real('b'), FluentDbColumn.boolean('c')]));
      await db.restart([v3]);
      final List<FluentIssue> changed = issuesOf(FluentIssueKind.columnTypeChanged).toList();
      expect(changed.map((i) => i.subject), unorderedEquals(['a', 'b']), reason: 'integer -> boolean keeps the INTEGER affinity');
      expect(changed.firstWhere((i) => i.subject == 'a').title, allOf(contains('INTEGER'), contains('TEXT')));
    });

    test('a removed column next to a new one of the same type hints at a rename (archive or drop wording); different types do not', () async {
      final v1 = DynamicProvider('t', cols(() => [FluentDbColumn.text('old_name'), FluentDbColumn.integer('n')]));
      await db.open([v1]);
      await v1.db.insert('t', {'old_name': 'x', 'n': 1});
      final v2 = DynamicProvider('t', cols(() => [FluentDbColumn.text('new_name'), FluentDbColumn.integer('n')]));
      await db.restart([v2]);
      final List<FluentIssue> rename = issuesOf(FluentIssueKind.possibleRename).toList();
      expect(rename, hasLength(1));
      expect(rename.single.title, allOf(contains('"old_name"'), contains('"new_name"'), contains('were archived')));
      expect(rename.single.fix, contains('restoreColumns'));

      final v3 = DynamicProvider('t', cols(() => [FluentDbColumn.real('other'), FluentDbColumn.integer('n')]));
      await db.restart([v3]);
      expect(issuesOf(FluentIssueKind.possibleRename), hasLength(1), reason: 'a real column does not look like the removed text one');

      final v4 = DynamicProvider('t', cols(() => [FluentDbColumn.real('other'), FluentDbColumn.integer('n'), FluentDbColumn.text('again')]));
      await db.restart([v4], removedColumns: FluentColumnRemoval.drop);
      expect(issuesOf(FluentIssueKind.possibleRename), hasLength(1), reason: 'nothing was removed this time');
    });

    test('with removedColumns: drop the rename hint says the values were dropped and points to oldName', () async {
      final v1 = DynamicProvider('t', cols(() => [FluentDbColumn.text('old_name')]));
      await db.open([v1]);
      await v1.db.insert('t', {'old_name': 'x'});
      final v2 = DynamicProvider('t', cols(() => [FluentDbColumn.text('new_name')]));
      await db.restart([v2], removedColumns: FluentColumnRemoval.drop);
      final FluentIssue issue = issuesOf(FluentIssueKind.possibleRename).single;
      expect(issue.title, contains('were dropped'));
      expect(issue.fix, contains('oldName'));
    });

    test('a column that comes back as the same type reports where its archived values are', () async {
      final v1 = DynamicProvider('t', cols(() => [FluentDbColumn.text('name'), FluentDbColumn.text('note')]));
      await db.open([v1]);
      await v1.db.insert('t', {'name': 'a', 'note': 'n'});
      await db.restart([DynamicProvider('t', cols(() => [FluentDbColumn.text('name')]))]);
      final same = DynamicProvider('t', cols(() => [FluentDbColumn.text('name'), FluentDbColumn.text('note')]));
      await db.restart([same]);
      expect(issuesOf(FluentIssueKind.columnRestorable).single.subject, 'note');
      expect((await same.db.query('t')).single['note'], isNull, reason: 'it starts empty; the values stay in the archive');
    });
  });

  group('the plan names every kind of change', () {
    Future<List<(FluentSchemaChangeKind, String)>> planOf(DynamicProvider p, {FluentColumnRemoval removedColumns = FluentColumnRemoval.archive}) async =>
        [for (final c in (await db.plan([p], removedColumns: removedColumns)).changes) (c.kind, c.description)];

    test('renames, archives, drops, a new NOT NULL column, a new key and purged archives are described, in place and with a rebuild', () async {
      final v1 = DynamicProvider('t', cols(() => [FluentDbColumn.text('a'), FluentDbColumn.text('b'), FluentDbColumn.text('u', isUnique: true), FluentDbColumn.text('keep')]));
      await db.open([v1]);
      await v1.db.insert('t', {'a': 'x', 'b': 'y', 'u': 'z', 'keep': 'k'});

      // In place: a rename, an archive, a new NOT NULL column that existing rows cannot have yet.
      final inPlace = DynamicProvider(
        't',
        cols(() => [FluentDbColumn(name: 'c', type: FluentDbDataType.text, oldName: 'a'), FluentDbColumn.text('u', isUnique: true), FluentDbColumn.text('keep'), FluentDbColumn.text('must', isNotNull: true)]),
      );
      final List<(FluentSchemaChangeKind, String)> changes = await planOf(inPlace);
      final List<String> inPlaceTexts = [for (final c in changes) c.$2];
      expect(inPlaceTexts, contains('renamed column "a" to "c"'));
      expect(inPlaceTexts.where((t) => t.startsWith('archived column "b" as "__fluent_removed_b_r2"')), hasLength(1));
      // Without RENAME COLUMN (before 3.25) a rename rebuilds the table, and the plan words this as the rebuild does.
      expect(inPlaceTexts, contains(await sqliteAtLeast(25) ? 'added column "must" (NOT NULL pending: existing rows have no value)' : 'added column "must" (NOT NULL pending)'));

      // Dropping a column with a rule (UNIQUE) needs a rebuild: it is described too.
      final dropping = DynamicProvider('t', cols(() => [FluentDbColumn.text('a'), FluentDbColumn.text('b'), FluentDbColumn.text('keep')]));
      final List<(FluentSchemaChangeKind, String)> dropped = await planOf(dropping, removedColumns: FluentColumnRemoval.drop);
      expect(dropped.map((c) => c.$2), contains('dropped column "u" with its data'));
      expect(dropped.map((c) => c.$1), contains(FluentSchemaChangeKind.rebuildTable));

      // A rebuild with a rename, a new NOT NULL column that has rows (pending) and a new key.
      final rebuilding = DynamicProvider.spec(
        't',
        TableSpec(
          columns: () => [
            FluentDbColumn(name: 'code', type: FluentDbDataType.text, isPrimaryKey: true),
            FluentDbColumn(name: 'c', type: FluentDbDataType.integer, oldName: 'a'),
            FluentDbColumn.text('keep'),
            FluentDbColumn.text('must', isNotNull: true),
          ],
          key: () => FluentDbColumn(name: 'code', type: FluentDbDataType.text, isPrimaryKey: true),
        ),
      );
      final List<(FluentSchemaChangeKind, String)> rebuilt = await planOf(rebuilding);
      final List<String> texts = [for (final c in rebuilt) c.$2];
      expect(texts, contains('renamed column "a" to "c"'));
      expect(texts, contains('added column "must" (NOT NULL pending)'));
      expect(texts, contains('changed definition of "c"'));
      expect(texts.where((t) => t.startsWith('primary key [id] → [code]')), hasLength(1));
      expect(rebuilt.where((c) => c.$1 == FluentSchemaChangeKind.archiveColumn).map((c) => c.$2).join(' | '), allOf(contains('"b"'), contains('"u"')));
    });

    test('an archive that a rebuild carries over expires on its day and is described when purged', () async {
      final v1 = DynamicProvider('t', cols(() => [FluentDbColumn.text('keep'), FluentDbColumn.text('u', isUnique: true)]));
      await db.open([v1]);
      await v1.db.insert('t', {'keep': 'k', 'u': 'x'});
      // UNIQUE: the column goes through a rebuild into its archive.
      final v2 = DynamicProvider('t', cols(() => [FluentDbColumn.text('keep')]));
      await db.restart([v2]);
      expect(await archivesOf(v2.db, 't'), hasLength(1));
      expect((await v2.db.rawQuery('SELECT "${(await archivesOf(v2.db, 't')).single}" AS v FROM t')).single['v'], 'x');

      db.clock.advance(const Duration(days: 31));
      final v3 = DynamicProvider('t', cols(() => [FluentDbColumn.text('keep')]));
      final List<(FluentSchemaChangeKind, String)> purge = await planOf(v3);
      expect(purge.map((c) => c.$1), contains(FluentSchemaChangeKind.purgeArchive));
      await db.restart([v3]);
      expect(await archivesOf(v3.db, 't'), isEmpty, reason: 'the archive made by a rebuild is recorded, so it is purged after its retention');
    });

    test('a NOT NULL column without a default added to a table with rows stays nullable with a hint, then is enforced', () async {
      final v1 = DynamicProvider('t', cols(() => [FluentDbColumn.text('name')]));
      await db.open([v1]);
      await v1.db.insert('t', {'name': 'a'});
      final v2 = DynamicProvider('t', cols(() => [FluentDbColumn.text('name'), FluentDbColumn.text('must', isNotNull: true)]));
      await db.restart([v2]);
      expect(db.issues.where((i) => i.kind == FluentIssueKind.columnKeptNullable && i.title.contains('"must"')), hasLength(1));
      expect((await v2.db.rawQuery("PRAGMA table_info('t')")).firstWhere((r) => r['name'] == 'must')['notnull'], 0);
      await v2.db.update('t', {'must': 'now'});
      final v3 = DynamicProvider('t', cols(() => [FluentDbColumn.text('name'), FluentDbColumn.text('must', isNotNull: true)]));
      await db.restart([v3]);
      expect((await v3.db.rawQuery("PRAGMA table_info('t')")).firstWhere((r) => r['name'] == 'must')['notnull'], 1);
    });
  });
}
