// dev.8 audit of the big-row fallback (`_FluentBigRows`):
// - H1: many medium values that are too big together, and a huge bigValueBytes, no longer fail the fallback again;
// - M1: a row that changes under the chunk reader is read again, never left out;
// - M2: the fallback costs a few statements per chunk of keys, not 4+ per row;
// - M3: a commit on the same connection between two chunks (PRAGMA data_version does not show it) is noticed.
@Timeout(Duration(seconds: 20))
library;

import 'dart:typed_data';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';
// ignore: implementation_imports, depend_on_referenced_packages
import 'package:sqflite_common/src/database.dart' show SqfliteDatabase;
// ignore: implementation_imports, depend_on_referenced_packages
import 'package:sqflite_common/src/mixin/import_mixin.dart' show SqfliteInvokeHandler;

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

/// The window of the tests (bytes) and the chunk; a row may read 2 chunks (16 KB) of values at once.
const int _window = 60 * 1024;
const int _chunk = 8 * 1024;
const int _small = 2 * _chunk;

Uint8List pattern(int n) => Uint8List.fromList([for (int i = 0; i < n; i++) (i * 7 + 3) % 251]);

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late Docs docs;

  Future<void> open({bool persistent = false, FluentConfig config = const FluentConfig()}) async {
    db = FluentTestDb(name: 'big_rows_audit_${DateTime.now().microsecondsSinceEpoch}', persistent: persistent);
    docs = Docs();
    await db.open([docs], fluentConfig: config);
  }

  setUp(() {
    FluentProviderInternals.cursorWindowBytes = _window;
    FluentProviderInternals.chunkBytes = _chunk;
  });

  tearDown(() async {
    FluentProviderInternals.cursorWindowBytes = null;
    FluentProviderInternals.chunkBytes = 512 * 1024;
    FluentDb.configure(const FluentConfig());
    await db.close();
  });

  group('H1: which values are big', () {
    late QueryCounter counter;

    setUp(() async {
      counter = await QueryCounter.install();
      await open();
      counter.reset();
    });

    tearDown(() => counter.uninstall());

    int substr() => counter.statements.where((s) => s.contains('SUBSTR(')).length;

    DynamicProvider wide(int columns) {
      final FluentDbColumn id = FluentDbColumn.integer('id').copyWith(isPrimaryKey: true);
      return DynamicProvider.spec('wide$columns', TableSpec(columns: () => [id, for (int i = 0; i < columns; i++) FluentDbColumn.text('c$i')], key: () => id));
    }

    test('many medium values, each under the chunk size, too big together: the row comes whole', () async {
      final DynamicProvider p = wide(10);
      await db.open([p]);
      await p.save(p.row({'id': 1, for (int i = 0; i < 10; i++) 'c$i': '$i' * 7000})); // 70 KB, no value over 8 KB
      final DynamicModel row = (await p.findAll()).single;
      for (int i = 0; i < 10; i++) {
        expect(row['c$i'], '$i' * 7000);
      }
      expect(substr(), greaterThan(0), reason: 'the biggest values were cut until the rest fits');
    });

    test('the same with bigValueBytes set (no failing first read) and with a huge bigValueBytes', () async {
      final DynamicProvider p = wide(10);
      await db.open([p]);
      await p.save(p.row({'id': 1, for (int i = 0; i < 10; i++) 'c$i': '$i' * 7000}));
      for (final int bigFrom in [_chunk, 1 << 30]) {
        FluentDb.configure(FluentConfig(bigValueBytes: bigFrom));
        expect((await p.findAll()).single['c9'], '9' * 7000, reason: 'bigValueBytes $bigFrom');
      }
      await p.save(p.row({'id': 2, 'c0': 'z' * 100000}));
      expect((await p.findById(2))!['c0'], 'z' * 100000, reason: 'a huge bigValueBytes cannot make a 100 KB value small');
    });

    test('edges of the threshold: exactly at bigValueBytes comes with the row, one byte more is cut', () async {
      FluentDb.configure(const FluentConfig(bigValueBytes: 4096));
      await docs.save(Doc(id: 1, data: pattern(4096)));
      counter.reset();
      expect((await docs.findById(1))!.data, pattern(4096));
      expect(substr(), 0);
      await docs.save(Doc(id: 1, data: pattern(4097)));
      counter.reset();
      expect((await docs.findById(1))!.data, pattern(4097));
      expect(substr(), 1, reason: 'a blob of 4097 bytes is one chunk of 8 KB');
    });

    test('edges of the row budget: values exactly at it come whole, one byte more cuts the biggest', () async {
      final DynamicProvider p = wide(2);
      await db.open([p]);
      FluentDb.configure(const FluentConfig(bigValueBytes: 1 << 30));
      await p.save(p.row({'id': 1, 'c0': '', 'c1': 'y' * 6000}));
      final List<String> names = [for (final Map<String, Object?> c in await p.db.rawQuery('PRAGMA table_info("wide2")')) c['name']! as String];
      final int rest = (await p.db.rawQuery('SELECT ${[for (final String n in names) 'IFNULL(LENGTH(CAST("$n" AS BLOB)), 0)'].join(' + ')} AS n FROM "wide2"')).first['n']! as int;
      await p.save(p.row({'id': 1, 'c0': 'x' * (_small - rest), 'c1': 'y' * 6000}));
      counter.reset();
      expect((await p.findById(1))!['c0'], 'x' * (_small - rest));
      expect(substr(), 0, reason: 'the row takes exactly the budget');
      await p.save(p.row({'id': 1, 'c0': 'x' * (_small - rest + 1), 'c1': 'y' * 6000}));
      counter.reset();
      expect((await p.findById(1))!['c0'], 'x' * (_small - rest + 1));
      expect(substr(), ((_small - rest + 1) / (_chunk ~/ 4)).ceil(), reason: 'only the biggest value (c0) is cut');
    });

    test('a table of one value column, and rows without any big value', () async {
      final DynamicProvider p = wide(1);
      await db.open([p]);
      await p.saveAll([p.row({'id': 1, 'c0': 'a' * 100000}), p.row({'id': 2, 'c0': 'b'}), p.row({'id': 3, 'c0': null})]);
      expect((await p.findAll(orderBy: 'id')).map((r) => (r['c0'] as String?)?.length), [100000, 1, null]);
      FluentDb.configure(const FluentConfig(bigValueBytes: _chunk));
      await p.deleteWhere(FluentFilter.eq('id', 1));
      counter.reset();
      expect((await p.findAll(orderBy: 'id')).map((r) => r['c0']), ['b', null]);
      expect(substr(), 0);
    });
  });

  group('M2: cost of the fallback', () {
    late QueryCounter counter;

    setUp(() async {
      counter = await QueryCounter.install();
      await open(config: const FluentConfig(bigValueBytes: _chunk));
    });

    tearDown(() => counter.uninstall());

    Future<int> statementsOfFindAll(int expectRows) async {
      await docs.findAll(); // one-time costs (name check) are paid by the first read
      counter.reset();
      expect(await docs.findAll(orderBy: 'id'), hasLength(expectRows));
      return counter.statements.length;
    }

    test('N rows with no / one / every row big: keys, marks and probe per chunk of keys, one query per set of big columns, the chunks', () async {
      await docs.saveAll([for (int i = 1; i <= 50; i++) Doc(id: i, title: 't$i')]);
      // keys 1 + mark 2 (data_version, total_changes) + probe 1 + rows 1 + mark 2
      expect(await statementsOfFindAll(50), 7);
      await docs.save(Doc(id: 7, data: pattern(20000)));
      expect(await statementsOfFindAll(50), 7 + 1 + 3, reason: 'its other columns in one query, 3 chunks of 8 KB');
      await docs.saveAll([for (int i = 1; i <= 50; i++) Doc(id: i, data: pattern(20000))]);
      expect(await statementsOfFindAll(50), 1 + 2 + 1 + 1 + 50 * 3 + 2, reason: 'one query for the 50 rows of the same big set; the chunks only grow with the big values');
      final List<Doc> rows = await docs.findAll(orderBy: 'id');
      expect(rows.every((d) => d.data.length == 20000), isTrue);
    });

    test('the chunk of keys: 900 rows in one, 901 in two', () async {
      await docs.saveAll([for (int i = 1; i <= 900; i++) Doc(id: i)]);
      expect(await statementsOfFindAll(900), 7);
      await docs.save(Doc(id: 901));
      expect(await statementsOfFindAll(901), 1 + 2 * 6);
    });

    test('rows that fit cost one statement without bigValueBytes (findAll, findById)', () async {
      FluentDb.configure(const FluentConfig());
      await docs.saveAll([Doc(id: 1, body: 'x'), Doc(id: 2, body: 'y')]);
      expect(await statementsOfFindAll(2), 1);
      await docs.findById(1);
      counter.reset();
      expect((await docs.findById(2))!.body, 'y');
      expect(counter.statements, hasLength(1));
    });

    test('an empty result costs the key read only', () async {
      expect(await statementsOfFindAll(0), 1);
    });
  });

  group('M1 / M3: rows changing under the reader', () {
    late FaultyDatabaseFactory faults;
    late DatabaseFactory inner;

    setUp(() async {
      FluentProviderInternals.cursorWindowBytes = null;
      inner = databaseFactory;
      faults = await FaultyDatabaseFactory.install();
      await open(persistent: true, config: const FluentConfig(bigValueBytes: _chunk, readConnections: 0));
    });

    tearDown(() async {
      faults.heal();
      faults.beforeEach = null;
      await db.close();
      faults.uninstall();
    });

    Future<void> otherConnection(String sql) async {
      // singleInstance: false, or sqflite hands back the main connection (whose lock the running read holds)
      final Database other = await databaseFactory.openDatabase('${await getDatabasesPath()}/${db.name}.db', options: OpenDatabaseOptions(singleInstance: false));
      await other.execute(sql);
      await other.close();
    }

    /// Runs [sql] once, before the [n]th chunk read, by the hook.
    void beforeChunk(int n, Future<void> Function() change) {
      int chunks = 0;
      faults.beforeEach = (SqlCall call) async {
        if (!(call.sql ?? '').contains('SUBSTR(')) return;
        if (++chunks == n) await change();
      };
    }

    test('M1: a big value that becomes NULL between two chunks: the row is read again, not left out', () async {
      await docs.save(Doc(id: 1, title: 'v1', data: pattern(100000)));
      beforeChunk(2, () => otherConnection('UPDATE "docs" SET "data" = NULL, "title" = \'v2\' WHERE "id" = 1'));
      final Doc? row = await docs.findById(1).timeout(const Duration(seconds: 10));
      expect(row, isNotNull, reason: 'the row is still there');
      expect(row!.title, 'v2');
      expect(row.data, isEmpty);
    });

    test('M1: a row deleted between two chunks is gone from the result; the others are whole', () async {
      await docs.saveAll([Doc(id: 1, data: pattern(100000)), Doc(id: 2, body: 'b' * 50000)]);
      beforeChunk(2, () => otherConnection('DELETE FROM "docs" WHERE "id" = 1'));
      final List<Doc> rows = await docs.findAll(orderBy: 'id').timeout(const Duration(seconds: 10));
      expect(rows.map((d) => d.id), [2]);
      expect(rows.single.body, 'b' * 50000);
    });

    test('M3: a commit on the same connection between two chunks is noticed: no torn value', () async {
      await docs.save(Doc(id: 1, title: 'v1', body: 'A' * 100000));
      final int? id = (FluentBusyWait.unwrap(docs.db) as SqfliteDatabase).id;
      beforeChunk(3, () async {
        // Straight to the native connection of the main database (its Dart lock is held by the running read).
        await (inner as SqfliteInvokeHandler).invokeMethod<Object?>('execute', {'id': id, 'sql': 'UPDATE "docs" SET "title" = \'v2\', "body" = \'${'B' * 100000}\' WHERE "id" = 1'});
      });
      final Doc row = (await docs.findById(1).timeout(const Duration(seconds: 10)))!;
      expect(row.title, 'v2');
      expect(row.body, 'B' * 100000, reason: 'one version of the value, never a mix of A and B');
    });

    test('M1: a row that keeps changing on the same connection fails typed', () async {
      await docs.save(Doc(id: 1, body: 'A' * 100000));
      final int? id = (FluentBusyWait.unwrap(docs.db) as SqfliteDatabase).id;
      int n = 0;
      faults.beforeEach = (SqlCall call) async {
        if (!(call.sql ?? '').contains('SUBSTR(')) return;
        await (inner as SqfliteInvokeHandler).invokeMethod<Object?>('execute', {'id': id, 'sql': 'UPDATE "docs" SET "body" = \'${'${n++ % 10}' * 100000}\' WHERE "id" = 1'});
      };
      await expectLater(docs.findById(1).timeout(const Duration(seconds: 10)), throwsA(isA<FluentQueryException>().having((e) => e.code, 'code', FluentErrorCode.rowTooBig)));
    });

    test('inside a transaction the chunks need no marks and the row is whole', () async {
      await docs.save(Doc(id: 1, body: 'q' * 100000));
      faults.calls.clear();
      final Doc? row = await FluentDb.transaction(() => docs.findById(1));
      expect(row!.body, 'q' * 100000);
      expect(faults.calls.where((c) => (c.sql ?? '').contains('data_version') || (c.sql ?? '').contains('total_changes')), isEmpty);
    });
  });
}
