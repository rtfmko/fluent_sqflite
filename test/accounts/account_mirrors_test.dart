// `account:` on the mirrors of the FluentDb calls: the provider calls, the model extensions and the FluentAccountDb
// handle run in that account's database without switching the active one; shared tables ignore it.
@Timeout(Duration(seconds: 20))
library;

import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// A row of an account's data.
class Item extends FluentStorable {
  Item({this.id, required this.title});

  final int? id;
  final String title;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title};
}

class ItemProvider extends FluentProvider<Item> {
  @override
  String get tableName => 'items';

  @override
  Item get modelSample => Item(title: '');

  @override
  Item fromCacheJson(Map<String, dynamic> json) => Item(id: json['id'] as int?, title: json['title'] as String);
}

/// Shared data (nobody's in particular).
class Product extends FluentStorable {
  Product({this.id, required this.name});

  final int? id;
  final String name;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};
}

class ProductProvider extends FluentProvider<Product> {
  @override
  String get tableName => 'products';

  @override
  Product get modelSample => Product(name: '');

  @override
  Product fromCacheJson(Map<String, dynamic> json) => Product(id: json['id'] as int?, name: json['name'] as String);
}

Matcher failsWith<T extends FluentException>(FluentErrorCode code) => throwsA(isA<T>().having((e) => e.code, 'code', code));

Future<List<String>> titles(String account) async => [for (final Item i in await FluentDb.find<Item>(account: account, orderBy: 'id')) i.title];

