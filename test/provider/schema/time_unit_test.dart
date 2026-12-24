// FluentDateTimeFormat.timestampMicros: exact times in the column itself, and what happens when the unit of a column
// that holds times changes: the start is refused before any change, until a step converts the times and says so
// (renames, rebuilds, archives, own converters, files without a snapshot, read-only files, referenced keys included).
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';

import '../../helpers/query_counter.dart';

const FluentTableConfig _ms = FluentTableConfig();
const FluentTableConfig _us = FluentTableConfig(dateTimeFormat: FluentDateTimeFormat.timestampMicros);
const FluentTableConfig _iso = FluentTableConfig(dateTimeFormat: FluentDateTimeFormat.iso8601);

/// Stores tenths as an int.
class _Tenths extends FluentConverter<double, int> {
  const _Tenths();

  @override
  FluentDbDataType get sqlType => FluentDbDataType.integer;

  @override
  int toSql(double value) => (value * 10).round();

  @override
  double fromSql(int value) => value / 10;
}

/// Stores a DateTime in microseconds, like apps did before the format existed.
class _MicrosConverter extends FluentConverter<DateTime, int> {
  const _MicrosConverter();

  @override
  FluentDbDataType get sqlType => FluentDbDataType.integer;

  @override
  int toSql(DateTime value) => value.microsecondsSinceEpoch;

  @override
  DateTime fromSql(int value) => DateTime.fromMicrosecondsSinceEpoch(value, isUtc: true);
}

class _Row extends FluentStorable {
  _Row(this.config, this.columns, this.steps, [this.values = const {}]);

  final FluentTableConfig config;
  final List<FluentDbColumn> Function() columns;
  final List<FluentDbMigration> steps;
  final Map<String, dynamic> values;

  @override
  FluentTableConfig get tableConfig => config;

  @override
  List<FluentDbColumn> get tableSchema => columns();

  @override
  List<FluentDbMigration> get migrations => steps;

  @override
  Map<String, dynamic> buildJson() => Map.of(values);

  Object? operator [](String column) => values[column];
}

class _Rows extends FluentProvider<_Row> {
  _Rows(this.config, this.columns, {this.steps = const []});

  final FluentTableConfig config;
  final List<FluentDbColumn> Function() columns;
  final List<FluentDbMigration> steps;

  @override
  String get tableName => 'events';

  @override
  _Row get modelSample => _Row(config, columns, steps);

  @override
  _Row fromJson(Map<String, dynamic> json) => _Row(config, columns, steps, json);

  _Row row(Map<String, dynamic> values) => _Row(config, columns, steps, values);
}

/// The step the hint of [e] shows, as an app would paste it.
FluentDbMigration stepOf(FluentSchemaException e) {
  final String hint = e.hint!;
  return FluentDbMigration(
    id: RegExp("id: '([^']+)'").firstMatch(hint)!.group(1),
    dateTimeFormat: FluentDateTimeFormat.values.byName(RegExp(r'dateTimeFormat: FluentDateTimeFormat\.(\w+), rawSql').firstMatch(hint)!.group(1)!),
    rawSql: [for (final RegExpMatch m in RegExp('r"""(.*?)"""').allMatches(hint)) m.group(1)!],
  );
}

/// A model with the library's own time columns (timestamps, soft delete).
class _Timed extends FluentStorable with FluentTimestamps, FluentSoftDeletable {
  _Timed(this.tableConfig, {this.id, this.at});

  final int? id;
  final DateTime? at;

  @override
  final FluentTableConfig tableConfig;

  @override
  List<FluentDbColumn> get tableSchema => [FluentDbColumn.primary(), FluentDbColumn.timestamp('at')];

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'at': at};
}

class _TimedRows extends FluentProvider<_Timed> {
  _TimedRows(this.config);

  final FluentTableConfig config;

  @override
  String get tableName => 'timed';

  @override
  _Timed get modelSample => _Timed(config);

  @override
  _Timed fromJson(Map<String, dynamic> json) => _Timed(config, id: json['id'] as int?, at: json['at'] as DateTime?);
}

