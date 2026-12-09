// NULL never reaches a column converter, on rows with type tags (`_fs_metadata`) and without (KNOWN_BUGS 17): a
// converter whose `decode` maps NULL to a default used to answer differently per row.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/schema_models.dart';

/// Overrides `decode` to turn NULL into a default (what the library must never ask it).
class _Defaulting extends FluentConverter<String, String> {
  const _Defaulting();

  @override
  FluentDbDataType get sqlType => FluentDbDataType.text;

  @override
  String toSql(String value) => value;

  @override
  String fromSql(String value) => value;

  @override
  Object? decode(Object? value) => value ?? 'default';
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late DynamicProvider notes;

  setUp(() async {
    db = FluentTestDb();
    notes = DynamicProvider('notes', () => [FluentDbColumn.integer('id'), FluentDbColumn.converted('note', const _Defaulting()), FluentDbColumn.text('title')]);
    await db.open([notes]);
    await notes.saveAll([notes.row({'id': 1, 'note': null, 'title': 'a'}), notes.row({'id': 2, 'note': null, 'title': 'b'}), notes.row({'id': 3, 'note': 'x', 'title': 'c'})]);
    // Row 1 carries type tags of its own: it is decoded by the tagged path.
    await notes.db.rawUpdate('UPDATE "notes" SET "_fs_metadata" = ? WHERE "id" = 1', ['{}']);
  });

  tearDown(() => db.close());

  test('a NULL reads as null on a tagged and an untagged row alike; values still go through the converter', () async {
    final Map<Object?, Object?> byId = {for (final DynamicModel m in await notes.findAll()) m.values['id']: m.values['note']};
    expect(byId, {1: null, 2: null, 3: 'x'});
  });

  test('pluck and findMaps agree', () async {
    expect(await notes.pluck<String?>('note', orderBy: 'id'), [null, null, 'x']);
    expect([for (final Map<String, dynamic> r in await notes.findMaps(orderBy: 'id')) r['note']], [null, null, 'x']);
  });
}
