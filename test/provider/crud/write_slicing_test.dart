// Saving a long list prepares its rows in slices (the UI isolate gets the event loop between them), like the mapping
// of a long read: 100 000 models were one 800 ms block on a phone.
@Timeout(Duration(seconds: 30))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

int built = 0;

class Slice extends FluentStorable {
  Slice({this.id});
  final int? id;
  @override
  Map<String, dynamic> buildJson() {
    built++;
    return {'id': id};
  }
}

class SliceProvider extends FluentProvider<Slice> {
  @override
  String get tableName => 'slices';
  @override
  Slice get modelSample => Slice();
  @override
  Slice fromJson(Map<String, dynamic> json) => Slice(id: json['id'] as int?);
}

class Auto extends FluentStorable {
  Auto({this.id, this.tag = ''});
  int? id;
  final String tag;
  @override
  Map<String, dynamic> buildJson() => {'id': id, 'tag': tag};
}

class AutoProvider extends FluentProvider<Auto> {
  @override
  String get tableName => 'autos';
  @override
  Auto get modelSample => Auto();
  @override
  Auto fromJson(Map<String, dynamic> json) => Auto(id: json['id'] as int?, tag: json['tag'] as String);
}

void main() {
  setUpFluentTests();

  /// Whether an event-loop task ran while the models were being built (some, not all, `buildJson` calls done).
  Future<bool> loopRanMidway(FluentConfig config, int rows) async {
    final SliceProvider p = SliceProvider();
    final FluentTestDb db = FluentTestDb(name: 'write_slicing');
    await db.open([p], fluentConfig: config);
    built = 0;
    bool midway = false;
    bool done = false;
    void tick() {
      if (done) return;
      if (built > 0 && built < rows) midway = true;
      Timer.run(tick);
    }

    Timer.run(tick);
    await p.saveAll([for (int i = 1; i <= rows; i++) Slice(id: i)]);
    done = true;
    expect(await p.count(), rows, reason: 'every row is written');
    await db.close();
    return midway;
  }

  const FluentConfig tiny = FluentConfig(frameBudget: Duration(microseconds: 1));

  test('a long list is prepared in slices: the event loop runs in the middle of it', () async {
    expect(await loopRanMidway(tiny, 2000), isTrue);
  });

  test('a list under sliceAfterRows is prepared in one go', () async {
    expect(await loopRanMidway(tiny, 299), isFalse);
  });

  test('sliceAfterRows: 0 turns slicing off', () async {
    expect(await loopRanMidway(const FluentConfig(sliceAfterRows: 0, frameBudget: Duration(microseconds: 1)), 2000), isFalse);
  });

  test('exactly sliceAfterRows (300) rows already slice', () async {
    expect(await loopRanMidway(tiny, 300), isTrue);
  });

  test('the rows written are the same sliced or not (order, count, values)', () async {
    final SliceProvider p = SliceProvider();
    final FluentTestDb db = FluentTestDb(name: 'write_slicing_same');
    await db.open([p], fluentConfig: tiny);
    await p.saveAll([for (int i = 1; i <= 1000; i++) Slice(id: i)]);
    await p.saveAll([for (int i = 500; i <= 1500; i++) Slice(id: i)]); // 501 updates, 500 inserts
    expect((await p.find(orderBy: 'id')).map((s) => s.id), [for (int i = 1; i <= 1500; i++) i]);
    await db.close();
  });

  group('the statements of a long save are sent in slices', () {
    late FluentTestDb db;
    late AutoProvider autos;
    setUp(() async {
      db = FluentTestDb(name: 'write_slicing_batch');
      autos = AutoProvider();
      await db.open([autos], fluentConfig: tiny);
    });
    tearDown(() => db.close());

    test('generated keys of a sliced insert come back in item order', () async {
      final List<Auto> items = [for (int i = 1; i <= 1500; i++) Auto(tag: 't$i')];
      await autos.saveAll(items);
      expect(items.map((a) => a.primaryKeyValue), [for (int i = 1; i <= 1500; i++) i]);
      expect((await autos.findById(777))!.tag, 't777');
    });

    test('updated rows of a sliced update are counted, a missing row is inserted by an upsert', () async {
      await autos.saveAll([for (int i = 1; i <= 800; i++) Auto(id: i, tag: 'a')]);
      final List<Auto> second = [for (int i = 1; i <= 1200; i++) Auto(id: i, tag: 'b')];
      await autos.saveAll(second);
      expect(await autos.count(), 1200);
      expect((await autos.find(where: FluentFilter.eq('tag', 'b'))).length, 1200);
    });

    test('a failure in a late slice rolls back the slices already sent', () async {
      // An item whose buildJson throws after 1 200 good ones: the transaction of the call is rolled back as a whole.
      final List<Auto> items = [for (int i = 1; i <= 1200; i++) Auto(id: i, tag: 't'), _Bad()];
      await expectLater(autos.saveAll(items), throwsA(anything));
      expect(await autos.count(), 0);
    });
  });
}
class _Bad extends Auto {
  _Bad() : super(id: 5000);
  @override
  Map<String, dynamic> buildJson() => throw StateError('broken model');
}
