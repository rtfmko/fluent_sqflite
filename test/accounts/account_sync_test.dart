// Sync per account (dev.6 A9): FluentSyncSetup.accountRoutes, account databases joining and leaving a running auto
// sync when they open and close, the active account's routes first, entries / stats / retry per account database.
@Timeout(Duration(seconds: 30))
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
  Order fromCacheJson(Map<String, dynamic> json) => Order(id: json['id'] as int?, status: json['status'] as String);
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
  Todo fromCacheJson(Map<String, dynamic> json) => Todo(id: json['id'] as int?, title: json['title'] as String);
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
  Product fromCacheJson(Map<String, dynamic> json) => Product(id: json['id'] as int?, name: json['name'] as String);
}

final FluentDbKey catalog = FluentDbKey('catalog');

String dbOf(String id) => 'user_${FluentAccountIds.short(id)}';

/// What the fake server received: "<route>:<account>:<order id>:<status>", and the todos pushed per account.
class Api {
  final List<String> calls = [];
  final Map<String?, List<String>> pushed = {};
  FutureOr<FluentSendResult> Function(FluentOutboxEntry<Order> e)? answer;

  FluentSend<Order> sender(String route) => FluentSend.one((e) async {
    calls.add('$route:${e.account}:${e.model!.id}:${e.model!.status}');
    return await answer?.call(e) ?? const FluentSendResult.sent();
  });

  Future<FluentPushResult<Todo>> pushTodos(FluentSyncBatch<Todo> b) async {
    (pushed[b.account] ??= []).addAll(b.changed.map((t) => t.title));
    return const FluentPushResult.accepted();
  }
}

