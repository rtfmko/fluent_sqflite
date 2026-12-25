// A background worker with accounts (dev.6 A12): FluentDb.runSync syncs the shared routes, then every known account
// one after another (last active first, then retired ones, then the others), opening and closing each; retired accounts
// only send (the app deletes them once drained); an account the app never synced, or whose drain ran out, is skipped;
// the budget and the app's claim end the run. Deleting an account runs the accountDeleted hooks (secrets), and a
// deletion left by a crash waits while a worker holds the file.
@Timeout(Duration(seconds: 60))
library;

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

class ProductProvider extends FluentProvider<Product> with FluentSyncable<Product> {
  @override
  String get tableName => 'products';

  @override
  Product get modelSample => Product(name: '');

  @override
  Product fromJson(Map<String, dynamic> json) => Product(id: json['id'] as int?, name: json['name'] as String);
}

final FluentDbKey catalog = FluentDbKey('catalog');

String dbOf(String id) => 'user_${FluentAccountIds.short(id)}';

Future<String> fileOf(String id) async => '${await getDatabasesPath()}/${FluentAccountIds.fileName('user', id)}';

class Api {
  final List<String> calls = [];
  final List<String> pulls = [];
  bool down = false;

  /// Moves the library's clock on every send (a slow server), for the budget tests.
  Duration perSend = Duration.zero;
  FluentTestClock? clock;

  FluentSend<Order> sender() => FluentSend.one((e) async {
    if (down) return const FluentSendResult.retryLater();
    calls.add('${e.account}:${e.model!.id}');
    if (perSend > Duration.zero) clock!.advance(perSend);
    return const FluentSendResult.sent();
  });

  Future<FluentPullResult<Todo>> pull(FluentPullRequest q) async {
    pulls.add('${q.account}');
    return const FluentPullResult(items: []);
  }
}

late Api api;
bool withShared = false;

List<FluentGroup> groups() => [
  FluentGroup.account(name: 'user', providers: [OrderProvider.new, TodoProvider.new]),
  if (withShared) FluentGroup(dbKey: catalog, providerList: [ProductProvider()]),
];

FluentSyncSetup setup() => FluentSyncSetup(
  groups: groups(),
  routes: [
    if (withShared)
      FluentRoute.state<Product>(
        onPush: (b) async => const FluentPushResult.accepted(),
        onPull: (q) async {
          api.pulls.add('shared');
          return const FluentPullResult(items: []);
        },
        window: FluentWindow.immediate,
      ),
  ],
  accountRoutes: (a) => [
    FluentRoute.event<Order>('status', when: (o, n) => n != null && o?.status != n.status, send: api.sender(), window: FluentWindow.immediate),
    FluentRoute.state<Todo>(onPush: (b) async => const FluentPushResult.accepted(), onPull: api.pull, window: FluentWindow.immediate),
  ],
  stableFor: Duration.zero,
);

