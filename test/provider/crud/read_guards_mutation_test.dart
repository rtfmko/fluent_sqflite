// Mutation-driven tests of the read guards: orderBy terms, the raw query scanner, key shapes, hidden bookkeeping
// columns, distinct projections, unordered paging hints, complete keyset pages in both directions, search paging.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

class Note extends FluentStorable {
  Note({this.id, this.title = '', this.rank, this.body = '', super.timeToLive});

  int? id;
  String title;
  int? rank;
  Object body;

  @override
  List<FluentIndex> get indexes => const [FluentIndex.fullText(['title', 'body'])];

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title, 'rank': rank, 'body': body};

  @override
  List<FluentDbColumn> get tableSchema => [FluentDbColumn.integer('id'), FluentDbColumn.text('title'), FluentDbColumn.integer('rank'), FluentDbColumn.text('body')];
}

class NoteProvider extends FluentProvider<Note> {
  @override
  String get tableName => 'notes';

  @override
  Note get modelSample => Note();

  @override
  Note fromCacheJson(Map<String, dynamic> json) => Note(id: json['id'] as int?, title: json['title'] as String? ?? '', rank: json['rank'] as int?, body: json['body'] as String? ?? '');
}

class Cell extends FluentStorable {
  Cell(this.a, this.b);

  int a;
  int b;

  @override
  List<FluentDbColumn> get primaryKeys => [FluentDbColumn.integer('a'), FluentDbColumn.integer('b')];

  @override
  Map<String, dynamic> buildJson() => {'a': a, 'b': b};

  @override
  List<FluentDbColumn> get tableSchema => [FluentDbColumn.integer('a'), FluentDbColumn.integer('b')];
}

class CellProvider extends FluentProvider<Cell> {
  @override
  String get tableName => 'cells';

  @override
  Cell get modelSample => Cell(0, 0);

  @override
  Cell fromCacheJson(Map<String, dynamic> json) => Cell(json['a'] as int, json['b'] as int);
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late NoteProvider notes;
  late CellProvider cells;

  setUp(() async {
    db = FluentTestDb(name: 'rg_${DateTime.now().microsecondsSinceEpoch}');
    notes = NoteProvider();
    cells = CellProvider();
    await db.open([notes, cells]);
  });

  tearDown(() => db.close());

  Future<void> seed() => notes.saveAll([
    Note(id: 1, title: 'alpha', rank: 3, body: 'red apple'),
    Note(id: 2, title: 'beta', rank: null, body: 'green apple pie'),
    Note(id: 3, title: 'gamma', rank: 1, body: 'blue sky'),
    Note(id: 4, title: 'delta', rank: null, body: 'apple tree'),
    Note(id: 5, title: 'eps', rank: 3, body: 'grape'),
    Note(id: 6, title: 'zeta', rank: 2, body: 'apple'),
  ]);

  Matcher argError([String? text]) => throwsA(isA<FluentArgumentException>().having((e) => '${e.message} ${e.hint}', 'text', text == null ? anything : contains(text)));

  group('orderBy', () {
    test('every term is checked, not only the last one', () async {
      await seed();
      await expectLater(notes.find(orderBy: '(SELECT 1), id'), argError('may only name columns'));
      await expectLater(notes.find(orderBy: 'id, rank; DROP TABLE notes, title'), argError('may only name columns'));
      await expectLater(notes.find(orderBy: 'rank DESC, id; --, title'), argError());
      expect(await notes.count(), 6);
      expect([for (final Note n in await notes.find(orderBy: 'rank DESC, id')) n.id], [1, 5, 6, 3, 2, 4]);
    });

    test('an unquoted name with a space is told to be quoted; other mistakes get no such line', () async {
      await expectLater(notes.find(orderBy: 'first name desc'), argError('must be quoted: orderBy: \'"first name"\''));
      await expectLater(notes.find(orderBy: 'id, first name'), argError('must be quoted'));
      await expectLater(notes.find(orderBy: '(SELECT 1)'), throwsA(isA<FluentArgumentException>().having((e) => e.hint, 'hint', isNot(contains('must be quoted')))));
    });
  });

