// Mutation-driven tests of the read API: orderBy checks, raw query guard, paging arguments, projections, keyset
// pages (nulls, descending, composite keys, bad cursors), findByIds, search.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

class Note extends FluentStorable with FluentTimestamps {
  Note({this.id, this.title = '', this.rank, this.body = ''});

  int? id;
  String title;
  int? rank;
  String body;

  @override
  List<FluentIndex> get indexes => const [FluentIndex.fullText(['title', 'body'])];

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title, 'rank': rank, 'body': body, 'first name': title};

  @override
  List<FluentDbColumn> get tableSchema => [
    FluentDbColumn.integer('id'),
    FluentDbColumn.text('title'),
    FluentDbColumn.integer('rank'),
    FluentDbColumn.text('body'),
    FluentDbColumn.text('first name'),
  ];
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
  Cell(this.a, this.b, [this.v = 0]);

  int a;
  int b;
  int v;

  @override
  List<FluentDbColumn> get primaryKeys => [FluentDbColumn.integer('a'), FluentDbColumn.integer('b')];

  @override
  Map<String, dynamic> buildJson() => {'a': a, 'b': b, 'v': v};

  @override
  List<FluentDbColumn> get tableSchema => [FluentDbColumn.integer('a'), FluentDbColumn.integer('b'), FluentDbColumn.integer('v')];
}

class CellProvider extends FluentProvider<Cell> {
  @override
  String get tableName => 'cells';

  @override
  Cell get modelSample => Cell(0, 0);

  @override
  Cell fromCacheJson(Map<String, dynamic> json) => Cell(json['a'] as int, json['b'] as int, json['v'] as int);
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late NoteProvider notes;
  late CellProvider cells;

  setUp(() async {
    db = FluentTestDb(name: 'ra_${DateTime.now().microsecondsSinceEpoch}');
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
  ]);

  Matcher argError([String? text]) => throwsA(isA<FluentArgumentException>().having((e) => '${e.message} ${e.hint}', 'text', text == null ? anything : contains(text)));

  group('orderBy', () {

    test('a comma inside a quoted name does not split the terms', () async {
      await seed();
      // "a,b" is no column: SQLite fails, but orderBy is accepted as one term (no argument error)
      await expectLater(notes.find(orderBy: '"first name", id'), completes);
      await expectLater(notes.find(orderBy: '"a,b" DESC'), throwsA(isNot(isA<FluentArgumentException>())));
    });
  });

  group('paging arguments', () {
    test('negative limit / offset fail with the argument name', () async {
      await expectLater(notes.find(limit: -1), argError('limit'));
      await expectLater(notes.find(offset: -1), argError('offset'));
      await expectLater(notes.find(limit: -1, offset: -1), argError('negative limit'));
      await expectLater(notes.findMaps(offset: -5), argError('negative offset (-5)'));
      await expectLater(notes.search('x', limit: -2), argError('negative limit (-2)'));
      expect(await notes.find(limit: 0), isEmpty);
    });
  });

  group('projections', () {
    test('findMaps without columns hides the bookkeeping columns; unknown, empty and internal columns are refused', () async {
      await seed();
      final Map<String, dynamic> row = (await notes.findMaps(orderBy: 'id', limit: 1)).single;
      expect(row.keys.toSet(), containsAll(['id', 'title', 'rank', 'body']));
      expect(row.keys.any((k) => k.startsWith('_fs') || k.startsWith('__')), isFalse, reason: 'no internal columns: $row');
      await expectLater(notes.findMaps(columns: ['nope']), argError('no column "nope"'));
      await expectLater(notes.findMaps(columns: []), argError('empty column list'));
      await expectLater(notes.findMaps(columns: ['_fs_metadata']), argError('no column'));
    });
  });

