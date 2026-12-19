// A save of many owners with relations prepares their rows in slices too (the graph writer has its own preparation
// loop): 5 500 articles with comments were one 86 ms block of the UI isolate on a phone.
@Timeout(Duration(seconds: 30))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

int built = 0;

class Kid extends FluentStorable {
  Kid({this.id});
  final int? id;
  @override
  Map<String, dynamic> buildJson() => {'id': id};
}

class Parent extends FluentStorable with FluentRelations {
  Parent({this.id, this.kids});
  final int? id;
  final List<Kid>? kids;
  @override
  Map<String, dynamic> buildJson() {
    built++;
    return {'id': id};
  }

  @override
  List<FluentRelation> get relations => [FluentRelation.many<Parent, Kid>('kids', (p) => p.kids, orderBy: 'id')];
}

class KidProvider extends FluentProvider<Kid> {
  @override
  String get tableName => 'kids';
  @override
  Kid get modelSample => Kid();
  @override
  Kid fromJson(Map<String, dynamic> json) => Kid(id: json['id'] as int?);
}

class ParentProvider extends FluentProvider<Parent> {
  @override
  String get tableName => 'parents';
  @override
  Parent get modelSample => Parent();
  @override
  Parent fromJson(Map<String, dynamic> json) => Parent(id: json['id'] as int?, kids: (json['kids'] as List?)?.cast<Kid>());
}

void main() {
  setUpFluentTests();

  /// Whether an event-loop task ran while the owners were being prepared (some, not all, `buildJson` calls done).
  Future<bool> loopRanMidway(FluentConfig config, int rows) async {
    final ParentProvider parents = ParentProvider();
    final KidProvider kids = KidProvider();
    final FluentTestDb db = FluentTestDb(name: 'relation_write_slicing');
    await db.open([parents, kids], fluentConfig: config);
    built = 0;
    bool midway = false;
    bool done = false;
    void tick() {
      if (done) return;
      if (built > 0 && built < rows) midway = true;
      Timer.run(tick);
    }

    Timer.run(tick);
    await parents.saveAll([for (int i = 1; i <= rows; i++) Parent(id: i, kids: [Kid(id: i)])]);
    done = true;
    expect(await parents.count(), rows, reason: 'every owner is written');
    expect(await kids.count(), rows, reason: 'every child is written');
    final Parent? last = await parents.findById(rows);
    expect(last!.kids!.map((k) => k.id), [rows]);
    await db.close();
    return midway;
  }

  const FluentConfig tiny = FluentConfig(frameBudget: Duration(microseconds: 1));

  test('a long list of owners is prepared in slices: the event loop runs in the middle of it', () async {
    expect(await loopRanMidway(tiny, 2000), isTrue);
  });

  test('owners under sliceAfterRows are prepared in one go', () async {
    expect(await loopRanMidway(tiny, 299), isFalse);
  });

  test('exactly sliceAfterRows (300) owners already slice', () async {
    expect(await loopRanMidway(tiny, 300), isTrue);
  });

  test('sliceAfterRows: 0 turns slicing off', () async {
    expect(await loopRanMidway(const FluentConfig(sliceAfterRows: 0, frameBudget: Duration(microseconds: 1)), 2000), isFalse);
  });

  test('a save that fails late rolls every slice back', () async {
    final ParentProvider parents = ParentProvider();
    final KidProvider kids = KidProvider();
    final FluentTestDb db = FluentTestDb(name: 'relation_write_slicing_fail');
    await db.open([parents, kids], fluentConfig: tiny);
    final List<Parent> items = [for (int i = 1; i <= 1000; i++) Parent(id: i, kids: [Kid(id: i)]), _Broken()];
    await expectLater(parents.saveAll(items), throwsA(anything));
    expect(await parents.count(), 0);
    expect(await kids.count(), 0);
    await db.close();
  });
}

class _Broken extends Parent {
  _Broken() : super(id: 5000);
  @override
  Map<String, dynamic> buildJson() => throw StateError('broken model');
}
