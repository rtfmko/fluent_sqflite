// Rows over Android's 2 MB CursorWindow (`rowTooBig`): a read of whole rows that fails with it is repeated by key, the
// big text / blob columns in chunks, so the rows come back whole. Desktop SQLite has no window: the tests make one
// (`FluentProviderInternals.cursorWindowBytes`) or inject the error Android gives (`FaultyDatabaseFactory`).
// Also: the write-time warning for a row that comes close to the window.
@Timeout(Duration(seconds: 30))
library;

import 'dart:typed_data';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';

import '../../helpers/faults.dart';
import '../../helpers/query_counter.dart';
import '../../helpers/schema_models.dart';

class Doc extends FluentStorable {
  Doc({this.id, this.title = '', this.body = '', Uint8List? data}) : data = data ?? Uint8List(0);

  final int? id;
  final String title;
  final String body;
  final Uint8List data;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title, 'body': body, 'data': data};
}

class Docs extends FluentProvider<Doc> {
  @override
  String get tableName => 'docs';

  @override
  Doc get modelSample => Doc();

  @override
  Doc fromJson(Map<String, dynamic> json) => Doc(id: json['id'] as int?, title: json['title'] as String, body: json['body'] as String, data: json['data'] as Uint8List?);
}

/// A table that declares its own `bigValueBytes` (the model's `tableConfig`).
class TableDoc extends Doc {
  TableDoc({super.id, super.body});

  static int? bigFrom;

  @override
  FluentTableConfig get tableConfig => FluentTableConfig(bigValueBytes: bigFrom);
}

class TableDocs extends Docs {
  @override
  Doc get modelSample => TableDoc();

  @override
  Doc fromJson(Map<String, dynamic> json) => TableDoc(id: json['id'] as int?, body: json['body'] as String);
}

/// The window of the tests (bytes) and the chunk: a row of 100 KB does not fit, the chunks do.
const int _window = 60 * 1024;
const int _chunk = 8 * 1024;

