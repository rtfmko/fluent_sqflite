// Value notes: what a stored form cannot hold (the sign of -0.0, the second pass of a repeated local
// hour) is kept in the row's _fs_metadata and restored on every read. NUL: nul_text_test.dart.
// The repeated hour needs a time zone with clock changes: TZ=Europe/Berlin (CI runs this file that way once more).
@Timeout(Duration(seconds: 20))
library;

import 'dart:convert';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/query_counter.dart';
import '../../helpers/schema_models.dart';

/// Turns a text into the double it names, so a converter can produce -0.0.
class _Signed extends FluentConverter<String, double> {
  const _Signed();

  @override
  FluentDbDataType get sqlType => FluentDbDataType.real;

  @override
  double toSql(String value) => double.parse(value);

  @override
  String fromSql(double value) => value.isNegative ? 'neg ${value.abs()}' : '$value';
}

class _Row extends FluentStorable {
  _Row(this.config, [this.values = const {}]);

  final FluentTableConfig config;
  final Map<String, dynamic> values;

  @override
  FluentTableConfig get tableConfig => config;

  @override
  List<FluentDbColumn> get tableSchema => [
    FluentDbColumn.integer('id'),
    FluentDbColumn.real('price'),
    FluentDbColumn.converted('signed', const _Signed()),
    FluentDbColumn.timestamp('at'),
    FluentDbColumn.text('other'),
  ];

  @override
  Map<String, dynamic> buildJson() => Map.of(values);

  Object? operator [](String column) => values[column];
}

class _Rows extends FluentProvider<_Row> {
  _Rows(this.table, this.config);

  final String table;
  final FluentTableConfig config;

  @override
  String get tableName => table;

  @override
  _Row get modelSample => _Row(config);

  @override
  _Row fromJson(Map<String, dynamic> json) => _Row(config, json);

  _Row row(Map<String, dynamic> values) => _Row(config, values);
}

Matcher get _negativeZero => isA<double>().having((d) => d, 'value', 0.0).having((d) => d.isNegative, 'isNegative', isTrue);