  group('rawQuery guard', () {
    final List<String> accepted = [
      'SELECT 1 AS x',
      'select 1 as x;',
      '  VALUES (1)',
      'WITH c AS (SELECT 1 AS x) SELECT x FROM c',
      'WITH c AS (SELECT 1 AS x) VALUES (2)',
      'WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c WHERE n < 3) SELECT n FROM c',
      'PRAGMA user_version',
      'PRAGMA main.user_version',
      'PRAGMA table_info(notes)',
      'PRAGMA main.table_info(notes)',
      "SELECT ';' AS s",
      "SELECT 'a;b''c' AS s",
      'SELECT 1 AS "a;b"',
      'SELECT 1 AS [a;b]',
      'SELECT 1 AS `a;b`',
      'SELECT 1 /* ; DELETE */ AS x',
      'SELECT 1 AS x -- ; DELETE\n',
      '/* c */ -- d\nSELECT 1 AS x',
      'SELECT 1 AS é',
      "SELECT 'DELETE' AS x",
      'SELECT 1 AS "DELETE"',
      'WITH c AS (SELECT 1 AS "DELETE") SELECT * FROM c',
      'WITH c AS (SELECT 1 AS x) SELECT x FROM c WHERE x IN (SELECT 1)',
      'SELECT 1 AS x;;',
    ];
    final List<String> refused = [
      'DELETE FROM notes',
      'INSERT INTO notes (id) VALUES (99)',
      'UPDATE notes SET title = 1',
      'DROP TABLE notes',
      '',
      '   ',
      ';',
      'SELECT 1; SELECT 2',
      'SELECT 1; DELETE FROM notes',
      "SELECT '--'; DELETE FROM notes",
      'SELECT 1 /* x */; DELETE FROM notes',
      'WITH c AS (SELECT 1 AS x) DELETE FROM notes',
      'WITH c AS (SELECT 1 AS x) UPDATE notes SET title = 1',
      'WITH c AS (SELECT 1 AS x) INSERT INTO notes (id) SELECT x FROM c',
      'WITH c AS (SELECT 1 AS x) REPLACE INTO notes (id) SELECT x FROM c',
      'PRAGMA user_version = 3',
      'PRAGMA main.user_version = 3',
      'PRAGMA user_version(3)',
      'PRAGMA journal_mode(WAL)',
      'PRAGMA main.journal_mode(WAL)',
      'PRAGMA optimize',
      'PRAGMA main.optimize',
      'PRAGMA wal_checkpoint',
      'PRAGMA incremental_vacuum',
      'PRAGMA shrink_memory',
      'VACUUM',
      'EXPLAIN SELECT 1',
    ];

    test('read-only statements run', () async {
      for (final String sql in accepted) {
        await expectLater(notes.rawQuery(sql), completes, reason: sql);
      }
    });

    test('statements that write or that are not one statement are refused before they run', () async {
      await seed();
      for (final String sql in refused) {
        await expectLater(notes.rawQuery(sql), argError(), reason: sql);
      }
      expect(await notes.count(), 5);
    });

    test('the refusal says why', () async {
      await expectLater(notes.rawQuery('SELECT 1; SELECT 2'), argError('several statements'));
      await expectLater(notes.rawQuery('WITH c AS (SELECT 1 AS x) DELETE FROM notes'), argError('WITH ... DELETE'));
      await expectLater(notes.rawQuery('PRAGMA user_version = 3'), argError('USER_VERSION = ... changes a setting'));
      await expectLater(notes.rawQuery('PRAGMA journal_mode(WAL)'), argError('JOURNAL_MODE'));
      await expectLater(notes.rawQuery('PRAGMA optimize'), argError('changes the database'));
      await expectLater(notes.rawQuery('  '), argError('empty'));
      await expectLater(notes.rawQuery('DELETE FROM notes'), argError('starts with DELETE'));
    });
  });

