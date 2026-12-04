// Mutation-driven tests of how save matches rows by conflictOn values: a value is the same row when SQLite's column
// affinity stores it the same (text '5' / int 5 / real 5.0), and a different row when it stores something else.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/schema_models.dart';

void main() {
  setUpFluentTests();

  late FluentTestDb db;

  setUp(() => db = FluentTestDb(name: 'mv_${DateTime.now().microsecondsSinceEpoch}'));

  tearDown(() => db.close());

  /// A table with a key and one UNIQUE column `k` declared by [column]: [first] is saved, every value of [same] must
  /// update that row (by conflictOn), every value of [other] must insert a row of its own.
  Future<void> check(FluentDbColumn Function() column, Object? first, List<Object?> same, List<Object?> other) async {
    final DynamicProvider p = DynamicProvider('t', () => [FluentDbColumn.primary(), column()]);
    await db.open([p]);
    Future<FluentRowOutcome> save(Object? v) async => (await p.save(p.row({'id': null, 'k': v}), conflictOn: ['k'])).outcomes.single;
    expect(await save(first), FluentRowOutcome.inserted);
    for (final Object? v in same) {
      expect(await save(v), FluentRowOutcome.updated, reason: '$v (${v.runtimeType}) is the row of $first');
    }
    expect(await p.count(), 1, reason: 'one row for ${[first, ...same]}');
    int rows = 1;
    for (final Object? v in other) {
      expect(await save(v), FluentRowOutcome.inserted, reason: '$v (${v.runtimeType}) is not the row of $first');
      expect(await p.count(), ++rows, reason: '$v');
    }
    // every row is still found by its own value
    for (final Object? v in other) {
      expect(await save(v), FluentRowOutcome.updated, reason: 'again $v');
    }
    expect(await p.count(), rows);
    // insertOnly sees the same rows: equal values are skipped, others are not
    for (final Object? v in same) {
      expect((await p.save(p.row({'id': null, 'k': v}), conflictOn: ['k'], strategy: FluentSaveStrategy.insertOnly)).outcomes.single, FluentRowOutcome.skipped, reason: 'insertOnly $v');
    }
    expect(await p.count(), rows);
    // repeated values of one call are one row, different values never lose a row
    await p.clearTable();
    final FluentSaveResult many = await p.saveAll([for (final Object? v in [first, ...other]) p.row({'id': null, 'k': v})], conflictOn: ['k']);
    expect(many.inserted, 1 + other.length);
    expect(await p.count(), 1 + other.length, reason: 'rows with different values in one call');
    await p.clearTable();
    final FluentSaveResult dup = await p.saveAll([for (final Object? v in [first, ...same]) p.row({'id': null, 'k': v})], conflictOn: ['k']);
    expect(dup.outcomes.length, 1 + same.length);
    expect(await p.count(), 1, reason: 'equal values of one call are one row');
    final FluentSaveResult dupFirst = await p.saveAll([for (final Object? v in [first, ...same]) p.row({'id': null, 'k': v})], conflictOn: ['k'], strategy: FluentSaveStrategy.insertOnly);
    expect(dupFirst.skipped, 1 + same.length);
  }

  FluentDbColumn custom(String sql) => FluentDbColumn(name: 'k', type: FluentDbDataType.custom, customSql: sql);

  group('declared types', () {
    test('INTEGER: numeric text and whole doubles are the same number', () async {
      await check(() => FluentDbColumn.integer('k', isUnique: true), 5, ['5', ' 5 ', 5.0, '5.0', '+5', '05'], [6, 5.5]);
    });

    test('INTEGER: a fraction is its own value and found again as text', () async {
      await check(() => FluentDbColumn.integer('k', isUnique: true), 5, [5], [5.5, 5.25]);
      final DynamicProvider p = DynamicProvider('t', () => [FluentDbColumn.primary(), FluentDbColumn.integer('k', isUnique: true)]);
      await db.open([p]);
      await p.save(p.row({'id': null, 'k': 7.5}), conflictOn: ['k']);
      expect((await p.save(p.row({'id': null, 'k': '7.5'}), conflictOn: ['k'])).updated, 1);
      expect(await p.count(), 1);
    });

    test('REAL: whole numbers, numeric text and doubles are one value', () async {
      await check(() => FluentDbColumn(name: 'k', type: FluentDbDataType.real, isUnique: true), 3.0, [3, '3', '3.0', 3.0, ' 3 '], [3.5]);
    });

    test('BLOB: no affinity, so 5 and "5" are different values', () async {
      await check(() => FluentDbColumn(name: 'k', type: FluentDbDataType.blob, isUnique: true), 5, [5], ['5', '05']);
    });

    test('custom TEXT / INTEGER / REAL / NUMERIC / BOOLEAN follow SQLite affinity of their declared type', () async {
      await check(() => custom('TEXT UNIQUE'), '5', ['5', 5], ['05']);
      await check(() => custom('INTEGER UNIQUE'), 5, ['5', 5.0], [5.5, '6']);
      await check(() => custom('REAL UNIQUE'), 3.0, [3, '3', '3.0'], [3.5]);
      await check(() => custom('NUMERIC UNIQUE'), 5, ['5', 5.0, '5.0'], [5.5]);
      await check(() => custom('BOOLEAN UNIQUE'), 1, ['1', true], [2, 0]);
    });

    test('custom BLOB has no affinity: text stays text', () async {
      await check(() => custom('BLOB UNIQUE'), 5, [5], ['5']);
    });

    test('custom with a lowercase or padded declaration is read the same way', () async {
      await check(() => custom('  integer unique'), 5, ['5'], [6]);
      await check(() => custom('text unique'), '5', [5], ['05']);
    });
  });
}
