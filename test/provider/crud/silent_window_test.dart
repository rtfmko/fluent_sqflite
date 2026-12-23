// Android 7.0 to 8.1 returns a row over the 2 MB CursorWindow as NULLs in every column, without an error. The library
// must read the real value (in chunks) or fail with `rowTooBig`, and a save must never write such a null back. The
// platform is played by `SilentWindowFactory`; the last group uses real sizes, so on a phone it meets the real window.
@Timeout(Duration(seconds: 60))
library;

import 'dart:typed_data';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../helpers/schema_models.dart';
import '../../helpers/silent_window_factory.dart';

const int _window = 60 * 1024;
const int _chunk = 8 * 1024;

DynamicProvider _docs() => DynamicProvider('docs', () => [FluentDbColumn.text('title'), FluentDbColumn.text('body'), FluentDbColumn.blob('data'), FluentDbColumn.text('note')]);

Uint8List _pattern(int n) => Uint8List.fromList([for (int i = 0; i < n; i++) (i * 7 + 3) % 251]);

Matcher get _tooBig => throwsA(isA<FluentQueryException>().having((e) => e.code, 'code', FluentErrorCode.rowTooBig).having((e) => e.hint, 'hint', contains('findMaps')));

void main() {
  setUpFluentTests();

  final String big = 'b' * 150000;

  for (final bool persistent in [true, false]) {
    group(persistent ? 'a file' : 'in memory', () {
      late SilentWindowFactory window;
      late FluentTestDb db;
      late DynamicProvider docs;

      Future<void> open({bool checked = true, FluentConfig config = const FluentConfig()}) async {
        window = await SilentWindowFactory.install(windowBytes: _window, checked: checked);
        db = FluentTestDb(name: 'silent_${DateTime.now().microsecondsSinceEpoch}', persistent: persistent);
        docs = _docs();
        await db.open([docs], fluentConfig: config);
        await docs.saveAll([
          docs.row({'id': 1, 'title': 'small', 'body': 'a'}),
          docs.row({'id': 2, 'title': 'big text', 'body': big}),
          docs.row({'id': 3, 'title': 'big blob', 'data': _pattern(200000)}),
          docs.row({'id': 4, 'title': 'last'}),
        ]);
        window.reads.clear();
        window.lost = 0;
      }

      setUp(() => FluentProviderInternals.chunkBytes = _chunk);

      tearDown(() async {
        FluentProviderInternals.chunkBytes = 512 * 1024;
        FluentProviderInternals.pagedReads = null;
        await db.close();
        window.uninstall();
      });

      Future<String?> stored(Object id) async {
        final String sql = 'SELECT LENGTH("body") AS n, TYPEOF("body") AS t FROM "docs" WHERE "id" = $id';
        final Map<String, Object?> row = (await docs.rawQuery(sql)).single;
        return '${row['t']} ${row['n']}';
      }

      test('the platform without the check: the row is gone, nothing says so', () async {
        await open(checked: false);
        expect((await docs.rawQuery('SELECT * FROM "docs" WHERE "id" = 2')).single.values, everyElement(isNull));
      });

      test('whole-row reads give the real values', () async {
        await open();
        expect((await docs.findById(2))!['body'], big);
        final List<DynamicModel> all = await docs.findAll(orderBy: 'id');
        expect([for (final DynamicModel d in all) d['title']], ['small', 'big text', 'big blob', 'last']);
        expect(all[1]['body'], big);
        expect(all[2]['data'], _pattern(200000));
        expect(all[3]['body'], isNull, reason: 'a real null stays null');
        final List<DynamicModel?> merged = await Future.wait([docs.findById(3), docs.findById(99), docs.findById(2)]);
        expect(merged[0]!['data'], _pattern(200000));
        expect(merged[1], isNull);
        expect(merged[2]!['body'], big);
        expect(window.lost, greaterThan(0));
      });

      test('a read model saved again keeps the value', () async {
        await open();
        final DynamicModel doc = (await docs.findById(2))!;
        await docs.save(docs.row({...doc.buildJson(), 'title': 'renamed'}));
        expect(await stored(2), 'text 150000');
        expect((await docs.findById(2))!['title'], 'renamed');
        await docs.updateById(2, {'title': 'again'});
        expect(await stored(2), 'text 150000');
      });

      test('reads through a cursor', () async {
        FluentProviderInternals.pagedReads = true;
        await open();
        final List<DynamicModel> all = await docs.findAll(orderBy: 'id');
        expect(all, hasLength(4));
        expect(all[1]['body'], big);
        await expectLater(docs.rawQuery('SELECT * FROM "docs"'), _tooBig);
      });

      test('inside a transaction, also right after a nested call opened its savepoint', () async {
        await open();
        await FluentDb.transaction(() async {
          await docs.save(docs.row({'id': 5, 'title': 'new', 'body': 'c' * 100000}));
          expect((await docs.findById(5))!['body'], 'c' * 100000);
          await FluentDb.transaction(() async => expect((await docs.findById(2))!['body'], big));
          await expectLater(docs.rawQuery('SELECT "body" FROM "docs" WHERE "id" = 2'), _tooBig);
        });
        expect(await stored(5), 'text 100000');
      });

      test('raw queries, aggregates and searches fail typed, never null', () async {
        await open();
        for (final String sql in [
          'SELECT * FROM "docs"',
          'SELECT "body" FROM "docs" WHERE "id" = 2;',
          '-- a comment\nSELECT "body" FROM "docs" WHERE "id" = 2 -- another',
          'WITH "x" AS (SELECT * FROM "docs") SELECT "body" FROM "x" ORDER BY "id"',
          'SELECT "note" FROM "docs" UNION ALL SELECT "body" FROM "docs"',
        ]) {
          await expectLater(docs.rawQuery(sql), _tooBig, reason: sql);
        }
        await expectLater(docs.rawQuery('SELECT "body" FROM "docs" WHERE "id" = ? AND "title" = ?', arguments: [2, 'big text']), _tooBig);
        await expectLater(docs.max<String>('body'), _tooBig);
        await expectLater(docs.aggregate(values: {'m': const FluentAggregate.max('body')}, groupBy: ['title']), _tooBig);
      });

      test('real nulls stay nulls: rows of nulls, two columns of one name, empty aggregates, PRAGMA', () async {
        await open();
        expect(await docs.rawQuery('SELECT "note" FROM "docs"'), List.filled(4, {'note': null}));
        expect(await docs.rawQuery('SELECT "note" FROM "docs" WHERE "id" = ?;', arguments: [1]), [{'note': null}]);
        expect(await docs.rawQuery('SELECT "id", "note" AS "id" FROM "docs" WHERE "id" = 1'), [{'id': null}], reason: 'the map shows the last column of the name');
        expect(await docs.rawQuery('SELECT MAX("id") AS m FROM "docs" WHERE "id" > 100'), [{'m': null}]);
        expect(await docs.max<String>('note'), isNull);
        expect(await docs.pluck<String?>('note'), List.filled(4, null));
        expect(await docs.rawQuery('PRAGMA table_info("docs")'), isNotEmpty);
        expect(await docs.rawQuery('SELECT ${List.filled(250, 'NULL').indexed.map(((int, String) c) => 'NULL AS c${c.$1}').join(', ')}'), hasLength(1), reason: 'more columns than COALESCE takes');
      });

      test('a big row among real null rows is found', () async {
        await open();
        await expectLater(docs.rawQuery('SELECT "body" FROM "docs"'), _tooBig, reason: 'two bodies are null, one is lost');
      });

      test('the queries of a batch are checked', () async {
        await open();
        final Batch reads = docs.db.batch()
          ..rawQuery('SELECT "title" FROM "docs" WHERE "id" = 1')
          ..query('docs', columns: ['note'], where: 'id = ?', whereArgs: [1])
          ..query('docs', where: 'id = ?', whereArgs: [2]);
        await expectLater(reads.commit(), throwsA(isA<FluentRowLostError>()));
        final Batch fine = docs.db.batch()
          ..execute('UPDATE "docs" SET "note" = NULL')
          ..query('docs', columns: ['note'], where: 'id = ?', whereArgs: [1]);
        expect(((await fine.commit())[1]! as List).single, {'note': null});
        await (docs.db.batch()..query('docs', where: 'id = ?', whereArgs: [2])).commit(noResult: true);
      });

      test('the cost: no statement more unless a row holds nothing but nulls', () async {
        await open();
        await docs.find(where: FluentFilter.inList('id', [1, 4])); // pays the one-time read of the column names
        window.reads.clear();
        await docs.find(where: FluentFilter.inList('id', [1, 4]));
        expect(window.reads, hasLength(1));
        window.reads.clear();
        await docs.rawQuery('SELECT "id", "note" FROM "docs"');
        expect(window.reads, hasLength(1));
        window.reads.clear();
        await docs.rawQuery('SELECT "note" FROM "docs"');
        expect(window.reads, hasLength(2), reason: 'one count for the whole result, whatever its rows');
      });

      if (persistent) {
        test('a pooled read connection is checked too', () async {
          await open(config: const FluentConfig(readConnections: 2));
          expect((await docs.findById(2))!['body'], big);
          await expectLater(docs.rawQuery('SELECT * FROM "docs"'), _tooBig);
        });
      }

      test('a projection reads the real value', () async {
        await open();
        expect(await docs.findMaps(columns: ['body'], where: FluentFilter.eq('id', 2)), [{'body': big}]);
        expect(await docs.pluck<String?>('body', orderBy: 'id'), ['a', big, null, null]);
      });
    });
  }

  test('desktop, iOS and Android 9 or later check nothing', () async {
    if (FluentSilentWindow.override == null) {
      final Database probe = await databaseFactory.openDatabase(inMemoryDatabasePath, options: OpenDatabaseOptions(singleInstance: false));
      final bool needed = await FluentSilentWindow.needed(probe);
      final Object? lost = (await probe.rawQuery('SELECT 1 AS a, ZEROBLOB(8388608) AS b').then<List<Object?>>((r) => r.first.values.toList(), onError: (Object _) => const <Object?>[1])).first;
      await probe.close();
      expect(needed, lost == null, reason: 'on exactly where the platform loses the row');
    }
  });

  group('real sizes', () {
    late FluentTestDb db;
    late DynamicProvider docs;

    setUp(() async {
      db = FluentTestDb(name: 'silent_real', persistent: true);
      docs = _docs();
      await db.open([docs]);
    });

    tearDown(() => db.close());

    for (final int bytes in [2 * 1024 * 1024 - 600, 2 * 1024 * 1024, 5 * 1024 * 1024]) {
      test('$bytes bytes: every read gives the value or rowTooBig, a save keeps it', () async {
        await docs.saveAll([docs.row({'id': 1, 'title': 's'}), docs.row({'id': 2, 'title': 't', 'data': _pattern(bytes)}), docs.row({'id': 3, 'title': 'e'})]);
        final DynamicModel read = (await docs.findById(2))!;
        expect(read['data'], _pattern(bytes));
        await docs.save(docs.row({...read.buildJson(), 'title': 'u'}));
        final List<DynamicModel> all = await docs.findAll(orderBy: 'id');
        expect([for (final DynamicModel d in all) (d['data'] as Uint8List?)?.length], [null, bytes, null]);
        expect((await docs.findMaps(columns: ['data'], where: FluentFilter.eq('id', 2))).single['data'], _pattern(bytes));
        final Object? raw = await docs.rawQuery('SELECT "data" FROM "docs" WHERE "id" = 2').then<Object?>((r) => (r.single['data'] as Uint8List?)?.length, onError: (Object e) => (e as FluentException).code);
        expect(raw, anyOf(bytes, FluentErrorCode.rowTooBig));
      });
    }
  });
}
