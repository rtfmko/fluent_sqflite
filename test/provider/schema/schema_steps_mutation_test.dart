// Schema sync guarantees found by mutation testing (round 2): steps that drop columns, renames and exchanges over
// several starts, archives next to NOT NULL / DEFAULT rules, columns added to an empty table.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../helpers/old_sqlite.dart';
import '../../helpers/schema_models.dart';

List<FluentDbColumn> Function() cols(List<FluentDbColumn> Function() extra) => () => [FluentDbColumn.primary(), ...extra()];

Future<List<Map<String, Object?>>> infoOf(Database db, String table) => db.rawQuery("PRAGMA table_info('$table')");

Future<List<String>> columnNames(Database db, String table) async => [for (final r in await infoOf(db, table)) r['name']! as String];

Future<List<String>> archivesOf(Database db, String table) async => [for (final String c in await columnNames(db, table)) if (c.startsWith('__fluent_removed_')) c];

Future<String> allChanges() async => (await FluentDb.schemaReport()).single.history.expand((h) => h.changes).join(' | ');

FluentDbColumn text(String name, [String? oldName]) => FluentDbColumn(name: name, type: FluentDbDataType.text, oldName: oldName);

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  int counter = 0;
  Future<DynamicProvider> reopen(DynamicProvider p) async {
    await db.restart([p]);
    return p;
  }

  setUp(() {
    db = FluentTestDb(name: 'sst_${counter++}', persistent: true);
    db.clock.set(DateTime.utc(2026));
  });
  tearDown(() async {
    FluentLog.reset();
    FluentDb.setupLogging(enabled: false);
    await db.close();
  });

  group('steps', () {
    test('a step with only code writes no "SQL statement(s)" entry', () async {
      final v1 = DynamicProvider('t', cols(() => [FluentDbColumn.text('name')]));
      await db.open([v1]);
      bool ran = false;
      final v2 = DynamicProvider.spec(
        't',
        TableSpec(
          columns: cols(() => [FluentDbColumn.text('name')]),
          migrations: [
            FluentDbMigration(
              id: 'code',
              onMigrate: (txn) async {
                ran = true;
              },
            ),
          ],
        ),
      );
      await db.restart([v2]);
      expect(ran, isTrue);
      final String changes = await allChanges();
      expect(changes, contains('step "code": onMigrate'));
      expect(changes, isNot(contains('SQL statement(s)')));
    });

    test('dropColumns of a UNIQUE column (SQLite cannot drop it in place) rebuilds, keeps data, indexes and the next start is quiet', () async {
      final v1 = DynamicProvider('t', cols(() => [FluentDbColumn.text('name', indexed: true), FluentDbColumn.text('code', isUnique: true)]));
      await db.open([v1]);
      await v1.db.insert('t', {'name': 'a', 'code': 'c1'});
      await v1.db.insert('t', {'name': 'b', 'code': 'c2'});
      TableSpec spec() => TableSpec(
        columns: cols(() => [FluentDbColumn.text('name', indexed: true)]),
        migrations: const [FluentDbMigration(id: 'drop_code', dropColumns: ['code'])],
      );
      final v2 = await reopen(DynamicProvider.spec('t', spec()));
      final List<String> names = await columnNames(v2.db, 't');
      expect(names, isNot(contains('code')));
      expect(await archivesOf(v2.db, 't'), isEmpty);
      expect([for (final r in await v2.db.query('t', orderBy: 'id')) r['name']], ['a', 'b']);
      final idx = [for (final r in await v2.db.rawQuery("SELECT sql FROM sqlite_master WHERE type = 'index' AND tbl_name = 't' AND sql IS NOT NULL")) r['sql']! as String];
      expect(idx.where((s) => s.contains('"name"')), isNotEmpty, reason: 'the index of the model is back after the rebuild');
      expect(await allChanges(), contains('step "drop_code": dropped column "code" with its data'));
      final plan = await db.plan([DynamicProvider.spec('t', spec())]);
      expect(plan.changes, isEmpty, reason: 'the snapshot no longer knows the dropped column');
    });

    test('dropColumns naming a column that is only an archive removes the archive and reports no dropped live column', () async {
      final v1 = DynamicProvider('t', cols(() => [FluentDbColumn.text('name'), FluentDbColumn.text('note')]));
      await db.open([v1]);
      await v1.db.insert('t', {'name': 'a', 'note': 'n'});
      final v2 = await reopen(DynamicProvider('t', cols(() => [FluentDbColumn.text('name')])));
      expect(await archivesOf(v2.db, 't'), hasLength(1));
      final v3 = await reopen(
        DynamicProvider.spec('t', TableSpec(columns: cols(() => [FluentDbColumn.text('name')]), migrations: const [FluentDbMigration(id: 'purge', dropColumns: ['note'])])),
      );
      expect(await archivesOf(v3.db, 't'), isEmpty);
      final String changes = await allChanges();
      expect(changes, contains('removed archived column'));
      expect(changes, isNot(contains('dropped column "note" with its data')), reason: 'there was no live column to drop');
      expect((await v3.db.query('t')).single['name'], 'a');
    });
  });

  group('archive in place', () {
    test('a NOT NULL column with a default is archived by a rename, without rebuilding the table', () async {
      final v1 = DynamicProvider('t', cols(() => [FluentDbColumn.text('name'), FluentDbColumn.integer('n', isNotNull: true, defaultValue: 5)]));
      await db.open([v1]);
      await v1.db.insert('t', {'name': 'a'});
      final v2 = await reopen(DynamicProvider('t', cols(() => [FluentDbColumn.text('name')])));
      final String changes = await allChanges();
      expect(changes, contains('archived column "n"'));
      // In place needs RENAME COLUMN (3.25); before it the table is rebuilt.
      expect(changes.contains('rebuilt table'), !await sqliteAtLeast(25), reason: 'a default makes the archive harmless: rows written without it are accepted');
      final List<String> archives = await archivesOf(v2.db, 't');
      expect((await v2.db.rawQuery('SELECT "${archives.single}" AS v FROM t')).single['v'], 5);
      await v2.db.insert('t', {'name': 'b'});
    });
  });

  group('renames over several starts', () {
    test('three columns that rotate their names keep their values; a second start does not rotate again', () async {
      final v1 = DynamicProvider('t', cols(() => [text('a'), text('b'), text('c')]));
      await db.open([v1]);
      await v1.db.insert('t', {'a': 'A', 'b': 'B', 'c': 'C'});
      List<FluentDbColumn> rotated() => [text('a', 'b'), text('b', 'c'), text('c', 'a')];
      final v2 = await reopen(DynamicProvider('t', cols(rotated)));
      final r = (await v2.db.query('t')).single;
      expect([r['a'], r['b'], r['c']], ['B', 'C', 'A']);
      final v3 = await reopen(DynamicProvider('t', cols(() => [...rotated(), text('d')]))); // another change: the sync runs again
      final r3 = (await v3.db.query('t')).single;
      expect([r3['a'], r3['b'], r3['c']], ['B', 'C', 'A'], reason: 'an applied exchange stays applied');
    });

    test('an exchange of names that also needs a rebuild runs once', () async {
      final v1 = DynamicProvider('t', cols(() => [text('a'), text('b')]));
      await db.open([v1]);
      await v1.db.insert('t', {'a': 'A', 'b': 'B'});
      TableSpec spec() => TableSpec(columns: cols(() => [text('a', 'b'), text('b', 'a')]), checks: const [FluentCheck('length(a) > 0')]);
      final v2 = await reopen(DynamicProvider.spec('t', spec()));
      expect([(await v2.db.query('t')).single['a'], (await v2.db.query('t')).single['b']], ['B', 'A']);
      final v3 = await reopen(DynamicProvider.spec('t', TableSpec(columns: cols(() => [text('a', 'b'), text('b', 'a'), text('d')]), checks: const [FluentCheck('length(a) > 0')])));
      expect([(await v3.db.query('t')).single['a'], (await v3.db.query('t')).single['b']], ['B', 'A'], reason: 'recorded as applied');
    });

    test('an oldName that points to an archived column reports it and starts empty; an unknown oldName reports nothing', () async {
      final v1 = DynamicProvider('t', cols(() => [text('name'), text('old')]));
      await db.open([v1]);
      await v1.db.insert('t', {'name': 'a', 'old': 'o'});
      await reopen(DynamicProvider('t', cols(() => [text('name')]))); // old is archived
      final int seen = db.issues.length;
      final v3 = await reopen(DynamicProvider('t', cols(() => [text('name'), text('ghost', 'never_existed')])));
      expect(db.issues.skip(seen).where((i) => i.kind == FluentIssueKind.schemaFallback), isEmpty, reason: 'nothing to restore: no report');
      final v4 = await reopen(DynamicProvider('t', cols(() => [text('name'), text('ghost'), text('fresh', 'old')])));
      final fallbacks = db.issues.skip(seen).where((i) => i.kind == FluentIssueKind.schemaFallback).toList();
      expect(fallbacks, hasLength(1));
      expect(fallbacks.single.title, contains('"old" is archived'));
      expect((await v4.db.query('t')).single['fresh'], isNull);
      expect(v3, isNotNull);
    });

    test('an oldName whose column is live again is renamed from it and is not reported as archived', () async {
      final v1 = DynamicProvider('t', cols(() => [text('name'), text('old')]));
      await db.open([v1]);
      await v1.db.insert('t', {'name': 'a', 'old': 'first'});
      await reopen(DynamicProvider('t', cols(() => [text('name')]))); // archived as old
      final v3 = await reopen(DynamicProvider('t', cols(() => [text('name'), text('old')]))); // old is back, empty
      await v3.db.update('t', {'old': 'second'});
      final int seen = db.issues.length;
      final v4 = await reopen(DynamicProvider('t', cols(() => [text('name'), text('new', 'old')])));
      expect((await v4.db.query('t')).single['new'], 'second');
      expect(db.issues.skip(seen).where((i) => i.kind == FluentIssueKind.schemaFallback), isEmpty);
    });
  });

  group('tables made outside the library are read as SQLite wrote them', () {
    Future<Database> outside(List<String> statements) async {
      await db.open([DynamicProvider('other', cols(() => []))]);
      await FluentTestDb.closeCurrent();
      final Database raw = await openDatabase('${await getDatabasesPath()}/${db.name}.db');
      for (final String sql in statements) {
        await raw.execute(sql);
      }
      return raw;
    }

    test('odd column names (a comma, a keyword, brackets, backticks, a doubled quote) are columns, not constraints or split points', () async {
      final Database raw = await outside([
        'CREATE TABLE "t" ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "a,b" TEXT UNIQUE, "check" TEXT UNIQUE, [my col] TEXT UNIQUE, `tick` TEXT UNIQUE, "q""uote" TEXT UNIQUE, "_fs_metadata" TEXT, "expiry_date" INTEGER)',
        'CREATE INDEX "idx_t_expiry_date" ON "t" ("expiry_date")',
      ]);
      await raw.close();
      final p = DynamicProvider(
        't',
        cols(() => [
          FluentDbColumn.text('a,b', isUnique: true),
          FluentDbColumn.text('check', isUnique: true),
          FluentDbColumn.text('my col', isUnique: true),
          FluentDbColumn.text('tick', isUnique: true),
          FluentDbColumn.text('q"uote', isUnique: true),
        ]),
      );
      final FluentMigrationPlan plan = await db.plan([p]);
      expect(plan.changes.map((c) => c.description), isEmpty, reason: 'every column is recognised with its own definition');
    });
  });

  group('columns added to an empty table', () {
    List<FluentDbColumn> base() => [FluentDbColumn.primary(), FluentDbColumn.text('name')];

    test('a NOT NULL column without a default is enforced at once; nullable and defaulted columns are added in place', () async {
      final v1 = DynamicProvider('t', base);
      await db.open([v1]);
      final plan = await db.plan([DynamicProvider('t', () => [...base(), FluentDbColumn.text('plain')])]);
      expect(plan.changes.map((c) => c.kind), isNot(contains(FluentSchemaChangeKind.rebuildTable)), reason: 'a nullable column is a cheap ADD COLUMN');
      final withDefault = await db.plan([DynamicProvider('t', () => [...base(), FluentDbColumn.integer('n', isNotNull: true, defaultValue: 3)])]);
      expect(withDefault.changes.map((c) => c.kind), isNot(contains(FluentSchemaChangeKind.rebuildTable)));

      final v2 = await reopen(DynamicProvider('t', () => [...base(), FluentDbColumn.text('must', isNotNull: true)]));
      final info = (await infoOf(v2.db, 't')).firstWhere((r) => r['name'] == 'must');
      expect(info['notnull'], 1, reason: 'no rows lack a value, so the rule holds from the start');
      expect(db.issues.where((i) => i.kind == FluentIssueKind.columnKeptNullable), isEmpty);
      await expectLater(v2.db.insert('t', {'name': 'x'}), throwsA(isA<DatabaseException>()));
    });

    test('changing only the order of a composite key rebuilds the table with the new key', () async {
      FluentDbColumn key(String n) => FluentDbColumn(name: n, type: FluentDbDataType.text, isPrimaryKey: true);
      TableSpec spec(List<String> order) => TableSpec(columns: () => [key('a'), key('b'), FluentDbColumn.text('v')], keys: () => [for (final n in order) key(n)]);
      final v1 = DynamicProvider.spec('t', spec(['a', 'b']));
      await db.open([v1]);
      await v1.db.insert('t', {'a': '1', 'b': '2', 'v': 'x'});
      final plan = await db.plan([DynamicProvider.spec('t', spec(['b', 'a']))]);
      expect(plan.changes.map((c) => c.kind), contains(FluentSchemaChangeKind.primaryKey));
      final v2 = await reopen(DynamicProvider.spec('t', spec(['b', 'a'])));
      final sql = (await v2.db.rawQuery("SELECT sql FROM sqlite_master WHERE name = 't'")).single['sql']! as String;
      expect(sql, contains('PRIMARY KEY ("b", "a")'));
      expect((await v2.db.query('t')).single['v'], 'x');
    });
  });
}