  group('keyset pages', () {
    test('a cursor of another order is refused', () async {
      await seed();
      final FluentPage<Note> page = await notes.findPage(orderBy: 'rank', limit: 2);
      await expectLater(notes.findPage(orderBy: 'rank', descending: true, limit: 2, after: page.next), argError('belongs to orderBy "rank"'));
      await expectLater(notes.findPage(orderBy: 'title', limit: 2, after: page.next), argError('belongs to orderBy'));
      await expectLater(notes.findPage(orderBy: 'rank', limit: 0), argError('at least 1'));
      await expectLater(notes.findPage(orderBy: 'nope'), argError('not a column'));
      await expectLater(notes.findPage(orderBy: '_fs_metadata'), argError('not a column'));
    });

    test('a cursor that does not fit the table is refused with the reason', () async {
      await seed();
      FluentCursor cursor({Object? value = 1, Map<String, Object?>? key}) => FluentCursor(orderBy: 'id', descending: false, value: value, key: key ?? {'id': 1});
      await expectLater(notes.findPage(after: cursor(key: {})), argError('no value for the key column "id"'));
      await expectLater(cells.findPage(orderBy: 'v', after: FluentCursor(orderBy: 'v', descending: false, value: 1, key: {'a': 1})), argError('no value for the key column "b"'));
      await expectLater(cells.findPage(orderBy: 'v', after: FluentCursor(orderBy: 'v', descending: false, value: 1, key: {})), argError('key columns "a", "b"'));
      await expectLater(notes.findPage(after: cursor(value: 'abc', key: {'id': 'abc'})), argError('text, but the column stores numbers'));
      await expectLater(notes.findPage(after: cursor(value: DateTime(2020), key: {'id': 1})), argError('not a stored value'));
      await expectLater(notes.findPage(orderBy: 'rank', after: FluentCursor(orderBy: 'rank', descending: false, value: 'x', key: {'id': 1})), argError('"rank" is text'));
      // numeric text and bytes are stored values
      expect((await notes.findPage(after: cursor(value: '2', key: {'id': '2'}))).items.first.id, 3);
      expect((await notes.findPage(orderBy: 'title', after: FluentCursor(orderBy: 'title', descending: false, value: 'beta', key: {'id': 2}))).items.first.id, 4);
    });

    test('paging a composite key table by another column', () async {
      await cells.saveAll([Cell(1, 1, 5), Cell(1, 2, 5), Cell(2, 1, 5), Cell(2, 2, 4), Cell(3, 1, 6)]);
      final List<String> seen = [];
      FluentCursor? after;
      do {
        final FluentPage<Cell> page = await cells.findPage(orderBy: 'v', limit: 2, after: after);
        seen.addAll([for (final Cell c in page.items) '${c.a}${c.b}']);
        after = page.next;
      } while (after != null);
      expect(seen, ['22', '11', '12', '21', '31']);
    });
  });

  group('search', () {
    test('search finds rows with every word, ranked or ordered; where, limit and offset apply', () async {
      await seed();
      expect({for (final Note n in await notes.search('apple')) n.id}, {1, 2, 4});
      expect({for (final Note n in await notes.search('green apple')) n.id}, {2});
      expect({for (final Note n in await notes.search('app')) n.id}, {1, 2, 4}, reason: 'the last word is a prefix');
      expect(await notes.search('app', prefix: false), isEmpty);
      expect([for (final Note n in await notes.search('apple', orderBy: 'id DESC')) n.id], [4, 2, 1]);
      expect([for (final Note n in await notes.search('apple', orderBy: 'id', limit: 1, offset: 1)) n.id], [2]);
      expect((await notes.search('apple', limit: 2)).length, 2);
      expect((await notes.search('apple', limit: 2, offset: 2)).length, 1);
      expect((await notes.search('apple', limit: 5, offset: 1)).length, 2);
      expect({for (final Note n in await notes.search('apple', where: FluentFilter.eq('rank', 3))) n.id}, {1});
      expect((await notes.search('')).length, 5, reason: 'empty text lists every row');
      expect((await notes.search('  ', orderBy: 'id', limit: 2)).length, 2);
    });
  });
}
