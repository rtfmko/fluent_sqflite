// Mutation-driven tests of values going into filters and rows: long lists (temporary tables) around the argument
// limit, concurrent reads that must not share a result, lone surrogates and numeric text, NaN, keys.
@Timeout(Duration(seconds: 30))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

class Row extends FluentStorable {
  Row({this.id, this.grp = 0, this.title = '', this.qty = 0, this.score = 0});

  int? id;
  int grp;
  String title;
  int qty;
  double score;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'grp': grp, 'title': title, 'qty': qty, 'score': score};

  @override
  List<FluentDbColumn> get tableSchema => [
    FluentDbColumn.integer('id'),
    FluentDbColumn.integer('grp'),
    FluentDbColumn.text('title'),
    FluentDbColumn.integer('qty'),
    FluentDbColumn(name: 'score', type: FluentDbDataType.real),
  ];
}

class RowProvider extends FluentProvider<Row> {
  @override
  String get tableName => 'rows';

  @override
  Row get modelSample => Row();

  @override
  Row fromCacheJson(Map<String, dynamic> json) => Row(id: json['id'] as int?, grp: json['grp'] as int? ?? 0, title: json['title'] as String? ?? '', qty: json['qty'] as int? ?? 0, score: (json['score'] as num?)?.toDouble() ?? 0);
}

class Cell extends FluentStorable {
  Cell(this.a, this.b);

  int a;
  String b;

  @override
  List<FluentDbColumn> get primaryKeys => [FluentDbColumn.integer('a'), FluentDbColumn.text('b')];

  @override
  Map<String, dynamic> buildJson() => {'a': a, 'b': b};

  @override
  List<FluentDbColumn> get tableSchema => [FluentDbColumn.integer('a'), FluentDbColumn.text('b')];
}

class CellProvider extends FluentProvider<Cell> {
  @override
  String get tableName => 'cells';

  @override
  Cell get modelSample => Cell(0, '');

  @override
  Cell fromCacheJson(Map<String, dynamic> json) => Cell(json['a'] as int, json['b'] as String);
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late RowProvider rows;
  late CellProvider cells;
  const int max = FluentFilterInternals.maxListArguments;

  setUp(() async {
    db = FluentTestDb(name: 'fv_${DateTime.now().microsecondsSinceEpoch}');
    rows = RowProvider();
    cells = CellProvider();
    await db.open([rows, cells]);
  });

  tearDown(() => db.close());

  Matcher argError([String? text]) => throwsA(isA<FluentArgumentException>().having((e) => '${e.message} ${e.hint}', 'text', text == null ? anything : contains(text)));

  Future<void> seed(int n) => rows.saveAll([for (int i = 1; i <= n; i++) Row(id: i, grp: i % 3, title: 't$i', qty: i)]);

  List<int?> ids(List<Row> l) => [for (final Row r in l) r.id];