void main() {
  setUpFluentTests();

  late FluentTestClock clock;
  FluentAutoSync? sync;

  Future<void> init() => FluentDb.init(groups(), accounts: const FluentAccountsConfig(startAccount: FluentStartAccount.none));

  /// The app goes away: sync stops, every database closes, the library forgets this run (the registry stays).
  Future<void> appGone() async {
    await sync?.stop();
    sync = null;
    await FluentDb.close();
    FluentDbInternals.reset();
  }

  /// Signs [ids] in (the last one stays active) with one unsent status change each (the server is down).
  Future<void> appWithUnsent(List<String> ids) async {
    await init();
    sync = await FluentDb.autoSync(setup);
    api.down = true;
    for (final String id in ids) {
      await FluentDb.signIn(id);
      await Order(id: ids.indexOf(id) + 1, status: 'new').save();
    }
    await sync!.syncNow();
    expect(api.calls, isEmpty);
    api.down = false;
  }

  Future<FluentAccountState?> stateOf(String id) async => (await FluentAccountRegistry.instance.get(id))?.state;

  setUp(() async {
    api = Api();
    withShared = false;
    clock = FluentTestClock()..set(DateTime(2026, 12, 1, 12));
    api.clock = clock;
    await FluentAccountRegistry.instance.reset();
  });

  tearDown(() async {
    await sync?.stop();
    sync = null;
    await FluentDb.close();
    FluentDbInternals.reset();
    FluentLifecycleHooks.accountDeleted.clear();
    await FluentAccountRegistry.instance.reset();
    clock.reset();
    final Directory dir = Directory(await getDatabasesPath());
    if (dir.existsSync()) {
      for (final FileSystemEntity f in dir.listSync()) {
        if (f is File) f.deleteSync();
      }
    }
  });

  group('worker over accounts', () {
    test('syncs every known account, the last active one first, and closes each', () async {
      await appWithUnsent(['a', 'b', 'c']);
      await FluentDb.switchTo('b');
      await appGone();
      final FluentSyncRunReport r = await FluentDb.runSync(setup);
      expect(api.calls.first, 'b:2', reason: 'the last active account goes first');
      expect(api.calls.toSet(), {'a:1', 'b:2', 'c:3'});
      expect(r.sent, 3);
      expect(r.skipped, isNull);
      expect(r.errors, isEmpty);
      expect(api.pulls.toSet(), {'a', 'b', 'c'});
      expect(FluentDb.isOpen(), isFalse, reason: 'the worker closes everything');
      for (final String id in ['a', 'b', 'c']) {
        expect(File(await fileOf(id)).existsSync(), isTrue);
      }
    });

    test('accounts open one at a time: never two account files at once', () async {
      await appWithUnsent(['a', 'b']);
      await appGone();
      final List<int> openAtSend = [];
      api.calls.clear();
      FluentSyncSetup counting() {
        final FluentSyncSetup s = setup();
        return FluentSyncSetup(
          groups: s.groups,
          routes: s.routes,
          accountRoutes: (a) => [
            FluentRoute.event<Order>('status', when: (o, n) => n != null, send: FluentSend.one((e) async {
              openAtSend.add(FluentDbInternals.openAccounts.length);
              return const FluentSendResult.sent();
            }), window: FluentWindow.immediate),
          ],
          stableFor: Duration.zero,
        );
      }
      final FluentSyncRunReport r = await FluentDb.runSync(counting);
      expect(r.sent, 2);
      expect(openAtSend, [1, 1]);
    });

    test('the shared routes run once, before the accounts', () async {
      withShared = true;
      await appWithUnsent(['a', 'b']);
      await appGone();
      api.pulls.clear();
      await FluentDb.runSync(setup);
      expect(api.pulls.first, 'shared');
      expect(api.pulls.where((p) => p == 'shared'), hasLength(1));
      expect(api.pulls.toSet(), {'shared', 'a', 'b'});
    });

    test('nothing known: the run is the shared one alone', () async {
      withShared = true;
      await init();
      sync = await FluentDb.autoSync(setup);
      await appGone();
      api.pulls.clear();
      final FluentSyncRunReport r = await FluentDb.runSync(setup);
      expect(api.pulls, ['shared']);
      expect(r.errors, isEmpty);
    });

    test('an account the app never synced (no sync tables) is skipped; the others sync', () async {
      await init();
      await FluentDb.signIn('plain'); // no auto sync: its file has no sync tables
      await Order(id: 9, status: 'new').save();
      await appGone();
      await appWithUnsent(['a']);
      await appGone();
      final FluentSyncRunReport r = await FluentDb.runSync(setup);
      expect(api.calls, ['a:1']);
      expect(r.errors, isEmpty);
      expect(r.retryLater, isFalse);
    });

    test('a deleting account is left out; its files are not opened', () async {
      await appWithUnsent(['a', 'b']);
      await appGone();
      await FluentAccountRegistry.instance.markDeleting('a', [await fileOf('a')]);
      final FluentSyncRunReport r = await FluentDb.runSync(setup);
      expect(api.calls, ['b:2']);
      expect(r.sent, 1);
    });

    test('the budget ends the run between accounts', () async {
      await appWithUnsent(['a', 'b', 'c']);
      await appGone();
      api.perSend = const Duration(minutes: 1);
      final FluentSyncRunReport r = await FluentDb.runSync(setup, budget: const Duration(seconds: 30));
      expect(api.calls, hasLength(1), reason: 'the first account used up the budget');
      expect(r.sent, 1);
      api.perSend = Duration.zero;
      final FluentSyncRunReport next = await FluentDb.runSync(setup);
      expect(next.sent, 2, reason: 'the next run sends the rest');
    });

    test('the app holding the claim of the shared database: no account is touched', () async {
      withShared = true;
      await appWithUnsent(['a']);
      await appGone();
      final Database raw = await databaseFactory.openDatabase('${await getDatabasesPath()}/catalog.db');
      await raw.rawUpdate("UPDATE __fluent_sync_owner SET owner = 'app-1', kind = 'app', alive_until = ? WHERE id = 1", [FluentClock.millis + const Duration(minutes: 5).inMilliseconds]);
      await raw.close();
      final FluentSyncRunReport r = await FluentDb.runSync(setup);
      expect(r.skipped, FluentSyncSkip.appActive);
      expect(api.calls, isEmpty);
    });

    test('failures of one account are in the report; the next account still syncs', () async {
      await appWithUnsent(['a', 'b']);
      await appGone();
      FluentSyncSetup failingA() {
        final FluentSyncSetup s = setup();
        return FluentSyncSetup(
          groups: s.groups,
          routes: const [],
          accountRoutes: (a) => [
            FluentRoute.event<Order>('status', when: (o, n) => n != null, send: FluentSend.one((e) async {
              if (e.account == 'a') throw const SocketException('a down');
              api.calls.add('${e.account}:${e.model!.id}');
              return const FluentSendResult.sent();
            }), window: FluentWindow.immediate),
          ],
          stableFor: Duration.zero,
        );
      }
      final FluentSyncRunReport r = await FluentDb.runSync(failingA);
      expect(api.calls, contains('b:2'));
      expect(r.sent, 1);
      expect(r.failed + r.errors.length, greaterThan(0));
    });
  });

  // dev.8.4: signOut with `keep` or `deleteNow` stops a worker that is sending from the account's database.
  group('a sign-out next to a worker', () {
    Future<Map<String, Object?>> claimOf(String id, {bool byWorker = false}) async {
      final Database raw = await databaseFactory.openDatabase(await fileOf(id), options: OpenDatabaseOptions(singleInstance: false));
      try {
        if (byWorker) await raw.rawUpdate("UPDATE __fluent_sync_owner SET owner = 'worker-x', kind = 'worker', alive_until = ?, wanted = 0 WHERE id = 1", [FluentClock.millis + 60000]);
        return (await raw.rawQuery('SELECT * FROM __fluent_sync_owner')).single;
      } finally {
        await raw.close();
      }
    }

    test('keep: a worker that holds the account is asked to stop, open or closed account alike', () async {
      await appWithUnsent(['a', 'b']);
      await sync!.stop();
      sync = null;
      await claimOf('a', byWorker: true);
      await claimOf('b', byWorker: true);
      await FluentDb.signOut(data: FluentAccountData.keep);
      expect((await claimOf('b'))['wanted'], 1);
      expect((await claimOf('a'))['wanted'], 0, reason: 'the other account stays with the worker');
      await FluentDbInternals.closeAccount('a');
      await FluentDb.signOut(account: 'a', data: FluentAccountData.keep);
      expect((await claimOf('a'))['wanted'], 1);
    });

    test('deleteNow: asked to stop too; its files stay until the next start (it may be in a call)', () async {
      await appWithUnsent(['a']);
      await sync!.stop();
      sync = null;
      await claimOf('a', byWorker: true);
      await FluentDb.signOut(data: FluentAccountData.deleteNow);
      expect((await claimOf('a'))['wanted'], 1);
      expect(await stateOf('a'), FluentAccountState.deleting);
    });

    test('keep: a run that has not come to the account yet leaves it out and syncs the others', () async {
      await appWithUnsent(['a', 'b']);
      await FluentDb.signOut(data: FluentAccountData.keep); // b
      await appGone();
      final FluentSyncRunReport r = await FluentDb.runSync(setup);
      expect(api.calls, ['a:1']);
      expect((r.sent, r.errors.length), (1, 0));
      for (int i = 0; i < 2; i++) {
        clock.advance(const Duration(days: 1));
        expect((await FluentDb.runSync(setup)).sent, 0, reason: 'nothing of a kept account is sent until it signs in again');
        await appGone();
      }
      expect(api.calls, ['a:1']);
      await init();
      expect([for (final FluentAccount a in await FluentDbInternals.workerAccounts()) a.id], ['a'], reason: 'its file is not even opened');
      await FluentDb.signIn('b');
      await FluentDb.switchTo('a'); // b only is not active: workers send it
      await FluentDb.accounts(); // the switch is stored
      await appGone();
      clock.advance(const Duration(minutes: 11));
      expect((await FluentDb.runSync(setup)).sent, 1);
      expect(api.calls, ['a:1', 'b:2']);
    });

    test('sendAndKeep: a worker sends the changes; the app closes the account at its next run, later workers leave it alone', () async {
      await appWithUnsent(['a']);
      api.down = true;
      await FluentDb.signOut(data: FluentAccountData.sendAndKeep);
      await appGone();
      api.down = false;
      expect((await FluentDb.runSync(setup)).sent, 1);
      expect(await stateOf('a'), FluentAccountState.retired, reason: 'the drain ends in the app');
      await appGone();
      await init();
      sync = await FluentDb.autoSync(setup);
      await sync!.syncNow();
      for (int i = 0; i < 300 && await stateOf('a') != FluentAccountState.closed; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(await stateOf('a'), FluentAccountState.closed);
      expect(File(await fileOf('a')).existsSync(), isTrue);
      final int pulls = api.pulls.length;
      await appGone();
      clock.advance(const Duration(days: 1));
      await FluentDb.runSync(setup);
      expect(api.calls, ['a:1']);
      expect(api.pulls.length, pulls);
    });

    test('keep: a worker in the middle of the account ends its call, sends nothing more from it and goes on with the others', () async {
      await appWithUnsent(['b', 'a']);
      await Order(id: 5, status: 'new').save();
      await Order(id: 6, status: 'new').save();
      await appGone();
      int calls = 0;
      FluentSyncSetup leaving() => FluentSyncSetup(
        groups: groups(),
        routes: const [],
        accountRoutes: (a) => [
          FluentRoute.event<Order>('status', when: (o, n) => n != null, send: FluentSend.one((e) async {
            api.calls.add('${e.account}:${e.model!.id}');
            if (calls++ == 0) {
              // The app's isolate signs the account out while this call runs.
              final Database raw = await databaseFactory.openDatabase(await fileOf('a'), options: OpenDatabaseOptions(singleInstance: false));
              expect(await raw.transaction(FluentManualClaim.keepWorkersOff), isTrue);
              await raw.close();
            }
            return const FluentSendResult.sent();
          }), window: FluentWindow.immediate),
        ],
        stableFor: Duration.zero,
      );
      final FluentSyncRunReport r = await FluentDb.runSync(leaving);
      expect(api.calls, ['a:2', 'b:1']);
      expect((r.sent, r.failed, r.errors.length), (2, 0, 0), reason: 'the answer of the call that ran is stored');
    });

    test('signed in again: the app syncs the account at once', () async {
      await appWithUnsent(['a']);
      await FluentDb.signOut(data: FluentAccountData.keep);
      await FluentDb.signIn('a');
      await sync!.syncNow();
      expect(api.calls, ['a:1']);
    });

    test('an account auto sync never touched signs out without sync tables', () async {
      await init();
      await FluentDb.signIn('a');
      await Order(id: 1, status: 'new').save();
      await FluentDb.signOut(data: FluentAccountData.keep);
      expect(await stateOf('a'), FluentAccountState.closed);
    });
  });

  group('worker reports in the app', () {
    Future<List<FluentSyncRunReport>> appSees({FluentRunRetention keep = FluentRunRetention.untilSeen}) async {
      await init();
      sync = await FluentDb.autoSync(() {
        final FluentSyncSetup s = setup();
        return FluentSyncSetup(groups: s.groups, routes: const [], accountRoutes: s.accountRoutes, keepRuns: keep, stableFor: Duration.zero);
      });
      for (final String id in ['a', 'b']) {
        await FluentDbInternals.openAccount(id);
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
      return sync!.backgroundRuns();
    }

    test("each account's run is seen by the app once its database joins (untilSeen)", () async {
      await appWithUnsent(['a', 'b']);
      await appGone();
      await FluentDb.runSync(setup);
      final List<FluentSyncRunReport> runs = await appSees();
      expect(runs.fold<int>(0, (s, r) => s + r.sent), 2);
      expect(runs.every((r) => r.runner == FluentSyncRunner.worker), isTrue);
    });

    test('kept for a time: read from every account database', () async {
      await appWithUnsent(['a', 'b']);
      await appGone();
      await FluentDb.runSync(setup);
      final List<FluentSyncRunReport> runs = await appSees(keep: const FluentRunRetention.duration(Duration(days: 1)));
      expect(runs.fold<int>(0, (s, r) => s + r.sent), 2);
    });
  });

  group('retired accounts in the worker', () {
    Future<void> appWithRetired() async {
      await appWithUnsent(['a', 'b']);
      api.down = true;
      await FluentDb.signOut(account: 'a'); // a has unsent changes: retired
      expect(await stateOf('a'), FluentAccountState.retired);
      await appGone();
      api.down = false;
    }

    test('drained push only, never deleted by the worker; the app deletes it and calls onDrained', () async {
      await appWithRetired();
      api.pulls.clear();
      final FluentSyncRunReport r = await FluentDb.runSync(setup);
      expect(api.calls, containsAll(['a:1', 'b:2']));
      expect(api.calls, ['b:2', 'a:1'], reason: 'the last active account (b), then the retired one');
      expect(api.pulls, isNot(contains('a')), reason: 'a retired account never pulls');
      expect(r.sent, 2);
      expect(await stateOf('a'), FluentAccountState.retired, reason: 'the worker deletes nothing');
      expect(File(await fileOf('a')).existsSync(), isTrue);
      // The app starts: the drained account is deleted and onDrained called.
      final List<String> drained = [];
      await init();
      sync = await FluentDb.autoSync(() {
        final FluentSyncSetup s = setup();
        return FluentSyncSetup(groups: s.groups, routes: const [], accountRoutes: s.accountRoutes, onDrained: (a, rep) => drained.add(a.id), stableFor: Duration.zero);
      });
      await sync!.syncNow();
      for (int i = 0; i < 200 && await stateOf('a') != null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(await stateOf('a'), isNull);
      expect(drained, ['a']);
      expect(File(await fileOf('a')).existsSync(), isFalse);
    });

    test('order: the last active account, then retired ones, then the others', () async {
      await appWithUnsent(['a', 'b', 'c']); // c is active
      api.down = true;
      await FluentDb.signOut(account: 'a');
      await appGone();
      api.down = false;
      await FluentDb.runSync(setup);
      expect(api.calls, ['c:3', 'a:1', 'b:2']);
    });

    test('a retired account whose drain ran out is left for the app (not sent)', () async {
      await appWithRetired();
      clock.advance(const Duration(days: 8)); // past the default drainFor of 7 days
      await FluentDb.runSync(setup);
      expect(api.calls, ['b:2']);
      expect(await stateOf('a'), FluentAccountState.retired);
    });
  });

  group('copies of a fresh sign-in in the worker', () {
    test('a copy still draining is sent by the worker under its user id, beside the new account; the app deletes it', () async {
      await appWithUnsent(['a']);
      api.down = true;
      await FluentDb.signOut(); // a: order 1 unsent, retired
      await FluentDb.signIn('a', fresh: true);
      await Order(id: 7, status: 'new').save();
      await appGone();
      api.down = false;
      final List<String> seen = [];
      FluentSyncSetup recording() {
        final FluentSyncSetup s = setup();
        return FluentSyncSetup(groups: s.groups, routes: const [], accountRoutes: (a) {
          seen.add(a.id);
          return s.accountRoutes!(a);
        }, stableFor: Duration.zero);
      }

      final FluentSyncRunReport r = await FluentDb.runSync(recording);
      expect(api.calls, unorderedEquals(['a:7', 'a:1']));
      expect(r.sent, 2);
      expect(seen.toSet(), {'a'}, reason: 'the copy is built with its user id');
      final String copy = FluentAccountIds.drainKey('a', 1);
      expect(File(await fileOf(copy)).existsSync(), isTrue, reason: 'the worker deletes nothing');
      final List<String> drained = [];
      await init();
      sync = await FluentDb.autoSync(() {
        final FluentSyncSetup s = setup();
        return FluentSyncSetup(groups: s.groups, routes: const [], accountRoutes: s.accountRoutes, onDrained: (a, rep) => drained.add(a.id), stableFor: Duration.zero);
      });
      await sync!.syncNow();
      for (int i = 0; i < 200 && File(await fileOf(copy)).existsSync(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(File(await fileOf(copy)).existsSync(), isFalse);
      expect(drained, ['a']);
      expect(await stateOf('a'), isNot(isNull), reason: 'the new account stays');
    });

    test('deleting a copy runs no accountDeleted hook: the secrets belong to the user, still signed in', () async {
      final List<String> deleted = [];
      FluentLifecycleHooks.accountDeleted.add((id) async => deleted.add(id));
      await appWithUnsent(['a']);
      api.down = true;
      await FluentDb.signOut();
      await FluentDb.signIn('a', fresh: true);
      api.down = false;
      await sync!.syncNow();
      final String copy = FluentAccountIds.drainKey('a', 1);
      for (int i = 0; i < 200 && File(await fileOf(copy)).existsSync(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(File(await fileOf(copy)).existsSync(), isFalse);
      expect(deleted, isEmpty);
    });
  });

  group('deleting accounts', () {
    test('signOut with data, removeAccount and moveAccount run the accountDeleted hooks with the id', () async {
      final List<String> deleted = [];
      FluentLifecycleHooks.accountDeleted.add((id) async => deleted.add(id));
      await init();
      await FluentDb.signIn('a');
      await FluentDb.signIn('b');
      await FluentDb.signIn('c');
      await FluentDb.signIn('d');
      await FluentDb.signOut(account: 'a');
      await FluentDb.removeAccount('b');
      await FluentDb.moveAccount(from: 'c', to: 'd');
      await FluentDb.signOut(account: 'd', data: FluentAccountData.keep);
      expect(deleted, ['a', 'b', 'c'], reason: 'keep deletes nothing');
    });

    test('a failing hook is reported; the account is deleted all the same', () async {
      FluentLifecycleHooks.accountDeleted.add((id) async => throw StateError('secrets locked'));
      await init();
      await FluentDb.signIn('a');
      await FluentDb.signOut();
      expect(await stateOf('a'), isNull);
      expect(File(await fileOf('a')).existsSync(), isFalse);
    });

    test('a deletion left by a crash waits while a worker holds the file, and finishes once it let go', () async {
      final List<String> deleted = [];
      await appWithUnsent(['a', 'b']);
      await appGone();
      final String path = await fileOf('a');
      final Database raw = await databaseFactory.openDatabase(path);
      await raw.rawUpdate("UPDATE __fluent_sync_owner SET owner = 'w-1', kind = 'worker', alive_until = ? WHERE id = 1", [FluentClock.millis + const Duration(minutes: 5).inMilliseconds]);
      await raw.close();
      await FluentAccountRegistry.instance.markDeleting('a', [path]);
      FluentLifecycleHooks.accountDeleted.add((id) async => deleted.add(id));
      await init(); // start: finishes pending deletions
      expect(File(path).existsSync(), isTrue, reason: 'a worker syncs it now');
      expect(await stateOf('a'), FluentAccountState.deleting);
      expect(deleted, isEmpty);
      await appGone();
      clock.advance(const Duration(minutes: 10)); // the worker's claim ran out
      await init();
      expect(File(path).existsSync(), isFalse);
      expect(await stateOf('a'), isNull);
      expect(deleted, ['a']);
    });
  });
}
