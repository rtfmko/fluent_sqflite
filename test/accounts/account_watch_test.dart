// Watches of account group tables: a watch without `account:` follows the active account (emits the new account's
// result at once on a switch, silent while nobody is signed in); a watch with `account:` is pinned (silent while that
// account is closed, goes on when it opens, ends with accountRemoved when it is deleted).
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';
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

/// Everything a stream emitted: values (as a short string) and error codes.
class Recorder<T> {
  Recorder(Stream<T> stream, String Function(T value) show) {
    sub = stream.listen((v) => events.add(show(v)), onError: (Object e) => events.add('error:${e is FluentException ? e.code.name : e}'), onDone: () => events.add('done'));
  }

  final List<String> events = [];
  // ignore: cancel_subscriptions, every test cancels it (sub.cancel) or the stream ends
  late final StreamSubscription<T> sub;

  /// Waits until [events] has [n] entries (fails the test after 3 s), then lets late events arrive.
  Future<void> waitFor(int n) async {
    for (int i = 0; i < 300 && events.length < n; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await settle();
  }
}

/// Lets the queued calls, watch frames and their queries run (like `FluentTestDb.settle`, for databases opened by
/// accounts).
Future<void> settle() async {
  for (int round = 0; round < 3; round++) {
    await FluentEngine().whenIdle(const Duration(seconds: 5));
    await Future<void>.delayed(const Duration(milliseconds: 20)); // one watch frame (16 ms)
    for (int i = 0; i < 3; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }
}

String titles(List<Item> items) => items.map((i) => i.title).join(',');

void main() {
  setUpFluentTests();

  setUp(() async {
    await FluentDb.init([
      FluentGroup.account(name: 'user', providers: [ItemProvider.new]),
      FluentGroup(dbKey: FluentDbKey('catalog'), providerList: [ProductProvider()]),
    ]);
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

  group('following the active account', () {
    test('a switch emits the new account\'s rows at once, an empty list too', () async {
      await FluentDb.signIn('a');
      await FluentDb.save(Item(title: 'a1'));
      await FluentDb.signIn('b');
      await FluentDb.switchTo('a');
      final Recorder<List<Item>> r = Recorder(FluentDb.watch<Item>(orderBy: 'id'), titles);
      await r.waitFor(1);
      expect(r.events, ['a1']);
      await FluentDb.switchTo('b');
      await r.waitFor(2);
      expect(r.events, ['a1', ''], reason: 'b has no rows: the old rows are replaced by an empty list');
      await FluentDb.save(Item(title: 'b1'));
      await r.waitFor(3);
      expect(r.events.last, 'b1');
      await r.sub.cancel();
    });

    test('changes of the account switched away from are not emitted', () async {
      await FluentDb.signIn('a');
      await FluentDb.signIn('b');
      final Recorder<List<Item>> r = Recorder(FluentDb.watch<Item>(), titles);
      await r.waitFor(1);
      await FluentDb.switchTo('a');
      await r.waitFor(2);
      final int before = r.events.length;
      await FluentDb.save(Item(title: 'b-late'), account: 'b');
      await settle();
      expect(r.events.length, before, reason: 'the watch reads a now; b is not watched');
      await FluentDb.save(Item(title: 'a1'));
      await r.waitFor(before + 1);
      expect(r.events.last, 'a1');
      await r.sub.cancel();
    });

    test('silent while nobody is signed in, starts at sign-in', () async {
      final Recorder<List<Item>> r = Recorder(FluentDb.watch<Item>(), titles);
      await settle();
      expect(r.events, isEmpty, reason: 'no error, no value: nobody is signed in');
      await FluentDb.signIn('a');
      await r.waitFor(1);
      expect(r.events, ['']);
      await r.sub.cancel();
    });

    test('sign-out of the active account: one empty list (no error), then silent; the next sign-in emits fresh', () async {
      await FluentDb.signIn('a');
      await FluentDb.save(Item(title: 'a1'));
      final Recorder<List<Item>> r = Recorder(FluentDb.watch<Item>(), titles);
      await r.waitFor(1);
      await FluentDb.signOut(data: FluentAccountData.keep);
      await r.waitFor(2);
      expect(r.events, ['a1', ''], reason: "the old user's rows do not stay on screen");
      await FluentDb.save(Item(title: 'a2'), account: 'a');
      await settle();
      expect(r.events, ['a1', ''], reason: 'silent while nobody is signed in');
      await FluentDb.signIn('b');
      await r.waitFor(3);
      expect(r.events, ['a1', '', '']);
      await FluentDb.switchTo('a');
      await r.waitFor(4);
      expect(r.events.last, 'a1,a2', reason: 'a was closed by the sign-out and opens again');
      await r.sub.cancel();
    });

    test('removing the active account leaves the watch silent, without an error', () async {
      await FluentDb.signIn('a');
      final Recorder<List<Item>> r = Recorder(FluentDb.watch<Item>(), titles);
      await r.waitFor(1);
      await FluentDb.removeAccount('a');
      await r.waitFor(2);
      expect(r.events, ['', '']);
      await FluentDb.signIn('b');
      await r.waitFor(3);
      expect(r.events, ['', '', '']);
      await r.sub.cancel();
    });

    test('fast switches back and forth end on the last account, one value per switch at most', () async {
      await FluentDb.signIn('a');
      await FluentDb.save(Item(title: 'a1'));
      await FluentDb.signIn('b');
      await FluentDb.save(Item(title: 'b1'));
      final Recorder<List<Item>> r = Recorder(FluentDb.watch<Item>(), titles);
      await r.waitFor(1);
      final List<Future<void>> switches = [for (int i = 0; i < 6; i++) FluentDb.switchTo(i.isEven ? 'a' : 'b')];
      await Future.wait(switches);
      await FluentDb.switchTo('a');
      await settle();
      expect(r.events.last, 'a1');
      expect(r.events.length, lessThanOrEqualTo(1 + 7));
      expect(r.events.where((e) => e.startsWith('error')), isEmpty);
      await r.sub.cancel();
    });

    test('watchById and watchValue follow too', () async {
      await FluentDb.signIn('a');
      await FluentDb.save(Item(title: 'a1'));
      await FluentDb.signIn('b');
      await FluentDb.save(Item(title: 'b1'));
      await FluentDb.save(Item(title: 'b2'));
      final Recorder<Item?> byId = Recorder(FluentDb.watchById<Item>(1), (i) => i?.title ?? 'null');
      final Recorder<int> count = Recorder(FluentDb.watchValue<Item, int>(() => FluentDb.count<Item>()), (n) => '$n');
      await byId.waitFor(1);
      await count.waitFor(1);
      expect(byId.events, ['b1']);
      expect(count.events, ['2']);
      await FluentDb.switchTo('a');
      await byId.waitFor(2);
      await count.waitFor(2);
      expect(byId.events, ['b1', 'a1']);
      expect(count.events, ['2', '1']);
      await byId.sub.cancel();
      await count.sub.cancel();
    });

    test('sign-out: watchById emits null, watchValue emits nothing (no empty value)', () async {
      await FluentDb.signIn('a');
      await FluentDb.save(Item(title: 'a1'));
      final Recorder<Item?> byId = Recorder(FluentDb.watchById<Item>(1), (i) => i?.title ?? 'null');
      final Recorder<int> count = Recorder(FluentDb.watchValue<Item, int>(() => FluentDb.count<Item>()), (n) => '$n');
      await byId.waitFor(1);
      await count.waitFor(1);
      await FluentDb.signOut(data: FluentAccountData.keep);
      await byId.waitFor(2);
      expect(byId.events, ['a1', 'null']);
      expect(count.events, ['1']);
      await byId.sub.cancel();
      await count.sub.cancel();
    });

    test('a watch made while nobody is signed in emits nothing at a sign-out of nobody', () async {
      final Recorder<List<Item>> r = Recorder(FluentDb.watch<Item>(), titles);
      await FluentDb.signOut(); // nobody signed in: ignored
      await settle();
      expect(r.events, isEmpty);
      await r.sub.cancel();
    });

    test('a watch of a shared table is not touched by a switch', () async {
      await FluentDb.signIn('a');
      await FluentDb.save(Product(name: 'p'));
      final Recorder<List<Product>> r = Recorder(FluentDb.watch<Product>(), (l) => '${l.length}');
      await r.waitFor(1);
      await FluentDb.signIn('b');
      await FluentDb.switchTo('a');
      await settle();
      expect(r.events, ['1'], reason: 'one value, not one per switch');
      await r.sub.cancel();
    });

    test('close: one empty list, then silent; cancel after close completes', () async {
      await FluentDb.signIn('a');
      await FluentDb.save(Item(title: 'a1'));
      final Recorder<List<Item>> r = Recorder(FluentDb.watch<Item>(), titles);
      await r.waitFor(1);
      await FluentDb.close();
      await r.waitFor(2);
      expect(r.events, ['a1', '']);
      await r.sub.cancel().timeout(const Duration(seconds: 2));
    });

    test('a cancelled watch does not react to later switches', () async {
      await FluentDb.signIn('a');
      final Recorder<List<Item>> r = Recorder(FluentDb.watch<Item>(), titles);
      await r.waitFor(1);
      await r.sub.cancel();
      await FluentDb.signIn('b');
      await FluentDb.save(Item(title: 'b1'));
      await settle();
      expect(r.events, ['']);
    });
  });

  group('pinned with account:', () {
    test('keeps showing its account while another one is active', () async {
      await FluentDb.signIn('a');
      await FluentDb.save(Item(title: 'a1'));
      await FluentDb.signIn('b');
      final Recorder<List<Item>> r = Recorder(FluentDb.watch<Item>(account: 'a', orderBy: 'id'), titles);
      await r.waitFor(1);
      expect(r.events, ['a1']);
      await FluentDb.switchTo('a');
      await FluentDb.switchTo('b');
      await FluentDb.save(Item(title: 'b1'));
      await settle();
      expect(r.events, ['a1'], reason: 'neither the switches nor b\'s rows reach it');
      await FluentDb.save(Item(title: 'a2'), account: 'a');
      await r.waitFor(2);
      expect(r.events.last, 'a1,a2');
      await r.sub.cancel();
    });

    test('silent while its account is signed out, goes on when it opens again', () async {
      await FluentDb.signIn('a');
      await FluentDb.save(Item(title: 'a1'));
      await FluentDb.signIn('b');
      final Recorder<List<Item>> r = Recorder(FluentDb.watch<Item>(account: 'a'), titles);
      await r.waitFor(1);
      await FluentDb.signOut(account: 'a', data: FluentAccountData.keep);
      await settle();
      expect(r.events, ['a1'], reason: 'pinned: no empty list, no databaseNotOpen error');
      await FluentDb.save(Item(title: 'a2'), account: 'a'); // a call with account: opens it again
      await r.waitFor(2);
      expect(r.events.last, 'a1,a2');
      await r.sub.cancel();
    });

    test('ends with accountRemoved when its account is deleted', () async {
      await FluentDb.signIn('a');
      await FluentDb.signIn('b');
      final Recorder<List<Item>> r = Recorder(FluentDb.watch<Item>(account: 'a'), titles);
      await r.waitFor(1);
      await FluentDb.removeAccount('a');
      await r.waitFor(3);
      expect(r.events, ['', 'error:accountRemoved', 'done']);
    });

    test('ends with accountRemoved when its account moves into another one', () async {
      await FluentDb.signIn('a');
      await FluentDb.signIn('b');
      final Recorder<List<Item>> r = Recorder(FluentDb.watch<Item>(account: 'a'), titles);
      await r.waitFor(1);
      await FluentDb.moveAccount(from: 'a', to: 'b');
      await r.waitFor(3);
      expect(r.events.sublist(r.events.length - 2), ['error:accountRemoved', 'done']);
    });

    test('a watch pinned to another account is not ended by a deletion', () async {
      await FluentDb.signIn('a');
      await FluentDb.signIn('b');
      final Recorder<List<Item>> r = Recorder(FluentDb.watch<Item>(account: 'b'), titles);
      await r.waitFor(1);
      await FluentDb.removeAccount('a');
      await FluentDb.save(Item(title: 'b1'));
      await r.waitFor(2);
      expect(r.events, ['', 'b1']);
      await r.sub.cancel();
    });

    test('a provider watch with account: survives a sign-out and reopen (new provider objects)', () async {
      await FluentDb.signIn('a');
      await FluentDb.signIn('b');
      final FluentProvider<Item> items = FluentDb.providerOf<Item>(); // b's
      final Recorder<List<Item>> r = Recorder(items.watch(account: 'a'), titles);
      await r.waitFor(1);
      await FluentDb.signOut(account: 'a', data: FluentAccountData.keep);
      await settle();
      await FluentDb.switchTo('a');
      await r.waitFor(2);
      await FluentDb.save(Item(title: 'a1'));
      await r.waitFor(3);
      expect(r.events, ['', '', 'a1']);
      await FluentDb.removeAccount('a');
      await r.waitFor(5);
      expect(r.events.sublist(3), ['error:accountRemoved', 'done']);
    });

    test('FluentDb.of(id).watch is pinned', () async {
      await FluentDb.signIn('a');
      await FluentDb.save(Item(title: 'a1'));
      await FluentDb.signIn('b');
      final Recorder<List<Item>> r = Recorder(FluentDb.of('a').watch<Item>(), titles);
      await r.waitFor(1);
      await FluentDb.switchTo('a');
      await FluentDb.switchTo('b');
      await settle();
      expect(r.events, ['a1']);
      await r.sub.cancel();
    });

    test('an unknown or empty account fails the stream', () async {
      await FluentDb.signIn('a');
      final Recorder<List<Item>> unknown = Recorder(FluentDb.watch<Item>(account: 'nobody'), titles);
      final Recorder<List<Item>> empty = Recorder(FluentDb.watch<Item>(account: ''), titles);
      await unknown.waitFor(1);
      await empty.waitFor(1);
      expect(unknown.events.first, 'error:unknownAccount');
      expect(empty.events.first, 'error:invalidArgument');
      await unknown.sub.cancel();
      await empty.sub.cancel();
    });

    test('a shared table ignores account:', () async {
      await FluentDb.signIn('a');
      await FluentDb.save(Product(name: 'p'));
      final Recorder<List<Product>> r = Recorder(FluentDb.providerOf<Product>().watch(account: 'a'), (l) => '${l.length}');
      await r.waitFor(1);
      expect(r.events, ['1']);
      await r.sub.cancel();
    });
  });

  test('many watches over many switches: each emits once per switch, no error', () async {
    await FluentDb.signIn('a');
    await FluentDb.signIn('b');
    final List<Recorder<List<Item>>> all = [for (int i = 0; i < 20; i++) Recorder(FluentDb.watch<Item>(), titles)];
    for (final Recorder<List<Item>> r in all) {
      await r.waitFor(1);
    }
    for (int i = 0; i < 5; i++) {
      await FluentDb.switchTo(i.isEven ? 'a' : 'b');
      await settle();
    }
    for (final Recorder<List<Item>> r in all) {
      expect(r.events, List.filled(6, ''));
      await r.sub.cancel();
    }
  });
}
