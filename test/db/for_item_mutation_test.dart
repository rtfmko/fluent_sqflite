// Which provider a model instance goes to when it is saved through FluentDb (subtypes, several databases, no type given).
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

class Base extends FluentStorable {
  Base({this.id, this.name = ''});

  int? id;
  String name;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};
}

class Special extends Base {
  Special({super.id, super.name});
}

class Stranger extends FluentStorable {
  Stranger({this.id});

  int? id;

  @override
  Map<String, dynamic> buildJson() => {'id': id};
}

class BaseProvider extends FluentProvider<Base> {
  @override
  String get tableName => 'fi_bases';

  @override
  Base get modelSample => Base();

  @override
  Base fromCacheJson(Map<String, dynamic> json) => Base(id: json['id'] as int?, name: json['name'] as String? ?? '');
}

class SpecialProvider extends FluentProvider<Special> {
  @override
  String get tableName => 'fi_specials';

  @override
  Special get modelSample => Special();

  @override
  Special fromCacheJson(Map<String, dynamic> json) => Special(id: json['id'] as int?, name: json['name'] as String? ?? '');
}

void main() {
  setUpFluentTests();

  late FluentDbKey keyA;
  late FluentDbKey keyB;
  late BaseProvider baseA;
  late BaseProvider baseB;
  late SpecialProvider specialA;

  setUp(() async {
    await FluentDb.close();
    FluentDbInternals.reset();
    final int now = DateTime.now().microsecondsSinceEpoch;
    keyA = FluentDbKey('fi_a_$now');
    keyB = FluentDbKey('fi_b_$now');
    baseA = BaseProvider();
    baseB = BaseProvider();
    specialA = SpecialProvider();
    await FluentDb.init([
      FluentGroup(dbKey: keyA, providerList: [baseA, specialA], inMemory: true),
      FluentGroup(dbKey: keyB, providerList: [baseB], inMemory: true),
    ]);
  });

  tearDown(() async {
    await FluentDb.close();
    FluentDbInternals.reset();
  });

  test('a subtype held in a variable of its base type goes to its own table of the database asked for', () async {
    await FluentDb.save<Base>(Special(name: 's'), dbKey: keyA);
    expect(await specialA.count(), 1);
    expect(await baseA.count(), 0);
  });

  test('a subtype that has no table in the database asked for is saved by the provider of the base type there', () async {
    await FluentDb.save<Base>(Special(name: 's'), dbKey: keyB);
    expect(await baseB.count(), 1, reason: 'the table of the subtype is in the other database');
    expect(await specialA.count(), 0);
    await FluentDb.saveAll<Base>([Special(name: 's2'), Base(name: 'b')], dbKey: keyB);
    expect(await baseB.count(), 3);
  });

  test('a model of a type no provider serves fails with a typed error naming the type, also when no type is given', () async {
    await expectLater(
      FluentDb.save<FluentStorable>(Stranger(), dbKey: keyA),
      throwsA(isA<FluentException>().having((e) => e.message, 'message', contains('Stranger'))),
    );
    await expectLater(
      FluentDb.save<Stranger>(Stranger(), dbKey: keyA),
      throwsA(isA<FluentException>().having((e) => e.message, 'message', contains('Stranger'))),
    );
    expect(await FluentDb.save<FluentStorable>(Special(name: 'x'), dbKey: keyA).then((r) => r.outcomes), hasLength(1), reason: 'without a type the runtime type decides');
    expect(await specialA.count(), 1);
  });
}
