// Edge cases of the row mapping and the regression tests of the mapping audit (dev.8: mapping_audit_fixes was merged in; its tests
// are the group mapping_audit_fixes).
@Timeout(Duration(seconds: 30))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../helpers/relation_models.dart';
import '../../helpers/schema_models.dart';

class _Upper extends FluentConverter<String, String> {
  const _Upper();

  @override
  FluentDbDataType get sqlType => FluentDbDataType.text;

  @override
  String toSql(String value) => value.toUpperCase();

  @override
  String fromSql(String value) => value.toLowerCase();
}

class Reading extends FluentStorable {
  Reading({this.id, required this.label, required this.value, required this.at});

  final int? id;
  final String label;
  final double value;
  final DateTime at;

  static Reading fromJson(Map<String, dynamic> json) => Reading(id: json['id'] as int?, label: json['label'] as String, value: (json['value'] as num).toDouble(), at: json['at'] as DateTime);

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'label': label, 'value': value, 'at': at};
}

class ReadingProvider extends FluentProvider<Reading> {
  ReadingProvider({this.withFactory = true});

  final bool withFactory;

  @override
  String get tableName => 'readings';

  @override
  Reading get modelSample => Reading(label: '', value: 0, at: DateTime(2000));

  @override
  Reading fromJson(Map<String, dynamic> json) => Reading.fromJson(json);

  @override
  Reading Function(Map<String, dynamic> json)? get isolateFromJson => withFactory ? Reading.fromJson : null;
}

enum _Mood { on, off }

class _Item extends FluentStorable {
  _Item({this.id, required this.title});

  int? id;
  String title;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title};
}

class _ItemProvider extends FluentProvider<_Item> {
  @override
  String get tableName => 'items';

  @override
  _Item get modelSample => _Item(title: '');

  @override
  _Item fromJson(Map<String, dynamic> json) => _Item(id: json['id'] as int?, title: json['title'] as String);
}

class _Pattern extends FluentStorable {
  _Pattern({this.id, required this.regex});

  int? id;
  RegExp regex;

  @override
  FluentTableConfig get tableConfig => const FluentTableConfig(isolateMapping: FluentIsolateMapping.always);

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'regex': regex};
}

_Pattern _patternFromJson(Map<String, dynamic> json) => _Pattern(id: json['id'] as int?, regex: json['regex'] as RegExp);

class _PatternProvider extends FluentProvider<_Pattern> {
  @override
  String get tableName => 'patterns';

  @override
  _Pattern get modelSample => _Pattern(regex: RegExp('x'));

  @override
  _Pattern fromJson(Map<String, dynamic> json) => _patternFromJson(json);

  @override
  _Pattern Function(Map<String, dynamic> json)? get isolateFromJson => _patternFromJson;
}

class _Task extends FluentStorable {
  _Task({this.id, this.mood});

  int? id;
  _Mood? mood;

  @override
  Map<String, List<Enum>> get enumValues => {'mood': _Mood.values};

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'mood': mood};
}

class _TaskProvider extends FluentProvider<_Task> {
  @override
  String get tableName => 'tasks';

  @override
  _Task get modelSample => _Task(mood: _Mood.on);

  @override
  _Task fromJson(Map<String, dynamic> json) => _Task(id: json['id'] as int?, mood: json['mood'] as _Mood?);
}

class _RequiredTask extends _Task {
  _RequiredTask({super.id, super.mood});

  @override
  List<FluentDbColumn> get missingColumns => [FluentDbColumn.text('mood', isNotNull: true).copyWith(valueKind: FluentValueKind.enumValue)];
}

class _RequiredTaskProvider extends FluentProvider<_RequiredTask> {
  @override
  String get tableName => 'req_tasks';

  @override
  _RequiredTask get modelSample => _RequiredTask(mood: _Mood.on);

  @override
  _RequiredTask fromJson(Map<String, dynamic> json) => _RequiredTask(id: json['id'] as int?, mood: json['mood'] as _Mood?);
}

class _Reading extends FluentStorable {
  _Reading({this.id, this.value, this.at});

  int? id;
  double? value;
  DateTime? at;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'value': value, 'at': at};
}

class _ReadingProvider extends FluentProvider<_Reading> {
  @override
  String get tableName => 'readings';

  @override
  _Reading get modelSample => _Reading(value: 1, at: DateTime(2000));