Uint8List pattern(int n) => Uint8List.fromList([for (int i = 0; i < n; i++) (i * 7 + 3) % 251]);

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late Docs docs;
  late int chunkedBefore;

  Future<void> open({bool persistent = false, FluentConfig config = const FluentConfig()}) async {
    db = FluentTestDb(name: 'big_rows_${DateTime.now().microsecondsSinceEpoch}', persistent: persistent);
    docs = Docs();
    await db.open([docs], fluentConfig: config);
    chunkedBefore = FluentProviderInternals.chunkedRows;
  }

  setUp(() {
    FluentProviderInternals.cursorWindowBytes = _window;
    FluentProviderInternals.chunkBytes = _chunk;
  });

  tearDown(() async {
    FluentProviderInternals.cursorWindowBytes = null;
    FluentProviderInternals.chunkBytes = 512 * 1024;
    await db.close();
  });

  int chunked() => FluentProviderInternals.chunkedRows - chunkedBefore;

  Future<void> seed() async {
    await docs.saveAll([
      Doc(id: 1, title: 'small', body: 'a'),
      Doc(id: 2, title: 'big text', body: 'b' * 150000),
      Doc(id: 3, title: 'big blob', data: pattern(200000)),
      Doc(id: 4, title: 'both', body: 'c' * 90000, data: pattern(90000)),
    ]);
  }

  void expectSeed(List<Doc> rows) {
    expect([for (final Doc d in rows) d.id], [1, 2, 3, 4]);
    expect(rows[0].body, 'a');
    expect(rows[1].body, 'b' * 150000);
    expect(rows[2].data, pattern(200000));
    expect(rows[3].body, 'c' * 90000);
    expect(rows[3].data, pattern(90000));
    expect(rows[3].title, 'both');
  }

  group('whole-row reads', () {
    setUp(open);

    test('findAll reads rows over the window in chunks and gives every value intact', () async {
      await seed();
      expectSeed(await docs.findAll(orderBy: 'id'));
      expect(chunked(), 4, reason: 'the failed read is repeated by key: all four rows came through the chunk reader');
    });

    test('rows under the window need no fallback; an empty table neither', () async {
      expect(await docs.findAll(), isEmpty);
      await docs.saveAll([Doc(id: 1, body: 'x' * 1000), Doc(id: 2, data: pattern(_window - 400))]);
      expect(await docs.findAll(orderBy: 'id'), hasLength(2));
      expect(chunked(), 0);
    });

    test('the window edge: just under reads at once, just over goes through chunks', () async {
      await docs.save(Doc(id: 1, data: pattern(_window - 200)));
      expect((await docs.findAll()).single.data.length, _window - 200);
      expect(chunked(), 0);
      await docs.save(Doc(id: 2, data: pattern(_window + 100)));
      final List<Doc> rows = await docs.findAll(orderBy: 'id');
      expect(rows.map((d) => d.data.length), [_window - 200, _window + 100]);
      expect(rows[1].data, pattern(_window + 100));
      expect(chunked(), 2);
    });

    test('four-byte characters: a text chunk stays under the limit and the text is whole', () async {
      final String emoji = '😀' * 40000; // 160 KB of UTF-8, 80000 UTF-16 units
      const List<String> kinds = ['a', 'é', '€', '😀'];
      final String mixed = [for (int i = 0; i < 60000; i++) kinds[i % 4]].join();
      await docs.saveAll([Doc(id: 1, body: emoji), Doc(id: 2, body: mixed)]);
      final List<Doc> rows = await docs.findAll(orderBy: 'id');
      expect(rows[0].body, emoji);
      expect(rows[1].body, mixed);
      expect(chunked(), 2);
    });

    // SQLite's LENGTH and SUBSTR of a text stop at a NUL character: the value came back cut and a save stored it so.
    for (final int at in [0, 1, _chunk - 1, _chunk, 99999]) {
      test('a text with a NUL at $at is read whole and a save keeps it', () async {
        final String body = '${'a' * at}\u0000${'é😀b' * 15000}';
        await docs.saveAll([Doc(id: 1, body: 'small'), Doc(id: 2, body: body)]);
        Future<Object?> stored() async => (await docs.rawQuery('SELECT LENGTH(CAST("body" AS BLOB)) AS n FROM "docs" WHERE "id" = 2')).single['n'];
        final Object? before = await stored();
        final Doc doc = (await docs.findById(2))!;
        expect(doc.body == body, isTrue, reason: '${doc.body.length} of ${body.length} units');
        expect((await docs.findMaps(columns: ['body'], where: FluentFilter.eq('id', 2))).single['body'] == body, isTrue);
        await docs.save(Doc(id: 2, title: 'renamed', body: doc.body));
        expect(await stored(), before);
        expect(chunked(), greaterThan(0));
      });
    }

    test('chunks cut inside a character: every offset of 1 to 4 byte characters gives the text back', () async {
      FluentProviderInternals.chunkBytes = 1021; // odd, so the cuts fall on every byte of a character
      final String body = 'aé€😀' * 7000;
      await docs.saveAll([for (int i = 0; i < 4; i++) Doc(id: i + 1, body: '${'x' * i}$body')]);
      final List<Doc> rows = await docs.findAll(orderBy: 'id');
      for (int i = 0; i < 4; i++) {
        expect(rows[i].body == '${'x' * i}$body', isTrue, reason: 'offset $i');
      }
    });

    test('findById, merged findById calls, findFirst, findOne and findMaps', () async {
      await seed();
      expect((await docs.findById(2))!.body, 'b' * 150000);
      final List<Doc?> merged = await Future.wait([docs.findById(3), docs.findById(1), docs.findById(99), docs.findById(4)]);
      expect(merged[0]!.data, pattern(200000));
      expect(merged[1]!.body, 'a');
      expect(merged[2], isNull);
      expect(merged[3]!.body, 'c' * 90000);
      expect((await docs.findFirst(where: FluentFilter.eq('title', 'big blob')))!.data, pattern(200000));
      expect((await docs.findOne(FluentFilter.eq('title', 'both')))!.data, pattern(90000));
      final List<Map<String, dynamic>> maps = await docs.findMaps(where: FluentFilter.eq('title', 'big text'));
      expect(maps.single['body'], 'b' * 150000);
      expect(maps.single['title'], 'big text');
    });

    test('order, filter, limit and offset are those of the original read', () async {
      await seed();
      final List<Doc> rows = await docs.find(where: FluentFilter.gt('id', 1), orderBy: 'id DESC', limit: 2, offset: 1);
      expect([for (final Doc d in rows) d.id], [3, 2]);
      expect(rows[0].data, pattern(200000));
      expect(rows[1].body, 'b' * 150000);
      expect(await docs.find(where: FluentFilter.eq('title', 'nobody')), isEmpty);
    });

    test('a raw query and an aggregate keep the typed error with a hint', () async {
      await seed();
      for (final Future<Object?> Function() call in [
        () => docs.rawQuery('SELECT * FROM "docs" WHERE id = 2'),
        () => docs.max<String>('body'),
      ]) {
        final FluentException e = await call().then<FluentException>((_) => fail('the read must fail'), onError: (Object e) => e as FluentException);
        expect(e.code, FluentErrorCode.rowTooBig);
        expect(e.hint, contains('file'));
        expect(e.hint, contains('without'), reason: 'the hint names the way out: read the other columns');
      }
      expect((await docs.findMaps(columns: ['id', 'title'], where: FluentFilter.eq('id', 2))).single['title'], 'big text');
    });

    test('inside a transaction the chunks are read in it, with the rows it wrote', () async {
      await seed();
      final List<Doc> rows = await FluentDb.transaction(() async {
        await docs.save(Doc(id: 5, body: 'd' * 120000));
        return docs.findAll(orderBy: 'id');
      });
      expect(rows.map((d) => d.id), [1, 2, 3, 4, 5]);
      expect(rows.last.body, 'd' * 120000);
    });

    test('a composite key: the rows are found again by both key columns', () async {
      final FluentDbColumn a = FluentDbColumn.text('a').copyWith(isPrimaryKey: true);
      final FluentDbColumn b = FluentDbColumn.integer('b').copyWith(isPrimaryKey: true);
      final DynamicProvider p = DynamicProvider.spec('pairs', TableSpec(columns: () => [a, b, FluentDbColumn.text('body')], keys: () => [a, b]));
      await db.open([p]);
      await p.saveAll([
        p.row({'a': 'x', 'b': 1, 'body': 'p' * 100000}),
        p.row({'a': 'x', 'b': 2, 'body': 'q' * 100000}),
        p.row({'a': 'y', 'b': 1, 'body': 'small'}),
      ]);
      final List<DynamicModel> rows = await p.findAll(orderBy: 'a, b');
      expect([for (final DynamicModel r in rows) '${r['a']}${r['b']}'], ['x1', 'x2', 'y1']);
      expect(rows[0]['body'], 'p' * 100000);
      expect(rows[1]['body'], 'q' * 100000);
      expect(rows[2]['body'], 'small');
    });

    test('repeated and concurrent reads give the same rows', () async {
      await seed();
      final List<List<Doc>> all = await Future.wait([for (int i = 0; i < 4; i++) docs.findAll(orderBy: 'id')]);
      all.forEach(expectSeed);
      expectSeed(await docs.findAll(orderBy: 'id'));
    });
  });

  for (final String encoding in ['UTF-16le', 'UTF-16be']) {
    test('a $encoding file (made by another app): big texts are read whole', () async {
      final String name = 'big_utf16_${DateTime.now().microsecondsSinceEpoch}';
      final Database made = await databaseFactory.openDatabase('${await getDatabasesPath()}/$name.db', options: OpenDatabaseOptions(singleInstance: false));
      await made.execute('PRAGMA encoding = "$encoding"');
      await made.execute('CREATE TABLE made (id INTEGER)');
      final Object? stored = (await made.rawQuery('PRAGMA encoding')).single['encoding'];
      await made.close();
      if (stored != encoding) {
        await databaseFactory.deleteDatabase('${await getDatabasesPath()}/$name.db');
        db = FluentTestDb(); // for tearDown
        return markTestSkipped('the platform fixes the encoding when it creates a file ($stored)');
      }
      db = FluentTestDb(name: name, persistent: true);
      docs = Docs();
      await db.open([docs]);
      FluentProviderInternals.chunkBytes = 1021; // odd: cuts through the units
      final String body = 'aé€😀\u0000' * 8000;
      await docs.save(Doc(id: 1, body: body));
      expect((await docs.findById(1))!.body == body, isTrue);
    });
  }

  group('the error Android gives', () {
    late FaultyDatabaseFactory faults;

    setUp(() async {
      FluentProviderInternals.cursorWindowBytes = null; // the injected error is the only window
      faults = await FaultyDatabaseFactory.install();
      await open(persistent: true);
    });

    tearDown(() async {
      faults.heal();
      await db.close();
      faults.uninstall();
    });

    bool wholeRows(SqlCall c) => c.isRead && c.matches('SELECT * FROM "docs"');

    test('the fallback follows the platform text (SQLiteBlobTooBigException too)', () async {
      await seed();
      for (final String message in [FaultyDatabaseFactory.androidRowTooBig, 'android.database.sqlite.SQLiteBlobTooBigException: Row too big to fit into CursorWindow']) {
        faults.heal();
        faults.failWhere(wholeRows, message: message);
        expectSeed(await docs.findAll(orderBy: 'id'));
        expect(faults.injected, isNotEmpty);
        expect(faults.calls.any((c) => (c.sql ?? '').contains('SUBSTR(')), isTrue, reason: 'the big columns came in chunks');
        faults.injected.clear();
      }
    });

    test('a failure that is not a window error is not retried by key', () async {
      await seed();
      faults.failWhere(wholeRows, times: 1);
      await expectLater(docs.findAll(), throwsA(isA<FluentException>().having((e) => e.code, 'code', isNot(FluentErrorCode.rowTooBig))));
      expect(chunked(), 0);
    });

    test('a row written while its chunks are read is read again: no torn value', () async {
      await docs.save(Doc(id: 1, title: 'v1', body: 'A' * 100000));
      FluentProviderInternals.chunkBytes = _chunk;
      faults.failWhere(wholeRows, times: 1, message: FaultyDatabaseFactory.androidRowTooBig);
      final String path = '${await getDatabasesPath()}/${db.name}.db';
      int chunkReads = 0;
      bool written = false;
      faults.beforeEach = (SqlCall call) async {
        if (written || !(call.sql ?? '').contains('SUBSTR(')) return;
        if (++chunkReads < 3) return;
        written = true; // another connection commits in the middle of the row
        final Database other = await databaseFactory.openDatabase(path);
        await other.update('docs', {'title': 'v2', 'body': 'B' * 100000}, where: 'id = 1');
        await other.close();
      };
      final Doc row = (await docs.findById(1))!;
      expect(written, isTrue);
      expect(row.title, 'v2');
      expect(row.body, 'B' * 100000, reason: 'one version of the value, never a mix of A and B');
    });

    test('a row that keeps changing fails typed after three readings', () async {
      await docs.save(Doc(id: 1, body: 'A' * 100000));
      faults.failWhere(wholeRows, message: FaultyDatabaseFactory.androidRowTooBig);
      final String path = '${await getDatabasesPath()}/${db.name}.db';
      int n = 0;
      faults.beforeEach = (SqlCall call) async {
        if (!(call.sql ?? '').contains('SUBSTR(')) return;
        final Database other = await databaseFactory.openDatabase(path);
        await other.update('docs', {'body': '${n++ % 10}' * 100000}, where: 'id = 1');
        await other.close();
      };
      await expectLater(docs.findById(1), throwsA(isA<FluentQueryException>().having((e) => e.code, 'code', FluentErrorCode.rowTooBig)));
    });

    test('a pooled read connection reads the chunks too', () async {
      await db.close();
      await open(persistent: true, config: const FluentConfig(readConnections: 2));
      await seed();
      faults.failWhere(wholeRows, message: FaultyDatabaseFactory.androidRowTooBig);
      expectSeed(await docs.findAll(orderBy: 'id'));
    });
  });

  // `bigValueBytes`: a table known to hold big values skips the failing first attempt (dev.8 A1).
  group('bigValueBytes', () {
    late QueryCounter counter;

    setUp(() async {
      counter = await QueryCounter.install();
      await open();
      await seed();
      counter.reset();
    });

    tearDown(() => counter.uninstall());

    List<String> wholeRowReads() => [for (final String s in counter.statements) if (s.contains('SELECT *') && s.contains('"docs"')) s];

    test('default (null): the whole row first, one failing read, then the keys and the chunks', () async {
      expectSeed(await docs.findAll(orderBy: 'id'));
      expect(wholeRowReads(), hasLength(1), reason: 'the first attempt is the one failing read');
      expect(chunked(), 4);
    });

    test('rows that fit cost exactly one statement with the default: no probe, no extra query', () async {
      await docs.deleteWhere(FluentFilter.gt('id', 0));
      await docs.saveAll([Doc(id: 1, body: 'x'), Doc(id: 2, body: 'y')]);
      counter.reset();
      expect(await docs.findAll(orderBy: 'id'), hasLength(2));
      expect(counter.statements, hasLength(1));
    });

    test('FluentDb.configure changes it while the app runs: no failing read, values intact; null brings it back', () async {
      FluentDb.configure(const FluentConfig(bigValueBytes: _chunk));
      expectSeed(await docs.findAll(orderBy: 'id'));
      expect(wholeRowReads(), isEmpty, reason: 'the keys were read first, then each row by key');
      expect(chunked(), 4);
      FluentDb.configure(const FluentConfig());
      counter.reset();
      expectSeed(await docs.findAll(orderBy: 'id'));
      expect(wholeRowReads(), hasLength(1), reason: 'the setting was lifted without a restart');
    });

    test('the database level counts, and the table level wins over it and over the global one', () async {
      await open(config: const FluentConfig(bigValueBytes: _chunk));
      await seed();
      counter.reset();
      expectSeed(await docs.findAll(orderBy: 'id'));
      expect(wholeRowReads(), isEmpty, reason: 'global');
      await db.close();
      db = FluentTestDb(name: 'big_rows_db_${DateTime.now().microsecondsSinceEpoch}');
      docs = Docs();
      await db.open([docs], config: const FluentDbConfig(bigValueBytes: _chunk));
      await seed();
      counter.reset();
      expectSeed(await docs.findAll(orderBy: 'id'));
      expect(wholeRowReads(), isEmpty, reason: 'database');
      // The table says "chunk nothing that fits" (a size no value reaches): it beats the global setting, so a value over
      // the global size but within what a row may read at once (two chunks) comes whole; one too big for the window is
      // still cut (a huge size cannot make it "small").
      TableDoc.bigFrom = 1 << 30;
      final TableDocs tableDocs = TableDocs();
      await db.open([tableDocs], fluentConfig: const FluentConfig(bigValueBytes: _chunk));
      await tableDocs.saveAll([TableDoc(id: 1, body: 'y' * 12000), TableDoc(id: 3, body: 'z' * 150000)]);
      counter.reset();
      expect((await tableDocs.findAll(orderBy: 'id')).map((d) => d.body.length), [12000, 150000]);
      expect(counter.statements.where((s) => s.contains('SUBSTR')).length, 19, reason: 'only the 150 KB value: ceil(150000 / 8192); the 12 KB one is over the global size, under the table one');
      TableDoc.bigFrom = _chunk; // the table config is read once per provider: a new provider
      final TableDocs chunking = TableDocs();
      await db.open([chunking]);
      await chunking.save(TableDoc(id: 2, body: 'w' * 150000));
      counter.reset();
      expect((await chunking.findAll(orderBy: 'id')).map((d) => d.id), [2]);
      expect(wholeRowReads(), isEmpty, reason: 'table');
      TableDoc.bigFrom = null;
    });

    test('only values over the size are chunked; smaller ones come with the row', () async {
      FluentDb.configure(const FluentConfig(bigValueBytes: 12 * 1024));
      await docs.deleteWhere(FluentFilter.gt('id', 0));
      await docs.saveAll([Doc(id: 1, body: 'a' * 10000), Doc(id: 2, body: 'b' * 14000)]);
      counter.reset();
      final List<Doc> rows = await docs.findAll(orderBy: 'id');
      expect([rows[0].body, rows[1].body], ['a' * 10000, 'b' * 14000]);
      expect(counter.statements.where((s) => s.contains('SUBSTR')).length, 2, reason: 'only the 14 KB value: ceil(14000 / 8 KB) chunks');
    });

    test('edges: empty table, one row, a transaction, a row deleted meanwhile, a composite key', () async {
      FluentDb.configure(const FluentConfig(bigValueBytes: _chunk));
      await docs.deleteWhere(FluentFilter.gt('id', 0));
      expect(await docs.findAll(), isEmpty);
      await docs.save(Doc(id: 1, body: 'q' * 100000));
      expect((await docs.findById(1))!.body, 'q' * 100000);
      final List<Doc> inTx = await FluentDb.transaction(() async {
        await docs.save(Doc(id: 2, body: 'r' * 100000));
        return docs.findAll(orderBy: 'id');
      });
      expect(inTx.map((d) => d.body.length), [100000, 100000]);
      expect(await docs.findById(99), isNull);
      final FluentDbColumn a = FluentDbColumn.text('a').copyWith(isPrimaryKey: true);
      final FluentDbColumn b = FluentDbColumn.integer('b').copyWith(isPrimaryKey: true);
      final DynamicProvider p = DynamicProvider.spec('pairs', TableSpec(columns: () => [a, b, FluentDbColumn.text('body')], keys: () => [a, b]));
      await db.open([p]);
      await p.saveAll([p.row({'a': 'x', 'b': 1, 'body': 'p' * 100000}), p.row({'a': 'y', 'b': 1, 'body': 'small'})]);
      expect((await p.findAll(orderBy: 'a')).map((r) => (r['body'] as String).length), [100000, 5]);
    });

    test('a raw query keeps the typed error: it cannot be repeated by key', () async {
      FluentDb.configure(const FluentConfig(bigValueBytes: _chunk));
      await expectLater(docs.rawQuery('SELECT * FROM "docs" WHERE id = 2'), throwsA(isA<FluentException>().having((e) => e.code, 'code', FluentErrorCode.rowTooBig)));
    });

    test('a size under 1 is refused with a configFallback warning and the whole row is read first', () async {
      FluentDb.configure(const FluentConfig(bigValueBytes: 0));
      expectSeed(await docs.findAll(orderBy: 'id'));
      expect(wholeRowReads(), hasLength(1));
      await db.settle();
      expect([for (final FluentIssue i in db.issues) if (i.kind == FluentIssueKind.configFallback && i.subject == 'bigValueBytes') i], hasLength(1), reason: 'once, not per read');
    });
  });

  group('the early warning', () {
    setUp(open);

    List<FluentIssue> large() => [for (final FluentIssue i in db.issues) if (i.kind == FluentIssueKind.largeValue) i];

    test('a row whose values together come close to the window is reported once per table; one big value only by itself', () async {
      await docs.save(Doc(id: 1, title: 'a' * 600000, body: 'b' * 600000));
      await docs.save(Doc(id: 2, title: 'a' * 700000, body: 'b' * 700000));
      expect(large(), hasLength(1), reason: 'once per table and run');
      expect(large().single.subject, '*');
      expect(large().single.title, contains('row'));
      expect(large().single.fix, contains('file'));
    });

    test('small rows and a row under the threshold stay quiet; a single value over it is reported by value only', () async {
      await docs.save(Doc(id: 1, title: 'a' * 400000, body: 'b' * 400000));
      expect(large(), isEmpty);
      await docs.save(Doc(id: 2, body: 'b' * (FluentSqlSanitizer.largeValueBytes + 1)));
      expect([for (final FluentIssue i in large()) i.subject], ['body']);
    });

    test('multi-byte text counts its bytes in the row total', () async {
      await docs.save(Doc(id: 1, title: '€' * 200000, body: '€' * 200000)); // 1.2 MB of UTF-8
      expect(large(), hasLength(1));
    });
  });
}
