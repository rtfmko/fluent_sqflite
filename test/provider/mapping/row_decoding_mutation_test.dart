// Mutation-driven tests of the row mapping: internal columns never reach the caller, type tags of one row do not leak
// into the next, converters win over stale tags, hints of failures, the old three-digit ISO text.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/schema_models.dart';

enum _Level { low, high }

const FluentTableConfig _iso = FluentTableConfig(dateTimeFormat: FluentDateTimeFormat.iso8601);

class _Model extends DynamicModel {
  _Model(super.spec, this.config, {super.values});

  final FluentTableConfig config;

  @override
  FluentTableConfig get tableConfig => config;
}

class _Provider extends DynamicProvider {
  _Provider(super.table, super.columns, {this.config = const FluentTableConfig(), this.build});

  final FluentTableConfig config;
  final DynamicModel Function(Map<String, dynamic> json)? build;

  @override
  DynamicModel get modelSample => _Model(spec, config);

  @override
  DynamicModel fromJson(Map<String, dynamic> json) => build?.call(json) ?? _Model(spec, config, values: json);

  @override
  DynamicModel row(Map<String, dynamic> values) => _Model(spec, config, values: values);
}

void main() {
  setUpFluentTests();
  late FluentTestDb db;
  setUp(() => db = FluentTestDb(name: 'rd_${DateTime.now().microsecondsSinceEpoch}'));
  tearDown(() => db.close());

  List<FluentDbColumn> columns() => [FluentDbColumn.primary(), FluentDbColumn.text('label'), FluentDbColumn.text('v')];

  group('internal columns', () {
    test('type metadata never reaches a model or a map, also when no column needs a tag', () async {
      final p = _Provider('plain', columns);
      await db.open([p]);
      await p.save(p.row({'label': 'a', 'v': 'x'}));
      await p.execute("UPDATE plain SET _fs_metadata = '{}'");
      final maps = await p.findMaps();
      expect(maps.single.keys.toSet(), {'id', 'label', 'v'});
      final models = await p.findAll();
      expect(models.single.values.keys.toSet(), {'id', 'label', 'v'});
    });
  });

  group('type tags', () {
    test('a column with a converter is read by it, a stale tag of the row is ignored', () async {
      final p = _Provider('conv', () => [FluentDbColumn.primary(), FluentDbColumn.converted('at', const FluentIsoDateTimeConverter())]);
      await db.open([p]);
      await p.execute('INSERT INTO conv (at, _fs_metadata) VALUES (\'2020-01-02T03:04:05.000000Z\', \'{"at":"bool"}\')');
      expect((await p.findAll()).single['at'], DateTime.utc(2020, 1, 2, 3, 4, 5));
    });

    test('an enum without enumValues reads back as its name, without a warning', () async {
      final p = _Provider('enums', columns);
      await db.open([p]);
      await p.save(p.row({'label': 'a', 'v': _Level.high}));
      expect((await p.findAll()).single['v'], 'high');
      expect(db.issues.where((i) => i.kind == FluentIssueKind.mappingValue), isEmpty);
    });
  });

  group('failures name what to do', () {
    test('an unknown enum value and a converter that cannot read tell their own fix', () async {
      final p = _Provider('bad', () => [FluentDbColumn.primary(), FluentDbColumn.converted('lvl', const FluentEnumConverter(_Level.values)), FluentDbColumn.converted('at', const FluentIsoDateTimeConverter())]);
      await db.open([p]);
      await p.execute("INSERT INTO bad (lvl, at) VALUES ('gone', NULL)");
      await expectLater(p.findAll(), throwsA(isA<FluentSchemaException>().having((e) => e.columnName, 'column', 'lvl').having((e) => e.hint, 'hint', contains('renamed or removed'))));
      await p.execute("UPDATE bad SET lvl = 'low', at = 'garbage'");
      await expectLater(p.findAll(), throwsA(isA<FluentSchemaException>().having((e) => e.columnName, 'column', 'at').having((e) => e.hint, 'hint', contains('does not match the converter'))));
    });

    test('a factory that throws arrives typed; a cast error gets the hint about types', () async {
      DynamicModel boom(Map<String, dynamic> json) => throw json['label'] == 'cast' ? TypeError() : const FormatException('bad row');
      final p = _Provider('boom', columns, build: boom);
      await db.open([p]);
      await p.execute("INSERT INTO boom (label) VALUES ('cast'), ('other')");
      await expectLater(p.find(where: FluentFilter.eq('label', 'cast')), throwsA(isA<FluentSchemaException>().having((e) => e.hint, 'hint', allOf(contains('as T?'), contains('List<dynamic>')))));
      await expectLater(p.find(where: FluentFilter.eq('label', 'other')), throwsA(isA<FluentSchemaException>().having((e) => e.hint, 'hint', contains('fromJson of the provider')).having((e) => e.cause, 'cause', isA<FormatException>())));
    });
  });

  group('old three-digit ISO text', () {
    Future<List<Object?>> readAndFix(_Provider p, String column) async {
      await p.findAll();
      await db.settle(); // issues arrive through a stream
      final issues = db.issues.where((i) => i.kind == FluentIssueKind.mappingValue && i.title.contains('three-digit') && (i.fix ?? '').contains('"$column"')).toList();
      expect(issues, hasLength(1), reason: 'reported once per column');
      final String fix = issues.single.fix ?? '';
      final String sql = fix.substring(fix.indexOf('UPDATE'), fix.lastIndexOf("'") + 1);
      await p.execute(sql);
      return [for (final r in await p.rawQuery('SELECT "$column" FROM "${p.table}" ORDER BY id')) r[column]];
    }

    test('a converter column reports it once, and the statement of the hint pads every old value, nothing else', () async {
      final p = _Provider('isoc', () => [FluentDbColumn.primary(), FluentDbColumn.converted('at', const FluentIsoDateTimeConverter()), FluentDbColumn.text('label')]);
      await db.open([p]);
      await p.execute("INSERT INTO isoc (at, label) VALUES ('2026-01-01T12:00:00.123Z', 'a'), ('2026-01-01T12:00:00.456', 'b'), ('2026-01-01T12:00:00.789000Z', 'c')");
      expect(await readAndFix(p, 'at'), ['2026-01-01T12:00:00.123000Z', '2026-01-01T12:00:00.456000', '2026-01-01T12:00:00.789000Z']);
      expect((await p.rawQuery('SELECT label FROM isoc ORDER BY id')).map((r) => r['label']), ['a', 'b', 'c']);
    });

    test('local and UTC dates of an ISO table are both checked', () async {
      final p = _Provider('isot', () => [FluentDbColumn.primary(), FluentDbColumn(name: 'loc', type: FluentDbDataType.text, valueKind: FluentValueKind.dateTime), FluentDbColumn(name: 'utc', type: FluentDbDataType.text, valueKind: FluentValueKind.dateTime)], config: _iso);
      await db.open([p]);
      await p.save(p.row({'loc': DateTime(2026, 1, 1, 12), 'utc': DateTime.utc(2026, 1, 1, 12)}));
      await p.execute("UPDATE isot SET loc = '2026-01-01T12:00:00.250', utc = '2026-01-01T12:00:00.250Z'");
      await p.findAll();
      await db.settle(); // issues arrive through a stream
      final issues = db.issues.where((i) => i.kind == FluentIssueKind.mappingValue && i.title.contains('three-digit')).toList();
      expect(issues.where((i) => (i.fix ?? '').contains('"loc"')), hasLength(1));
      expect(issues.where((i) => (i.fix ?? '').contains('"utc"')), hasLength(1));
    });

    test('opening an ISO table pads old values of its date columns, never other text', () async {
      db = FluentTestDb(name: 'rd_adopt_${DateTime.now().microsecondsSinceEpoch}', persistent: true);
      List<FluentDbColumn> v1() => [FluentDbColumn.primary(), FluentDbColumn(name: 'at', type: FluentDbDataType.text, valueKind: FluentValueKind.dateTime), FluentDbColumn.text('label')];
      final p1 = _Provider('adopt', v1, config: _iso);
      await db.open([p1]);
      await p1.execute("INSERT INTO adopt (at, label) VALUES ('2026-01-01T12:00:00.123Z', '2026-01-01T12:00:00.123Z')");
      final p2 = _Provider('adopt', () => [...v1(), FluentDbColumn.text('extra')], config: _iso);
      await db.restart([p2]);
      final row = (await p2.rawQuery('SELECT at, label FROM adopt')).single;
      expect(row['at'], '2026-01-01T12:00:00.123000Z');
      expect(row['label'], '2026-01-01T12:00:00.123Z', reason: 'text of other columns is left alone');
    });
  });
}
