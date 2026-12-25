// The status of every account (dev.6 A11): FluentDb.accountStatus(id) counts one account's calls, unsent changes,
// listed entries and last sync in its open databases; FluentDb.accountStatusChanges emits the map of all known
// accounts again after writes (once idle), account events and sync runs, only while someone listens.
@Timeout(Duration(seconds: 30))
library;

import 'dart:async';
import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../helpers/query_counter.dart';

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

Matcher failsWith(FluentErrorCode code) => throwsA(isA<FluentException>().having((e) => e.code, 'code', code));

class Api {
  bool down = false;
  bool refuse = false;
  int pulls = 0;

  FluentSend<Order> sender() => FluentSend.one((e) async {
    if (refuse) return const FluentSendResult.rejected('no');
    if (down) return const FluentSendResult.retryLater();
    return const FluentSendResult.sent();
  });

  Future<FluentPushResult<Todo>> push(FluentSyncBatch<Todo> b) async {
    if (down) throw const SocketException('down');
    return const FluentPushResult.accepted();
  }

  Future<FluentPullResult<Todo>> pull(FluentPullRequest q) async {
    pulls++;
    return const FluentPullResult(items: []);
  }
}

/// Lets the engine, the idle hooks and the status counts run.
Future<void> settle() async {
  for (int round = 0; round < 4; round++) {
    await FluentEngine().whenIdle(const Duration(seconds: 5));
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<void> eventually(FutureOr<bool> Function() ok, {String reason = ''}) async {
  for (int i = 0; i < 300; i++) {
    if (await ok()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(await ok(), isTrue, reason: reason);
}

/// The maps [FluentDb.accountStatusChanges] emitted.
class Recorder {
  Recorder() {
    sub = FluentDb.accountStatusChanges.listen(maps.add);
  }

  final List<Map<String, FluentAccountStatus>> maps = [];
  // ignore: cancel_subscriptions
  late final StreamSubscription<Map<String, FluentAccountStatus>> sub;

  Map<String, FluentAccountStatus> get last => maps.last;

  Future<void> cancel() => sub.cancel();
}

void main() {
  setUpFluentTests();

  late Api api;
  late FluentTestClock clock;
  FluentAutoSync? sync;
  QueryCounter? counter;

  Future<void> init({bool shared = false}) => FluentDb.init([
    FluentGroup.account(name: 'user', providers: [OrderProvider.new, TodoProvider.new]),
    if (shared) FluentGroup(dbKey: FluentDbKey('catalog'), providerList: [ProductProvider()]),
  ], accounts: const FluentAccountsConfig(startAccount: FluentStartAccount.none));

  Future<FluentAutoSync> start() async => sync = await FluentDb.autoSync(
    () => FluentSyncSetup(
      groups: const [],
      routes: const [],
      accountRoutes: (a) => [
        FluentRoute.event<Order>('status', when: (o, n) => n != null && o?.status != n.status, send: api.sender(), window: FluentWindow.immediate),
        FluentRoute.state<Todo>(onPush: api.push, onPull: api.pull, window: FluentWindow.immediate),
      ],
      stableFor: Duration.zero,
    ),
  );

  setUp(() async {
    api = Api();
    clock = FluentTestClock()..set(DateTime(2026, 12, 1, 12));
    await FluentAccountRegistry.instance.reset();
  });

  tearDown(() async {
    await sync?.stop();
    sync = null;
    await FluentDb.close();
    FluentDbInternals.reset();
    await FluentAccountRegistry.instance.reset();
    counter?.uninstall();
    counter = null;
    clock.reset();
    final Directory dir = Directory(await getDatabasesPath());
    if (dir.existsSync()) {
      for (final FileSystemEntity f in dir.listSync()) {
        if (f is File) f.deleteSync();
      }
    }
  });

  group('accountStatus', () {
    test('a fresh account: active, nothing to do, no sync yet', () async {
      await init();
      await FluentDb.signIn('a');
      final FluentAccountStatus s = await FluentDb.accountStatus('a');
      expect(s.accountId, 'a');
      expect(s.state, FluentAccountState.active);
      expect([s.queued, s.pending, s.sending, s.failed, s.sent, s.dead], everyElement(0));
      expect(s.isBusy, isFalse);
      expect(s.isDraining, isFalse);
      expect(s.lastSyncAt, isNull);
      expect(s.toString(), isNot(contains("'a'")), reason: 'the id is shown as its short hash');
    });

    test('fails for an empty id, an unknown account, and without account groups', () async {
      await init();
      await FluentDb.signIn('a');
      await expectLater(FluentDb.accountStatus(''), failsWith(FluentErrorCode.invalidArgument));
      await expectLater(FluentDb.accountStatus('nobody'), failsWith(FluentErrorCode.unknownAccount));
      await FluentDb.close();
      FluentDbInternals.reset();
      await FluentDb.init([FluentGroup(dbKey: FluentDbKey('catalog'), providerList: [ProductProvider()])]);
      await expectLater(FluentDb.accountStatus('a'), failsWith(FluentErrorCode.invalidConfiguration));
    });

    test('before init it fails like the other account calls', () async {
      await expectLater(FluentDb.accountStatus('a'), throwsA(isA<FluentException>()));
    });

    test('unsent changes: pending state rows, failed events; after a good run: sent, last send and pull', () async {
      await init();
      await start();
      await FluentDb.signIn('a');
      api.down = true;
      await Order(id: 1, status: 'new').save();
      await Todo(title: 'x').save();
      await Todo(title: 'y').save();
      await sync!.syncNow();
      FluentAccountStatus s = await FluentDb.accountStatus('a');
      expect(s.pending, 2, reason: 'two todo rows not pushed');
      expect(s.failed, 1, reason: 'the status event was tried and failed');
      expect(s.unsent, 3);
      expect(s.isBusy, isTrue);
      expect(s.lastSentAt, isNull);
      api.down = false;
      clock.advance(const Duration(minutes: 5));
      await sync!.syncNow();
      await settle(); // the run's own bookkeeping after it (stored report, purge) counts as queued while it runs
      s = await FluentDb.accountStatus('a');
      expect(s.unsent, 0);
      expect(s.isBusy, isFalse);
      expect(s.sent, greaterThanOrEqualTo(1));
      expect(s.lastSentAt, isNotNull);
      expect(s.lastPullAt, isNotNull);
      expect(s.lastSyncAt, isNotNull);
    });

    test('refused entries count as dead, not unsent', () async {
      await init();
      await start();
      await FluentDb.signIn('a');
      api.refuse = true;
      await Order(id: 1, status: 'new').save();
      await sync!.syncNow();
      await settle();
      final FluentAccountStatus s = await FluentDb.accountStatus('a');
      expect(s.dead, 1);
      expect(s.unsent, 0);
      expect(s.isBusy, isFalse);
    });

    test('each account counts its own database; an inactive one is open; the shared zone is not counted', () async {
      await init(shared: true);
      await start();
      await FluentDb.signIn('a');
      await FluentDb.signIn('b');
      api.down = true;
      await Todo(title: 'b1').save();
      await Todo(title: 'a1').save(account: 'a');
      await Todo(title: 'a2').save(account: 'a');
      await Product(name: 'p').save();
      await settle();
      final FluentAccountStatus a = await FluentDb.accountStatus('a');
      final FluentAccountStatus b = await FluentDb.accountStatus('b');
      expect(a.state, FluentAccountState.open);
      expect(b.state, FluentAccountState.active);
      expect(a.pending, 2);
      expect(b.pending, 1);
    });

    test('a closed account is not opened: state closed, its unsent changes are read from its file', () async {
      counter = await QueryCounter.install();
      await init();
      await FluentDb.signIn('a');
      await Todo(title: 'kept').save();
      await FluentDb.signIn('b');
      await FluentDb.signOut(account: 'a', data: FluentAccountData.keep);
      counter!.reset();
      final FluentAccountStatus s = await FluentDb.accountStatus('a');
      expect(s.state, FluentAccountState.closed);
      expect(s.unsent, 1);
      expect(counter!.statements, isNot(contains(matches(RegExp(r'^\s*(INSERT|UPDATE|DELETE|CREATE|ALTER|DROP)', caseSensitive: false)))), reason: 'the file is only read');
      expect(FluentDb.isOpen(dbKey: FluentDbKey('user_${FluentAccountIds.short('a')}')), isFalse);
    });

    test('dev.8 B2: a closed file is read once; counted again only after something wrote to it', () async {
      counter = await QueryCounter.install();
      await init();
      await FluentDb.signIn('a');
      await Todo(title: 'kept').save();
      await FluentDb.signIn('b');
      await FluentDb.signOut(account: 'a', data: FluentAccountData.keep);
      // Written a while ago: the count of a file written in the last 2 s is not kept.
      for (final FileSystemEntity f in Directory(await getDatabasesPath()).listSync()) {
        if (f is File) f.setLastModifiedSync(DateTime.now().subtract(const Duration(hours: 1)));
      }
      expect((await FluentDb.accountStatus('a')).unsent, 1);
      counter!.reset();
      expect((await FluentDb.accountStatus('a')).unsent, 1);
      expect(counter!.statements, isEmpty, reason: 'the file did not change: no open, no statement');
      await FluentDb.signIn('a');
      await Todo(title: 'second').save();
      await FluentDb.signOut(account: 'a', data: FluentAccountData.keep);
      expect((await FluentDb.accountStatus('a')).unsent, 2, reason: 'the file changed: counted again');
    });

    test('cost: two reads per synced table (rows, deletions) plus two for the outbox, per account database', () async {
      counter = await QueryCounter.install();
      await init();
      await FluentDb.signIn('a');
      await Todo(title: 'x').save();
      await FluentDb.accountStatus('a'); // first call may pay one-time costs
      await FluentDbInternals.readersSettled(); // the account's read pool opens in the background
      counter!.reset();
      await FluentDb.accountStatus('a');
      expect(counter!.reads, 4, reason: counter!.statements.join('\n'));
    });

    test('calls queued or running in its databases count as queued', () async {
      await init();
      await FluentDb.signIn('a');
      final Completer<void> inside = Completer<void>();
      final Completer<void> release = Completer<void>();
      final Future<void> txn = FluentDb.transaction<void>(() async {
        await Todo(title: 'in txn').save();
        inside.complete();
        await release.future;
      });
      await inside.future.timeout(const Duration(seconds: 5));
      final Future<FluentAccountStatus> status = FluentDb.accountStatus('a');
      release.complete();
      await txn.timeout(const Duration(seconds: 5));
      final FluentAccountStatus s = await status.timeout(const Duration(seconds: 5));
      expect(s.queued, greaterThanOrEqualTo(1));
      expect(s.isBusy, isTrue);
      expect((await FluentDb.accountStatus('a')).queued, 0);
    });

    test('a retired account (signed out with unsent changes) is draining', () async {
      await init();
      await start();
      await FluentDb.signIn('a');
      api.down = true;
      await Order(id: 1, status: 'new').save();
      await sync!.syncNow();
      await FluentDb.signOut();
      final FluentAccountStatus s = await FluentDb.accountStatus('a');
      expect(s.state, FluentAccountState.retired);
      expect(s.isDraining, isTrue);
      expect(s.unsent, 1);
    });

    test('dev.8 B1: the copies set aside by signIn(fresh: true) still count for the id until they are drained', () async {
      await init();
      await start();
      await FluentDb.signIn('a');
      api.down = true;
      await Order(id: 1, status: 'new').save();
      await sync!.syncNow();
      await FluentDb.signOut();
      expect((await FluentDb.accountStatus('a')).unsent, 1);
      await FluentDb.signIn('a', fresh: true);
      expect(await FluentDb.count<Order>(), 0, reason: 'a clean start');
      final FluentAccountStatus own = await FluentDb.accountStatus('a');
      expect(own.state, FluentAccountState.active);
      expect(own.unsent, 1, reason: 'the copy of the earlier sign-in still has its change to send');
      await Order(id: 2, status: 'new').save();
      await sync!.syncNow();
      await FluentDb.signOut();
      await FluentDb.signIn('a', fresh: true);
      expect((await FluentDb.accountStatus('a')).unsent, 2, reason: 'two copies, one change each');
    });

    test('status equality and lastSyncAt pick the later time', () {
      final DateTime t1 = DateTime(2026, 1, 3);
      final DateTime t2 = DateTime(2026, 1, 4);
      const FluentAccountStatus x = FluentAccountStatus(accountId: 'a', state: FluentAccountState.open, pending: 1);
      expect(x, const FluentAccountStatus(accountId: 'a', state: FluentAccountState.open, pending: 1));
      expect(x.hashCode, const FluentAccountStatus(accountId: 'a', state: FluentAccountState.open, pending: 1).hashCode);
      expect(x == const FluentAccountStatus(accountId: 'a', state: FluentAccountState.open, pending: 2), isFalse);
      expect(FluentAccountStatus(accountId: 'a', state: FluentAccountState.open, lastSentAt: t1, lastPullAt: t2).lastSyncAt, t2);
      expect(FluentAccountStatus(accountId: 'a', state: FluentAccountState.open, lastSentAt: t2, lastPullAt: t1).lastSyncAt, t2);
      expect(FluentAccountStatus(accountId: 'a', state: FluentAccountState.open, lastSentAt: t1).lastSyncAt, t1);
      expect(FluentAccountStatus(accountId: 'a', state: FluentAccountState.open, lastPullAt: t1).lastSyncAt, t1);
    });

    test('a database that is closing is counted through its file, an open one through its connection', () async {
      await init();
      await FluentDb.signIn('a');
      await FluentDb.signIn('b');
      final String name = FluentDb.providerOf<Order>(account: 'a').db.path.split(RegExp(r'[\\/]')).last.replaceAll('.db', '');
      final int start = FluentDbInternals.countedThroughFile;
      await FluentDb.accountStatus('a');
      expect(FluentDbInternals.countedThroughFile, start, reason: 'open: counted through its connection');
      final Completer<void> held = Completer<void>(), release = Completer<void>();
      FluentLifecycleHooks.beforeCloseDatabase.add((db) async {
        if (db != name) return;
        held.complete();
        await release.future; // the database is closing but still registered
      });
      addTearDown(FluentLifecycleHooks.beforeCloseDatabase.clear);
      final Future<bool> closing = FluentDbInternals.closeDatabase(FluentDbKey(name));
      await held.future.timeout(const Duration(seconds: 10));
      final Future<FluentAccountStatus> status = FluentDb.accountStatus('a');
      release.complete();
      expect((await status).accountId, 'a');
      expect(await closing, isTrue);
      expect(FluentDbInternals.countedThroughFile, greaterThan(start), reason: 'closing: counted through its file, not through a connection that is going away');
    });
  });

  group('accountStatusChanges', () {
    test('the first map lists every known account; an empty map with none', () async {
      await init();
      final Recorder none = Recorder();
      await eventually(() => none.maps.isNotEmpty);
      expect(none.last, isEmpty);
      await none.cancel();
      await FluentDb.signIn('a');
      await FluentDb.signIn('b');
      final Recorder r = Recorder();
      await eventually(() => r.maps.isNotEmpty);
      expect(r.last.keys.toSet(), {'a', 'b'});
      expect(r.last['b']!.state, FluentAccountState.active);
      expect(r.last['a']!.state, FluentAccountState.open);
      await r.cancel();
    });

    test('a write emits the new counts once the database is idle; a burst is counted far fewer times', () async {
      await init();
      await FluentDb.signIn('a');
      final Recorder r = Recorder();
      await settle();
      final int before = r.maps.length;
      await Future.wait([for (int i = 0; i < 20; i++) Todo(title: 't$i').save()]);
      await settle();
      expect(r.last['a']!.pending, 20);
      expect(r.maps.length - before, lessThan(20), reason: 'writes of a burst are counted together');
      await r.cancel();
    });

    test('reads emit nothing (the counts themselves never trigger a count)', () async {
      await init();
      await FluentDb.signIn('a');
      await Todo(title: 'x').save();
      final Recorder r = Recorder();
      await settle();
      final int n = r.maps.length;
      expect(n, 1);
      await FluentDb.findAll<Todo>();
      await FluentDb.accountStatus('a');
      await settle();
      expect(r.maps, hasLength(n));
      await r.cancel();
    });

    test('switch, keep-sign-out and removal change the map', () async {
      await init();
      await FluentDb.signIn('a');
      await FluentDb.signIn('b');
      final Recorder r = Recorder();
      await settle();
      await FluentDb.switchTo('a');
      await eventually(() => r.last['a']!.state == FluentAccountState.active && r.last['b']!.state == FluentAccountState.open);
      await FluentDb.signOut(account: 'b', data: FluentAccountData.keep);
      await eventually(() => r.last['b']!.state == FluentAccountState.closed, reason: 'closed after its database closed');
      await FluentDb.removeAccount('b');
      await eventually(() => !r.last.containsKey('b'));
      await FluentDb.signIn('c');
      await eventually(() => r.last['c']?.state == FluentAccountState.active && r.last['a']!.state == FluentAccountState.open);
      await r.cancel();
    });

    test('a sync run emits its result (sent, last pull)', () async {
      await init();
      await start();
      await FluentDb.signIn('a');
      api.down = true;
      await Order(id: 1, status: 'new').save();
      await sync!.syncNow();
      final Recorder r = Recorder();
      await eventually(() => r.maps.isNotEmpty && r.last['a']!.failed == 1);
      api.down = false;
      await sync!.syncNow();
      await eventually(() => r.last['a']!.unsent == 0 && r.last['a']!.sent >= 1 && r.last['a']!.lastPullAt != null);
      await r.cancel();
    });

    test('a second listener gets the current map at once; the maps cannot be changed', () async {
      await init();
      await FluentDb.signIn('a');
      final Recorder first = Recorder();
      await eventually(() => first.maps.isNotEmpty);
      final Recorder second = Recorder();
      await pumpEventQueue();
      expect(second.maps, hasLength(1));
      expect(second.last, first.last);
      expect(() => second.last.remove('a'), throwsUnsupportedError);
      await first.cancel();
      await second.cancel();
    });

    test('nothing is counted while nobody listens; a new listener counts again', () async {
      counter = await QueryCounter.install();
      await init();
      await FluentDb.signIn('a');
      final Recorder r = Recorder();
      await settle();
      await r.cancel();
      counter!.reset();
      await Todo(title: 'x').save();
      await settle();
      expect(counter!.statements.where((s) => s.contains('__fluent_outbox GROUP BY')), isEmpty);
      final Recorder again = Recorder();
      await eventually(() => again.maps.isNotEmpty);
      expect(again.last['a']!.pending, 1, reason: 'not the stale map of the first listener');
      await again.cancel();
    });

    test('a write in an inactive account counts only that account', () async {
      counter = await QueryCounter.install();
      await init();
      await FluentDb.signIn('a');
      await FluentDb.signIn('b');
      final Recorder r = Recorder();
      await settle();
      counter!.reset();
      await Todo(title: 'x').save(account: 'a');
      await settle();
      expect(r.last['a']!.pending, 1);
      expect(counter!.statements.where((s) => s.contains('__fluent_outbox GROUP BY')), hasLength(1), reason: 'only a was counted again');
      await r.cancel();
    });

    test('close: the accounts are closed in the next map; init again counts them again', () async {
      await init();
      await FluentDb.signIn('a');
      final Recorder r = Recorder();
      await settle();
      await FluentDb.close();
      await eventually(() => r.last.isEmpty || r.last['a']!.state != FluentAccountState.active);
      await init();
      await FluentDb.switchTo('a');
      await eventually(() => r.last['a']?.state == FluentAccountState.active);
      await r.cancel();
    });
  });
}
