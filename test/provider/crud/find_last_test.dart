// findLast: the first row of the reversed order; without orderBy only for a single numeric key.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';

import '../../helpers/relation_models.dart';
import '../../helpers/schema_models.dart';

FluentDbColumn _text(String name, {bool key = false}) => FluentDbColumn(name: name, type: FluentDbDataType.text, isPrimaryKey: key);

DynamicProvider _events() => DynamicProvider('events', () => [_text('name'), FluentDbColumn(name: 'at', type: FluentDbDataType.integer)]);

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  setUp(() => db = FluentTestDb());
  tearDown(() => db.close());

  Future<List<Object?>> names(DynamicProvider p, {String? orderBy, FluentFilter? where}) async => [(await p.findLast(orderBy: orderBy, where: where))?['name']];

  test('empty table, one row, many rows: the highest numeric key without orderBy', () async {
    final DynamicProvider p = _events();
    await db.open([p]);
    expect(await p.findLast(), isNull);
    await p.save(p.row({'id': 5, 'name': 'a'}));
    expect(await names(p), ['a']);
    await p.saveAll([p.row({'id': 9, 'name': 'b'}), p.row({'id': 2, 'name': 'c'})]);
    expect(await names(p), ['b']);
    expect(await names(p, where: FluentFilter.lt('id', 9)), ['a']);
    expect(await names(p, where: FluentFilter.lt('id', 0)), [null]);
  });

  test('orderBy is turned around, ties go to the highest key', () async {
    final DynamicProvider p = _events();
    await db.open([p]);
    await p.saveAll([
      p.row({'id': 1, 'name': 'a', 'at': 20}),
      p.row({'id': 2, 'name': 'b', 'at': 20}),
      p.row({'id': 3, 'name': 'c', 'at': 10}),
      p.row({'id': 4, 'name': 'd'}),
    ]);
    expect(await names(p, orderBy: 'at'), ['b']); // NULL sorts first, so it is never last ascending
    expect(await names(p, orderBy: 'at DESC'), ['d']);
    expect(await names(p, orderBy: 'at, id DESC'), ['a']);
    expect(await names(p, orderBy: 'name COLLATE NOCASE'), ['d']);
    expect(await names(p, orderBy: 'lower(name)'), ['d']);
  });

  test('NULLS FIRST / LAST are turned around too', () async {
    final DynamicProvider p = _events();
    await db.open([p]);
    final List<String> version = ((await p.rawQuery('SELECT sqlite_version() AS v')).single['v'] as String).split('.');
    if (int.parse(version[0]) == 3 && int.parse(version[1]) < 30) return markTestSkipped('NULLS needs SQLite 3.30');
    await p.saveAll([p.row({'id': 1, 'name': 'a', 'at': 20}), p.row({'id': 2, 'name': 'c', 'at': 10}), p.row({'id': 3, 'name': 'd'})]);
    expect(await names(p, orderBy: '"at" asc nulls last'), ['d']);
    expect(await names(p, orderBy: 'at DESC NULLS FIRST'), ['c']);
  });

  test('words of an order inside a quoted name belong to the name; case and spaces of the real ones do not matter', () async {
    final DynamicProvider p = DynamicProvider('events', () => [_text('name'), FluentDbColumn(name: 'at desc nulls last', type: FluentDbDataType.integer)]);
    await db.open([p]);
    await p.saveAll([p.row({'id': 1, 'name': 'a', 'at desc nulls last': 20}), p.row({'id': 2, 'name': 'B', 'at desc nulls last': 10}), p.row({'id': 3, 'name': 'c'})]);
    expect(await names(p, orderBy: '"at desc nulls last"'), ['a']);
    expect(await names(p, orderBy: '"at desc nulls last"  Desc '), ['c']);
    expect(await names(p, orderBy: 'name  collate  nocase  DESC'), ['a']);
    final String? version = fluentSqliteVersions[databaseFactory];
    fluentSqliteVersions[databaseFactory] = '3.22.0';
    addTearDown(() => fluentSqliteVersions[databaseFactory] = version);
    expect(await names(p, orderBy: '"at desc nulls last" nulls first'), ['a']);
    expect(await names(p, orderBy: '"at desc nulls last"  desc  NULLS  first'), ['b'.toUpperCase()]);
    expect((await p.findFirst(orderBy: '"at desc nulls last" DESC NULLS FIRST'))!['name'], 'c');
  });

  test('an orderBy that is no plain order fails like find', () async {
    final DynamicProvider p = _events();
    await db.open([p]);
    await expectLater(p.findLast(orderBy: 'at; DROP TABLE events'), throwsA(isA<FluentArgumentException>()));
    await expectLater(p.findLast(orderBy: 'nope'), throwsA(isA<FluentException>()));
  });

  test('a text or composite key needs orderBy', () async {
    final DynamicProvider uuid = DynamicProvider('u', () => [_text('name')], key: () => _text('id', key: true));
    final DynamicProvider pair = DynamicProvider.spec(
      'pair',
      TableSpec(columns: () => [_text('name')], keys: () => [FluentDbColumn(name: 'a', type: FluentDbDataType.integer, isPrimaryKey: true), FluentDbColumn(name: 'b', type: FluentDbDataType.integer, isPrimaryKey: true)]),
    );
    await db.open([uuid, pair]);
    for (final DynamicProvider p in [uuid, pair]) {
      await expectLater(p.findLast(), throwsA(isA<FluentArgumentException>().having((e) => e.message, 'message', contains('orderBy'))));
    }
    await uuid.saveAll([uuid.row({'id': 'z', 'name': 'a'}), uuid.row({'id': 'a', 'name': 'b'})]);
    expect(await names(uuid, orderBy: 'name'), ['b']);
    await pair.saveAll([pair.row({'a': 1, 'b': 2, 'name': 'x'}), pair.row({'a': 1, 'b': 1, 'name': 'x'})]);
    expect((await pair.findLast(orderBy: 'name'))!['b'], 2);
  });

  test('soft-deleted rows are hidden, withTrash has its own; statics and relations work', () async {
    final CommentProvider comments = CommentProvider();
    await db.open([comments]);
    await comments.saveAll([Comment(id: 1, text: 'a'), Comment(id: 2, text: 'b')]);
    await comments.deleteById(2);
    expect((await comments.findLast())!.text, 'a');
    expect((await comments.withTrash.findLast())!.text, 'b');
    expect((await FluentDb.findLast<Comment>())!.text, 'a');
  });

  test('expired rows only with includeExpired', () async {
    final DynamicProvider p = _events();
    await db.open([p]);
    await p.save(p.row({'id': 1, 'name': 'a'}));
    await p.execute("INSERT INTO events (id, name, expiry_date) VALUES (2, 'old', 1)");
    expect(await names(p), ['a']);
    expect((await p.findLast(includeExpired: true))!['name'], 'old');
  });
}