  group('long lists', () {
    test('long lists work in writes, aggregates and watches', () async {
      await seed(20);
      final List<int> list = [for (int i = 1; i <= max + 5; i++) i <= 5 ? i : 7000 + i];
      expect(await rows.updateWhere(FluentFilter.inList('id', list), {'title': 'low'}), 5);
      expect(await rows.sum('qty', where: FluentFilter.notInList('id', list)), (6 + 20) * 15 ~/ 2);
      expect((await rows.aggregate(values: {'n': const FluentAggregate.count()}, where: FluentFilter.inList('id', list))).single['n'], 5);
      expect(await rows.deleteWhere(FluentFilter.ids(list)), 5);
      expect(await rows.count(), 15);
      final List<int> seen = [];
      final sub = rows.watch(where: FluentFilter.notInList('id', list)).listen((l) => seen.add(l.length));
      await db.settle();
      expect(seen, [15]);
      await sub.cancel();
    });

    test('the temporary tables of long lists are gone when the call is done, also after a rollback and an error', () async {
      await seed(10);
      final List<int> list = [for (int i = 1; i <= max + 5; i++) i <= 5 ? i : 7000 + i];
      Future<List<Object?>> leftovers() async => [for (final Map<String, dynamic> r in await rows.rawQuery("SELECT name FROM sqlite_temp_master WHERE name LIKE '__fluent_list_%'")) r['name']];
      await rows.find(where: FluentFilter.inList('id', list));
      await rows.count(where: FluentFilter.notInList('id', list));
      await rows.aggregate(values: {'n': const FluentAggregate.count()}, where: FluentFilter.ids(list));
      await rows.updateWhere(FluentFilter.inList('id', list), {'title': 'x'});
      expect(await leftovers(), isEmpty);
      await expectLater(
        FluentDb.transaction(() async {
          await rows.deleteWhere(FluentFilter.inList('id', list));
          throw StateError('abort');
        }),
        throwsA(anything),
      );
      expect(await rows.count(), 10, reason: 'rolled back');
      await expectLater(rows.find(where: FluentFilter.inList('id', list), orderBy: 'nope; x'), argError());
      expect(await leftovers(), isEmpty);
      // the same list again after the tables were dropped
      expect(await rows.count(where: FluentFilter.inList('id', list)), 5);
    });

    test('reads that run together with different long lists each get their own result', () async {
      await seed(30);
      final List<int> a = [for (int i = 1; i <= max + 5; i++) i <= 10 ? i : 5000 + i];
      final List<int> b = [for (int i = 1; i <= max + 5; i++) i > 10 && i <= 20 ? i : 6000 + i];
      final Future<List<Row>> fa = rows.find(where: FluentFilter.inList('id', a), orderBy: 'id');
      final Future<List<Row>> fb = rows.find(where: FluentFilter.inList('id', b), orderBy: 'id');
      final Future<List<Row>> fn = rows.find(where: FluentFilter.notInList('id', a), orderBy: 'id');
      final Future<int> ca = rows.count(where: FluentFilter.inList('id', a));
      final Future<int> cn = rows.count(where: FluentFilter.notInList('id', a));
      expect(ids(await fa), [for (int i = 1; i <= 10; i++) i]);
      expect(ids(await fb), [for (int i = 11; i <= 20; i++) i]);
      expect(ids(await fn).length, 20);
      expect([await ca, await cn], [10, 20]);
    });

    test('long key lists of a composite key table', () async {
      await cells.saveAll([for (int i = 1; i <= 10; i++) Cell(i, 'b$i')]);
      final List<FluentKey> keys = [for (int i = 1; i <= max; i++) FluentKey({'a': i <= 10 && i.isEven ? i : 4000 + i, 'b': i <= 10 && i.isEven ? 'b$i' : 'none'})];
      expect([for (final Cell c in await cells.find(where: FluentFilter.ids(keys), orderBy: 'a')) c.a], [2, 4, 6, 8, 10]);
      expect(await cells.deleteWhere(FluentFilter.ids(keys)), 5);
      expect(await cells.count(), 5);
      final List<FluentKey> few = [FluentKey({'a': 1, 'b': 'b1'}), FluentKey({'a': 3, 'b': 'b3'}), FluentKey({'a': 3, 'b': 'wrong'})];
      expect([for (final Cell c in await cells.findByIds(few)) c.a], [1, 3]);
    });
  });

  group('values that SQLite would silently change', () {
    test('a lone surrogate is refused with the column name, a valid pair is stored', () async {
      await rows.save(Row(id: 1, title: 'ok \u{1F600} end'));
      expect((await rows.findById(1))!.title, 'ok \u{1F600} end');
      for (final String bad in ['\uD800', 'a\uDBFF', '\uDBFFb', '\uDC00', '\uDFFF', 'x\uD800y', '\uD800\uD800', '\uDC00\uD800']) {
        await expectLater(rows.save(Row(id: 2, title: bad)), argError('title'), reason: bad.codeUnits.toString());
        await expectLater(rows.updateById(1, {'title': bad}), argError('lone UTF-16 surrogate'), reason: bad.codeUnits.toString());
      }
      for (final String good in ['퟿', '', '􏰀', '􏿿', '𐀀', '𐏿', '😀😀']) {
        await rows.save(Row(id: 3, title: good));
        expect((await rows.findById(3))!.title, good, reason: good.codeUnits.toString());
      }
      expect(await rows.count(), 2);
      expect((await rows.findById(1))!.title, 'ok \u{1F600} end');
    });

    test('text in a numeric column must be a number; the message names the column and its type', () async {
      await rows.save(Row(id: 1));
      await expectLater(rows.updateById(1, {'qty': 'abc'}), argError('INTEGER'));
      await expectLater(rows.updateById(1, {'score': 'abc'}), argError('REAL'));
      await expectLater(rows.updateById(1, {'qty': '99999999999999999999'}), argError('qty'));
      await rows.updateById(1, {'qty': ' 7 ', 'score': '2.5e1'});
      final Row r = (await rows.findById(1))!;
      expect([r.qty, r.score], [7, 25.0]);
    });
  });

  group('keys', () {
    test('a composite key is found by a FluentKey, a map-like key with other columns is refused', () async {
      await cells.saveAll([Cell(1, 'x'), Cell(2, 'y')]);
      expect((await cells.findById(FluentKey({'a': 2, 'b': 'y'})))!.a, 2);
      expect(await cells.exists(FluentKey({'a': 2, 'b': 'x'})), isFalse);
      await expectLater(cells.findById(FluentKey({'a': 2})), argError());
      await expectLater(cells.findById(FluentKey({'a': 2, 'b': 'y', 'c': 1})), argError());
      await expectLater(cells.findById(FluentKey({'a': 2, 'c': 'y'})), argError());
      await expectLater(cells.findById(5), argError());
      expect(FluentKey({'a': 1, 'b': 'x'}) == FluentKey({'b': 'x', 'a': 1}), isTrue);
      expect(FluentKey({'a': 1, 'b': 'x'}) == FluentKey({'a': 1, 'b': 'y'}), isFalse);
    });
  });
}