/// The second instant of a repeated local hour of 2026 in this time zone, or `null` (no clock changes).
DateTime? _secondPass() {
  for (DateTime utc = DateTime.utc(2026); utc.year == 2026; utc = utc.add(const Duration(minutes: 30))) {
    final DateTime local = utc.toLocal();
    final DateTime parsed = DateTime.parse(local.toIso8601String());
    if (parsed != local) return local.add(const Duration(minutes: 7, microseconds: 5));
  }
  return null;
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late _Rows rows;

  Future<void> open(String name, [FluentTableConfig config = const FluentTableConfig()]) async {
    db = FluentTestDb(name: name);
    rows = _Rows('${name}_rows', config);
    await db.open([rows]);
  }

  tearDown(() => db.close());

  Future<Object?> meta(int id) async => (await rows.db.rawQuery('SELECT _fs_metadata AS m FROM "${rows.tableName}" WHERE id = ?', [id])).single['m'];

  group('-0.0', () {
    test('every read gives the sign back', () async {
      await open('neg_reads');
      await rows.save(rows.row({'id': 1, 'price': -0.0}));
      expect((await rows.findById(1))!['price'], _negativeZero);
      expect((await rows.find()).single['price'], _negativeZero);
      expect((await rows.findMaps()).single['price'], _negativeZero);
      expect((await rows.findMaps(columns: ['price'])).single['price'], _negativeZero);
      expect((await rows.pluck<double>('price')).single, _negativeZero);
      expect((await rows.pluck<double>('price', distinct: true)).single, _negativeZero);
      expect(await rows.min<double>('price'), _negativeZero);
      expect(await rows.max<double>('price'), _negativeZero);
      expect((await rows.watch().first).single['price'], _negativeZero);
      expect(await rows.find(where: FluentFilter.eq('price', 0.0)), hasLength(1), reason: 'SQL sees zero');
    });

    test('only rows that lose something carry a note', () async {
      await open('neg_only');
      await rows.saveAll([
        for (final (int id, double? v) in [(1, 0.0), (2, -1.5), (3, null), (4, -0.0)]) rows.row({'id': id, 'price': v}),
      ]);
      expect([await meta(1), await meta(2), await meta(3)], [null, null, null]);
      expect(await meta(4), '{"price":"negzero"}', reason: 'under the key of a type tag: dev.8.2 clears it when it updates the column');
      expect(((await rows.findById(1))!['price']! as double).isNegative, isFalse);
    });

    test('saves and partial updates set and clear the note with the value', () async {
      await open('neg_update');
      await rows.save(rows.row({'id': 1, 'price': -0.0, 'signed': '-0.0'}));
      await rows.save(rows.row({'id': 1, 'price': 5.0, 'signed': '5.0'}));
      expect(await meta(1), isNull);

      await rows.updateById(1, {'price': -0.0});
      expect((await rows.findById(1))!['price'], _negativeZero);
      await rows.updateById(1, {'other': 'x'});
      expect((await rows.findById(1))!['price'], _negativeZero, reason: 'another column keeps the note');
      await rows.updateById(1, {'price': 2.0});
      expect(await meta(1), isNull);

      await rows.updateWhere(FluentFilter.eq('id', 1), {'price': -0.0});
      expect((await rows.findById(1))!['price'], _negativeZero);
      await rows.updateById(1, {'price': FluentUpdate.increment(3)});
      expect((await rows.findById(1))!['price'], 3.0);
      expect(await meta(1), isNull);
    });

    test('a patch keeps the note of an untouched field and replaces the note of a patched one', () async {
      await open('neg_patch');
      await rows.save(rows.row({'id': 1, 'price': -0.0, 'signed': '-0.0'}));
      await rows.save(rows.row({'id': 1, 'signed': '1.0'}), strategy: FluentSaveStrategy.patch);
      expect((await rows.findById(1))!['price'], _negativeZero);
      expect((await rows.findById(1))!['signed'], '1.0');
      await rows.save(rows.row({'id': 1, 'price': 4.0}), strategy: FluentSaveStrategy.patch);
      expect(await meta(1), isNull);
    });

    test('a converter reads the restored value, on every read path', () async {
      await open('neg_converter');
      await rows.save(rows.row({'id': 1, 'signed': '-0.0'}));
      expect((await rows.findById(1))!['signed'], 'neg 0.0');
      expect((await rows.pluck<String>('signed')).single, 'neg 0.0');
      expect((await rows.findMaps(columns: ['signed'])).single['signed'], 'neg 0.0');
      await rows.updateById(1, {'signed': '0.0'});
      expect(await meta(1), isNull);
      await rows.updateById(1, {'signed': '-0.0'});
      expect((await rows.findById(1))!['signed'], 'neg 0.0');
    });

    test('a later raw write wins over the note', () async {
      await open('neg_raw');
      await rows.save(rows.row({'id': 1, 'price': -0.0}));
      await rows.db.rawUpdate('UPDATE "${rows.tableName}" SET price = 7.5');
      expect((await rows.findById(1))!['price'], 7.5);
    });
  });

  test('the timestamp format cuts microseconds, reports it and writes no note', () async {
    await open('us_off');
    await rows.save(rows.row({'id': 1, 'at': DateTime.utc(2026, 3, 4, 5, 6, 7, 8, 9)}));
    expect((await rows.findById(1))!['at'], DateTime.utc(2026, 3, 4, 5, 6, 7, 8));
    expect(db.issues.where((i) => i.kind == FluentIssueKind.precisionLost), hasLength(1));
    expect(await meta(1), isNot(contains(jsonEncode(FluentTypeCodecs.noteKey('at')))));
  });

  group('the repeated local hour in ISO text', () {
    final DateTime? second = _secondPass();
    final String? skip = second == null ? 'this time zone has no clock changes (run with TZ=Europe/Berlin)' : null;
    const FluentTableConfig iso = FluentTableConfig(dateTimeFormat: FluentDateTimeFormat.iso8601);

    test('the second pass reads back as the second instant, without a warning', () async {
      await open('late_hour', iso);
      final DateTime first = DateTime.parse(second!.toIso8601String());
      expect(first, isNot(second));
      await rows.saveAll([rows.row({'id': 1, 'at': second}), rows.row({'id': 2, 'at': first})]);
      expect((await rows.findById(1))!['at'], second);
      expect((await rows.findById(2))!['at'], first);
      expect(await rows.pluck<DateTime>('at', orderBy: 'id'), [second, first]);
      expect((await rows.findMaps(orderBy: 'id')).first['at'], second);
      expect(await meta(1), contains('${jsonEncode(FluentTypeCodecs.noteKey('at'))}:"late:'));
      expect(await meta(2), isNot(contains(jsonEncode(FluentTypeCodecs.noteKey('at')))));
      expect(db.issues.where((i) => i.kind == FluentIssueKind.precisionLost), isEmpty);
      await rows.updateById(1, {'at': first});
      expect((await rows.findById(1))!['at'], first);
    }, skip: skip);

    test('a later raw write into the same hour makes the note stale', () async {
      await open('late_raw', iso);
      await rows.save(rows.row({'id': 1, 'at': second}));
      final DateTime other = DateTime.parse(second!.toIso8601String()).add(const Duration(minutes: 2));
      await rows.db.rawUpdate('UPDATE "${rows.tableName}" SET at = ?', [other.toIso8601String()]);
      expect((await rows.findById(1))!['at'], other, reason: 'the first pass: what the text says');
    }, skip: skip);
  });

  group('schema changes', () {
    List<FluentDbColumn> v1() => [
      FluentDbColumn.integer('id'),
      FluentDbColumn.real('a'),
      FluentDbColumn.real('b'),
      FluentDbColumn(name: 'at', type: FluentDbDataType.integer),
    ];
    final DateTime utc = DateTime.utc(2026, 1, 2);

    Future<List<Map<String, Object?>>> after(String name, List<FluentDbColumn> Function() v2) async {
      db = FluentTestDb(name: name, persistent: true);
      DynamicProvider p = DynamicProvider(name, v1);
      await db.open([p]);
      await p.saveAll([p.row({'id': 1, 'a': -0.0, 'b': 0.0, 'at': utc}), p.row({'id': 2, 'a': 1.5, 'b': -0.0, 'at': null}), p.row({'id': 3, 'a': 0.0, 'b': 0.0, 'at': null})]);
      p = DynamicProvider(name, v2);
      await db.restart([p]);
      return p.findMaps(orderBy: 'id');
    }

    test('a renamed column keeps its notes and type tags', () async {
      final List<Map<String, Object?>> rows = await after('note_rename', () => [
        FluentDbColumn.integer('id'),
        FluentDbColumn(name: 'x"a', oldName: 'a', type: FluentDbDataType.real),
        FluentDbColumn.real('b'),
        FluentDbColumn(name: 'when', oldName: 'at', type: FluentDbDataType.integer),
      ]);
      expect(rows[0]['x"a'], _negativeZero);
      expect(rows[0]['when'], utc);
      expect((rows[0]['b']! as double).isNegative, isFalse);
      expect(rows[1]['b'], _negativeZero);
      expect((rows[2]['x"a']! as double).isNegative, isFalse);
    });

    test('exchanged names exchange their notes', () async {
      final List<Map<String, Object?>> rows = await after('note_swap', () => [
        FluentDbColumn.integer('id'),
        FluentDbColumn(name: 'a', oldName: 'b', type: FluentDbDataType.real),
        FluentDbColumn(name: 'b', oldName: 'a', type: FluentDbDataType.real),
        FluentDbColumn(name: 'at', type: FluentDbDataType.integer),
      ]);
      expect(rows[0]['b'], _negativeZero);
      expect((rows[0]['a']! as double).isNegative, isFalse);
      expect(rows[1]['a'], _negativeZero);
      expect(rows[1]['b'], 1.5);
    });

    test('a rename in a rebuild (another column changes too) keeps the notes', () async {
      final List<Map<String, Object?>> rows = await after('note_rebuild', () => [
        FluentDbColumn.integer('id'),
        FluentDbColumn(name: 'c', oldName: 'a', type: FluentDbDataType.real),
        FluentDbColumn.text('b'),
        FluentDbColumn(name: 'at', type: FluentDbDataType.integer),
      ]);
      expect(rows[0]['c'], _negativeZero);
      expect(rows[0]['at'], utc);
    });

    test('an old name used again for a new column starts without the notes of the renamed one', () async {
      final List<Map<String, Object?>> rows = await after('note_reuse', () => [
        FluentDbColumn.integer('id'),
        FluentDbColumn(name: 'c', oldName: 'a', type: FluentDbDataType.real),
        FluentDbColumn(name: 'a', type: FluentDbDataType.real, defaultValue: 0.0),
        FluentDbColumn.real('b'),
        FluentDbColumn(name: 'at', type: FluentDbDataType.integer),
      ]);
      expect(rows[0]['c'], _negativeZero);
      expect((rows[0]['a']! as double).isNegative, isFalse);
    });
  });

  group('restoreColumns into another name', () {
    List<FluentDbColumn> v1() => [FluentDbColumn.integer('id'), FluentDbColumn.real('a'), FluentDbColumn(name: 'at', type: FluentDbDataType.integer)];
    final DateTime utc = DateTime.utc(2026, 1, 2);
    const List<FluentDbMigration> steps = [FluentDbMigration(id: 'back', restoreColumns: {'a': 'x"b', 'at': 'when'})];

    /// Saves three rows, archives `a` and `at`, runs [between] on the smaller table and restores them into [v3].
    Future<List<Map<String, Object?>>> restored(String name, {List<FluentDbColumn> Function()? v2, Future<void> Function(DynamicProvider p)? between, required List<FluentDbColumn> Function() v3}) async {
      db = FluentTestDb(name: name, persistent: true);
      DynamicProvider p = DynamicProvider(name, v1);
      await db.open([p]);
      await p.saveAll([p.row({'id': 1, 'a': -0.0, 'at': utc}), p.row({'id': 2, 'a': 0.0, 'at': utc.toLocal()}), p.row({'id': 3, 'a': null, 'at': null})]);
      p = DynamicProvider(name, v2 ?? () => [FluentDbColumn.integer('id'), FluentDbColumn.text('t')]);
      await db.restart([p]);
      await between?.call(p);
      p = DynamicProvider.spec(name, TableSpec(columns: v3, migrations: steps));
      await db.restart([p]);
      return p.findMaps(orderBy: 'id');
    }

    List<FluentDbColumn> target() => [FluentDbColumn.integer('id'), FluentDbColumn.text('t'), FluentDbColumn.real('x"b'), FluentDbColumn(name: 'when', type: FluentDbDataType.integer)];

    test('carries the notes and type tags of the archived values', () async {
      final List<Map<String, Object?>> rows = await restored('restore_notes', v3: target);
      expect(rows[0]['x"b'], _negativeZero);
      expect(rows[0]['when'], utc);
      expect((rows[1]['x"b']! as double).isNegative, isFalse);
      expect(rows[1]['when'], utc.toLocal());
      expect([rows[2]['x"b'], rows[2]['when']], [null, null]);
    });

    test('over a value the target already has: the note of the overwritten value is gone', () async {
      final List<Map<String, Object?>> rows = await restored(
        'restore_over',
        v2: target,
        // A field update keeps the notes of the archived columns.
        between: (p) => p.updateWhere(FluentFilter.gte('id', 0), {'x"b': -0.0, 'when': DateTime.utc(2030)}),
        v3: target,
      );
      expect(rows[0]['x"b'], _negativeZero);
      expect(rows[0]['when'], utc);
      expect((rows[1]['x"b']! as double).isNegative, isFalse, reason: 'the archived 0.0, not the -0.0 it replaced');
      expect(rows[1]['when'], utc.toLocal());
      expect((rows[1]['when']! as DateTime).isUtc, isFalse);
      expect(rows[2]['x"b'], _negativeZero, reason: 'nothing was archived in this row');
      expect(rows[2]['when'], DateTime.utc(2030));
    });

    test('while the model has the old name again: its own values keep their notes', () async {
      List<FluentDbColumn> both() => [...target(), FluentDbColumn.real('a')];
      final List<Map<String, Object?>> rows = await restored(
        'restore_live',
        between: (_) async {
          final DynamicProvider p = DynamicProvider('restore_live', both);
          await db.restart([p]);
          await p.updateById(2, {'a': -0.0});
        },
        v3: both,
      );
      expect(rows[0]['x"b'], _negativeZero);
      expect(rows[0]['a'], isNull);
      expect((rows[1]['x"b']! as double).isNegative, isFalse);
      expect(rows[1]['a'], _negativeZero);
    });

    test('of a column whose name a renamed one took', () async {
      db = FluentTestDb(name: 'restore_displaced', persistent: true);
      DynamicProvider p = DynamicProvider('restore_displaced', () => [FluentDbColumn.integer('id'), FluentDbColumn.real('a'), FluentDbColumn.real('b')]);
      await db.open([p]);
      await p.saveAll([p.row({'id': 1, 'a': -0.0, 'b': 0.0}), p.row({'id': 2, 'a': 0.0, 'b': -0.0})]);
      List<FluentDbColumn> renamed() => [FluentDbColumn.integer('id'), FluentDbColumn(name: 'a', oldName: 'b', type: FluentDbDataType.real)];
      p = DynamicProvider('restore_displaced', renamed);
      await db.restart([p]);
      p = DynamicProvider.spec('restore_displaced', TableSpec(columns: () => [...renamed(), FluentDbColumn.real('c')], migrations: const [FluentDbMigration(id: 'back', restoreColumns: {'a': 'c'})]));
      await db.restart([p]);
      final List<Map<String, Object?>> rows = await p.findMaps(orderBy: 'id');
      expect([for (final Map<String, Object?> r in rows) (r['a']! as double).isNegative], [false, true]);
      expect([for (final Map<String, Object?> r in rows) (r['c']! as double).isNegative], [true, false]);
    });
  });

  test('a column named like an older note key keeps its own type tag', () async {
    db = FluentTestDb(name: 'note_names');
    final DynamicProvider p = DynamicProvider('note_names', () => [FluentDbColumn.integer('id'), FluentDbColumn.real('x'), FluentDbColumn.text('+x')]);
    await db.open([p]);
    await p.save(p.row({'id': 1, 'x': -0.0, '+x': [1, 2]}));
    final Map<String, Object?> row = (await p.findMaps()).single;
    expect(row['x'], _negativeZero);
    expect(row['+x'], [1, 2]);
    await p.updateById(1, {'x': 1.0});
    expect((await p.findMaps()).single['+x'], [1, 2]);
    expect(FluentTypeCodecs.noteKey('x'), startsWith('\u0000'), reason: 'SQLite allows a NUL in no column name');
  });

  group('database calls', () {
    late QueryCounter counter;
    setUp(() async => counter = await QueryCounter.install());
    tearDown(() => counter.uninstall());

    Future<int> calls(Future<Object?> Function() run) async {
      counter.reset();
      await run();
      return counter.reads + counter.writes;
    }

    test('a note adds no call to saves and reads', () async {
      await open('note_calls');
      final DateTime whole = DateTime(2026), fine = DateTime(2026, 1, 1, 0, 0, 0, 0, 7);
      List<_Row> list(double price, DateTime at) => [for (int i = 0; i < 100; i++) rows.row({'id': i, 'price': price, 'at': at, 'other': 'x'})];
      await rows.saveAll(list(1, whole));
      await rows.find();
      for (final (String name, Future<Object?> Function(double, DateTime) run) in <(String, Future<Object?> Function(double, DateTime))>[
        ('saveAll', (d, t) => rows.saveAll(list(d, t))),
        ('save', (d, t) => rows.save(list(d, t).first)),
        ('find', (d, t) => rows.find()),
        ('findById', (d, t) => rows.findById(1)),
        ('findMaps', (d, t) => rows.findMaps()),
        ('pluck', (d, t) => rows.pluck<double>('price')),
      ]) {
        await run(1, whole); // one-time costs
        final int plain = await calls(() => run(1, whole));
        expect(await calls(() => run(-0.0, fine)), plain, reason: name);
      }
    });

    test('a field update that sets or clears notes needs a fixed number of calls more, not one per row', () async {
      await open('note_update_calls');
      await rows.saveAll([for (int i = 0; i < 100; i++) rows.row({'id': i, 'price': 1.0, 'other': 'x'})]);
      final FluentFilter all = FluentFilter.gte('id', 0);
      await rows.updateWhere(all, {'price': 1.5});
      final int plain = await calls(() => rows.updateWhere(all, {'price': 2.0}));
      expect(await calls(() => rows.updateWhere(all, {'price': -0.0})) - plain, lessThanOrEqualTo(2));
      expect(await calls(() => rows.updateWhere(all, {'price': 3.0})) - plain, lessThanOrEqualTo(1), reason: 'the notes are cleared in one batch');
      expect(await calls(() => rows.updateWhere(all, {'price': 4.0})), plain);
    });
  });

  test('cut microseconds are reported once, and again after the issues are forgotten or unmuted', () async {
    await open('us_once');
    int lost() => FluentLog.seen.where((i) => i.kind == FluentIssueKind.precisionLost).length;
    final DateTime at = DateTime.utc(2026, 1, 1, 0, 0, 0, 0, 5);
    Future<void> save() => rows.saveAll([for (int i = 0; i < 3; i++) rows.row({'id': i, 'at': at})]);
    final Set<String> muted = FluentLog.mute;
    addTearDown(() => FluentLog.configure(mute: muted));
    FluentLog.configure(mute: {'precisionLost:*'});
    await save();
    expect(lost(), 0);
    FluentLog.configure(mute: const {});
    await save();
    expect(lost(), 1);
    FluentLog.forgetIssues();
    final List<FluentIssue> plan = [];
    await FluentLog.captureIssues(plan, () async => FluentSqlSanitizer.sanitize(value: at, config: const FluentTableConfig(), tableName: rows.tableName, key: 'at'));
    expect(plan, hasLength(1));
    await save();
    expect(lost(), 1, reason: 'a captured report is not the real one');
  });
}
