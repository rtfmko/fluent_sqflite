// Mutation-driven tests of the row writer: save strategies, conflictOn, repeated rows, trash revival, expiry, generated
// keys, order of merged saves, composite keys.
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

class Item extends FluentStorable with FluentSoftDeletable, FluentTimestamps {
  Item({this.id, this.code, this.name = '', this.qty, this.note, super.timeToLive});

  int? id;
  String? code;
  String name;
  int? qty;
  String? note;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'code': code, 'name': name, 'qty': qty, 'note': note};

  @override
  List<FluentDbColumn> get tableSchema => [
    FluentDbColumn.integer('id'),
    FluentDbColumn.text('code', isUnique: true),
    FluentDbColumn.text('name'),
    FluentDbColumn.integer('qty'),
    FluentDbColumn.text('note'),
  ];
}

class ItemProvider extends FluentProvider<Item> {
  @override
  String get tableName => 'items';

  @override
  Item get modelSample => Item();

  @override
  Item fromCacheJson(Map<String, dynamic> json) =>
      Item(id: json['id'] as int?, code: json['code'] as String?, name: json['name'] as String? ?? '', qty: json['qty'] as int?, note: json['note'] as String?);
}

/// Composite key (a, b) with a payload.
class Pair extends FluentStorable {
  Pair(this.a, this.b, [this.v = '']);

  int a;
  int b;
  String v;

  @override
  List<FluentDbColumn> get primaryKeys => [FluentDbColumn.integer('a'), FluentDbColumn.integer('b')];

  @override
  Map<String, dynamic> buildJson() => {'a': a, 'b': b, 'v': v};

  @override
  List<FluentDbColumn> get tableSchema => [FluentDbColumn.integer('a'), FluentDbColumn.integer('b'), FluentDbColumn.text('v')];
}

class PairProvider extends FluentProvider<Pair> {
  @override
  String get tableName => 'pairs';

  @override
  Pair get modelSample => Pair(0, 0);

  @override
  Pair fromCacheJson(Map<String, dynamic> json) => Pair(json['a'] as int, json['b'] as int, json['v'] as String? ?? '');
}

class Strict extends FluentStorable {
  Strict({this.id, this.name});

  int? id;
  String? name;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};

  @override
  List<FluentDbColumn> get tableSchema => [FluentDbColumn.integer('id'), FluentDbColumn.text('name', isNotNull: true)];
}

class StrictProvider extends FluentProvider<Strict> {
  @override
  String get tableName => 'stricts';

  @override
  Strict get modelSample => Strict(name: '');

  @override
  Strict fromCacheJson(Map<String, dynamic> json) => Strict(id: json['id'] as int?, name: json['name'] as String?);
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late ItemProvider items;
  late PairProvider pairs;
  late StrictProvider stricts;
  final DateTime t0 = DateTime.utc(2026, 3, 1, 12);

  setUp(() async {
    db = FluentTestDb(name: 'wr_${DateTime.now().microsecondsSinceEpoch}');
    db.clock.set(t0);
    items = ItemProvider();
    pairs = PairProvider();
    stricts = StrictProvider();
    await db.open([items, pairs, stricts]);
  });

  tearDown(() => db.close());

  Future<List<String>> rows() async => [for (final Item i in await items.find(orderBy: 'id')) '${i.id}:${i.code}:${i.name}:${i.qty}:${i.note}'];

  group('conflictOn', () {
    test('conflictOn that is not unique is reported; unknown column throws', () async {
      await items.save(Item(id: 1, code: 'x', name: 'n'));
      await items.save(Item(name: 'n'), conflictOn: ['name']);
      expect(db.issues.where((i) => i.kind == FluentIssueKind.conflictOn), isNotEmpty);
      await expectLater(items.save(Item(name: 'n'), conflictOn: ['nope']), throwsA(isA<FluentArgumentException>()));
      await expectLater(items.save(Item(name: 'n'), conflictOn: const []), throwsA(isA<FluentArgumentException>()));
    });

    test('conflictOn on the key column or a unique column is not reported', () async {
      await items.save(Item(id: 1, name: 'n'), conflictOn: ['id']);
      await items.save(Item(code: 'q', name: 'n'), conflictOn: ['code']);
      expect(db.issues.where((i) => i.kind == FluentIssueKind.conflictOn), isEmpty);
    });
  });

  group('strategies', () {
    test('updateOnly and patch skip a row in the trash and leave it there', () async {
      final Item it = Item(id: 1, code: 'k', name: 'a');
      await items.save(it);
      await items.delete(it);
      expect((await items.save(Item(id: 1, name: 'b'), strategy: FluentSaveStrategy.updateOnly)).outcomes, [FluentRowOutcome.skipped]);
      expect((await items.save(Item(id: 1, name: 'b'), strategy: FluentSaveStrategy.patch)).outcomes, [FluentRowOutcome.skipped]);
      expect(await items.count(), 0);
      expect((await items.trash.find()).single.name, 'a');
    });

    test('upsert and insertOnly of a trashed key bring the row back; keys and unique values stay', () async {
      final Item it = Item(id: 1, code: 'k', name: 'a');
      await items.save(it);
      await items.delete(it);
      final FluentSaveResult r = await items.save(Item(id: 1, code: 'k', name: 'back'));
      expect(r.outcomes, [FluentRowOutcome.restored]);
      expect(await rows(), ['1:k:back:null:null']);
      await items.delete(it);
      expect((await items.save(Item(id: 1, code: 'k', name: 'again'), strategy: FluentSaveStrategy.insertOnly)).outcomes, [FluentRowOutcome.restored]);
      expect(await rows(), ['1:k:again:null:null']);
      expect(db.issues.where((i) => i.kind == FluentIssueKind.trashRevived), isNotEmpty);
    });
  });

