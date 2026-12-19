// Follow-up fixes of the dev.6 accounts work: delete-all, writes into retired accounts, the worker's drainFor and sent
// count, accounts without routes, closed-account status, planMigrations, trash and held-provider watches of accounts
// that closed, runSync in the app's isolate, restart and read pools.
@Timeout(Duration(seconds: 60))
library;

import 'dart:async';
import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../helpers/relation_models.dart';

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

class Note extends FluentStorable with FluentSoftDeletable {
  Note({this.id, required this.text});

  final int? id;
  final String text;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'text': text};
}

class NoteProvider extends FluentProvider<Note> {
  @override
  String get tableName => 'notes';

  @override
  Note get modelSample => Note(text: '');

  @override
  Note fromJson(Map<String, dynamic> json) => Note(id: json['id'] as int?, text: json['text'] as String);
}

String dbOf(String id) => 'user_${FluentAccountIds.short(id)}';

Future<String> fileOf(String id) async => '${await getDatabasesPath()}/${FluentAccountIds.fileName('user', id)}';

Matcher failsWith(FluentErrorCode code) => throwsA(isA<FluentException>().having((e) => e.code, 'code', code));

class Api {
  final List<String> calls = [];
  final List<String> pushed = [];
  int pulls = 0;
  bool down = false;

  FluentSend<Order> sender(String route) => FluentSend.one((e) async {
    if (down) return const FluentSendResult.retryLater();
    calls.add('$route:${e.account}:${e.model!.id}');
    return const FluentSendResult.sent();
  });

  Future<FluentPushResult<Todo>> push(FluentSyncBatch<Todo> b) async {
    if (down) throw const SocketException('down');
    pushed.addAll(b.changed.map((t) => t.title));
    return const FluentPushResult.accepted();
  }

  Future<FluentPullResult<Todo>> pull(FluentPullRequest q) async {
    pulls++;
    return const FluentPullResult(items: []);
  }
}

