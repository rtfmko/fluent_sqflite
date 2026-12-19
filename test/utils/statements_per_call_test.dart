// Statements one call sends to SQLite (the cost of the hot paths), counted with FluentStatementCounter. A call that
// sends more than listed here has gained a statement: look for a redundant one before raising a number.
@Timeout(Duration(seconds: 30))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/relation_models.dart';

class Note extends FluentStorable with FluentSoftDeletable {
  Note({this.id, this.body = ''});
  final int? id;
  final String body;
  @override
  Map<String, dynamic> buildJson() => {'id': id, 'body': body};
}

class Notes extends FluentProvider<Note> {
  @override
  String get tableName => 'notes';
  @override
  Note get modelSample => Note();
  @override
  Note fromJson(Map<String, dynamic> json) => Note(id: json['id'] as int?, body: json['body'] as String);
}

class SyncNote extends FluentStorable {
  SyncNote({this.id, this.body = ''});
  final int? id;
  final String body;
  @override
  Map<String, dynamic> buildJson() => {'id': id, 'body': body};
}

class SyncNotes extends FluentProvider<SyncNote> with FluentSyncable<SyncNote> {
  @override
  String get tableName => 'sync_notes';
  @override
  SyncNote get modelSample => SyncNote();
  @override
  SyncNote fromJson(Map<String, dynamic> json) => SyncNote(id: json['id'] as int?, body: json['body'] as String);
}

void main() {
  setUpFluentTests();
  late FluentStatementCounter sql;
  late FluentTestDb db;
  late Notes notes;
  late SyncNotes syncNotes;
  late ArticleProvider articles;

  setUp(() async {
    sql = FluentStatementCounter.install();
    db = FluentTestDb(name: 'statements_per_call', persistent: true);
    notes = Notes();
    syncNotes = SyncNotes();
    final List<FluentProvider> related = relationProviders();
    articles = related.whereType<ArticleProvider>().single;
    await db.open([notes, syncNotes, ...related]);
    await notes.saveAll([for (int i = 1; i <= 20; i++) Note(id: i, body: 'n$i')]);
  });

  tearDown(() async {
    sql.uninstall();
    await db.close();
  });

  /// Statements of [call] (run once before to warm what is cached), after the engine settled.
  Future<List<String>> statementsOf(Future<Object?> Function() call, {bool warm = true}) async {
    if (warm) await call();
    await db.settle();
    sql.reset();
    await call();
    await db.settle();
    return sql.statements;
  }

  group('reads: one statement', () {
    test('findById / findByIds / findAll / find / count / exists', () async {
      expect((await statementsOf(() => notes.findById(5))), hasLength(1));
      expect((await statementsOf(() => notes.findById(999))), hasLength(1));
      expect((await statementsOf(() => notes.findByIds([1, 2, 3]))), hasLength(1));
      expect((await statementsOf(() => notes.findAll())), hasLength(1));
      expect((await statementsOf(() => notes.find(where: FluentFilter.gt('id', 3), limit: 5))), hasLength(1));
      expect((await statementsOf(() => notes.count())), hasLength(1));
      expect((await statementsOf(() => notes.exists(2))), hasLength(1));
    });
  });

  group('writes', () {
    test('save: BEGIN, one statement, COMMIT (new, and an update that needs no read)', () async {
      expect(await statementsOf(() => notes.save(Note(body: 'x')), warm: false), hasLength(3));
      expect(await statementsOf(() => notes.save(Note(id: 3, body: 'y'))), hasLength(3));
    });

    test('saveAll: one statement per row inside one transaction', () async {
      expect(await statementsOf(() => notes.saveAll([for (int i = 0; i < 10; i++) Note(body: 'm$i')]), warm: false), hasLength(12));
    });

    test('a soft delete is one UPDATE inside a transaction', () async {
      expect(await statementsOf(() => notes.deleteById(6), warm: false), hasLength(3));
    });

    test('a syncable save adds only the tombstone check (BEGIN, row, tombstone count, COMMIT): no CREATE TABLE per write', () async {
      await syncNotes.save(SyncNote(body: 'first'));
      final List<String> one = await statementsOf(() => syncNotes.save(SyncNote(body: 'x')), warm: false);
      expect(one.where((String s) => s.contains('CREATE')), isEmpty, reason: '$one');
      expect(one, hasLength(4), reason: '$one');
      final List<String> update = await statementsOf(() => syncNotes.save(SyncNote(id: 1, body: 'u')));
      expect(update, hasLength(4), reason: '$update');
    });
  });

  group('relations', () {
    Article make(int i) => Article(
      id: i,
      title: 'a$i',
      author: Person(id: 100 + i, name: 'p$i'),
      editor: Person(id: 200 + i, name: 'e$i'),
      comments: [Comment(id: i * 10 + 1, text: 'c1'), Comment(id: i * 10 + 2, text: 'c2')],
      tags: [Tag(id: 1, label: 'x')],
    );

    test('an eager read loads each relation with one statement, however many rows', () async {
      await articles.saveAll([for (int i = 1; i <= 11; i++) make(i)]);
      final List<String> one = await statementsOf(() => articles.findById(1));
      final List<String> many = await statementsOf(() => articles.findAll());
      expect(one, hasLength(5), reason: '$one');
      expect(many, hasLength(one.length), reason: 'the number of statements does not grow with the rows: $many');
    });

    test('saving the same tree again never sends more statements than the first save', () async {
      final List<String> first = await statementsOf(() => articles.save(make(1)), warm: false);
      final List<String> again = await statementsOf(() => articles.save(make(1)), warm: false);
      expect(again.length, lessThanOrEqualTo(first.length));
    });
  });

  group('watch', () {
    test('the first emit is the read, the expiry look and the one-time column check; a change re-reads once, an unrelated row not at all', () async {
      final List<List<Note>> emits = [];
      await db.settle();
      sql.reset();
      final sub = notes.watch(where: FluentFilter.lt('id', 5), orderBy: 'id').listen(emits.add);
      await db.settle();
      expect(emits, hasLength(1));
      expect(sql.reads, lessThanOrEqualTo(3), reason: '${sql.statements}');
      sql.reset();
      await notes.save(Note(id: 15, body: 'unrelated'));
      await db.settle();
      expect(emits, hasLength(1), reason: 'a row outside the filter does not emit');
      sql.reset();
      await notes.save(Note(id: 2, body: 'changed'));
      await db.settle();
      expect(emits, hasLength(2));
      expect(sql.reads, lessThanOrEqualTo(3), reason: '${sql.statements}');
      await sub.cancel();
    });
  });
}
