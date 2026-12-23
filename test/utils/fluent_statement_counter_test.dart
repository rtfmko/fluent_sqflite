// FluentStatementCounter: counts what reaches SQLite through the public sqflite types (dev.8, ROADMAP 2.5).
@Timeout(Duration(seconds: 20))
library;

import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:sqflite/sqflite.dart';

import '../helpers/platform.dart';
import '../helpers/schema_models.dart';

void main() {
  setUpFluentTests();

  late FluentStatementCounter sql;
  late FluentTestDb db;
  late DynamicProvider notes;
  int n = 0;

  DynamicProvider provider() => DynamicProvider('notes', () => [FluentDbColumn.primary(), FluentDbColumn.text('body')]);

  setUp(() async {
    sql = FluentStatementCounter.install();
    db = FluentTestDb(name: 'counter_${n++}', persistent: true);
    notes = provider();
    await db.open([notes]);
    sql.reset();
  });

  tearDown(() async {
    await db.close();
    sql.uninstall();
  });


  test('a read counts one statement and keeps its text; reset starts again', () async {
    await notes.findAll(); // on a phone the first paged read measures row sizes (one more statement)
    await db.settle(); // a first read also lets the stats tracker write
    sql.reset();
    expect(await notes.findAll(), isEmpty);
    expect(sql.count, 1);
    expect(sql.reads, 1);
    expect(sql.writes, 0);
    expect(sql.statements.single, startsWith('query: '));
    expect(sql.statements.single, contains('notes'));
    sql.reset();
    expect((sql.count, sql.reads, sql.writes, sql.statements.length), (0, 0, 0, 0));
  });

  test('a write counts, a transaction counts its statements and the rows come back', () async {
    await notes.save(notes.row({'body': 'a'}));
    expect(sql.writes, greaterThan(0));
    sql.reset();
    await FluentDb.transaction(() async {
      await notes.save(notes.row({'body': 'b'}));
      await notes.save(notes.row({'body': 'c'}));
    });
    expect(sql.writes, greaterThanOrEqualTo(2), reason: 'statements inside a transaction are counted too');
    expect((await notes.findAll()).map((r) => r['body']), ['a', 'b', 'c']);
  });

  test('a batch counts one statement per operation; a cursor counts once', () async {
    final Database raw = notes.db;
    sql.reset();
    final Batch batch = raw.batch();
    batch.insert('notes', {'body': 'x'});
    batch.rawInsert('INSERT INTO notes (body) VALUES (?)', ['y']);
    batch.rawQuery('SELECT 1');
    expect(sql.count, 3);
    await batch.commit(noResult: true);
    sql.reset();
    final QueryCursor cursor = await raw.rawQueryCursor('SELECT * FROM notes', null, bufferSize: 1);
    while (await cursor.moveNext()) {}
    await cursor.close();
    expect(sql.count, 1);
    expect(sql.reads, 1);
  });

  test('a transaction counts its BEGIN and COMMIT, a failed one its ROLLBACK', () async {
    final Database raw = notes.db;
    sql.reset();
    await raw.transaction((Transaction txn) async => txn.insert('notes', {'body': 'tx'}));
    expect(sql.statements, ['execute: BEGIN', 'insert: notes', 'execute: COMMIT']);
    sql.reset();
    await expectLater(raw.transaction((Transaction txn) async => throw StateError('boom')), throwsStateError);
    expect(sql.statements, ['execute: BEGIN', 'execute: ROLLBACK']);
  });

  test('the helpers that take a table are named by it', () async {
    final Database raw = notes.db;
    sql.reset();
    await raw.insert('notes', {'body': 'h'});
    await raw.update('notes', {'body': 'i'}, where: 'body = ?', whereArgs: ['h']);
    await raw.delete('notes', where: 'body = ?', whereArgs: ['i']);
    await raw.query('notes');
    expect(sql.statements.map((s) => s.split(' ').first), ['insert:', 'update:', 'delete:', 'query:']);
    expect((sql.reads, sql.writes), (1, 3));
  });

  test('uninstall stops counting new connections; a connection opened before install is not counted', () async {
    await notes.findAll(); // on a phone the first paged read measures row sizes (one more statement)
    await db.settle(); // a first read also lets the stats tracker write
    sql.reset();
    final FluentStatementCounter late = FluentStatementCounter.install(); // replaces `sql`: for the databases opened from now on
    await notes.findAll(); // this database was opened before `late` existed
    expect(late.count, 0, reason: 'only databases opened after install are counted');
    expect(sql.count, 1, reason: 'the old counter keeps its connection');
    late.uninstall();
    await db.restart([provider()]);
    expect(late.count, 0, reason: 'uninstalled: the reopened database is not handed to it');
  });

  test('after uninstall a connection that is already wrapped stops recording; the numbers stay', () async {
    await notes.save(notes.row({'body': 'a'}));
    final int writes = sql.writes;
    final int count = sql.count;
    expect(count, greaterThan(0));
    sql.uninstall();
    sql.uninstall(); // twice: nothing happens
    await notes.save(notes.row({'body': 'b'}));
    await notes.findAll();
    await notes.db.transaction((Transaction txn) async => txn.insert('notes', {'body': 'c'}));
    await notes.db.batch().commit();
    expect((sql.count, sql.writes), (count, writes), reason: 'uninstalled: no statement is recorded any more');
    expect(sql.statements, hasLength(count));
  });

  test('a query without where is recorded without "WHERE null"; with where it keeps the text', () async {
    final Database raw = notes.db;
    sql.reset();
    await raw.query('notes');
    final QueryCursor cursor = await raw.queryCursor('notes');
    await cursor.close();
    await raw.query('notes', where: 'id = ?', whereArgs: [1]);
    expect(sql.statements, ['query: notes', 'query: notes', 'query: notes WHERE id = ?']);
  });

  test('txn.database is the counting connection, not the raw one', () async {
    final Database raw = notes.db;
    sql.reset();
    await raw.transaction((Transaction txn) async {
      expect(txn.database, same(raw), reason: 'the wrapper, not the raw connection');
      await txn.rawQuery('SELECT 1'); // (a call on txn.database inside the transaction would wait for it: sqflite deadlock)
    });
    expect(sql.statements, ['execute: BEGIN', 'query: SELECT 1', 'execute: COMMIT']);
    sql.reset();
    await raw.readTransaction((Transaction txn) async {
      expect(txn.database, same(raw));
    });
    expect(sql.statements, ['execute: BEGIN', 'execute: COMMIT']);
  });

  test('execute() is classified by what it does: SELECT, EXPLAIN and a PRAGMA read are reads, the rest writes', () async {
    final Database raw = notes.db;
    sql.reset();
    await raw.execute('SELECT 1');
    await raw.execute("  -- a comment\n  select 2");
    await raw.execute('PRAGMA user_version');
    await raw.execute('EXPLAIN SELECT 1');
    await raw.execute('WITH t AS (SELECT 1) SELECT * FROM t');
    expect((sql.reads, sql.writes), (5, 0));
    expect(sql.statements.first, 'execute: SELECT 1', reason: 'the recorded text keeps its prefix');
    sql.reset();
    await raw.execute('PRAGMA user_version = 7');
    await raw.execute("INSERT INTO notes (body) VALUES ('w')");
    await raw.execute('UPDATE notes SET body = body');
    await raw.execute('WITH t AS (SELECT 1) INSERT INTO notes (body) SELECT 1 FROM t');
    await raw.execute('CREATE TABLE IF NOT EXISTS extra_t (a INTEGER)');
    expect((sql.reads, sql.writes), (0, 5));
    final Batch batch = raw.batch();
    batch.execute('PRAGMA user_version');
    batch.execute('DELETE FROM notes');
    sql.reset();
    expect((sql.reads, sql.writes), (0, 0));
    final Batch again = raw.batch();
    again.execute('SELECT 1');
    again.execute('DELETE FROM notes');
    expect((sql.reads, sql.writes), (1, 1), reason: 'a batch execute is classified the same way');
  }, skip: onPlatform && Platform.isAndroid ? 'Android refuses a SELECT through execute' : null);
}
