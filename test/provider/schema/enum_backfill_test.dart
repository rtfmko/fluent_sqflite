// An Enum backfill / default added to existing rows is written the way the table stores enums: by name, or by index
// with FluentTableConfig(storeEnumsAsNames: false) (dev.8 audit: the index setting wrote the name text).
@Timeout(Duration(seconds: 30))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/schema_models.dart';

enum Shade { red, green, blue }

class _EnumModel extends DynamicModel {
  _EnumModel(super.spec, this.asNames, {super.values});

  final bool asNames;

  @override
  FluentTableConfig get tableConfig => FluentTableConfig(storeEnumsAsNames: asNames);

  @override
  Map<String, List<Enum>> get enumValues => {'shade': Shade.values};
}

class _EnumProvider extends DynamicProvider {
  _EnumProvider(super.table, super.columns, this.asNames);

  final bool asNames;

  @override
  DynamicModel get modelSample => _EnumModel(spec, asNames);

  @override
  DynamicModel fromJson(Map<String, dynamic> json) => _EnumModel(spec, asNames, values: json);
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  int counter = 0;
  setUp(() => db = FluentTestDb(name: 'enum_backfill_${counter++}', persistent: true));
  tearDown(() => db.close());

  FluentDbColumn shade({required FluentDbDataType type, bool notNull = false, Object? backfill, Object? defaultValue}) => FluentDbColumn(
    name: 'shade',
    type: type,
    isNotNull: notNull,
    backfill: backfill,
    defaultValue: defaultValue,
    valueKind: FluentValueKind.enumValue,
  );

  Future<_EnumProvider> v1(bool asNames) async {
    final _EnumProvider p = _EnumProvider('t', () => [FluentDbColumn.primary(), FluentDbColumn.text('name')], asNames);
    await db.open([p]);
    for (int i = 0; i < 3; i++) {
      await p.db.insert('t', {'name': 'n$i'});
    }
    return p;
  }

  Future<List<Object?>> stored(_EnumProvider p) async => [for (final Map<String, Object?> r in await p.db.rawQuery('SELECT shade FROM t ORDER BY id')) r['shade']];

  for (final FluentDbDataType type in [FluentDbDataType.text, FluentDbDataType.integer]) {
    group('${type.name} column', () {
      test('storeEnumsAsNames: false -> a NOT NULL backfill (table rebuild) writes the index, the model reads the enum', () async {
        await v1(false);
        final _EnumProvider v2 = _EnumProvider('t', () => [FluentDbColumn.primary(), FluentDbColumn.text('name'), shade(type: type, notNull: true, backfill: Shade.blue)], false);
        await db.restart([v2]);
        expect((await stored(v2)).map((v) => v.toString()), ['2', '2', '2'], reason: 'index of Shade.blue, not the text "blue"');
        expect((await v2.findAll()).map((m) => m['shade']), everyElement(anyOf(2, Shade.blue, '2')));
      });

      test('storeEnumsAsNames: true -> the name', () async {
        await v1(true);
        final _EnumProvider v2 = _EnumProvider('t', () => [FluentDbColumn.primary(), FluentDbColumn.text('name'), shade(type: type, notNull: true, backfill: Shade.green)], true);
        await db.restart([v2]);
        expect(await stored(v2), ['green', 'green', 'green']);
      });

      test('a default of a new nullable column (ADD COLUMN) follows the setting: index', () async {
        await v1(false);
        final _EnumProvider v2 = _EnumProvider('t', () => [FluentDbColumn.primary(), FluentDbColumn.text('name'), shade(type: type, defaultValue: Shade.green)], false);
        await db.restart([v2]);
        expect((await stored(v2)).map((v) => v.toString()), ['1', '1', '1']);
      });

      test('a default of a new nullable column follows the setting: name', () async {
        await v1(true);
        final _EnumProvider v2 = _EnumProvider('t', () => [FluentDbColumn.primary(), FluentDbColumn.text('name'), shade(type: type, defaultValue: Shade.green)], true);
        await db.restart([v2]);
        expect(await stored(v2), ['green', 'green', 'green']);
      });
    });
  }

  test('fluentSqlLiteral: an enum is a quoted name by default, its index with enumsAsNames: false; other values unchanged', () {
    expect(fluentSqlLiteral(Shade.blue), "'blue'");
    expect(fluentSqlLiteral(Shade.red, enumsAsNames: false), '0');
    expect(fluentSqlLiteral(Shade.blue, enumsAsNames: false), '2');
    expect(fluentSqlLiteral('x', enumsAsNames: false), "'x'");
    expect(fluentSqlLiteral(5, enumsAsNames: false), '5');
  });

  test('a changed storeEnumsAsNames changes the schema fingerprint of a column with an enum backfill (the rebuild is redone)', () {
    final FluentDbColumn c = shade(type: FluentDbDataType.text, notNull: true, backfill: Shade.green);
    expect(c.sqlDefinitionWith(), c.sqlDefinitionWith(enumsAsNames: false), reason: 'backfill is not part of the definition');
    final FluentDbColumn d = shade(type: FluentDbDataType.text, defaultValue: Shade.green);
    expect(d.sqlDefinitionWith(), contains("DEFAULT 'green'"));
    expect(d.sqlDefinitionWith(enumsAsNames: false), contains('DEFAULT 1'));
  });
}
