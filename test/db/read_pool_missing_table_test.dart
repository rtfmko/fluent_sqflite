// A read connection of the pool that answers "no such table" for a table the main connection knows (Android: a
// connection opened before the table existed cannot reload its schema while another connection holds a write
// transaction; dev.8 A3). The read runs again on the main connection; a table that is really missing still fails typed.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/faults.dart';

class Note extends FluentStorable {
  Note({this.id, this.text = ''});

  final int? id;
  final String text;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'text': text};
}

class Notes extends FluentProvider<Note> {
  @override
  String get tableName => 'notes';

  @override
  Note get modelSample => Note();

  @override
  Note fromJson(Map<String, dynamic> json) => Note(id: json['id'] as int?, text: json['text'] as String);
}

void main() {
  setUpFluentTests();

  late FaultyDatabaseFactory faults;
  late FluentTestDb db;
  late Notes notes;

  Future<void> open(int readers) async {
    db = FluentTestDb(name: 'pool_missing_$readers', persistent: true);
    notes = Notes();
    await db.open([notes], fluentConfig: FluentConfig(readConnections: readers));
    await notes.saveAll([Note(id: 1, text: 'a'), Note(id: 2, text: 'b')]);
  }

  setUp(() async => faults = await FaultyDatabaseFactory.install());

  tearDown(() async {
    faults.heal();
    await db.close();
    faults.uninstall();
  });

  /// Fails the next read of `notes` as a stale connection does.
  void staleOnce() => faults.failWhere((c) => c.method == 'query' && c.matches('FROM "notes"'), times: 1, message: 'no such table: notes (code 1 SQLITE_ERROR)');

  test('the read runs again on the main connection and gives its rows', () async {
    await open(2);
    faults.calls.clear();
    staleOnce();
    expect((await notes.findAll(orderBy: 'id')).map((n) => n.text), ['a', 'b']);
    expect(faults.injected, hasLength(1));
    expect(faults.calls.where((c) => c.method == 'query' && c.matches('FROM "notes"')), hasLength(2), reason: 'the failed read and its repetition');
    expect(db.warnings, isEmpty, reason: 'the stale connection is not reported as an error');
  });

  test('findById, count and findMaps are repeated too, and the next reads are normal', () async {
    await open(2);
    for (final Future<Object?> Function() read in [() => notes.findById(2), () => notes.count(), () => notes.findMaps(), () => notes.exists(1)]) {
      staleOnce();
      expect(await read(), isNotNull);
    }
    expect(faults.injected, hasLength(4));
    faults.injected.clear();
    expect(await notes.count(), 2);
    expect(faults.injected, isEmpty);
  });

  test('without a read pool there is no other connection to ask: the error is typed noSuchTable', () async {
    await open(0);
    staleOnce();
    await expectLater(notes.findAll(), throwsA(isA<FluentQueryException>().having((e) => e.code, 'code', FluentErrorCode.noSuchTable)));
  });

  test('a table that is really missing fails typed after one repetition', () async {
    await open(2);
    faults.calls.clear();
    await expectLater(notes.rawQuery('SELECT * FROM "nope"'), throwsA(isA<FluentQueryException>().having((e) => e.code, 'code', FluentErrorCode.noSuchTable)));
    expect(faults.calls.where((c) => c.method == 'query' && c.matches('"nope"')), hasLength(2), reason: 'the pool connection, then the main connection');
  });

  test('inside a transaction nothing is repeated: the transaction connection is the one that answers', () async {
    await open(2);
    faults.calls.clear();
    staleOnce();
    await expectLater(FluentDb.transaction(() => notes.findAll()), throwsA(isA<FluentQueryException>()));
    expect(faults.calls.where((c) => c.method == 'query' && c.matches('FROM "notes"')), hasLength(1));
  });
}
