// `findMaps(columns:)` and `pluck` with a value over Android's CursorWindow: the projection is read again by key, the
// big values in chunks, as `find` does. The window is simulated (`FluentProviderInternals.cursorWindowBytes`).
@Timeout(Duration(seconds: 30))
library;

import 'dart:typed_data';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/query_counter.dart';
import '../../helpers/schema_models.dart';

Uint8List _pattern(int n) => Uint8List.fromList([for (int i = 0; i < n; i++) (i * 7 + 3) % 251]);

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late QueryCounter counter;
  late DynamicProvider docs;
  late int before;
  final String big = 'b' * 150000;

  Future<void> open({FluentConfig config = const FluentConfig()}) async {
    db = FluentTestDb(name: 'big_projection_${DateTime.now().microsecondsSinceEpoch}');
    docs = DynamicProvider('docs', () => [FluentDbColumn.text('title'), FluentDbColumn.text('body'), FluentDbColumn.blob('data'), FluentDbColumn.text('at')]);
    await db.open([docs], fluentConfig: config);
    await docs.saveAll([
      docs.row({'id': 1, 'title': 'c', 'body': 'a'}),
      docs.row({'id': 2, 'title': 'b', 'body': big, 'at': DateTime.utc(2026, 1, 2)}),
      docs.row({'id': 3, 'title': 'a', 'data': _pattern(200000), 'at': DateTime(2026, 1, 2)}),
      docs.row({'id': 4, 'title': 'd', 'body': big}),
    ]);
    before = FluentProviderInternals.chunkedRows;
    counter.reset();
  }

  setUp(() async {
    counter = await QueryCounter.install();
    FluentProviderInternals.cursorWindowBytes = 60 * 1024;
    FluentProviderInternals.chunkBytes = 8 * 1024;
  });

  tearDown(() async {
    FluentProviderInternals.cursorWindowBytes = null;
    FluentProviderInternals.chunkBytes = 512 * 1024;
    await db.close();
    counter.uninstall();
  });

  test('order, limit, offset and filter are those of the call; the maps have the asked columns in their order', () async {
    await open();
    final List<Map<String, dynamic>> rows = await docs.findMaps(columns: ['title', 'body'], orderBy: 'title');
    expect([for (final Map<String, dynamic> r in rows) r['title']], ['a', 'b', 'c', 'd']);
    expect(rows[1], {'title': 'b', 'body': big});
    expect(rows[1].keys, ['title', 'body'], reason: 'no key column the call did not ask for');
    expect(rows[0]['body'], isNull);
    final List<Map<String, dynamic>> page = await docs.findMaps(columns: ['id', 'data', 'body'], where: FluentFilter.gt('id', 1), orderBy: 'id DESC', limit: 2, offset: 1);
    expect([for (final Map<String, dynamic> r in page) r['id']], [3, 2]);
    expect(page[0]['data'], _pattern(200000));
    expect(page[1]['body'], big);
  });

  test('types: a DateTime keeps its UTC flag, columns not asked for are not read', () async {
    await open();
    final List<Map<String, dynamic>> rows = await docs.findMaps(columns: ['body', 'at'], where: FluentFilter.eq('id', 2));
    expect(rows.single['at'], DateTime.utc(2026, 1, 2));
    expect((rows.single['at'] as DateTime).isUtc, isTrue);
    expect(counter.statements.where((String s) => s.contains('"data"')), isEmpty);
  });

  test('distinct gives each value once, with its DateTime flag', () async {
    await open();
    final List<Map<String, dynamic>> rows = await docs.findMaps(columns: ['body'], distinct: true, orderBy: 'body');
    expect([for (final Map<String, dynamic> r in rows) r['body']], [null, 'a', big]);
    final List<Map<String, dynamic>> dated = await docs.findMaps(columns: ['body', 'at'], distinct: true, where: FluentFilter.eq('id', 2));
    expect(dated, [{'body': big, 'at': DateTime.utc(2026, 1, 2)}]);
  });

  test('pluck', () async {
    await open();
    expect(await docs.pluck<String?>('body', orderBy: 'id'), ['a', big, null, big]);
    expect(await docs.pluck<String>('body', distinct: true, where: FluentFilter.gt('body', 'b'), orderBy: 'body'), [big]);
    expect(await docs.pluck<String>('body', where: FluentFilter.eq('id', 99)), isEmpty);
  });

  test('a composite key', () async {
    await open();
    final DynamicProvider p = DynamicProvider.spec(
      'pairs',
      TableSpec(
        columns: () => [FluentDbColumn.text('a').copyWith(isPrimaryKey: true), FluentDbColumn.integer('b').copyWith(isPrimaryKey: true), FluentDbColumn.text('body')],
        keys: () => [FluentDbColumn.text('a').copyWith(isPrimaryKey: true), FluentDbColumn.integer('b').copyWith(isPrimaryKey: true)],
      ),
    );
    await db.open([p]);
    await p.saveAll([p.row({'a': 'x', 'b': 1, 'body': 'p' * 100000}), p.row({'a': 'x', 'b': 2, 'body': 'q' * 100000})]);
    expect(await p.findMaps(columns: ['body', 'b'], orderBy: 'b'), [{'body': 'p' * 100000, 'b': 1}, {'body': 'q' * 100000, 'b': 2}]);
  });

  test('inside a transaction, with the rows it wrote', () async {
    await open();
    await FluentDb.transaction(() async {
      await docs.save(docs.row({'id': 5, 'body': 'z' * 90000}));
      expect(await docs.pluck<String>('body', where: FluentFilter.eq('id', 5)), ['z' * 90000]);
    });
  });

  test('the cost: one statement when the projection fits, also with bigValueBytes set', () async {
    await open(config: const FluentConfig(bigValueBytes: 1000));
    expect(await docs.findMaps(columns: ['id', 'title']), hasLength(4));
    expect(counter.statements, hasLength(1));
    expect(FluentProviderInternals.chunkedRows, before);
    expect(await docs.pluck<String?>('body', where: FluentFilter.eq('id', 2)), [big]);
    expect(FluentProviderInternals.chunkedRows, before + 1);
  });
}