  group('expiry', () {
    test('expired rows: updateOnly / patch skip them, insertOnly writes over them, upsert renews them', () async {
      await items.save(Item(id: 1, name: 'a', timeToLive: const Duration(hours: 1)));
      await items.save(Item(id: 2, name: 'b', timeToLive: const Duration(hours: 1)));
      await items.save(Item(id: 3, name: 'c', timeToLive: const Duration(hours: 1)));
      await items.save(Item(id: 4, name: 'd', timeToLive: const Duration(hours: 1)));
      await items.save(Item(id: 5, name: 'live'));
      db.clock.advance(const Duration(hours: 2));
      expect(await items.count(), 1);
      expect((await items.save(Item(id: 1, name: 'u'), strategy: FluentSaveStrategy.updateOnly)).outcomes, [FluentRowOutcome.skipped]);
      expect((await items.save(Item(id: 1, name: 'u'), strategy: FluentSaveStrategy.patch)).outcomes, [FluentRowOutcome.skipped]);
      expect(await items.count(), 1);
      final FluentSaveResult over = await items.save(Item(id: 2, name: 'over'), strategy: FluentSaveStrategy.insertOnly);
      expect(over.outcomes, [FluentRowOutcome.inserted]);
      expect((await items.findById(2))!.name, 'over');
      expect((await items.findById(2))!.createdAt!.toUtc(), t0.add(const Duration(hours: 2)), reason: 'written like a new row');
      expect((await items.save(Item(id: 3, name: 'up'))).outcomes, [FluentRowOutcome.updated]);
      expect((await items.findById(3))!.name, 'up');
      expect((await items.save(Item(id: 5, name: 'liveagain'), strategy: FluentSaveStrategy.insertOnly)).outcomes, [FluentRowOutcome.skipped]);
      expect((await items.findById(5))!.name, 'live');
    });

    test('a live row without timeToLive keeps a model-less expiry; an expired one becomes live again on upsert', () async {
      await items.save(Item(id: 1, name: 'a', timeToLive: const Duration(hours: 1)));
      db.clock.advance(const Duration(minutes: 30));
      await items.save(Item(id: 1, name: 'b'));
      db.clock.advance(const Duration(hours: 1));
      expect(await items.findById(1), isNull, reason: 'the stored expiry (an hour after the first save) is kept');
      await items.save(Item(id: 1, name: 'c'));
      expect((await items.findById(1))?.name, 'c', reason: 'an expired row is made live again by the save');
    });

    test('insertOnly over an expired row found by conflictOn writes it and reports the stored key', () async {
      await items.save(Item(id: 3, code: 'e', name: 'a', timeToLive: const Duration(hours: 1)));
      db.clock.advance(const Duration(hours: 2));
      final Item incoming = Item(code: 'e', name: 'fresh');
      expect((await items.save(incoming, strategy: FluentSaveStrategy.insertOnly, conflictOn: ['code'])).outcomes, [FluentRowOutcome.inserted]);
      expect(incoming.primaryKeyValue, 3);
      expect((await items.findById(3))!.name, 'fresh');
    });
  });

  group('typed errors', () {
    Matcher fails<E extends FluentException>(FluentErrorCode code, {String? message, String? hint}) => throwsA(
      isA<E>().having((e) => e.code, 'code', code).having((e) => e.message, 'message', message == null ? anything : contains(message)).having((e) => e.hint ?? '', 'hint', hint == null ? anything : contains(hint)),
    );

    test('a duplicate unique value, an empty NOT NULL column and a missing reference are typed constraint errors', () async {
      await items.save(Item(id: 1, code: 'dup'));
      await expectLater(items.save(Item(id: 2, code: 'dup')), fails<FluentConstraintException>(FluentErrorCode.uniqueViolation, message: 'items.code', hint: 'conflictOn'));
      await expectLater(stricts.save(Strict(id: 1)), fails<FluentConstraintException>(FluentErrorCode.notNullViolation, message: 'stricts.name', hint: 'defaultValue'));
      expect(await items.count(), 1);
      expect(await stricts.count(), 0);
    });

    test('a missing table names the table; a missing column names the column; a syntax error hints at quoting', () async {
      await expectLater(items.rawQuery('SELECT * FROM nope'), fails<FluentQueryException>(FluentErrorCode.noSuchTable, message: 'Table "nope" does not exist', hint: 'Check the table name'));
      await expectLater(items.find(where: FluentFilter.eq('nope', 1)), throwsA(isA<FluentQueryException>().having((e) => e.message, 'message', contains('no such column')).having((e) => e.hint ?? '', 'hint', contains('typo'))));
      await expectLater(items.find(where: const FluentFilter('name ==== 1')), throwsA(isA<FluentQueryException>().having((e) => e.hint ?? '', 'hint', contains('must be quoted'))));
      await expectLater(items.find(where: const FluentFilter('name = = 1 AND')), throwsA(isA<FluentQueryException>().having((e) => e.message, 'message', contains('rejected the statement'))));
      await items.execute('DROP TABLE "pairs"');
      await expectLater(pairs.find(), fails<FluentQueryException>(FluentErrorCode.noSuchTable, message: 'Table "pairs" does not exist', hint: 'Register the provider of "pairs"'));
    });
  });
}
