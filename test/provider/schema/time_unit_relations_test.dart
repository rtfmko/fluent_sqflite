// A DateTime key that other rows reference, when the unit of the stored times changes: the step of the hint converts the
// references too, and a step that forgets them is refused instead of losing the rows to the orphan clean-up.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

const FluentTableConfig _ms = FluentTableConfig();
const FluentTableConfig _us = FluentTableConfig(dateTimeFormat: FluentDateTimeFormat.timestampMicros);

class _Day extends FluentStorable with FluentRelations {
  _Day(this.tableConfig, this.migrations, {required this.at, this.labels, this.items});

  final DateTime at;
  final List<_Label>? labels;
  final List<_Item>? items;

  @override
  final FluentTableConfig tableConfig;

  @override
  final List<FluentDbMigration> migrations;

  @override
  FluentDbColumn get primaryKey => FluentDbColumn(name: 'at', type: FluentDbDataType.integer, isPrimaryKey: true, valueKind: FluentValueKind.dateTime);

  @override
  List<FluentDbColumn> get tableSchema => [primaryKey];

  @override
  Map<String, dynamic> buildJson() => {'at': at};

  @override
  List<FluentRelation> get relations => [
    FluentRelation.manyToMany<_Day, _Label>('labels', (d) => d.labels),
    FluentRelation.many<_Day, _Item>('items', (d) => d.items),
  ];
}

class _Label extends FluentStorable {
  _Label(this.tableConfig, {this.id, required this.name});

  final int? id;
  final String name;

  @override
  final FluentTableConfig tableConfig;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};
}

class _Item extends FluentStorable {
  _Item(this.tableConfig, {this.id, required this.name});

  final int? id;
  final String name;

  @override
  final FluentTableConfig tableConfig;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};
}

class _Days extends FluentProvider<_Day> {
  _Days(this.config, [this.steps = const []]);

  final FluentTableConfig config;
  final List<FluentDbMigration> steps;

  @override
  String get tableName => 'days';

  @override
  _Day get modelSample => _Day(config, steps, at: DateTime.utc(2020));

  @override
  _Day fromJson(Map<String, dynamic> json) =>
      _Day(config, steps, at: json['at'] as DateTime, labels: (json['labels'] as List?)?.cast<_Label>(), items: (json['items'] as List?)?.cast<_Item>());
}

class _Labels extends FluentProvider<_Label> {
  _Labels(this.config);

  final FluentTableConfig config;

  @override
  String get tableName => 'labels';

  @override
  _Label get modelSample => _Label(config, name: '');

  @override
  _Label fromJson(Map<String, dynamic> json) => _Label(config, id: json['id'] as int?, name: json['name'] as String);
}

class _Items extends FluentProvider<_Item> {
  _Items(this.config);

  final FluentTableConfig config;

  @override
  String get tableName => 'items';

  @override
  _Item get modelSample => _Item(config, name: '');

  @override
  _Item fromJson(Map<String, dynamic> json) => _Item(config, id: json['id'] as int?, name: json['name'] as String);
}

/// References a day or a label (`oneOf`).
class _Note extends FluentStorable with FluentRelations {
  _Note(this.tableConfig, {this.id, this.target});

  final int? id;
  final FluentStorable? target;

  @override
  final FluentTableConfig tableConfig;

  @override
  Map<String, dynamic> buildJson() => {'id': id};

  @override
  List<FluentRelation> get relations => [
    FluentRelation.oneOf<_Note>('target', (n) => n.target, types: [_Day, _Label]),
  ];
}

class _Notes extends FluentProvider<_Note> {
  _Notes(this.config);

  final FluentTableConfig config;

  @override
  String get tableName => 'notes';

  @override
  _Note get modelSample => _Note(config);

  @override
  _Note fromJson(Map<String, dynamic> json) => _Note(config, id: json['id'] as int?, target: json['target'] as FluentStorable?);
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  setUp(() => db = FluentTestDb(name: 'time_unit_relations', persistent: true));
  tearDown(() => db.close());

