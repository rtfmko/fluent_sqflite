// Mutation-driven tests of what a save puts into a row: library-kept columns are never taken from buildJson, stale
// type tags are cleared, filters on time columns take DateTime values.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

class Doc extends FluentStorable with FluentTimestamps, FluentSoftDeletable {
  Doc({this.id, this.value = '', super.timeToLive, this.claimTimes = false});

  int? id;
  Object value;
  bool claimTimes;

  @override
  Map<String, dynamic> buildJson() => {
    'id': id,
    'value': value,
    // A model must not be able to write what the library keeps.
    if (claimTimes) ...{'created_at': 5, 'updated_at': 5, 'deleted_at': 5},
  };

  @override
  List<FluentDbColumn> get tableSchema => [FluentDbColumn.integer('id'), FluentDbColumn.text('value')];

  @override
  FluentTableConfig get tableConfig => const FluentTableConfig(dateTimeFormat: FluentDateTimeFormat.iso8601);
}

class DocProvider extends FluentProvider<Doc> {
  @override
  String get tableName => 'docs';

  @override
  Doc get modelSample => Doc();

  @override
  Doc fromCacheJson(Map<String, dynamic> json) => Doc(id: json['id'] as int?, value: (json['value'] as Object?) ?? '');
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late DocProvider docs;
  final DateTime t0 = DateTime.utc(2026, 3, 1, 12);

  setUp(() async {
    db = FluentTestDb(name: 'rw_${DateTime.now().microsecondsSinceEpoch}');
    db.clock.set(t0);
    docs = DocProvider();
    await db.open([docs]);
  });

  tearDown(() => db.close());

  test('times and the trash state of a row come from the library, not from buildJson', () async {
    await docs.save(Doc(id: 1, value: 'a', claimTimes: true));
    final Doc read = (await docs.findById(1))!;
    expect(read.createdAt!.toUtc(), t0);
    expect(read.updatedAt!.toUtc(), t0);
    expect(read.deletedAt, isNull);
    expect(await docs.count(), 1, reason: 'a model cannot put itself into the trash');
    db.clock.advance(const Duration(minutes: 5));
    await docs.save(Doc(id: 1, value: 'b', claimTimes: true));
    final Doc again = (await docs.findById(1))!;
    expect(again.createdAt!.toUtc(), t0, reason: 'creation time stays');
    expect(again.updatedAt!.toUtc(), t0.add(const Duration(minutes: 5)));
  });

  test('a type tag that no longer applies is cleared when the value changes', () async {
    await docs.save(Doc(id: 1, value: {'a': 1}));
    expect((await docs.rawQuery('SELECT _fs_metadata AS m FROM docs')).single['m'], isNotNull);
    await docs.save(Doc(id: 1, value: 'plain text'));
    expect((await docs.rawQuery('SELECT _fs_metadata AS m FROM docs')).single['m'], isNull);
    expect((await docs.findById(1))!.value, 'plain text');
    expect(db.issues.where((i) => i.kind == FluentIssueKind.mappingValue), isEmpty);
  });

  test('a DateTime in a filter on the expiry column means the same moment as on save', () async {
    await docs.save(Doc(id: 1, value: 'short', timeToLive: const Duration(hours: 1)));
    await docs.save(Doc(id: 2, value: 'long', timeToLive: const Duration(hours: 3)));
    final DateTime limit = t0.add(const Duration(hours: 2));
    expect([for (final Doc d in await docs.find(where: FluentFilter.lt('expiry_date', limit), orderBy: 'id')) d.id], [1]);
    expect([for (final Doc d in await docs.find(where: FluentFilter.gt('expiry_date', limit), orderBy: 'id')) d.id], [2]);
  });
}