  group('raw query scanner', () {
    test('a quote or comment never hides a second statement', () async {
      await expectLater(notes.rawQuery('SELECT 1 AS [a;b]; DELETE FROM notes'), argError('several statements'));
      await expectLater(notes.rawQuery('SELECT 1 +-1; DELETE FROM notes'), argError('several statements'));
      await expectLater(notes.rawQuery('SELECT count(*) FROM notes; DELETE FROM notes'), argError('several statements'));
      await expectLater(notes.rawQuery("SELECT 'a'; DELETE FROM notes"), argError('several statements'));
      await expectLater(notes.rawQuery('SELECT "a"; DELETE FROM notes'), argError('several statements'));
      await expectLater(notes.rawQuery("SELECT '' AS e; DELETE FROM notes"), argError('several statements'));
      await expectLater(notes.rawQuery('SELECT "" AS e; DELETE FROM notes'), argError('several statements'));
      await expectLater(notes.rawQuery('SELECT 1 /**/; DELETE FROM notes'), argError('several statements'));
      await expectLater(notes.rawQuery('SELECT 1 /*/ ; DELETE */ ; DELETE FROM notes'), argError('several statements'));
      await expectLater(notes.rawQuery('SELECT 1 /*/ ; DELETE FROM notes */'), completes);
    });

    test('a quoted PRAGMA name is still a write, and a bare PRAGMA or a lone dash is no crash', () async {
      await expectLater(notes.rawQuery('PRAGMA "user_version" = 3'), argError('changes a setting'));
      await expectLater(notes.rawQuery("PRAGMA 'user_version' = 3"), argError('changes a setting'));
      await expectLater(notes.rawQuery('PRAGMA OPTIMIZE'), argError('changes the database'));
      await expectLater(notes.rawQuery('PRAGMA'), throwsA(isA<FluentQueryException>()));
      await expectLater(notes.rawQuery('SELECT 1 -'), throwsA(isA<FluentQueryException>()));
      await expectLater(notes.rawQuery('SELECT 1 /'), throwsA(isA<FluentQueryException>()));
      await expectLater(notes.rawQuery('SELECT 1 AS "unterminated'), throwsA(isA<FluentQueryException>()));
      await expectLater(notes.rawQuery('SELECT 1 /* open'), completes);
      await expectLater(notes.rawQuery('SELECT 1 -- open'), completes);
    });
  });

  group('keys and ids', () {
    test('an id that does not fit a composite key fails with an argument error, also for exists', () async {
      await cells.save(Cell(1, 2));
      await expectLater(cells.findById(1), throwsA(isA<FluentArgumentException>()));
      await expectLater(cells.exists(1), throwsA(isA<FluentArgumentException>()));
      expect(await cells.exists(FluentKey({'a': 1, 'b': 2})), isTrue);
      expect(await cells.exists(FluentKey({'a': 1, 'b': 3})), isFalse);
      expect(await cells.findById(null), isNull);
      expect(await cells.exists(null), isFalse);
    });
  });

  group('findMaps', () {
    test('a column that carries a type tag is decoded in a projection; distinct reads the plain column', () async {
      await notes.saveAll([Note(id: 1, body: {'a': 1}), Note(id: 2, body: {'a': 1}), Note(id: 3, body: 'text')]);
      expect([for (final Map<String, dynamic> m in await notes.findMaps(columns: ['body'], orderBy: 'id')) m['body']], [
        {'a': 1},
        {'a': 1},
        'text',
      ]);
      expect(await notes.pluck<Object>('body', orderBy: 'id'), [
        {'a': 1},
        {'a': 1},
        'text',
      ]);
      expect(await notes.pluck<Object>('body', distinct: true), hasLength(2));
      expect(await notes.pluck<int>('id', orderBy: 'id desc', limit: 2, offset: 1), [2, 1]);
      await expectLater(notes.pluck<int>('rank'), argError('pluck<Null>'));
      expect(await notes.pluck<int?>('rank', distinct: true), [null]);
    });
  });

  group('unordered paging hint', () {
    int hints() => db.issues.where((i) => i.kind == FluentIssueKind.unordered).length;

    test('a page without orderBy is hinted once; a single row, a plain read or an ordered page is not', () async {
      await seed();
      await notes.find(limit: 1);
      await notes.find();
      await notes.find(limit: 5, orderBy: 'id');
      await notes.find(offset: 1, orderBy: 'id');
      expect(hints(), 0);
      await notes.find(limit: 2);
      expect(hints(), 1);
    });

    test('an offset alone, or an offset with one row, is hinted and names offset', () async {
      await seed();
      await notes.find(limit: 1, offset: 2);
      final Iterable<FluentIssue> found = db.issues.where((i) => i.kind == FluentIssueKind.unordered);
      expect(found, hasLength(1));
      expect(found.single.details, contains('findPage'));
      expect(found.single.details, contains('offset'));
    });
  });

  group('keyset cursors', () {
    test('a cursor of another direction says which direction it belongs to', () async {
      await seed();
      final FluentPage<Note> down = await notes.findPage(orderBy: 'rank', descending: true, limit: 2);
      await expectLater(notes.findPage(orderBy: 'rank', limit: 2, after: down.next), throwsA(isA<FluentArgumentException>().having((e) => e.message, 'message', endsWith('descending, not "rank"'))));
      final FluentPage<Note> up = await notes.findPage(orderBy: 'rank', limit: 2);
      await expectLater(notes.findPage(orderBy: 'rank', descending: true, limit: 2, after: up.next), throwsA(isA<FluentArgumentException>().having((e) => e.message, 'message', allOf(contains('not "rank" descending'), isNot(contains('"rank" descending, not'))))));
    });
  });

  group('search paging', () {
    test('an offset alone skips the best matches, a limit alone cuts the list', () async {
      await seed();
      final List<int> all = [for (final Note n in await notes.search('apple')) n.id!];
      expect(all.toSet(), {1, 2, 4, 6});
      expect([for (final Note n in await notes.search('apple', offset: 1)) n.id!], all.sublist(1));
      expect([for (final Note n in await notes.search('apple', limit: 2)) n.id!], all.sublist(0, 2));
      expect([for (final Note n in await notes.search('apple', limit: 2, offset: 1)) n.id!], all.sublist(1, 3));
    });
  });
}