  List<FluentProvider> all(_Days days) => [days, _Labels(days.config), _Items(days.config)];

  Future<_Days> restart(FluentTableConfig config, [List<FluentDbMigration> steps = const []]) async {
    final _Days days = _Days(config, steps);
    await db.restart(all(days));
    return days;
  }

  Future<FluentSchemaException> refused(FluentTableConfig config, [List<FluentDbMigration> steps = const []]) async {
    try {
      await restart(config, steps);
    } on FluentSchemaException catch (e) {
      expect(e.code, FluentErrorCode.migrationRefused);
      return e;
    }
    fail('The start was not refused.');
  }

  final List<DateTime> keys = [DateTime.utc(2026, 1, 2, 3, 4, 5, 6), DateTime.utc(1950, 1, 2, 3, 4, 5, 6)];

  Future<void> expectWhole(_Days days) async {
    final List<_Day> found = await days.find(orderBy: 'at DESC', relations: FluentLoad.all);
    expect([for (final _Day d in found) d.at], keys);
    expect([for (final _Day d in found) (d.labels?.length, d.items?.length)], [(1, 2), (1, 2)]);
  }

  for (final (FluentTableConfig from, FluentTableConfig to) in [(_ms, _us), (_us, _ms)]) {
    test('the step of the hint keeps children and links (${from.dateTimeFormat.name} to ${to.dateTimeFormat.name})', () async {
      _Days days = _Days(from);
      await db.open(all(days));
      await days.saveAll([
        for (final DateTime k in keys) _Day(from, const [], at: k, labels: [_Label(from, name: 'l$k')], items: [_Item(from, name: 'a'), _Item(from, name: 'b')]),
      ]);
      await expectWhole(days);

      final List<String> sql = [for (final RegExpMatch m in RegExp('r"""(.*?)"""').allMatches((await refused(to)).hint!)) m.group(1)!];
      expect(sql, hasLength(3), reason: 'the key, the reference of the items, the link table');

      // Only the key: the references would find no row, so nothing is changed.
      final FluentSchemaException e = await refused(to, [FluentDbMigration(id: 'x', dateTimeFormat: to.dateTimeFormat, rawSql: [sql.first])]);
      expect(e.message, contains('references it'));
      await expectWhole(await restart(from));

      for (int start = 0; start < 2; start++) {
        days = await restart(to, [FluentDbMigration(id: 'x', dateTimeFormat: to.dateTimeFormat, rawSql: sql)]);
        await expectWhole(days);
        expect(await days.db.rawQuery('PRAGMA foreign_key_check'), isEmpty);
      }
    });
  }

  test('a oneOf reference is converted only where it points at the converted key', () async {
    List<FluentProvider> withNotes(_Days days) => [...all(days), _Notes(days.config)];
    final _Days first = _Days(_ms);
    final _Notes notes = _Notes(_ms);
    await db.open([...all(first), notes]);
    await notes.saveAll([
      _Note(_ms, id: 1, target: _Day(_ms, const [], at: keys.first)),
      _Note(_ms, id: 2, target: _Label(_ms, id: 7, name: 'l')),
    ]);
    late final List<String> sql;
    try {
      await db.restart(withNotes(_Days(_us)));
      fail('The start was not refused.');
    } on FluentSchemaException catch (e) {
      sql = [for (final RegExpMatch m in RegExp('r"""(.*?)"""').allMatches(e.hint!)) m.group(1)!];
    }
    final _Days days = _Days(_us, [FluentDbMigration(id: 'x', dateTimeFormat: FluentDateTimeFormat.timestampMicros, rawSql: sql)]);
    final _Notes after = _Notes(_us);
    await db.restart([...all(days), after]);
    final List<_Note> found = await after.find(orderBy: 'id', relations: FluentLoad.all);
    expect((found.first.target! as _Day).at, keys.first);
    expect((found.last.target! as _Label).id, 7);
  });
}
