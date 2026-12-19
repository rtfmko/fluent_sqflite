// Keys are handled in chunks below SQLite's variable limit (900 for a single key column): a list of exactly one chunk costs one
// statement, one key more costs a second, and an exact multiple adds no empty statement (mutation check: `i <= ids.length`
// in the chunk loop survived every test).
@Timeout(Duration(seconds: 30))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

class Plain extends FluentStorable {
  Plain({this.id});
  final int? id;
  @override
  Map<String, dynamic> buildJson() => {'id': id};
}

class PlainProvider extends FluentProvider<Plain> {
  @override
  String get tableName => 'plain';
  @override
  Plain get modelSample => Plain();
  @override
  Plain fromJson(Map<String, dynamic> json) => Plain(id: json['id'] as int?);
}

void main() {
  setUpFluentTests();
  late FluentStatementCounter sql;
  late FluentTestDb db;
  late PlainProvider plain;

  setUp(() async {
    sql = FluentStatementCounter.install();
    db = FluentTestDb(name: 'key_chunks', persistent: true);
    plain = PlainProvider();
    await db.open([plain]);
  });
  tearDown(() async {
    sql.uninstall();
    await db.close();
  });

  final int chunk = PlainProvider().keysPerChunk(900);

  /// The DELETE statements of the library for one call of `deleteAll` on [count] rows.
  Future<(int deletes, int left)> deleteRows(int count) async {
    await plain.saveAll([for (int i = 1; i <= count; i++) Plain(id: i)]);
    final List<Plain> items = await plain.findAll();
    await db.settle();
    sql.reset();
    await plain.deleteAll(items);
    await db.settle();
    return (sql.statements.where((s) => s.contains('delete') && s.contains('plain')).length, await plain.count());
  }

  test('the chunk is 900 keys for a single key column', () => expect(chunk, 900));

  for (final (int rows, int expected) in [(1, 1), (899, 1), (900, 1), (901, 2), (1800, 2), (1801, 3)]) {
    test('$rows keys are deleted by $expected statement(s), none left, no empty statement at the boundary', () async {
      final (int deletes, int left) = await deleteRows(rows);
      expect(left, 0);
      expect(deletes, expected, reason: '${sql.statements.where((s) => s.contains('plain')).toList()}');
    });
  }
}
