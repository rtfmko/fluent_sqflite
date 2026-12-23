// The deprecated provider names fromCacheJson still works as an override; a provider without it and
// without fromJson fails with a typed error.
// ignore_for_file: deprecated_member_use
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/fluent_sqflite.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

class Item extends FluentStorable {
  Item({this.id, required this.name});

  final int? id;
  final String name;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};

  static Item fromJson(Map<String, dynamic> json) => Item(id: json['id'] as int?, name: json['name'] as String);
}

class OldNamesProvider extends FluentProvider<Item> {
  @override
  String get tableName => 'items';

  @override
  Item get modelSample => Item(name: '');

  @override
  Item fromCacheJson(Map<String, dynamic> json) => Item.fromJson(json);
}

class NoNamesProvider extends FluentProvider<Item> {
  @override
  String get tableName => 'items';

  @override
  Item get modelSample => Item(name: '');
}

void main() {
  setUpFluentTests();

  test('an override of the old name builds the models', () async {
    final OldNamesProvider items = OldNamesProvider();
    final FluentTestDb db = FluentTestDb();
    await db.open([items]);
    addTearDown(db.close);
    await items.save(Item(name: 'a'));

    expect((await items.find()).single.name, 'a');
  });

  test('a provider with neither name fails with a typed error', () async {
    final NoNamesProvider items = NoNamesProvider();
    final FluentTestDb db = FluentTestDb();
    await db.open([items]);
    addTearDown(db.close);
    await items.save(Item(name: 'a'));

    await expectLater(items.find(), throwsA(isA<FluentException>()));
  });
}