  @override
  _Reading fromJson(Map<String, dynamic> json) => _Reading(id: json['id'] as int?, value: json['value'] as double?, at: json['at'] as DateTime?);
}

/// A model that never carries its key in buildJson (the generated key lives in metadata).
class _Keyless extends FluentStorable {
  _Keyless({required this.title});

  String title;

  @override
  Map<String, dynamic> buildJson() => {'title': title};
}

class _KeylessProvider extends FluentProvider<_Keyless> {
  @override
  String get tableName => 'keyless';

  @override
  _Keyless get modelSample => _Keyless(title: '');

  @override
  _Keyless fromJson(Map<String, dynamic> json) => _Keyless(title: json['title'] as String);
}

class _RecordingTagProvider extends TagProvider {
  final List<Map<String, dynamic>> seen = [];

  @override
  Tag fromJson(Map<String, dynamic> json) {
    seen.add(Map<String, dynamic>.of(json));
    return super.fromJson(json);
  }
}

void main() {
  setUpFluentTests();

  // Edge cases of the row mapping: damaged and stale type metadata, converter columns with tags, isolate mapping
  // settings and the hint to add an isolateFromJson.
  group('mapping_edges', () {
    late FluentTestDb db;

    setUp(() {
      db = FluentTestDb(name: 'medges_${DateTime.now().microsecondsSinceEpoch}');
    });

    tearDown(() => db.close());

    Iterable<FluentIssue> issuesOf(FluentIssueKind kind) => db.issues.where((FluentIssue i) => i.kind == kind);

    group('type metadata', () {
      DynamicProvider table() => DynamicProvider('m', () => [FluentDbColumn.integer('id'), FluentDbColumn.boolean('flag'), FluentDbColumn.timestamp('at'), FluentDbColumn.converted<String, String>('word', const _Upper())]);

      test('damaged metadata falls back to the column kinds and reports one mappingValue issue with a hint', () async {
        final DynamicProvider p = table();
        await db.open([p]);
        await p.save(p.row({'id': 1, 'flag': true, 'at': DateTime.utc(2030), 'word': 'hello'}));
        await p.db.rawUpdate("UPDATE m SET _fs_metadata = '{not json'");
        final DynamicModel m = (await p.findById(1))!;
        expect(m['flag'], true, reason: 'the column kind restores the bool');
        expect((m['at'] as DateTime).isAtSameMomentAs(DateTime.utc(2030)), isTrue, reason: 'same instant; the UTC flag lived only in the damaged metadata and no intact row showed it');
        expect(m['word'], 'hello');
        final FluentIssue issue = issuesOf(FluentIssueKind.mappingValue).single;
        expect(issue.title, contains('Corrupted type metadata in "m"'));
        expect(issue.fix, contains('Re-save'));
      });

      test('damaged metadata keeps the UTC flag: readable tags and the tags of intact rows are used (known bug 1)', () async {
        final DynamicProvider p = table();
        await db.open([p]);
        await p.saveAll([
          p.row({'id': 1, 'flag': true, 'at': DateTime.utc(2030), 'word': 'a'}),
          p.row({'id': 2, 'flag': true, 'at': DateTime.utc(2031), 'word': 'b'}),
          p.row({'id': 3, 'flag': true, 'at': DateTime.utc(2032), 'word': 'c'}),
        ]);
        // Cut off in the middle: the pair before the cut is still readable.
        await p.db.rawUpdate('''UPDATE m SET _fs_metadata = '{"at":"datetime_utc","fl' WHERE id = 2''');
        // Unreadable: the tag comes from the intact row read before it.
        await p.db.rawUpdate("UPDATE m SET _fs_metadata = '{not json' WHERE id = 3");
        final DynamicModel cut = (await p.findById(2))!;
        expect((cut['at'] as DateTime).isUtc, isTrue);
        expect(cut['at'], DateTime.utc(2031));
        expect(cut['flag'], true, reason: 'the column kind still restores the bool');
        final List<DynamicModel> all = await p.find(orderBy: 'id');
        expect(all.map((m) => (m['at'] as DateTime).isUtc), [true, true, true]);
        expect(all.last['at'], DateTime.utc(2032));
        expect(issuesOf(FluentIssueKind.mappingValue), isNotEmpty, reason: 'the damage is still reported');
      });

      test('metadata that is valid JSON but not an object is damaged too', () async {
        final DynamicProvider p = table();
        await db.open([p]);
        await p.save(p.row({'id': 1, 'flag': false, 'at': DateTime.utc(2030), 'word': 'x'}));
        await p.db.rawUpdate("UPDATE m SET _fs_metadata = '[1,2]'");
        expect((await p.findById(1))!['flag'], false);
        expect(issuesOf(FluentIssueKind.mappingValue), isNotEmpty);
      });

      test('a stale tag on a converter column is ignored: the converter reads the value, other tags still apply', () async {
        final DynamicProvider p = table();
        await db.open([p]);
        await p.save(p.row({'id': 1, 'flag': true, 'at': DateTime.utc(2030), 'word': 'abc'}));
        await p.db.rawUpdate('''UPDATE m SET _fs_metadata = '{"word":"datetime","flag":"bool"}' ''');
        final DynamicModel m = (await p.findById(1))!;
        expect(m['word'], 'abc', reason: 'decoded by the converter, not as a date');
        expect(m['flag'], true);
        expect(issuesOf(FluentIssueKind.mappingValue), isEmpty);
      });

      test('stored JSON that cannot be decoded reaches the model as raw text with a warning naming the column', () async {
        final DynamicProvider p = DynamicProvider('j', () => [FluentDbColumn.integer('id'), FluentDbColumn(name: 'data', type: FluentDbDataType.text, valueKind: FluentValueKind.json)]);
        await db.open([p]);
        await p.save(p.row({'id': 1, 'data': {'a': 1}}));
        expect((await p.findById(1))!['data'], {'a': 1});
        await p.db.rawUpdate("UPDATE j SET data = '{broken'");
        expect((await p.findById(1))!['data'], '{broken');
        final FluentIssue issue = issuesOf(FluentIssueKind.mappingValue).single;
        expect(issue.title, contains('"j.data"'));
        expect(issue.fix, contains('valid value'));
      });

      test('a patch over damaged metadata still works: the damaged tags are replaced by the patched ones', () async {
        final DynamicProvider p = table();
        await db.open([p]);
        await p.save(p.row({'id': 1, 'flag': true, 'at': DateTime.utc(2030), 'word': 'abc'}));
        await p.db.rawUpdate("UPDATE m SET _fs_metadata = '{not json'");
        final FluentSaveResult r = await p.save(p.row({'id': 1, 'flag': false, 'at': null, 'word': null}), strategy: FluentSaveStrategy.patch);
        expect(r.updated, 1);
        final DynamicModel m = (await p.findById(1))!;
        expect(m['flag'], false);
        expect(m['word'], 'abc', reason: 'null fields are left untouched by a patch');
      });

      test('an empty metadata text and a NULL one use the column kinds', () async {
        final DynamicProvider p = table();
        await db.open([p]);
        await p.db.rawInsert("INSERT INTO m (id, flag, at, word, _fs_metadata) VALUES (1, 1, 1000, 'ABC', '')");
        await p.db.rawInsert('INSERT INTO m (id, flag, at, word) VALUES (2, 0, 2000, NULL)');
        final DynamicModel a = (await p.findById(1))!;
        final DynamicModel b = (await p.findById(2))!;
        expect([a['flag'], a['at'], a['word']], [true, DateTime.fromMillisecondsSinceEpoch(1000), 'abc']);
        expect([b['flag'], b['at'], b['word']], [false, DateTime.fromMillisecondsSinceEpoch(2000), null]);
      });
    });

    group('isolate mapping', () {
      Future<void> fill(ReadingProvider p, int n) => p.saveAll([for (int i = 1; i <= n; i++) Reading(id: i, label: 'r$i', value: i / 4, at: DateTime.utc(2030, 1, 1, 0, 0, i))]);

      test('always without an isolateFromJson maps on the UI isolate and suggests the factory once, with code to paste', () async {
        final ReadingProvider p = ReadingProvider(withFactory: false);
        await db.open([p], fluentConfig: const FluentConfig(isolateMapping: FluentIsolateMapping.always));
        await fill(p, 5);
        final List<Reading> found = await p.findAll(orderBy: 'id');
        expect(found.map((Reading r) => r.label), ['r1', 'r2', 'r3', 'r4', 'r5']);
        final FluentIssue issue = issuesOf(FluentIssueKind.isolate).single;
        expect(issue.details, contains('has no isolateFromJson'));
        expect(issue.code, contains('get isolateFromJson => Reading.fromJson'));
        await p.findAll();
        expect(issuesOf(FluentIssueKind.isolate), hasLength(1), reason: 'a hint is given once per run');
      });

      test('always with a factory, never and smart all return equal models', () async {
        final Map<String, List<Reading>> results = {};
        for (final FluentIsolateMapping mode in FluentIsolateMapping.values) {
          db = FluentTestDb(name: 'miso_${mode.name}_${DateTime.now().microsecondsSinceEpoch}');
          final ReadingProvider p = ReadingProvider();
          await db.open([p], fluentConfig: FluentConfig(isolateMapping: mode));
          await fill(p, 40);
          results[mode.name] = await p.findAll(orderBy: 'id');
          await db.close();
        }
        expect(results.length, FluentIsolateMapping.values.length);
        final List<Reading> base = results.values.first;
        expect(base, hasLength(40));
        for (final List<Reading> other in results.values) {
          expect(other.map((Reading r) => r.buildJson().toString()).toList(), base.map((Reading r) => r.buildJson().toString()).toList());
        }
        expect(base.first.at, DateTime.utc(2030, 1, 1, 0, 0, 1));
        expect(base.first.at.isUtc, isTrue);
        expect(base.last.value, 10.0);
      });

      test('never: nothing to suggest and nothing runs in a background isolate', () async {
        final ReadingProvider p = ReadingProvider(withFactory: false);
        await db.open([p]);
        await fill(p, 3);
        await p.findAll();
        expect(issuesOf(FluentIssueKind.isolate), isEmpty, reason: 'never: nothing to suggest');
      });
    });
  });

  // Regression tests of the mapping audit (MAP-1 ... MAP-9).
  group('mapping_audit_fixes', () {
    late FluentTestDb db;

    setUp(() {
      db = FluentTestDb(name: 'map_fix_${DateTime.now().microsecondsSinceEpoch}');
    });

    tearDown(() => db.close());

    test('MAP-1 buildJson wins over the injected key', () async {
      final items = _ItemProvider();
      await db.open([items]);

      final item = _Item(title: 'a');
      await items.save(item);
      expect(item.primaryKeyValue, 1);
      item.id = 7;
      expect(item.primaryKeyValue, 7);
      expect(item.key['id'], 7);
      await items.save(item);
      expect(await items.findById(7), isNotNull);
      expect(await items.count(), 2);
    });

    test('MAP-1 the injected key fills a key buildJson never carries', () async {
      final keyless = _KeylessProvider();
      await db.open([keyless]);
      final k = _Keyless(title: 'one');
      await keyless.save(k);
      k.title = 'two';
      await keyless.save(k);
      expect(await keyless.count(), 1);
      expect((await keyless.findAll()).single.title, 'two');
    });

    test('MAP-2 RegExp flags round trip; a row holding only the pattern still reads', () async {
      final patterns = _PatternProvider();
      await db.open([patterns]);

      await patterns.save(_Pattern(regex: RegExp('a+', caseSensitive: false, multiLine: true, unicode: true, dotAll: true)));
      await patterns.save(_Pattern(regex: RegExp('plain')));
      final List<_Pattern> all = await patterns.findAll();
      final RegExp flagged = all[0].regex;
      expect(flagged.pattern, 'a+');
      expect([flagged.isCaseSensitive, flagged.isMultiLine, flagged.isUnicode, flagged.isDotAll], [false, true, true, true]);
      expect(all[1].regex.pattern, 'plain');
      expect(all[1].regex.isCaseSensitive, isTrue);

      final Database sql = patterns.db;
      await sql.update('patterns', {'regex': 'old+', '_fs_metadata': '{"regex":"regexp"}'}, where: 'id = ?', whereArgs: [2]);
      expect((await patterns.findById(2))!.regex.pattern, 'old+');
    });

    test('MAP-3 bad stored data fails with a FluentSchemaException naming table and column (also in a background isolate)', () async {
      final patterns = _PatternProvider();
      await db.open([patterns]);
      await patterns.save(_Pattern(regex: RegExp('ok')));
      final Database sql = patterns.db;
      await sql.update('patterns', {'regex': '(', '_fs_metadata': '{"regex":"regexp"}'});

      final List<FluentIssue> issues = [];
      await FluentLog.captureIssues(issues, () async {
        for (int i = 0; i < 2; i++) {
          await expectLater(
            patterns.findAll(),
            throwsA(
              isA<FluentSchemaException>()
                  .having((e) => e.columnName, 'column', 'regex')
                  .having((e) => e.message, 'message', contains('patterns.regex'))
                  .having((e) => e.hint, 'hint', isNotNull),
            ),
          );
        }
      });
      expect(issues.where((i) => i.kind == FluentIssueKind.isolateFallback), isEmpty, reason: 'a data error must not switch isolate mapping off');

      await sql.update('patterns', {'regex': 'not json', '_fs_metadata': '{"regex":"regexp_flags"}'});
      await expectLater(patterns.findAll(), throwsA(isA<FluentSchemaException>()));
    });

    test('MAP-4 an unknown enum value reads as null (nullable column)', () async {
      final tasks = _TaskProvider();
      await db.open([tasks]);
      await tasks.save(_Task(mood: _Mood.on));
      await tasks.save(_Task(mood: _Mood.off));
      final Database sql = tasks.db;
      await sql.update('tasks', {'mood': 'gone'}, where: 'mood = ?', whereArgs: ['off']);

      final List<FluentIssue> issues = [];
      await FluentLog.captureIssues(issues, () async {
        expect((await tasks.findAll()).map((t) => t.mood), [_Mood.on, null]);
      });
      final warning = issues.where((i) => i.kind == FluentIssueKind.mappingValue).single;
      expect(warning.fix, contains('UPDATE'));
    });

    test('MAP-4 an unknown enum value in a NOT NULL column is a typed error naming value and column', () async {
      final required = _RequiredTaskProvider();
      await db.open([required]);
      await required.save(_RequiredTask(mood: _Mood.on));
      await required.db.execute("UPDATE req_tasks SET mood = 'gone'");

      await expectLater(
        required.findAll(),
        throwsA(
          isA<FluentSchemaException>()
              .having((e) => e.message, 'message', allOf(contains('gone'), contains('req_tasks.mood')))
              .having((e) => e.columnName, 'column', 'mood')
              .having((e) => e.hint, 'hint', isNotNull),
        ),
      );
    });

    test('MAP-5 microseconds are cut to milliseconds in timestamp mode (documented)', () async {
      final readings = _ReadingProvider();
      await db.open([readings]);
      final DateTime at = DateTime.utc(2024, 1, 2, 3, 4, 5, 6, 789);
      await readings.save(_Reading(value: 1, at: at));
      final DateTime back = (await readings.findAll()).single.at!;
      expect(back.millisecondsSinceEpoch, at.millisecondsSinceEpoch);
      expect(back.microsecond, 0);
    });

    test('MAP-6 NaN is refused with unsupportedValue; infinity round-trips', () async {
      final readings = _ReadingProvider();
      await db.open([readings]);

      await expectLater(
        readings.save(_Reading(value: double.nan, at: DateTime(2000))),
        throwsA(isA<FluentArgumentException>().having((e) => e.code, 'code', FluentErrorCode.unsupportedValue).having((e) => e.hint, 'hint', isNotNull)),
      );
      await readings.save(_Reading(value: double.infinity, at: DateTime(2000)));
      await readings.save(_Reading(value: double.negativeInfinity, at: DateTime(2000)));
      expect((await readings.findAll()).map((r) => r.value), [double.infinity, double.negativeInfinity]);
    });

    test('MAP-8 _unloaded_relations never reaches fromJson but the model still knows its unloaded relations', () async {
      final tags = _RecordingTagProvider();
      await db.open([...relationProviders().where((p) => p is! TagProvider), tags]);
      await tags.save(Tag(label: 'x'));

      final Tag lazy = (await tags.findAll()).single;
      final Tag bare = (await tags.findAll(relations: FluentLoad.none)).single;

      expect(tags.seen, isNotEmpty);
      expect(tags.seen.any((json) => json.containsKey('_unloaded_relations')), isFalse);
      expect(lazy.isRelationLoaded('articles'), isFalse);
      expect(bare.isRelationLoaded('articles'), isFalse);
    });

    test('MAP-9 toSnakeCase: 2.0 rule (1.x names are adopted at start, see round3/legacy_names_test)', () {
      expect(FluentUtils.toSnakeCase('UserName'), 'user_name');
      expect(FluentUtils.toSnakeCase('userName'), 'user_name');
      expect(FluentUtils.toSnakeCase('Item2'), 'item2');
      expect(FluentUtils.toSnakeCase('HTTPServer'), 'http_server');
      expect(FluentUtils.toSnakeCase('Box<Note>'), 'box_note');
      expect(FluentUtils.toSnakeCase('user_name'), 'user_name');
    });
  });
}
