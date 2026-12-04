// Mutation-driven tests of field updates (updateById / updateWhere): type tags of dynamic columns, stored-value
// checks, computed updates, library columns, generated keys taken back on rollback.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

/// `v` and `w` are integer columns without a value kind: a bool or DateTime stored in them is tagged in the metadata.
class Flex extends FluentStorable with FluentTimestamps {
  Flex({this.id, this.v, this.w, this.qty = 0, this.flag = false, this.label = ''});

  int? id;
  Object? v;
  Object? w;
  int qty;
  bool flag;
  String label;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'v': v, 'w': w, 'qty': qty, 'flag': flag, 'label': label};

  @override
  List<FluentDbColumn> get tableSchema => [
    FluentDbColumn.integer('id'),
    FluentDbColumn.integer('v'),
    FluentDbColumn.integer('w'),
    FluentDbColumn.integer('qty'),
    FluentDbColumn.boolean('flag'),
    FluentDbColumn.text('label'),
  ];
}

class FlexProvider extends FluentProvider<Flex> {
  @override
  String get tableName => 'flex';

  @override
  Flex get modelSample => Flex();

  @override
  Flex fromCacheJson(Map<String, dynamic> json) => Flex(id: json['id'] as int?, v: json['v'], w: json['w'], qty: json['qty'] as int? ?? 0, flag: json['flag'] as bool? ?? false, label: json['label'] as String? ?? '');
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late FlexProvider flex;
  final DateTime t0 = DateTime.utc(2026, 3, 1, 12);
  final DateTime d1 = DateTime.utc(2020, 1, 2, 3, 4, 5);

  setUp(() async {
    db = FluentTestDb(name: 'fu_${DateTime.now().microsecondsSinceEpoch}');
    db.clock.set(t0);
    flex = FlexProvider();
    await db.open([flex]);
  });

  tearDown(() => db.close());

  Matcher argError([String? text]) => throwsA(isA<FluentArgumentException>().having((e) => '${e.message} ${e.hint}', 'text', text == null ? anything : contains(text)));

  Future<Object?> v(int id) async => (await flex.findById(id))!.v;
  Future<Object?> w(int id) async => (await flex.findById(id))!.w;

  group('type tags of updated fields', () {
    test('a typed value written by updateById reads back typed; a plain one replaces the tag', () async {
      await flex.save(Flex(id: 1, v: true, w: true));
      expect(await v(1), true);
      await flex.updateById(1, {'v': d1});
      expect((await v(1) as DateTime).toUtc(), d1);
      expect(await w(1), true, reason: 'the tag of w is kept');
      await flex.updateById(1, {'v': 5});
      expect(await v(1), 5, reason: 'no stale DateTime tag');
      expect(await w(1), true);
      await flex.updateById(1, {'v': false, 'w': 7});
      expect(await v(1), false);
      expect(await w(1), 7);
    });

    test('updating an untagged column keeps the tags of the others and does not invent tags', () async {
      await flex.save(Flex(id: 1, v: true, w: d1, label: 'a'));
      await flex.updateById(1, {'label': 'b', 'qty': 4});
      final Flex f = (await flex.findById(1))!;
      expect([f.v, (f.w as DateTime).toUtc(), f.label, f.qty], [true, d1, 'b', 4]);
      await flex.updateById(1, {'w': null});
      expect((await flex.findById(1))!.w, isNull);
      expect(await v(1), true);
    });

    test('updating a column to a plain value in rows that carry other tags only', () async {
      await flex.saveAll([Flex(id: 1, v: 1, w: true), Flex(id: 2, v: 2)]);
      await flex.updateWhere(FluentFilter.empty, {'v': true});
      expect(await v(1), true);
      expect(await v(2), true);
      expect(await w(1), true);
      await flex.updateWhere(FluentFilter.empty, {'v': 9});
      expect(await v(1), 9);
      expect(await v(2), 9);
      expect(await w(1), true);
    });
  });

  group('checks', () {
    test('text that is no number is refused for a numeric column, numeric text is stored as a number', () async {
      await flex.save(Flex(id: 1, qty: 1));
      await expectLater(flex.updateById(1, {'qty': 'abc'}), argError('qty'));
      await expectLater(flex.updateWhere(FluentFilter.empty, {'qty': '1.5x'}), argError());
      expect((await flex.findById(1))!.qty, 1);
      expect(await flex.updateById(1, {'qty': '12'}), 1);
      expect((await flex.findById(1))!.qty, 12);
    });
  });

  group('computed updates', () {
    test('increment of a text / bool column and toggle of a number are refused with the column type', () async {
      await flex.save(Flex(id: 1));
      await expectLater(flex.updateById(1, {'label': FluentUpdate.increment()}), argError('is text'));
      await expectLater(flex.updateById(1, {'flag': FluentUpdate.increment()}), argError('is boolean'));
      await expectLater(flex.updateById(1, {'qty': FluentUpdate.toggle}), argError('needs a bool column'));
      await expectLater(flex.updateById(1, {'label': FluentUpdate.toggle}), argError('is text'));
      await expectLater(flex.updateById(1, {'qty': FluentUpdate.increment(double.infinity)}), argError());
      await expectLater(flex.updateById(1, {'qty': FluentUpdate.increment(double.nan)}), argError());
    });
  });

  group('generated keys', () {
    test('a key replaced by conflictOn inside a rolled back transaction is restored on the model', () async {
      await flex.save(Flex(id: 5, label: 'k'));
      final Flex incoming = Flex(id: 9, label: 'k');
      await expectLater(
        FluentDb.transaction(() async {
          await flex.save(incoming, conflictOn: ['label']);
          expect(incoming.primaryKeyValue, 5);
          throw StateError('abort');
        }),
        throwsA(anything),
      );
      expect(incoming.primaryKeyValue, 9);
    });
  });
}