void main() {
  setUpFluentTests();

  late Api api;
  FluentAutoSync? sync;
  final List<FluentIssue> issues = [];
  StreamSubscription<FluentIssue>? listening;

  FluentRoute statusRoute() => FluentRoute.event<Order>('status', when: (old, now) => now != null && old?.status != now.status, send: api.sender('status'), window: FluentWindow.immediate);
  FluentRoute auditRoute() => FluentRoute.event<Order>('audit', when: (old, now) => now != null, send: api.sender('audit'), window: FluentWindow.immediate);
  FluentRoute todoRoute() => FluentRoute.state<Todo>(onPush: api.pushTodos, window: FluentWindow.immediate);

  List<FluentRoute>? byRole(FluentAccount a) => switch (a.meta['role']) {
    'admin' => [statusRoute(), auditRoute(), todoRoute()],
    'guest' => null,
    _ => [statusRoute(), todoRoute()],
  };

  FluentSyncSetup setup({List<FluentRoute>? Function(FluentAccount a)? accountRoutes, List<FluentRoute> routes = const []}) =>
      FluentSyncSetup(groups: const [], routes: routes, accountRoutes: accountRoutes ?? byRole, stableFor: Duration.zero);

  Future<FluentAutoSync> start([FluentSyncSetup? s]) async {
    final FluentSyncSetup built = s ?? setup();
    sync = await FluentDb.autoSync(() => built);
    await sync!.syncNow();
    return sync!;
  }

  setUp(() async {
    api = Api();
    issues.clear();
    listening = FluentDb.onIssue().listen(issues.add);
    await FluentAccountRegistry.instance.reset();
    await FluentDb.init([
      FluentGroup.account(name: 'user', providers: [OrderProvider.new, TodoProvider.new]),
      FluentGroup(dbKey: catalog, providerList: [ProductProvider()]),
    ], accounts: const FluentAccountsConfig(startAccount: FluentStartAccount.none));
  });

  tearDown(() async {
    await sync?.stop();
    sync = null;
    await listening?.cancel();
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

  Future<List<Map<String, Object?>>> outboxOf(String id) => FluentDb.providerOf<Order>(dbKey: FluentDbKey(dbOf(id))).db.rawQuery("SELECT route FROM __fluent_outbox WHERE kind = 'event' ORDER BY id");

  group('joining', () {
    test('an account signed in after autoSync joins: its changes are captured in its own database and sent with its id', () async {
      await start();
      await FluentDb.signIn('a', meta: {'role': 'user'});
      await Order(id: 1, status: 'new').save();
      await sync!.syncNow();
      expect(api.calls, ['status:a:1:new']);
      expect((await outboxOf('a')).map((r) => r['route']), ['status']);
    });

    test('accounts open before autoSync join at its start', () async {
      await FluentDb.signIn('a', meta: {'role': 'user'});
      await start();
      await Order(id: 1, status: 'new').save();
      await sync!.syncNow();
      expect(api.calls, ['status:a:1:new']);
    });

    test('two accounts sync side by side, each with its own routes (role in meta) and its own data', () async {
      await start();
      await FluentDb.signIn('admin', meta: {'role': 'admin'});
      await FluentDb.signIn('u', meta: {'role': 'user'});
      await Order(id: 1, status: 'new').save(account: 'admin');
      await Order(id: 1, status: 'new').save(); // u is active
      await Todo(title: 'x').save(account: 'admin');
      await Todo(title: 'y').save();
      await sync!.syncNow();
      expect(api.calls, unorderedEquals(['status:admin:1:new', 'audit:admin:1:new', 'status:u:1:new']));
      expect(api.pushed, {'admin': ['x'], 'u': ['y']});
      final FluentSyncStats stats = await sync!.stats();
      expect({for (final FluentRouteStats r in stats.routes) '${r.account}/${r.route}'}, {'admin/status', 'admin/audit', 'admin/state:Todo', 'u/status', 'u/state:Todo'});
    });

    test('an account whose accountRoutes return null is not synced: no entries are written', () async {
      await start();
      await FluentDb.signIn('g', meta: {'role': 'guest'});
      await Order(id: 1, status: 'new').save();
      await sync!.syncNow();
      expect(api.calls, isEmpty);
      expect(await outboxOf('g'), isEmpty);
    });

    test('without accountRoutes, account databases never join (shared routes only)', () async {
      sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], routes: const [], stableFor: Duration.zero));
      await FluentDb.signIn('a', meta: {'role': 'user'});
      await Order(id: 1, status: 'new').save();
      await sync!.syncNow();
      expect(api.calls, isEmpty);
      expect((await sync!.stats()).routes, isEmpty);
    });

    test('a run before anybody signed in (only account routes) does nothing and keeps no report', () async {
      await start();
      final FluentSyncRunReport r = await sync!.syncNow();
      expect(r.sent, 0);
      expect(await sync!.backgroundRuns(), isEmpty);
      expect(await sync!.entries(), isEmpty);
    });
  });

  group('setup errors', () {
    test('a route of an account model in FluentSyncSetup.routes fails autoSync with a hint', () async {
      await expectLater(
        FluentDb.autoSync(() => setup(routes: [statusRoute()])),
        throwsA(isA<FluentConfigException>().having((e) => e.hint, 'hint', contains('accountRoutes'))),
      );
    });

    test('a route of a shared model in accountRoutes is reported and that account does not sync; others do', () async {
      await start(setup(accountRoutes: (a) => a.id == 'bad' ? [FluentRoute.event<Product>('p', when: (o, n) => true, send: FluentSend.one((_) async => const FluentSendResult.sent()))] : [statusRoute()]));
      await FluentDb.signIn('bad', meta: {});
      await FluentDb.signIn('ok', meta: {});
      await Order(id: 1, status: 'new').save(account: 'bad');
      await Order(id: 2, status: 'new').save();
      await sync!.syncNow();
      expect(api.calls, ['status:ok:2:new']);
      final FluentIssue issue = issues.singleWhere((i) => i.title.contains('not a model of an account group'));
      expect(issue.kind, FluentIssueKind.configFallback);
      expect(issue.subject, 'accountRoutes');
      expect(issue.fix, contains('accountRoutes'));
    });

    test('two account routes with one name: that account does not sync', () async {
      await start(setup(accountRoutes: (a) => [statusRoute(), statusRoute()]));
      await FluentDb.signIn('a', meta: {});
      await Order(id: 1, status: 'new').save();
      await sync!.syncNow();
      expect(api.calls, isEmpty);
    });

    test('accountRoutes that throw: reported, the account does not sync, the engine keeps running', () async {
      await start(setup(accountRoutes: (a) => a.id == 'boom' ? throw StateError('boom') : [statusRoute()]));
      await FluentDb.signIn('boom', meta: {});
      await FluentDb.signIn('a', meta: {});
      await Order(id: 1, status: 'new').save();
      await sync!.syncNow();
      expect(api.calls, ['status:a:1:new']);
    });
  });

  group('leaving and coming back', () {
    test('a closed account leaves: its routes are gone, the others keep syncing; reopening joins again and sends what waited', () async {
      await start();
      await FluentDb.signIn('a', meta: {'role': 'user'});
      api.answer = (_) => const FluentSendResult.retryLater();
      await Order(id: 1, status: 'new').save();
      await sync!.syncNow();
      api.answer = null;
      await FluentDb.signIn('b', meta: {'role': 'user'});
      await FluentDb.signOut(account: 'a', data: FluentAccountData.keep);
      expect((await sync!.stats()).routes.map((r) => r.account).toSet(), {'b'});
      await Order(id: 2, status: 'new').save();
      await sync!.syncNow();
      expect(api.calls.last, 'status:b:2:new');
      api.calls.clear();
      await FluentDb.switchTo('a');
      await sync!.syncNow();
      expect(api.calls, contains('status:a:1:new'), reason: 'the entry kept in the closed file goes once the account is back');
    });

    test('a sign-out from inside a route callback does not wait for the run that called it', () async {
      await start(setup(accountRoutes: (a) => [
        FluentRoute.event<Order>('bye', when: (o, n) => n != null, send: FluentSend.one((e) async {
          await FluentDb.signOut(account: e.account, data: FluentAccountData.keep).timeout(const Duration(seconds: 5));
          return const FluentSendResult.sent();
        }), window: FluentWindow.immediate),
      ]));
      await FluentDb.signIn('a', meta: {});
      await Order(id: 1, status: 'new').save();
      await sync!.syncNow().timeout(const Duration(seconds: 10));
      expect(FluentDb.isOpen(dbKey: FluentDbKey(dbOf('a'))), isFalse);
      expect((await sync!.stats()).routes, isEmpty);
    });

    test('after stop, a new account does not join', () async {
      await start();
      await sync!.stop();
      await FluentDb.signIn('a', meta: {'role': 'user'});
      await Order(id: 1, status: 'new').save();
      expect(FluentLifecycleHooks.afterOpenDatabase.length, lessThanOrEqualTo(1), reason: 'only the accounts priority hook stays');
      expect(api.calls, isEmpty);
      sync = null;
    });

    test('a second autoSync replaces the first: hooks are not doubled, accounts join once', () async {
      await start();
      await start();
      await FluentDb.signIn('a', meta: {'role': 'user'});
      await Order(id: 1, status: 'new').save();
      await sync!.syncNow();
      expect(api.calls, ['status:a:1:new']);
      expect((await sync!.stats()).routes.where((r) => r.route == 'status'), hasLength(1));
    });
  });

  group('order and entries', () {
    test("the active account's routes run first; a switch changes the order", () async {
      await start(setup(accountRoutes: (a) => [statusRoute()]));
      await FluentDb.signIn('a', meta: {});
      await FluentDb.signIn('b', meta: {}); // b active
      api.answer = (_) => const FluentSendResult.retryLater();
      await Order(id: 1, status: 'new').save(account: 'a');
      await Order(id: 2, status: 'new').save(account: 'b');
      await sync!.syncNow();
      api.answer = null;
      api.calls.clear();
      await sync!.syncNow();
      expect(api.calls, ['status:b:2:new', 'status:a:1:new']);
      await Order(id: 1, status: 'paid').save(account: 'a');
      await Order(id: 2, status: 'paid').save(account: 'b');
      await FluentDb.switchTo('a');
      api.calls.clear();
      await sync!.syncNow();
      expect(api.calls, ['status:a:1:paid', 'status:b:2:paid']);
    });

    test('entries carry their account; retry and discard change the row in that account database (ids are per file)', () async {
      await start(setup(accountRoutes: (a) => [statusRoute()]));
      await FluentDb.signIn('a', meta: {});
      await FluentDb.signIn('b', meta: {});
      api.answer = (e) => const FluentSendResult.rejected('no');
      await Order(id: 1, status: 'new').save(account: 'a');
      await Order(id: 2, status: 'new').save(account: 'b');
      await sync!.syncNow();
      final List<FluentOutboxEntry<Object?>> dead = await sync!.entries(status: FluentOutboxStatus.dead);
      expect(dead.map((e) => e.account).toSet(), {'a', 'b'});
      expect(dead.map((e) => e.id).toSet(), hasLength(1), reason: 'both files number their first entry 1');
      api.answer = null;
      final FluentOutboxEntry<Object?> ofB = dead.firstWhere((e) => e.account == 'b');
      expect(await sync!.retry(ofB), isTrue);
      api.calls.clear();
      await sync!.syncNow();
      expect(api.calls, ['status:b:2:new'], reason: "a's entry with the same id stays dead");
      final FluentOutboxEntry<Object?> ofA = dead.firstWhere((e) => e.account == 'a');
      expect(await sync!.discard(ofA), isTrue);
      expect((await sync!.entries(status: FluentOutboxStatus.discarded)).map((e) => e.account), ['a']);
    });

    test('a closed account entry cannot be retried (its database is not syncing)', () async {
      await start(setup(accountRoutes: (a) => [statusRoute()]));
      await FluentDb.signIn('a', meta: {});
      api.answer = (e) => const FluentSendResult.rejected('no');
      await Order(id: 1, status: 'new').save();
      await sync!.syncNow();
      final FluentOutboxEntry<Object?> e = (await sync!.entries(status: FluentOutboxStatus.dead)).single;
      await FluentDb.signOut(data: FluentAccountData.keep);
      expect(await sync!.retry(e), isFalse);
      expect(await sync!.discard(e), isFalse);
      expect(await sync!.attempts(e), isEmpty);
    });
  });
}
