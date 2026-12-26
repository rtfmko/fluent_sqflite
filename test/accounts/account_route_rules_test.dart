// Route rules with accounts: `priority` goes past the order of accounts, and `sendUnmeteredOnly` does not hold the last
// sends of an account that signed out (its data is deleted afterwards).
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';
import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class Order extends FluentStorable {
  Order({this.id, required this.status});

  final int? id;
  final String status;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'status': status};
}

class OrderProvider extends FluentProvider<Order> {
  @override
  String get tableName => 'orders';

  @override
  Order get modelSample => Order(status: '');

  @override
  Order fromJson(Map<String, dynamic> json) => Order(id: json['id'] as int?, status: json['status'] as String);
}

class Todo extends FluentStorable {
  Todo({this.id, required this.title});

  final int? id;
  final String title;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title};
}

class TodoProvider extends FluentProvider<Todo> with FluentSyncable<Todo> {
  @override
  String get tableName => 'todos';

  @override
  Todo get modelSample => Todo(title: '');

  @override
  Todo fromJson(Map<String, dynamic> json) => Todo(id: json['id'] as int?, title: json['title'] as String);
}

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
  Product fromJson(Map<String, dynamic> json) => Product(id: json['id'] as int?, name: json['name'] as String);
}

final FluentDbKey catalog = FluentDbKey('catalog');

String dbOf(String id) => 'user_${FluentAccountIds.short(id)}';

void main() {
  setUpFluentTests();

  final List<String> calls = [];
  FluentAutoSync? sync;
  const FluentWindow hold = FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 1000000);

  FluentSend<Order> send(String route) => FluentSend.one((e) async {
    calls.add('$route:${e.account ?? 'shared'}');
    return const FluentSendResult.sent();
  });

  setUp(() async {
    calls.clear();
    await FluentAccountRegistry.instance.reset();
    await FluentDb.init([
      FluentGroup.account(name: 'user', providers: [OrderProvider.new]),
      FluentGroup(dbKey: catalog, providerList: [ProductProvider()]),
    ], accounts: const FluentAccountsConfig(startAccount: FluentStartAccount.none));
  });

  tearDown(() async {
    await sync?.stop();
    sync = null;
    await FluentDb.close();
    FluentDbInternals.reset();
    await FluentAccountRegistry.instance.reset();
    final Directory dir = Directory(await getDatabasesPath());
    if (dir.existsSync()) {
      for (final FileSystemEntity f in dir.listSync()) {
        if (f is File) f.deleteSync();
      }
    }
  });

  test('an urgent shared route goes before the routes of the active account', () async {
    sync = await FluentDb.autoSync(
      () => FluentSyncSetup(
        groups: const [],
        stableFor: Duration.zero,
        maxConcurrency: 1,
        routes: [FluentRoute.event<Product>('news', when: (o, n) => true, window: hold, priority: 1, send: FluentSend.one((e) async {
          calls.add('news');
          return const FluentSendResult.sent();
        }))],
        accountRoutes: (a) => [FluentRoute.event<Order>('status', when: (o, n) => true, window: hold, send: send('status'))],
      ),
    );
    await FluentDb.signIn('a');
    await FluentDb.providerOf<Order>().save(Order(id: 1, status: 'x'));
    await FluentDb.providerOf<Product>().save(Product(id: 1, name: 'p'));
    await sync!.syncNow();
    expect(calls, ['news', 'status:a']);
  });

  test('a signed-out account sends its last changes on a metered network too', () async {
    final Completer<FluentDrainReport> drained = Completer<FluentDrainReport>();
    sync = await FluentDb.autoSync(
      () => FluentSyncSetup(
        groups: const [],
        stableFor: Duration.zero,
        routes: const [],
        unmetered: () => false,
        onDrained: (a, r) => drained.complete(r),
        accountRoutes: (a) => [FluentRoute.event<Order>('status', when: (o, n) => true, window: FluentWindow.immediate, sendUnmeteredOnly: true, send: send('status'))],
      ),
    );
    await FluentDb.signIn('a');
    await FluentDb.providerOf<Order>().save(Order(id: 1, status: 'x'));
    final FluentSyncRunReport held = await sync!.syncNow();
    expect((calls.join(), held.waitingForUnmetered), ('', 1));
    await FluentDb.signOut();
    final FluentDrainReport report = await drained.future.timeout(const Duration(seconds: 10));
    expect((calls.join(), report.sent, report.expired), ('status:a', 1, false));
  });

  test('an account route with the rule and no check of the network is reported, the account does not sync', () async {
    final List<FluentIssue> issues = [];
    final StreamSubscription<FluentIssue> listening = FluentDb.onIssue().listen(issues.add);
    sync = await FluentDb.autoSync(
      () => FluentSyncSetup(
        groups: const [],
        routes: const [],
        accountRoutes: (a) => [FluentRoute.event<Order>('status', when: (o, n) => true, sendUnmeteredOnly: true, send: send('status'))],
      ),
    );
    await FluentDb.signIn('a');
    await sync!.syncNow();
    expect(issues.map((i) => i.subject), contains('accountRoutes'));
    expect((await sync!.stats()).routes, isEmpty);
    await listening.cancel();
  });
}
