// `account` on outbox entries, push batches, pull requests and sync errors: null for a normal database, the account
// of the database it comes from otherwise (set through FluentOutboxCore.accountsByDb), never in a toString.
@Timeout(Duration(seconds: 60))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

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

void main() {
  setUpFluentTests();

  final FluentDbKey a = FluentDbKey('account_a');
  final FluentDbKey b = FluentDbKey('account_b');
  final FluentDbKey plain = FluentDbKey('account_none');

  /// What the callbacks saw, as "<database>:<what>:<account>".
  final List<String> seen = [];
  final List<FluentSyncError> errors = [];
  final Set<String> failing = {}; // "<database>:send" / "push" / "pull"
  FluentAutoSync? sync;

  void fail(String what) {
    if (failing.contains(what)) throw FluentSyncException('refused', statusCode: 500);
  }

  List<FluentRoute> routes(FluentDbKey key) {
    final String db = key.dbName;
    return [
      FluentRoute.state<Todo>(
        name: 'todos:$db',
        dbKey: key,
        window: FluentWindow.immediate,
        onPush: (batch) async {
          seen.add('$db:push:${batch.account}');
          fail('$db:push');
          return const FluentPushResult.accepted();
        },
        onPull: (request) async {
          seen.add('$db:pull:${request.account}');
          fail('$db:pull');
          return const FluentPullResult();
        },
      ),
      FluentRoute.event<Order>(
        'orders:$db',
        dbKey: key,
        window: FluentWindow.immediate,
        when: (old, now) => now != null,
        send: FluentSend.one((e) async {
          seen.add('$db:send:${e.account}');
          fail('$db:send');
          return const FluentSendResult.sent();
        }),
      ),
    ];
  }

  Future<FluentAutoSync> start(List<FluentDbKey> keys) async {
    final FluentSyncSetup setup = FluentSyncSetup(
      groups: [for (final FluentDbKey key in keys) FluentGroup(dbKey: key, providerList: [OrderProvider(), TodoProvider()])],
      routes: [for (final FluentDbKey key in keys) ...routes(key)],
      onError: errors.add,
      stableFor: Duration.zero,
    );
    sync = await FluentDb.autoSync(() => setup);
    await sync!.syncNow();
    return sync!;
  }

  Future<void> write(FluentDbKey key) async {
    await FluentDb.save<Order>(Order(status: 'new'), dbKey: key);
    await FluentDb.save<Todo>(Todo(title: 't'), dbKey: key);
  }

  setUp(() {
    seen.clear();
    errors.clear();
    failing.clear();
    FluentOutboxCore.accountsByDb.addAll({a.dbName: 'user-a', b.dbName: 'user-b'});
  });

  tearDown(() async {
    await sync?.stop();
    sync = null;
    await FluentDb.deleteDatabases(reopen: false);
    await FluentDb.close();
    FluentOutboxCore.accountsByDb.clear();
  });

  test('null for a database that is no account database, on every object', () async {
    await start([plain]);
    failing.addAll(['${plain.dbName}:send', '${plain.dbName}:push']);
    await write(plain);
    await sync!.syncNow();
    expect(seen, isNotEmpty);
    expect(seen.where((s) => !s.endsWith(':null')), isEmpty);
    expect(errors, isNotEmpty);
    expect(errors.map((e) => e.account), everyElement(isNull));
    expect((await sync!.entries()).map((e) => e.account), everyElement(isNull));
  });

  test('two account databases syncing: every entry, batch, request and error carries its own account', () async {
    await start([a, b]);
    failing.addAll(['${a.dbName}:send', '${b.dbName}:send', '${a.dbName}:push', '${b.dbName}:push']);
    await write(a);
    await write(b);
    await sync!.syncNow();
    expect(seen.toSet(), {
      for (final (FluentDbKey key, String account) in [(a, 'user-a'), (b, 'user-b')])
        for (final String what in ['send', 'push', 'pull']) '${key.dbName}:$what:$account',
    });
    String owner(String route) => route.endsWith(a.dbName) ? 'user-a' : 'user-b';
    expect({for (final FluentSyncError e in errors) e.route}, hasLength(4), reason: 'the send and push failures of both');
    for (final FluentSyncError e in errors) {
      expect(e.account, owner(e.route));
      expect(e.entries.map((entry) => entry.account), everyElement(owner(e.route)));
      expect('$e ${e.entries.join()}', isNot(contains('user-')));
    }
    final List<FluentOutboxEntry<Object?>> entries = await sync!.entries();
    expect(entries.map((e) => e.account).toSet(), {'user-a', 'user-b'});
    for (final FluentOutboxEntry<Object?> e in entries) {
      expect(e.account, owner(e.route));
    }
  });

  test('a failed pull carries the account', () async {
    failing.add('${a.dbName}:pull');
    await start([a]);
    expect(errors.map((e) => '${e.route}:${e.account}'), contains('todos:${a.dbName}:user-a'));
    expect(seen, contains('${a.dbName}:pull:user-a'));
  });

  test('entries read after a restart carry the account again', () async {
    await start([a]);
    failing.add('${a.dbName}:send');
    await write(a);
    await sync!.syncNow();
    await sync!.stop();
    await FluentDb.close();
    seen.clear();
    failing.clear();
    await start([a]);
    final List<FluentOutboxEntry<Object?>> entries = await sync!.entries(route: 'orders:${a.dbName}');
    expect(entries, isNotEmpty);
    expect(entries.map((e) => e.account), everyElement('user-a'));
  });

  test('syncWithServer without the engine: batch and request carry the account, null after it is removed', () async {
    final TodoProvider todos = TodoProvider();
    await FluentDb.init([FluentGroup(dbKey: a, providerList: [todos])]);
    final List<String?> accounts = [];
    Future<void> run() async {
      await todos.save(Todo(title: 't'));
      final FluentSyncResult<Todo> result = await todos.syncWithServer(
        onPush: (batch) async {
          accounts.add(batch.account);
          return const FluentPushResult.accepted();
        },
        onPull: (request) async {
          accounts.add(request.account);
          expect('$request', isNot(contains('user-')));
          return const FluentPullResult();
        },
      );
      expect(result.isSuccess, isTrue);
    }

    await run();
    FluentOutboxCore.accountsByDb.remove(a.dbName);
    await run();
    expect(accounts, ['user-a', 'user-a', null, null]);
  });
}