/// A key, a declared time, times in columns without a kind (INTEGER and TEXT), a plain number.
List<FluentDbColumn> _columns() => [
  FluentDbColumn.integer('id'),
  FluentDbColumn.timestamp('at'),
  FluentDbColumn(name: 'loose', type: FluentDbDataType.integer),
  FluentDbColumn.text('words'),
  FluentDbColumn.integer('n'),
];

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  setUp(() => db = FluentTestDb(name: 'time_unit_${DateTime.now().microsecondsSinceEpoch}', persistent: true));
  tearDown(() => db.close());

  Future<_Rows> open(FluentTableConfig config, [List<FluentDbColumn> Function() columns = _columns]) async {
    final _Rows rows = _Rows(config, columns);
    await db.open([rows]);
    return rows;
  }

  Future<_Rows> restart(FluentTableConfig config, [List<FluentDbColumn> Function() columns = _columns, List<FluentDbMigration> steps = const []]) async {
    final _Rows rows = _Rows(config, columns, steps: steps);
    await db.restart([rows]);
    return rows;
  }

  Future<List<Object?>> stored(_Rows rows, String column) async =>
      [for (final Map<String, Object?> r in await rows.db.rawQuery('SELECT "$column" AS v FROM events ORDER BY id')) r['v']];

  Future<List<Object?>> read(_Rows rows, String column) async => [for (final Map<String, Object?> r in await rows.findMaps(orderBy: 'id')) r[column]];

  /// Starts with [config], which must be refused with `migrationRefused`; the file stays for the next start.
  Future<FluentSchemaException> refused(FluentTableConfig config, [List<FluentDbColumn> Function() columns = _columns, List<FluentDbMigration> steps = const []]) async {
    try {
      await restart(config, columns, steps);
    } on FluentSchemaException catch (e) {
      expect(e.code, FluentErrorCode.migrationRefused);
      return e;
    }
    fail('The start was not refused.');
  }

  final DateTime utc = DateTime.utc(2026, 3, 4, 5, 6, 7, 8, 9);
  final DateTime utcMs = DateTime.utc(2026, 3, 4, 5, 6, 7, 8);
  final DateTime local = DateTime(2026, 3, 4, 5, 7, 7, 8, 999);
  final DateTime old = DateTime.utc(1950, 1, 2, 3, 4, 5, 6, 7);
  final DateTime oldMs = DateTime.utc(1950, 1, 2, 3, 4, 5, 6);

  group('the format', () {
    test('values, filters, order, distinct, min / max, groups and pages are exact', () async {
      final _Rows rows = await open(_us);
      // Five values within one millisecond, saved out of order.
      final List<DateTime> near = [for (final int us in [3, 1, 4, 0, 2]) DateTime.utc(2026, 1, 1, 0, 0, 0, 5, us)];
      await rows.saveAll([for (int i = 0; i < near.length; i++) rows.row({'id': i, 'at': near[i], 'loose': near[i], 'words': near[i], 'n': 1})]);
      expect(await stored(rows, 'at'), [for (final DateTime d in near) d.microsecondsSinceEpoch]);
      for (final String c in ['at', 'loose', 'words']) {
        expect(await read(rows, c), near, reason: c);
        expect([for (final _Row r in await rows.find(where: FluentFilter.eq(c, near[1]))) r['id']], [1], reason: c);
        expect(await rows.pluck<DateTime>(c, orderBy: c), [near[3], near[1], near[4], near[0], near[2]], reason: c);
        expect(await rows.pluck<DateTime>(c, distinct: true), hasLength(5), reason: c);
        expect(await rows.min<DateTime>(c), near[3], reason: c);
        expect(await rows.max<DateTime>(c), near[2], reason: c);
      }
      expect(await rows.count(where: FluentFilter.gt('at', near[4])), 2);
      expect(await rows.count(where: FluentFilter.between('at', near[1], near[0])), 3);
      final List<Map<String, dynamic>> groups = await rows.aggregate(values: {'n': const FluentAggregate.count()}, groupBy: ['at'], orderBy: 'at');
      expect([for (final Map<String, dynamic> g in groups) g['at']], [near[3], near[1], near[4], near[0], near[2]]);
      final List<Object?> paged = [];
      FluentCursor? after;
      do {
        final FluentPage<_Row> page = await rows.findPage(orderBy: 'at', limit: 2, after: after);
        paged.addAll([for (final _Row r in page.items) r['id']]);
        after = page.next;
      } while (after != null);
      expect(paged, [3, 1, 4, 0, 2]);
      expect(db.warnings, isEmpty);
    });

    test('UTC, local, null, pre-1970 and the limits of DateTime round trip; updates and now() too', () async {
      final _Rows rows = await open(_us);
      final List<DateTime?> values = [
        utc, local, old, null, DateTime.utc(1969, 12, 31, 23, 59, 59, 999, 999), DateTime.fromMicrosecondsSinceEpoch(0, isUtc: true),
        DateTime.fromMicrosecondsSinceEpoch(-8640000000000000000, isUtc: true), DateTime.fromMicrosecondsSinceEpoch(8640000000000000000, isUtc: true),
      ];
      await rows.saveAll([for (int i = 0; i < values.length; i++) rows.row({'id': i, 'at': values[i]})]);
      expect(await read(rows, 'at'), values);
      expect([for (final Object? d in await read(rows, 'at')) (d as DateTime?)?.isUtc], [for (final DateTime? d in values) d?.isUtc]);
      expect((await rows.db.rawQuery('SELECT _fs_metadata AS m FROM events WHERE id = 1')).single['m'], isNull, reason: 'a local time needs no metadata');
      await rows.updateById(3, {'at': utc});
      expect((await rows.findById(3))!['at'], utc);
      final DateTime now = DateTime.utc(2030, 1, 2, 3, 4, 5, 6, 7);
      db.clock.set(now);
      await rows.updateById(3, {'at': FluentUpdate.now});
      expect(((await rows.findById(3))!['at']! as DateTime).isAtSameMomentAs(now), isTrue);
      expect(db.warnings, isEmpty);
    });

    for (final FluentTableConfig config in [_us, _iso]) {
      test("the library's own time columns stay in milliseconds, also in an update (${config.dateTimeFormat.name})", () async {
        final _TimedRows rows = _TimedRows(config);
        await db.open([rows]);
        await rows.save(_Timed(config, id: 1, at: utc));
        final DateTime created = DateTime.utc(2020, 1, 1, 0, 0, 0, 7);
        await rows.updateById(1, {'created_at': created});
        final _Timed back = (await rows.findById(1))!;
        expect(back.at, utc);
        expect(back.createdAt!.isAtSameMomentAs(created), isTrue);
        expect(DateTime.now().difference(back.updatedAt!).abs(), lessThan(const Duration(minutes: 1)));
        expect((await rows.db.rawQuery('SELECT created_at AS v FROM timed')).single['v'], created.millisecondsSinceEpoch);
        expect(await rows.count(where: FluentFilter.eq('created_at', created)), 1);
        await rows.delete(back);
        final DateTime deleted = (await rows.trash.find()).single.deletedAt!;
        expect(DateTime.now().difference(deleted).abs(), lessThan(const Duration(minutes: 1)));
      });
    }

    test('costs no database call more than milliseconds', () async {
      final QueryCounter counter = await QueryCounter.install();
      addTearDown(counter.uninstall);
      Future<List<int>> run(FluentTableConfig config) async {
        final _Rows rows = await open(config);
        List<_Row> list(DateTime at) => [for (int i = 0; i < 50; i++) rows.row({'id': i, 'at': at})];
        await rows.saveAll(list(local));
        await rows.find();
        final List<int> calls = [];
        for (final Future<Object?> Function() call in <Future<Object?> Function()>[
          () => rows.saveAll(list(local)),
          () => rows.find(where: FluentFilter.gte('at', old)),
          () => rows.updateWhere(FluentFilter.gte('id', 0), {'at': DateTime(2027, 1, 1, 0, 0, 0, 0, 5)}),
        ]) {
          counter.reset();
          await call();
          calls.add(counter.reads + counter.writes);
        }
        await db.close();
        return calls;
      }

      final List<int> millis = await run(_ms);
      db = FluentTestDb(name: 'time_unit_calls', persistent: true);
      expect(await run(_us), millis);
    });
  });

  group('changing the format', () {
    Future<void> fill(_Rows rows) => rows.saveAll([
      rows.row({'id': 1, 'at': utc, 'loose': utc, 'words': utc, 'n': 1700000000000}),
      rows.row({'id': 2, 'at': local, 'loose': local, 'words': local, 'n': 5}),
      rows.row({'id': 3, 'at': old, 'loose': 42, 'words': '42', 'n': null}),
      rows.row({'id': 4, 'at': null, 'loose': null, 'words': '2026-01-02', 'n': 0}),
    ]);
    final DateTime localMs = DateTime(2026, 3, 4, 5, 7, 7, 8);

    test('is refused before anything is changed, at every start; the old format still opens', () async {
      _Rows rows = await open(_ms);
      await fill(rows);
      final List<Map<String, Object?>> before = await rows.db.rawQuery('SELECT * FROM events ORDER BY id');
      for (int start = 0; start < 2; start++) {
        final FluentSchemaException e = await refused(_us, () => [..._columns(), FluentDbColumn.text('more')]);
        expect(e.message, allOf(contains('"at", "loose", "words"'), contains('milliseconds'), contains('nothing was changed')));
        expect(e.hint, allOf(contains("id: 'events_times_us'"), contains('FluentDateTimeFormat.timestampMicros'), contains('without rawSql')));
      }
      rows = await restart(_ms);
      expect(await rows.db.rawQuery('SELECT * FROM events ORDER BY id'), before);
    });

    test('is refused also with resetOnSchemaError, which keeps the file', () async {
      final _Rows rows = await open(_ms);
      await fill(rows);
      await db.close(keepFile: true);
      await expectLater(
        FluentDb.init([FluentGroup(dbKey: db.key, providerList: [_Rows(_us, _columns)], resetOnSchemaError: true)]),
        throwsA(isA<FluentSchemaException>().having((e) => e.code, 'code', FluentErrorCode.migrationRefused)),
      );
      await FluentDb.close();
      expect(await (await restart(_ms)).count(), 4);
    });

    test('the step of the hint, milliseconds to microseconds: every time keeps its moment, other numbers stay; once', () async {
      _Rows rows = await open(_ms);
      await fill(rows);
      final FluentDbMigration step = stepOf(await refused(_us));
      for (int start = 0; start < 3; start++) {
        rows = await restart(_us, _columns, [step]);
        expect(await read(rows, 'at'), [utcMs, localMs, oldMs, null], reason: 'start $start');
        expect(await read(rows, 'loose'), [utcMs, localMs, 42, null], reason: 'start $start');
        expect(await read(rows, 'words'), [utcMs, localMs, '42', '2026-01-02'], reason: 'start $start');
        expect(await read(rows, 'n'), [1700000000000, 5, null, 0], reason: 'start $start');
        expect(await rows.count(where: FluentFilter.eq('at', utcMs)), 1);
      }
      expect(await stored(rows, 'at'), [utcMs.microsecondsSinceEpoch, localMs.microsecondsSinceEpoch, oldMs.microsecondsSinceEpoch, null]);
      // The applied step may go, and another change of the table later is no reason to convert again.
      rows = await restart(_us, () => [..._columns(), FluentDbColumn.text('more')]);
      expect(await read(rows, 'at'), [utcMs, localMs, oldMs, null]);
    });

    test('the step of the hint, microseconds to milliseconds, rounds down like Dart, also before 1970', () async {
      _Rows rows = await open(_us);
      await fill(rows);
      rows = await restart(_ms, _columns, [stepOf(await refused(_ms))]);
      expect(await stored(rows, 'at'), [utc.millisecondsSinceEpoch, local.millisecondsSinceEpoch, old.millisecondsSinceEpoch, null]);
      expect(await read(rows, 'loose'), [utcMs, localMs, 42, null]);
      expect(await read(rows, 'words'), [utcMs, localMs, '42', '2026-01-02']);
    });

    test('microseconds to ISO text and back keeps the microseconds of old rows; every step has its own id', () async {
      _Rows rows = await open(_us);
      await fill(rows);
      final FluentDbMigration toIso = stepOf(await refused(_iso));
      rows = await restart(_iso, _columns, [toIso]);
      expect(await read(rows, 'at'), [utc, local, old, null]);
      expect(await read(rows, 'loose'), [utc, local, 42, null]);
      expect(await read(rows, 'words'), [utc, local, '42', '2026-01-02']);
      await rows.save(rows.row({'id': 5, 'at': utc}));
      final FluentDbMigration toMicros = stepOf(await refused(_us, _columns, [toIso]));
      rows = await restart(_us, _columns, [toIso, toMicros]);
      expect(await read(rows, 'at'), [utc, local, old, null, utc], reason: 'the ISO text of the last row still reads');
      expect(await read(rows, 'words'), [utc, local, '42', '2026-01-02', null]);
      expect((await stored(rows, 'at')).take(3), [utc.microsecondsSinceEpoch, local.microsecondsSinceEpoch, old.microsecondsSinceEpoch]);
      final FluentDbMigration again = stepOf(await refused(_ms, _columns, [toIso, toMicros]));
      expect([toIso.id, toMicros.id, again.id], ['events_times_ms', 'events_times_us', 'events_times_ms_2']);
      rows = await restart(_ms, _columns, [toIso, toMicros, again]);
      expect((await read(rows, 'at')).take(3), [utcMs, localMs, oldMs]);
    });

    test('milliseconds and ISO text have the same unit: no step', () async {
      _Rows rows = await open(_ms);
      await rows.save(rows.row({'id': 1, 'at': utcMs}));
      rows = await restart(_iso);
      expect(await read(rows, 'at'), [utcMs]);
      rows = await restart(_ms);
      expect(await read(rows, 'at'), [utcMs]);
    });

    test('a device that skipped versions runs all steps; a new install and an empty table none', () async {
      const String toMicros = 'UPDATE events SET at = at * 1000', toMillis = 'UPDATE events SET at = at / 1000';
      const List<FluentDbMigration> steps = [
        FluentDbMigration(id: 'us', dateTimeFormat: FluentDateTimeFormat.timestampMicros, rawSql: [toMicros]),
        FluentDbMigration(id: 'ms', dateTimeFormat: FluentDateTimeFormat.timestamp, rawSql: [toMillis]),
        FluentDbMigration(id: 'us2', dateTimeFormat: FluentDateTimeFormat.timestampMicros, rawSql: [toMicros]),
      ];
      List<FluentDbColumn> idAt() => [FluentDbColumn.integer('id'), FluentDbColumn.timestamp('at')];
      _Rows rows = await open(_ms, idAt);
      await rows.save(rows.row({'id': 1, 'at': utcMs}));
      rows = await restart(_us, idAt, steps);
      expect(await read(rows, 'at'), [utcMs]);
      expect(await stored(rows, 'at'), [utcMs.microsecondsSinceEpoch]);
      // The last step does not end in the unit of the model.
      await db.close();
      db = FluentTestDb(name: 'time_unit_steps', persistent: true);
      rows = await open(_ms, idAt);
      await rows.save(rows.row({'id': 1, 'at': utcMs}));
      await refused(_us, idAt, steps.sublist(0, 2));
      await db.close();
      // New install, then rows, then a restart.
      db = FluentTestDb(name: 'time_unit_new', persistent: true);
      rows = _Rows(_us, idAt, steps: steps);
      await db.open([rows]);
      await rows.save(rows.row({'id': 1, 'at': utc}));
      expect(await read(await restart(_us, idAt, steps), 'at'), [utc]);
    });

    test('an empty table and one without times take the new format without a step', () async {
      _Rows rows = await open(_ms);
      rows = await restart(_us);
      await rows.save(rows.row({'id': 1, 'at': null, 'loose': 42, 'words': '42', 'n': 1}));
      rows = await restart(_ms);
      rows = await restart(_us);
      await rows.save(rows.row({'id': 2, 'at': utc, 'loose': utc}));
      rows = await restart(_us, () => [..._columns(), FluentDbColumn.text('more')]);
      expect(await read(rows, 'at'), [null, utc]);
      expect(await read(rows, 'loose'), [42, utc]);
    });

    test('a step that has nothing to convert does not run its SQL', () async {
      const FluentDbMigration step = FluentDbMigration(id: 'us', dateTimeFormat: FluentDateTimeFormat.timestampMicros, rawSql: ['UPDATE events SET at = at * 1000']);
      _Rows rows = await open(_us);
      await rows.save(rows.row({'id': 1, 'at': utc}));
      rows = await restart(_us, _columns, const [step]);
      expect(await read(rows, 'at'), [utc]);
    });

    test('a step with onMigrate converts too; a failed one leaves everything as it was and never resets the file', () async {
      _Rows rows = await open(_ms);
      await rows.save(rows.row({'id': 1, 'at': utcMs}));
      final FluentDbMigration bad = FluentDbMigration(id: 'us', dateTimeFormat: FluentDateTimeFormat.timestampMicros, onMigrate: (txn) async {
        await txn.rawUpdate('UPDATE events SET at = at * 1000');
        await txn.rawQuery('SELECT nope FROM nothing');
      });
      await db.close(keepFile: true);
      await expectLater(
        FluentDb.init([FluentGroup(dbKey: db.key, providerList: [_Rows(_us, _columns, steps: [bad])], resetOnSchemaError: true)]),
        throwsA(isA<FluentSchemaException>().having((e) => e.code, 'code', FluentErrorCode.migrationRefused)),
      );
      await FluentDb.close();
      rows = await restart(_us, _columns, [
        FluentDbMigration(id: 'us', dateTimeFormat: FluentDateTimeFormat.timestampMicros, onMigrate: (txn) => txn.rawUpdate('UPDATE events SET at = at * 1000')),
      ]);
      expect(await read(rows, 'at'), [utcMs]);
    });

    test('two times that become equal in a UNIQUE column fail the step and keep the file, also with resetOnSchemaError', () async {
      List<FluentDbColumn> unique() => [FluentDbColumn.integer('id'), FluentDbColumn.timestamp('at').copyWith(isUnique: true)];
      _Rows rows = await open(_us, unique);
      await rows.saveAll([rows.row({'id': 1, 'at': utc}), rows.row({'id': 2, 'at': utc.add(const Duration(microseconds: 1))})]);
      final FluentDbMigration step = stepOf(await refused(_ms, unique));
      await db.close(keepFile: true);
      await expectLater(
        FluentDb.init([FluentGroup(dbKey: db.key, providerList: [_Rows(_ms, unique, steps: [step])], resetOnSchemaError: true)]),
        throwsA(isA<FluentSchemaException>().having((e) => e.code, 'code', FluentErrorCode.migrationRefused)),
      );
      await FluentDb.close();
      rows = await restart(_us, unique);
      expect(await read(rows, 'at'), [utc, utc.add(const Duration(microseconds: 1))]);
    });

    test('a far future time is converted exactly', () async {
      _Rows rows = await open(_ms);
      final DateTime far = DateTime.utc(9999, 12, 31, 23, 59, 59, 999);
      await rows.save(rows.row({'id': 1, 'at': far}));
      rows = await restart(_us, _columns, [stepOf(await refused(_us))]);
      expect(await read(rows, 'at'), [far]);
    });

    test('together with a rename, a type change, a default and a backfill', () async {
      _Rows rows = await open(_ms);
      await fill(rows);
      final DateTime day = DateTime.utc(2025, 5, 5, 0, 0, 0, 0, 5);
      List<FluentDbColumn> next() => [
        FluentDbColumn.integer('id'),
        FluentDbColumn.timestamp('happened').copyWith(oldName: 'at'),
        FluentDbColumn(name: 'loose', type: FluentDbDataType.text),
        FluentDbColumn(name: 'free', oldName: 'words', type: FluentDbDataType.text),
        FluentDbColumn.integer('n'),
        FluentDbColumn.timestamp('filled', isNotNull: true).copyWith(backfill: day),
        FluentDbColumn.timestamp('preset', isNotNull: true).copyWith(defaultValue: day),
      ];
      final FluentSchemaException e = await refused(_us, next);
      expect(e.message, contains('"happened", "loose", "free"'));
      rows = await restart(_us, next, [stepOf(e)]);
      expect(await read(rows, 'happened'), [utcMs, localMs, oldMs, null]);
      expect(await read(rows, 'loose'), [utcMs, localMs, '42', null]);
      expect(await read(rows, 'free'), [utcMs, localMs, '42', '2026-01-02']);
      for (final String c in ['filled', 'preset']) {
        expect(await stored(rows, c), List.filled(4, day.microsecondsSinceEpoch), reason: c);
      }
    });

    for (final bool backfill in [true, false]) {
      test('a column that becomes NOT NULL in the same start never mixes units (${backfill ? 'backfill' : 'default'})', () async {
        _Rows rows = await open(_ms);
        await fill(rows);
        final DateTime day = DateTime.utc(2025, 5, 5, 0, 0, 0, 0, 5);
        List<FluentDbColumn> next() => [
          FluentDbColumn.integer('id'),
          backfill ? FluentDbColumn.timestamp('at', isNotNull: true).copyWith(backfill: day) : FluentDbColumn.timestamp('at', isNotNull: true).copyWith(defaultValue: day),
        ];
        final FluentDbMigration step = stepOf(await refused(_us, next));
        for (int start = 0; start < 3; start++) {
          rows = await restart(_us, next, [step]);
          final List<Object?> at = await read(rows, 'at');
          expect(at.take(3), [utcMs, localMs, oldMs], reason: 'start $start');
          expect((at.last! as DateTime).isAtSameMomentAs(day), isTrue, reason: 'start $start');
        }
        await expectLater(rows.db.rawInsert('INSERT INTO events (id, at) VALUES (9, NULL)'), throwsA(anything));
      });
    }

    test('the plan is refused like the start; with the step it shows it and changes nothing', () async {
      final _Rows rows = await open(_ms);
      await fill(rows);
      final List<Object?> before = await stored(rows, 'at');
      final FluentDbMigration step = stepOf(await refused(_us));
      Future<List<FluentMigrationPlan>> plan(List<FluentDbMigration> steps) => FluentDb.planMigrations([FluentGroup(dbKey: db.key, providerList: [_Rows(_us, _columns, steps: steps)])]);
      await db.close(keepFile: true);
      expect('${(await plan(const [])).single.failure}', contains('nothing was changed'));
      final List<FluentMigrationPlan> plans = await plan([step]);
      expect([for (final FluentMigrationPlan p in plans) for (final FluentSchemaChange c in p.changes) c.description], contains('step "events_times_us": the times are stored in microseconds now'));
      expect(await stored(await restart(_ms), 'at'), before);
    });

    test('a column that gets or loses a converter of the same unit keeps its numbers', () async {
      List<FluentDbColumn> converted() => [FluentDbColumn.integer('id'), FluentDbColumn.converted('at', const _MicrosConverter()), FluentDbColumn.converted('n', const _Tenths())];
      List<FluentDbColumn> plain() => [FluentDbColumn.integer('id'), FluentDbColumn.timestamp('at'), FluentDbColumn.integer('n')];
      _Rows rows = await open(_us, plain);
      await rows.save(rows.row({'id': 1, 'at': utc, 'n': 25000}));
      rows = await restart(_us, converted);
      expect(await read(rows, 'at'), [utc]);
      expect(await read(rows, 'n'), [2500.0], reason: 'a plain number that gets a converter is no time');
      // Back: the unit of the numbers a converter wrote is not known, so the app has to name it.
      final FluentSchemaException e = await refused(_us, plain);
      expect(e.message, contains('"at"'));
      rows = await restart(_us, plain, const [FluentDbMigration(id: 'own', dateTimeFormat: FluentDateTimeFormat.timestampMicros)]);
      expect(await read(rows, 'at'), [utc]);
      expect(await read(rows, 'n'), [25000]);
    });

    test('a converter that stored microseconds is replaced by the format with a step without SQL', () async {
      List<FluentDbColumn> converted() => [FluentDbColumn.integer('id'), FluentDbColumn.converted('at', const _MicrosConverter())];
      List<FluentDbColumn> plain() => [FluentDbColumn.integer('id'), FluentDbColumn.timestamp('at')];
      _Rows rows = await open(_ms, converted);
      await rows.save(rows.row({'id': 1, 'at': utc}));
      await refused(_us, plain);
      const List<FluentDbMigration> steps = [FluentDbMigration(id: 'own', dateTimeFormat: FluentDateTimeFormat.timestampMicros)];
      for (int start = 0; start < 2; start++) {
        rows = await restart(_us, plain, steps);
        // A converter keeps no UTC flag, so the time reads as a local one of the same moment.
        expect(((await read(rows, 'at')).single! as DateTime).isAtSameMomentAs(utc), isTrue);
      }
    });

    test('a declared column that loses its kind in the same start is still converted, local times too', () async {
      _Rows rows = await open(_us);
      await fill(rows);
      List<FluentDbColumn> next() => [FluentDbColumn.integer('id'), FluentDbColumn.integer('at')];
      rows = await restart(_ms, next, [stepOf(await refused(_ms, next))]);
      expect(await stored(rows, 'at'), [utc.millisecondsSinceEpoch, local.millisecondsSinceEpoch, old.millisecondsSinceEpoch, null]);
    });

    test('a file without a snapshot: microseconds are never guessed', () async {
      for (final (FluentTableConfig wrote, bool declares) in [(_us, true), (_ms, false)]) {
        _Rows rows = await open(wrote);
        await rows.save(rows.row({'id': 1, 'at': utcMs, 'loose': utcMs}));
        await rows.db.execute('DELETE FROM __fluent_schema');
        final FluentDbMigration step = stepOf(await refused(_us));
        rows = await restart(_us, _columns, [declares ? const FluentDbMigration(id: 'known', dateTimeFormat: FluentDateTimeFormat.timestampMicros) : step]);
        expect(await read(rows, 'at'), [utcMs]);
        expect(await read(rows, 'loose'), [utcMs]);
        await db.close();
        db = FluentTestDb(name: 'time_unit_adopted', persistent: true);
      }
    });

    test('costs no statement while the format stays', () async {
      final QueryCounter counter = await QueryCounter.install();
      addTearDown(counter.uninstall);
      Future<int> run(FluentTableConfig config) async {
        final _Rows rows = await open(config);
        await fill(rows);
        counter.reset();
        await restart(config, () => [..._columns(), FluentDbColumn.text('more')]);
        final int calls = counter.reads + counter.writes;
        await db.close();
        db = FluentTestDb(name: 'time_unit_cost', persistent: true);
        return calls;
      }

      expect(await run(_us), await run(_ms));
    });

    test('the format of a step is part of its hash only when set', () {
      const FluentDbMigration plain = FluentDbMigration(id: 'a', rawSql: ['SELECT 1']);
      const FluentDbMigration times = FluentDbMigration(id: 'a', rawSql: ['SELECT 1'], dateTimeFormat: FluentDateTimeFormat.timestampMicros);
      expect(times.contentHash, isNot(plain.contentHash));
      expect(const FluentDbMigration(id: 'a', dateTimeFormat: FluentDateTimeFormat.timestamp).hasSteps, isTrue);
      expect('$times', contains('timestampMicros'));
      expect('$plain', isNot(contains('dateTimeFormat')));
    });
  });

  group('archived columns', () {
    List<FluentDbColumn> without() => [FluentDbColumn.integer('id'), FluentDbColumn.integer('n')];
    List<FluentDbColumn> back(String name) => [...without(), FluentDbColumn.timestamp(name), FluentDbColumn(name: '${name}_loose', type: FluentDbDataType.integer)];
    const FluentDbMigration restore = FluentDbMigration(id: 'back', restoreColumns: {'at': 'again', 'loose': 'again_loose'});

    for (final (String name, FluentTableConfig first, FluentTableConfig second, FluentTableConfig third, bool converts) in [
      ('archived in milliseconds, restored in microseconds', _ms, _ms, _us, true),
      ('archived in the same start as the change', _ms, _us, _us, true),
      ('archived in microseconds, restored in milliseconds', _us, _us, _ms, true),
      ('no change of the unit', _us, _us, _us, false),
    ]) {
      test(name, () async {
        _Rows rows = await open(first);
        await rows.saveAll([rows.row({'id': 1, 'at': utcMs, 'loose': utcMs}), rows.row({'id': 2, 'at': oldMs, 'loose': 42})]);
        await restart(second, without);
        await restart(second, () => [...without(), FluentDbColumn.text('other')]);
        final List<FluentDbMigration> steps = [restore];
        if (converts) steps.add(stepOf(await refused(third, () => back('again'), steps)));
        rows = await restart(third, () => back('again'), steps);
        expect(await read(rows, 'again'), [utcMs, oldMs]);
        expect(await read(rows, 'again_loose'), [utcMs, 42]);
      });
    }

    test('an archive in the old unit does not hide that the live columns changed their unit twice', () async {
      List<FluentDbColumn> idAt() => [FluentDbColumn.integer('id'), FluentDbColumn.timestamp('at')];
      _Rows rows = await open(_us);
      await rows.save(rows.row({'id': 1, 'at': utcMs, 'loose': utcMs}));
      await restart(_us, idAt);
      final List<FluentDbMigration> steps = [stepOf(await refused(_ms, idAt))];
      rows = await restart(_ms, idAt, steps);
      expect(await read(rows, 'at'), [utcMs]);
      steps.add(stepOf(await refused(_us, idAt, steps)));
      rows = await restart(_us, idAt, steps);
      expect(await read(rows, 'at'), [utcMs]);
    });

    test('a column cannot get restored times of another unit beside its own', () async {
      List<FluentDbColumn> idAt() => [FluentDbColumn.integer('id'), FluentDbColumn.timestamp('at')];
      _Rows rows = await open(_ms);
      await rows.save(rows.row({'id': 1, 'loose': utcMs}));
      await restart(_ms, () => [FluentDbColumn.integer('id'), FluentDbColumn.timestamp('at')]);
      rows = await restart(_us, idAt);
      await rows.save(rows.row({'id': 2, 'at': utc}));
      const FluentDbMigration mix = FluentDbMigration(id: 'mix', restoreColumns: {'loose': 'at'});
      final FluentSchemaException e = await refused(_us, idAt, const [mix]);
      expect(e.hint, contains('a column of their own'));
      expect(await read(await restart(_us, idAt), 'at'), [null, utc]);
    });
  });

  group('a damaged snapshot', () {
    Future<List<Object?>> after(String Function(String raw) damage) async {
      _Rows rows = await open(_us);
      await rows.save(rows.row({'id': 1, 'at': utc}));
      final String raw = (await rows.db.query('__fluent_schema', where: "table_name = 'events'")).single['snapshot']! as String;
      await rows.db.update('__fluent_schema', {'snapshot': damage(raw)}, where: "table_name = 'events'");
      rows = await restart(_us);
      return read(rows, 'at');
    }

    test('that is cut off never converts twice', () async => expect(await after((raw) => raw.substring(0, raw.length ~/ 2)), [utc]));
    test('that says nothing never converts twice', () async => expect(await after((raw) => 'xx'), [utc]));

    test('of a table in milliseconds is still refused without a step', () async {
      _Rows rows = await open(_ms);
      await rows.save(rows.row({'id': 1, 'at': utcMs}));
      await rows.db.rawUpdate("UPDATE __fluent_schema SET snapshot = substr(snapshot, 1, 40) WHERE table_name = 'events'");
      rows = await restart(_us, _columns, [stepOf(await refused(_us))]);
      expect(await read(rows, 'at'), [utcMs]);
    });

    test('the columns are read from the start of the text', () {
      expect(fluentMicrosecondColumnsOf(r'{"microsecondColumns":{"a":true,"b\"}c":false},"colu'), {'a': true, 'b"}c': false});
      expect(fluentMicrosecondColumnsOf('{"columns":{"a'), isEmpty);
      expect(fluentMicrosecondColumnsOf('{"microsecondColumns":{"a":true,"b'), isNull);
      expect(fluentMicrosecondColumnsOf(''), isNull);
    });
  });

  group('a read-only file', () {
    Future<void> openReadOnly(_Rows rows) => FluentDb.init([FluentGroup(dbKey: db.key, providerList: [rows], readOnly: true)]);
    Future<void> refusedReadOnly(_Rows rows) async {
      await expectLater(
        openReadOnly(rows),
        throwsA(isA<FluentSchemaException>().having((e) => e.code, 'code', FluentErrorCode.migrationRefused).having((e) => e.hint, 'hint', contains('read-only'))),
      );
      await FluentDb.close();
    }

    for (final String column in ['at', 'loose']) {
      for (final (FluentTableConfig wrote, FluentTableConfig reads) in [(_ms, _us), (_us, _ms)]) {
        test('with times in "$column" in ${wrote.dateTimeFormat.name} opens only with that format', () async {
          final _Rows rows = await open(wrote);
          await rows.save(rows.row({'id': 1, column: utcMs}));
          await db.close(keepFile: true);
          await refusedReadOnly(_Rows(reads, _columns));
          // A step that would have to run cannot help; one that only names the unit does.
          await refusedReadOnly(_Rows(reads, _columns, steps: [FluentDbMigration(id: 'x', dateTimeFormat: reads.dateTimeFormat, rawSql: const ['SELECT 1'])]));
          final _Rows same = _Rows(wrote, _columns);
          await openReadOnly(same);
          expect(await read(same, column), [utcMs]);
          await FluentDb.close();
        });
      }
    }

    test('without a snapshot in microseconds needs a step that says so', () async {
      final _Rows rows = await open(_us);
      await rows.save(rows.row({'id': 1, 'at': utc}));
      await rows.db.execute('DROP TABLE __fluent_schema');
      await db.close(keepFile: true);
      await refusedReadOnly(_Rows(_us, _columns));
      final _Rows declared = _Rows(_us, _columns, steps: const [FluentDbMigration(id: 'known', dateTimeFormat: FluentDateTimeFormat.timestampMicros)]);
      await openReadOnly(declared);
      expect(await read(declared, 'at'), [utc]);
      await FluentDb.close();
    });

    test('without times opens with any format', () async {
      final _Rows rows = await open(_ms);
      await rows.save(rows.row({'id': 1, 'loose': 42}));
      await db.close(keepFile: true);
      final _Rows other = _Rows(_us, _columns);
      await openReadOnly(other);
      expect(await read(other, 'loose'), [42]);
      await FluentDb.close();
    });
  });

  test('a table in milliseconds stores the same snapshot as before', () async {
    final _Rows rows = await open(_ms);
    expect((await rows.db.query('__fluent_schema', where: "table_name = 'events'")).single['snapshot'], isNot(contains('microsecondColumns')));
    expect(Sqflite.firstIntValue(await rows.db.rawQuery('SELECT count(*) FROM __fluent_schema')), 1);
  });
}
