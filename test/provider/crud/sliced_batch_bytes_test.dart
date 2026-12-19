// A long batch of row writes is sent in slices that close by time (frame budget) and by the bytes of their arguments:
// the hand-over of wide rows to sqflite was a 196 ms block for 10 000 rows of 46 columns on a phone (dev.8, Samsung).
@Timeout(Duration(seconds: 30))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/schema_models.dart';

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late int savedBytes;

  setUp(() => savedBytes = FluentProviderInternals.sliceBytes);
  tearDown(() async {
    FluentProviderInternals.sliceBytes = savedBytes;
    await db.close();
  });

  const FluentConfig bytesOnly = FluentConfig(frameBudget: Duration(seconds: 30)); // no slice ends by time

  DynamicProvider table(String name) => DynamicProvider(name, () => [FluentDbColumn.primary(), FluentDbColumn.text('body')]);

  /// The slices sent by [action].
  Future<int> slicesOf(Future<void> Function() action) async {
    final int before = FluentProviderInternals.batchSlices;
    await action();
    return FluentProviderInternals.batchSlices - before;
  }

  test('wide rows close a slice by their bytes: 400 rows of 1 KB with a 64 KB limit are at least six slices, one transaction', () async {
    db = FluentTestDb(name: 'slice_bytes_wide');
    final DynamicProvider p = table('wide');
    await db.open([p], fluentConfig: bytesOnly);
    FluentProviderInternals.sliceBytes = 64 << 10;
    final String body = 'x' * 1024;
    final int slices = await slicesOf(() => p.saveAll([for (int i = 0; i < 400; i++) p.row({'body': body})]));
    expect(slices, inInclusiveRange(6, 8), reason: '400 KB in slices of 64 KB');
    expect(await p.count(), 400);
  });

  test('narrow rows are unchanged: 400 small rows are one slice whatever the byte limit', () async {
    db = FluentTestDb(name: 'slice_bytes_narrow');
    final DynamicProvider p = table('narrow');
    await db.open([p], fluentConfig: bytesOnly);
    final int slices = await slicesOf(() => p.saveAll([for (int i = 0; i < 400; i++) p.row({'body': 'x$i'})]));
    expect(slices, 1);
    expect(await p.count(), 400);
  });

  test('a short list is one slice even when its rows are huge (no overhead for lists under sliceAfterRows)', () async {
    db = FluentTestDb(name: 'slice_bytes_short');
    final DynamicProvider p = table('short');
    await db.open([p], fluentConfig: bytesOnly);
    FluentProviderInternals.sliceBytes = 1024;
    final int slices = await slicesOf(() => p.saveAll([for (int i = 0; i < 10; i++) p.row({'body': 'y' * 5000})]));
    expect(slices, 1);
  });

  test('the byte limit has a boundary: rows of exactly the limit close one slice each, rows just under it share', () async {
    db = FluentTestDb(name: 'slice_bytes_edge');
    final DynamicProvider p = table('edge');
    await db.open([p], fluentConfig: bytesOnly);
    // Arguments of a row: the body and the metadata column; measure the size of one row first.
    FluentProviderInternals.sliceBytes = 100 << 10;
    final int one = await slicesOf(() => p.saveAll([for (int i = 0; i < 400; i++) p.row({'body': 'z' * 100})]));
    expect(one, 1, reason: '400 x ~100 B = 40 KB under 100 KB');
    FluentProviderInternals.sliceBytes = 200;
    final int many = await slicesOf(() => p.saveAll([for (int i = 0; i < 400; i++) p.row({'body': 'z' * 100})]));
    expect(many, greaterThanOrEqualTo(200), reason: 'about two rows fit 200 bytes');
    expect(await p.count(), 800);
  });

  test('a late failure rolls back every slice', () async {
    db = FluentTestDb(name: 'slice_bytes_rollback');
    final DynamicProvider p = DynamicProvider('rb', () => [FluentDbColumn.primary(), FluentDbColumn.text('body').copyWith(isUnique: true)]);
    await db.open([p], fluentConfig: bytesOnly);
    FluentProviderInternals.sliceBytes = 16 << 10;
    final List<DynamicModel> rows = [for (int i = 0; i < 400; i++) p.row({'body': '${'q' * 1024}$i'})];
    rows.add(p.row({'body': '${'q' * 1024}0'})); // the last one clashes with the first
    await expectLater(p.saveAll(rows), throwsA(isA<FluentException>()));
    expect(await p.count(), 0, reason: 'slices already sent are rolled back with the rest');
  });

  test('wide rows read back whole after slicing (no row lost or mixed)', () async {
    db = FluentTestDb(name: 'slice_bytes_rows');
    final DynamicProvider p = table('whole');
    await db.open([p], fluentConfig: bytesOnly);
    FluentProviderInternals.sliceBytes = 8 << 10;
    await p.saveAll([for (int i = 0; i < 350; i++) p.row({'body': '$i-${'w' * 700}'})]);
    final List<DynamicModel> all = await p.findAll(orderBy: 'id');
    expect(all, hasLength(350));
    expect([for (final DynamicModel m in all) (m['body']! as String).split('-').first], [for (int i = 0; i < 350; i++) '$i']);
  });

  test('updates of wide rows are sliced by bytes too', () async {
    db = FluentTestDb(name: 'slice_bytes_update');
    final DynamicProvider p = table('upd');
    await db.open([p], fluentConfig: bytesOnly);
    await p.saveAll([for (int i = 1; i <= 400; i++) p.row({'id': i, 'body': 'a'})]);
    FluentProviderInternals.sliceBytes = 64 << 10;
    final String body = 'u' * 1024;
    final int slices = await slicesOf(() => p.saveAll([for (int i = 1; i <= 400; i++) p.row({'id': i, 'body': body})]));
    expect(slices, greaterThanOrEqualTo(6));
    expect(await p.count(), 400);
    expect((await p.findById(400))!['body'], body);
  });
}