void main() {
  setUpFluentTests();

  setUp(() async {
    await FluentDb.init([
      FluentGroup.account(name: 'user', providers: [ItemProvider.new]),
      FluentGroup(dbKey: FluentDbKey('catalog'), providerList: [ProductProvider()]),
    ]);
    await FluentDb.signIn('a');
    await FluentDb.signIn('b'); // b is active
  });

  tearDown(() async {
    await FluentDb.close();
    FluentDbInternals.reset();
    final Directory dir = Directory(await getDatabasesPath());
    if (dir.existsSync()) {
      for (final FileSystemEntity f in dir.listSync()) {
        if (f is File) f.deleteSync();
      }
    }
  });

  group('provider calls', () {
    test('save and reads with account: reach that account only', () async {
      final FluentProvider<Item> items = FluentDb.providerOf<Item>();
      await items.save(Item(title: 'one'), account: 'a');
      await items.saveAll([Item(title: 'two'), Item(title: 'three')], account: 'a');
      expect(await titles('a'), ['one', 'two', 'three']);
      expect(await titles('b'), isEmpty);
      expect(await items.count(), 0, reason: 'without account: the active one');
      expect(await items.count(account: 'a'), 3);
      expect(await items.find(account: 'a', limit: 1, orderBy: 'id'), hasLength(1));
      expect((await items.findById(1, account: 'a'))?.title, 'one');
      expect(await items.exists(1, account: 'a'), isTrue);
      expect(await items.exists(1), isFalse);
      expect(await items.pluck<String>('title', account: 'a', orderBy: 'id'), ['one', 'two', 'three']);
    });

    test('updates and deletes with account: reach that account only', () async {
      final FluentProvider<Item> items = FluentDb.providerOf<Item>();
      await items.save(Item(title: 'x'), account: 'a');
      await items.save(Item(title: 'x'));
      expect(await items.updateWhere(FluentFilter.eq('title', 'x'), {'title': 'y'}, account: 'a'), 1);
      expect(await titles('a'), ['y']);
      expect(await titles('b'), ['x']);
      expect(await items.deleteWhere(FluentFilter.eq('title', 'y'), account: 'a'), 1);
      expect(await items.deleteById(1, account: 'a'), 0);
      expect(await titles('a'), isEmpty);
      expect(await titles('b'), ['x']);
    });

    test('a call without account keeps its order against the calls before it', () async {
      final FluentProvider<Item> items = FluentDb.providerOf<Item>();
      final Future<FluentSaveResult> first = items.save(Item(title: 'first'));
      final Future<int> counted = items.count();
      await first;
      expect(await counted, anyOf(0, 1));
      expect(await items.count(), 1);
    });

    test('watch with account: emits that account\'s rows', () async {
      final FluentProvider<Item> items = FluentDb.providerOf<Item>();
      await items.save(Item(title: 'seen'), account: 'a');
      final List<Item> first = await items.watch(account: 'a').first;
      expect(first.map((i) => i.title), ['seen']);
      expect(await items.watch().first, isEmpty);
      expect((await items.watchById(1, account: 'a').first)?.title, 'seen');
    });
  });

  group('model extensions', () {
    test('save, update, delete and exists with account:', () async {
      final Item item = Item(title: 'mine');
      await item.save(account: 'a');
      expect(await titles('a'), ['mine']);
      expect(await titles('b'), isEmpty);
      final Item stored = (await FluentDb.findFirst<Item>(account: 'a'))!;
      expect(await stored.exists(account: 'a'), isTrue);
      expect(await stored.exists(), isFalse);
      expect((await stored.refresh(account: 'a'))?.title, 'mine');
      expect(await stored.delete(account: 'a'), 1);
      expect(await titles('a'), isEmpty);
    });

    test('saveAll on a collection with account:', () async {
      await [Item(title: 'p'), Item(title: 'q')].saveAll(account: 'a');
      expect(await titles('a'), ['p', 'q']);
      expect(await titles('b'), isEmpty);
    });
  });

  group('FluentDb.of handle', () {
    test('calls run in the handle\'s account', () async {
      final FluentAccountDb a = FluentDb.of('a');
      await a.save(Item(title: 'one'));
      await a.saveAll([Item(title: 'two')]);
      expect(await a.count<Item>(), 2);
      expect(await FluentDb.count<Item>(), 0);
      expect((await a.findFirst<Item>(orderBy: 'id'))?.title, 'one');
      expect(await a.exists<Item>(1), isTrue);
      expect(await a.deleteWhere<Item>(FluentFilter.eq('title', 'one')), 1);
      expect((await a.watch<Item>().first).map((i) => i.title), ['two']);
      expect(await a.transaction<int>(() => a.count<Item>()), 1);
    });
  });

  group('edges', () {
    test('a shared table ignores account:', () async {
      await Product(name: 'shared').save(account: 'a');
      expect(await FluentDb.count<Product>(account: 'b'), 1);
      expect(await FluentDb.providerOf<Product>().count(account: 'a'), 1);
      expect(await FluentDb.of('b').count<Product>(), 1);
    });

    test('an unknown account fails with unknownAccount', () async {
      final FluentProvider<Item> items = FluentDb.providerOf<Item>();
      await expectLater(items.find(account: 'nobody'), failsWith<FluentConfigException>(FluentErrorCode.unknownAccount));
      await expectLater(Item(title: 'x').save(account: 'nobody'), failsWith<FluentConfigException>(FluentErrorCode.unknownAccount));
      await expectLater(items.watch(account: 'nobody').first, failsWith<FluentConfigException>(FluentErrorCode.unknownAccount));
      await expectLater(FluentDb.of('nobody').count<Item>(), failsWith<FluentConfigException>(FluentErrorCode.unknownAccount));
    });

    test('an empty account fails with invalidArgument', () async {
      final FluentProvider<Item> items = FluentDb.providerOf<Item>();
      await expectLater(items.count(account: ''), failsWith<FluentArgumentException>(FluentErrorCode.invalidArgument));
      await expectLater(Item(title: 'x').save(account: ''), failsWith<FluentArgumentException>(FluentErrorCode.invalidArgument));
      await expectLater(items.watch(account: '').first, failsWith<FluentArgumentException>(FluentErrorCode.invalidArgument));
    });

    test('a signed-out account opens again and shows its kept rows', () async {
      final FluentProvider<Item> items = FluentDb.providerOf<Item>();
      await items.save(Item(title: 'kept'), account: 'a');
      await FluentDb.signOut(account: 'a', data: FluentAccountData.keep);
      expect(await items.find(account: 'a'), hasLength(1));
      expect((await FluentDb.of('a').findAll<Item>()).single.title, 'kept');
      expect(await FluentDb.find<Item>(), isEmpty, reason: 'b stays active and empty');
    });
  });
}