Future<void> eventually(FutureOr<bool> Function() ok, {String reason = ''}) async {
  for (int i = 0; i < 300; i++) {
    if (await ok()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(await ok(), isTrue, reason: reason);
}

void main() {
  setUpFluentTests();

  late Api api;
  late FluentTestClock clock;
  FluentAutoSync? sync;
  final List<FluentIssue> issues = [];
  final List<(FluentAccount, FluentDrainReport)> drained = [];
  final List<String> removedSecrets = [];
  StreamSubscription<FluentIssue>? listening;
  final FluentDbKey catalog = FluentDbKey('catalog');

  List<FluentGroup> groups() => [
    FluentGroup(dbKey: catalog, providerList: [ProductProvider()]),
    FluentGroup.account(
      name: 'user',
      providers: [OrderProvider.new, TodoProvider.new, NoteProvider.new, PersonProvider.new, ProfileProvider.new, CommentProvider.new, TagProvider.new, ArticleProvider.new, CategoryProvider.new],
    ),
  ];

  Future<void> init({Duration? drainFor = const Duration(days: 7), FluentConfig config = const FluentConfig()}) =>
      FluentDb.init(groups(), config: config, accounts: FluentAccountsConfig(startAccount: FluentStartAccount.none, drainFor: drainFor));

  List<FluentRoute> routes(FluentAccount a) => a.meta['role'] == 'nothing'
      ? const []
      : [
          FluentRoute.event<Order>('status', when: (o, n) => n != null && o?.status != n.status, send: api.sender('status'), window: FluentWindow.immediate),
          FluentRoute.state<Todo>(onPush: api.push, onPull: api.pull, window: FluentWindow.immediate),
        ];

  FluentSyncSetup setup({bool withAccounts = true}) => FluentSyncSetup(
    groups: groups(),
    routes: const [],
    accountRoutes: withAccounts ? routes : null,
    onDrained: (a, r) => drained.add((a, r)),
    stableFor: Duration.zero,
  );

  Future<FluentAutoSync> start({bool withAccounts = true}) async => sync = await FluentDb.autoSync(() => setup(withAccounts: withAccounts));

  Future<void> hook(String id) async => removedSecrets.add(id);

  Future<FluentAccountState?> stateOf(String id) async => (await FluentDb.accounts()).where((a) => a.id == id).firstOrNull?.state;

  /// Signs 'a' in with sync running and leaves one unsent status change (the server is down).
  Future<void> withUnsent({Duration? drainFor = const Duration(days: 7)}) async {
    await init(drainFor: drainFor);
    await start();
    await FluentDb.signIn('a');
    api.down = true;
    await Order(id: 1, status: 'new').save();
    await sync!.syncNow();
    expect(api.calls, isEmpty);
  }

  setUp(() async {
    api = Api();
    clock = FluentTestClock()..set(DateTime(2026, 12, 1, 12));
    issues.clear();
    drained.clear();
    removedSecrets.clear();
    listening = FluentDb.onIssue().listen(issues.add);
    await FluentAccountRegistry.instance.reset();
  });

  tearDown(() async {
    await sync?.stop();
    sync = null;
    await listening?.cancel();
    FluentLifecycleHooks.accountDeleted.remove(hook);
    FluentDbInternals.appLifecycle(AppLifecycleState.resumed);
    await FluentDb.close();
    FluentDbInternals.reset();
    await FluentAccountRegistry.instance.reset();
    clock.reset();
    final Directory dir = Directory(await getDatabasesPath());
    if (dir.existsSync()) {
      for (final FileSystemEntity f in dir.listSync()) {
        if (f is File) f.deleteSync();
      }
    }
  });

  group('deleteDatabases() without dbKey', () {
    test('deletes open, closed and retired accounts, their secrets and the registry', () async {
      FluentLifecycleHooks.accountDeleted.add(hook);
      await withUnsent();
      await FluentDb.signOut(); // 'a' is retired
      await FluentDb.signIn('a', fresh: true); // and its unsent change is set aside in a drain copy
      await FluentDb.signOut(); // the new 'a' has nothing unsent: deleted here, the copy goes on draining
      await FluentDb.signIn('closed');
      await FluentDb.save(Note(text: 'x'));
      await FluentDb.signOut(data: FluentAccountData.keep);
      await FluentDb.signIn('open');
      await FluentDb.save(Product(name: 'tea'));

      await FluentDb.deleteDatabases();

      expect(FluentDb.account, isNull);
      expect(Directory(await getDatabasesPath()).listSync().map((f) => f.uri.pathSegments.last).where((n) => n.startsWith('user_')), isEmpty, reason: 'no account or drain copy file is left');
      expect(removedSecrets.toSet(), {'a', 'closed', 'open'});
      expect(await FluentDb.accounts(), isEmpty);
      expect(await FluentDb.count<Product>(), 0, reason: 'the shared database is deleted and opened again');
    });

    test('the registry file is gone when nothing is left to finish', () async {
      FluentLifecycleHooks.accountDeleted.add(hook);
      await init();
      await FluentDb.signIn('a');
      await FluentDb.deleteDatabases(reopen: false);
      await FluentAccountRegistry.instance.closeFile();
      expect(File(await FluentAccountRegistry.pathOf()).existsSync(), isFalse);
    });


  });

  group('writes into a retired account', () {
    test('every write path fails with accountClosed; reads work; signing in again allows them', () async {
      await withUnsent();
      await FluentDb.signOut();
      expect(await stateOf('a'), FluentAccountState.retired);
      final FluentProvider<Order> held = FluentDb.providerOf<Order>(account: 'a');

      for (final Future<Object?> Function() write in <Future<Object?> Function()>[
        () => FluentDb.save(Order(id: 2, status: 'x'), account: 'a'),
        () => FluentDb.saveAll([Order(id: 2, status: 'x')], account: 'a'),
        () => FluentDb.updateById<Order>(1, {'status': 'x'}, account: 'a'),
        () => FluentDb.deleteById<Order>(1, account: 'a'),
        () => FluentDb.clearTable<Order>(account: 'a'),
        () => FluentDb.execute<Order>('DELETE FROM orders', account: 'a'),
        () => FluentDb.transaction(() => FluentDb.save(Order(id: 3, status: 'x')), account: 'a'),
        () => held.save(Order(id: 4, status: 'x')),
        () => FluentDb.attach(Article(id: 1, title: 'a'), 'tags', [Tag(id: 1, label: 't')], account: 'a'),
        () => FluentDb.detach(Article(id: 1, title: 'a'), 'tags', [Tag(id: 1, label: 't')], account: 'a'),
      ]) {
        await expectLater(write(), failsWith(FluentErrorCode.accountClosed));
      }
      expect((await FluentDb.find<Order>(account: 'a')).map((o) => o.id), [1]);
      expect(await FluentDb.count<Order>(account: 'a'), 1);

      await FluentDb.signIn('a');
      await FluentDb.save(Order(id: 5, status: 'y'));
      expect(await FluentDb.count<Order>(), 2);
    });

    test('the sync engine still sends and finishes the drain', () async {
      await withUnsent();
      await FluentDb.signOut();
      api.down = false;
      await sync!.syncNow();
      await eventually(() => drained.isNotEmpty);
      expect(drained.single.$2.sent, 1);
      await eventually(() async => await stateOf('a') == null); // the deletion ends before tearDown removes files
    });
  });

  group('drain', () {
    test('a background worker uses the drainFor of the app, not the default', () async {
      await withUnsent(drainFor: const Duration(hours: 1));
      await FluentDb.signOut();
      await sync!.stop();
      sync = null;
      await FluentDb.close();
      clock.advance(const Duration(hours: 2));
      api.down = false;

      await FluentDb.runSync(setup);

      expect(api.calls, isEmpty, reason: 'the drain ran out after an hour: the worker leaves the account to the app');
    });

    test('FluentDrainReport.sent includes what the background worker sent', () async {
      await withUnsent();
      await FluentDb.signOut();
      await sync!.stop();
      sync = null;
      await FluentDb.close();
      api.down = false;
      await FluentDb.runSync(setup);
      expect(api.calls, ['status:a:1']);

      await init();
      await start();
      await eventually(() => drained.isNotEmpty);
      expect(drained.single.$2.sent, 1);
      await eventually(() async => await stateOf('a') == null); // the deletion ends before tearDown removes files
    });

    test('an account the app gives no route is deleted at once, not after drainFor', () async {
      await init();
      await start();
      await FluentDb.signIn('a', meta: {'role': 'nothing'});
      await Todo(title: 'no route sends it').save();
      await FluentDb.signOut();
      await eventually(() async => await stateOf('a') == null);
      expect(File(await fileOf('a')).existsSync(), isFalse);
      expect(drained.single.$2.expired, isFalse);
      expect(drained.single.$2.left, 1);
      await pumpEventQueue();
      expect(issues.map((i) => i.kind), contains(FluentIssueKind.unsentChangesDiscarded), reason: 'dropped changes are never silent');
    });

    test('without accountRoutes a retired account waits (the app may send it itself)', () async {
      await init();
      await start(withAccounts: false);
      await FluentDb.signIn('a');
      await Todo(title: 'manual').save();
      await FluentDb.signOut();
      await sync!.syncNow();
      expect(await stateOf('a'), FluentAccountState.retired);
    });

    test('without accountRoutes it is deleted once the app has sent everything, not after drainFor', () async {
      await init();
      await start(withAccounts: false);
      await FluentDb.signIn('a');
      await Todo(title: 'manual').save();
      await FluentDb.signOut();

      await FluentDb.syncWithServer<Todo>(strategy: FluentSyncStrategy.push, onPush: api.push, account: 'a');
      expect(api.pushed, ['manual']);
      await sync!.syncNow();

      await eventually(() async => await stateOf('a') == null);
      expect(File(await fileOf('a')).existsSync(), isFalse);
      expect(drained.single.$2.expired, isFalse);
      expect(drained.single.$2.left, 0);
    });
  });

  group('runSync in the app isolate', () {
    test('keeps the open databases when no auto sync runs', () async {
      await init();
      await FluentDb.signIn('a');
      await FluentDb.save(Note(text: 'here'));

      await FluentDb.runSync(setup);

      expect(FluentDb.isOpen(), isTrue);
      expect(FluentDb.isOpen(dbKey: FluentDbKey(dbOf('a'))), isTrue);
      expect((await FluentDb.find<Note>()).single.text, 'here');
    });

    test('does nothing while auto sync runs', () async {
      await init();
      await start();
      await FluentDb.signIn('a');
      final FluentSyncRunReport report = await FluentDb.runSync(setup);
      expect(report.skipped, FluentSyncSkip.appActive);
      expect(FluentDb.isOpen(dbKey: FluentDbKey(dbOf('a'))), isTrue);
    });
  });

  group('closed accounts', () {
    Future<void> closedWithUnsent() async {
      await init();
      await FluentDb.signIn('a');
      await Todo(title: 'one').save();
      await Todo(title: 'two').save();
      await FluentDb.signOut(data: FluentAccountData.keep);
    }

    test('accountStatus counts their unsent changes without opening them', () async {
      await closedWithUnsent();
      final FluentAccountStatus s = await FluentDb.accountStatus('a');
      expect(s.state, FluentAccountState.closed);
      expect(s.pending, 2);
      expect(FluentDbInternals.openAccounts, isEmpty);
    });

    test('accountStatus reads the outbox of a closed account too', () async {
      await init();
      await start();
      await FluentDb.signIn('a');
      api.down = true;
      await Order(id: 1, status: 'new').save();
      await sync!.syncNow();
      await FluentDb.signOut(data: FluentAccountData.keep);
      final FluentAccountStatus s = await FluentDb.accountStatus('a');
      expect(s.state, FluentAccountState.closed);
      expect(s.pending + s.failed, 1);
    });

    test('accountStatus includes the changes a fresh sign-in set aside', () async {
      await withUnsent();
      await FluentDb.signOut();
      await FluentDb.signIn('a', fresh: true);
      final FluentAccountStatus s = await FluentDb.accountStatus('a');
      expect(s.pending + s.failed, 1);
    });

    test('planMigrations plans the account files the registry knows', () async {
      await closedWithUnsent();
      await FluentDb.close();
      final List<FluentMigrationPlan> plans = await FluentDb.planMigrations(groups());
      expect(plans.map((p) => p.database), containsAll(['catalog', dbOf('a')]));
      expect(plans.firstWhere((p) => p.database == dbOf('a')).changes, isEmpty);
    });

    test('FluentDb.trash(account:) and restore(account:) open the closed account', () async {
      await init();
      await FluentDb.signIn('a');
      await FluentDb.save(Note(id: 1, text: 'x'));
      await FluentDb.save(Note(id: 2, text: 'y'));
      final Note one = (await FluentDb.findById<Note>(1))!;
      await FluentDb.delete(one);
      await FluentDb.deleteById<Note>(2);
      await FluentDb.signOut(data: FluentAccountData.keep);
      await FluentDb.signIn('b');

      expect((await FluentDb.trash<Note>(account: 'a').find()).map((n) => n.id), unorderedEquals([1, 2]));
      await FluentDbInternals.closeAccount('a');
      expect(await FluentDb.trash<Note>().restore(one, account: 'a'), 1);
      await FluentDbInternals.closeAccount('a');
      expect(await FluentDb.trash<Note>(account: 'a').deleteForeverById(2), 1);
      expect((await FluentDb.find<Note>(account: 'a')).map((n) => n.id), [1]);
      expect(FluentDb.account, 'b');
      await expectLater(FluentDb.trash<Note>(account: 'nobody').find(), failsWith(FluentErrorCode.unknownAccount));
    });

    test('a watch on a held provider follows the database after it closed and opened again', () async {
      await init();
      await FluentDb.signIn('a');
      final FluentProvider<Note> held = FluentDb.providerOf<Note>();
      final List<int> seen = [];
      final List<Object> errors = [];
      final StreamSubscription<List<Note>> sub = held.watch().listen((l) => seen.add(l.length), onError: errors.add);
      addTearDown(sub.cancel);
      await eventually(() => seen.isNotEmpty);

      await FluentDb.signIn('b');
      await FluentDbInternals.closeAccount('a');
      await FluentDb.save(Note(text: 'while b is active'), account: 'a');
      await eventually(() => seen.last == 1, reason: 'the watch reads the reopened database: $seen $errors');
      expect(errors, isEmpty);

      // A one-off call with account: on the held provider also uses the reopened database.
      expect(await held.count(account: 'a'), 1);
    });

    test('a held watch of a deleted account ends with accountRemoved', () async {
      await init();
      await FluentDb.signIn('a');
      final List<Object> errors = [];
      final StreamSubscription<List<Note>> sub = FluentDb.providerOf<Note>().watch().listen((_) {}, onError: errors.add);
      addTearDown(sub.cancel);
      await FluentDb.removeAccount('a');
      await eventually(() => errors.isNotEmpty);
      expect((errors.single as FluentException).code, FluentErrorCode.accountRemoved);
    });

    test('restart reopens the active account and the draining ones, not the rest', () async {
      await withUnsent();
      await sync!.stop();
      sync = null;
      await FluentDb.signOut(); // no engine: 'a' stays retired
      await FluentDb.signIn('other');
      await FluentDb.signIn('active');
      await FluentDb.restart();
      expect(FluentDbInternals.openAccounts, {'a', 'active'});
    });
  });

  group('secrets removal', () {
    test('an account deleted before the hook was there is removed when it is', () async {
      await init();
      await FluentDb.signIn('a');
      await FluentDb.removeAccount('a');
      expect(await FluentAccountRegistry.instance.pendingRemovals(), ['a']);

      FluentLifecycleHooks.accountDeleted.add(hook);
      await FluentDbInternals.runPendingAccountRemovals();

      expect(removedSecrets, ['a']);
      expect(await FluentAccountRegistry.instance.pendingRemovals(), isEmpty);
    });

    test('a failing hook keeps the removal for later', () async {
      Future<void> broken(String id) async => throw StateError('locked');
      FluentLifecycleHooks.accountDeleted.add(broken);
      addTearDown(() => FluentLifecycleHooks.accountDeleted.remove(broken));
      await init();
      await FluentDb.signIn('a');
      await FluentDb.removeAccount('a');
      expect(await FluentAccountRegistry.instance.pendingRemovals(), ['a']);
    });

    test('the secrets of a deleted account that failed to go are removed before the same id signs in again', () async {
      Future<void> broken(String id) async => throw StateError('locked');
      FluentLifecycleHooks.accountDeleted.add(broken);
      await init();
      await FluentDb.signIn('a');
      await FluentDb.removeAccount('a');
      expect(await FluentAccountRegistry.instance.pendingRemovals(), ['a']);
      FluentLifecycleHooks.accountDeleted.remove(broken);
      FluentLifecycleHooks.accountDeleted.add(hook);
      addTearDown(() => FluentLifecycleHooks.accountDeleted.remove(hook));
      await FluentDb.signIn('a');
      expect(removedSecrets, ['a'], reason: 'the earlier account of this id must not leave its secrets to the new one');
      expect(await FluentAccountRegistry.instance.pendingRemovals(), isEmpty);
    });
  });

  group('library tasks and memory', () {
    test('after a sync run nothing of the library counts as queued', () async {
      await init();
      await start();
      await FluentDb.signIn('a');
      final List<int> queued = [];
      final StreamSubscription<Map<String, FluentAccountStatus>> sub = FluentDb.accountStatusChanges.listen((m) => queued.add(m['a']?.queued ?? 0));
      addTearDown(sub.cancel);
      for (int i = 0; i < 5; i++) {
        await sync!.syncNow();
        expect((await FluentDb.accountStatus('a')).queued, 0, reason: 'run $i');
      }
      expect(queued.where((q) => q > 0), isEmpty);
    });

    test('started in the background: no read pools until the app comes to the foreground', () async {
      // Only the framework knows: the app was launched in the background, no lifecycle change reached FluentDb yet.
      final TestWidgetsFlutterBinding binding = TestWidgetsFlutterBinding.ensureInitialized();
      binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      addTearDown(() => binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
      await init();
      await FluentDb.signIn('a');
      await FluentDbInternals.readersSettled();
      expect(FluentEngine().readConnectionCount('catalog'), 0);
      expect(FluentEngine().readConnectionCount(dbOf('a')), 0);

      FluentDbInternals.appLifecycle(AppLifecycleState.resumed);
      await FluentDbInternals.readersSettled();
      expect(FluentEngine().readConnectionCount('catalog'), greaterThan(0));
    });

    test('a memory warning leaves an inactive account on its small page cache', () async {
      await init(config: const FluentConfig(diagnostics: FluentDiagnostics(tuning: FluentTuning.full)));
      await FluentDb.signIn('a');
      await FluentDb.signIn('b');
      Future<int> cache(String id) async {
        final Database db = FluentDbInternals.providersOf(dbOf(id)).first.db;
        return (await db.rawQuery('PRAGMA cache_size')).first.values.first! as int;
      }

      await eventually(() async => await cache('a') == -256);
      final int full = await cache('b');
      await FluentTuner().handleMemoryPressure();
      expect(await cache('a'), -256);
      expect(await cache('b'), -FluentTuner.lowMemoryCacheKib);
      await FluentTuner().handleLifecycle(AppLifecycleState.resumed);
      await eventually(() async => await cache('b') == full, reason: 'the page cache is restored');
      expect(await cache('a'), -256);
    });
  });
}
