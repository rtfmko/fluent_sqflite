// Accounts: a sign-out, a deletion or a move that is killed, fails or meets a worker loses nothing and leaves nothing.
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'sign_out_drain_test.dart' show Api, Order, OrderProvider, TodoProvider, eventually, failsWith, fileOf;

void main() {
  setUpFluentTests();

  late Api api;
  late FluentTestClock clock;
  FluentAutoSync? sync;
  final List<FluentIssue> issues = [];
  StreamSubscription<FluentIssue>? listening;
  final List<String> secretsRemoved = [];
  Future<void> removeSecrets(String id) async => secretsRemoved.add(id);
  final String copy = FluentAccountIds.drainKey('a', 1);

  Future<void> init({List<String> names = const ['user'], Duration? busyTimeout}) => FluentDb.init(
    [
      FluentGroup.account(name: names.first, providers: [OrderProvider.new, TodoProvider.new], config: FluentDbConfig(busyTimeout: busyTimeout)),
      if (names.length > 1) FluentGroup.account(name: names[1], providers: [_ExtraProvider.new]),
    ],
    accounts: const FluentAccountsConfig(startAccount: FluentStartAccount.none),
  );

  Future<void> start({FutureOr<void> Function(FluentAccount a, FluentDrainReport r)? onDrained}) async {
    sync = await FluentDb.autoSync(
      () => FluentSyncSetup(
        groups: const [],
        routes: const [],
        accountRoutes: (a) => [
          FluentRoute.event<Order>('status', when: (o, n) => n != null && o?.status != n.status, send: api.sender('status'), window: FluentWindow.immediate),
        ],
        onDrained: onDrained,
        stableFor: Duration.zero,
      ),
    );
  }

  Future<void> stop() async {
    await sync?.stop();
    sync = null;
    await FluentDb.close();
    // Account operations run in turn: one that began before (the end of a drain) must not reach into the next test.
    await FluentDbInternals.drainCheck('nobody', drained: false);
    FluentDbInternals.reset();
    if (!FluentLifecycleHooks.accountDeleted.contains(removeSecrets)) FluentLifecycleHooks.accountDeleted.add(removeSecrets);
  }

  Future<Map<String, Uint8List>> snapshot() async => {
    for (final FileSystemEntity f in Directory(await getDatabasesPath()).listSync())
      if (f is File) f.path: f.readAsBytesSync(),
  };

  Future<void> wipe() async {
    await FluentAccountRegistry.instance.reset();
    for (final FileSystemEntity f in Directory(await getDatabasesPath()).listSync()) {
      if (f is File) f.deleteSync();
    }
  }

  /// The app is killed: the files are what they were at [at]; it starts again.
  Future<void> restartFrom(Map<String, Uint8List> at) async {
    await stop();
    await wipe();
    at.forEach((path, bytes) => File(path).writeAsBytesSync(bytes));
    await init();
  }

  Future<FluentAccountState?> stateOf(String id) async => (await FluentDb.accounts()).where((a) => a.id == id).firstOrNull?.state;

  /// Takes the files of the moment the databases of an account start to close.
  Map<String, Uint8List>? atClose;
  Future<void> onClosing(String db) async => atClose ??= await snapshot();

  setUp(() async {
    api = Api();
    clock = FluentTestClock()..set(DateTime(2026, 12, 1, 12));
    issues.clear();
    secretsRemoved.clear();
    atClose = null;
    listening = FluentDb.onIssue().listen(issues.add);
    await FluentAccountRegistry.instance.reset();
    FluentLifecycleHooks.accountDeleted.add(removeSecrets);
  });

  tearDown(() async {
    await listening?.cancel();
    await stop();
    FluentLifecycleHooks.accountDeleted.remove(removeSecrets);
    await wipe();
    clock.reset();
  });

  Future<void> withUnsent() async {
    await init();
    await start();
    await FluentDb.signIn('a');
    api.down = true;
    await Order(id: 1, status: 'new').save();
    await sync!.syncNow();
    expect(api.calls, isEmpty);
  }

  for (final FluentAccountData data in [FluentAccountData.delete, FluentAccountData.deleteNow]) {
    test('signOut(${data.name}) killed before the files are marked: the next start finishes the deletion', () async {
      await init();
      await FluentDb.signIn('a');
      await Order(id: 1, status: 'x').save();
      FluentDbInternals.hooksOf(FluentSpace.app).beforeCloseDatabase.add(onClosing);
      await FluentDb.signOut(data: data);
      expect(atClose, isNotNull);
      await restartFrom(atClose!);
      expect(await stateOf('a'), isNull, reason: 'the user signed out with the data deleted');
      expect(File(await fileOf('a')).existsSync(), isFalse);
    });
  }

  test('signOut() of a fresh sign-in with nothing unsent: the copy of the earlier sign-in still sends', () async {
    await withUnsent();
    await FluentDb.signOut();
    await FluentDb.signIn('a', fresh: true);
    issues.clear();
    await FluentDb.signOut();
    expect(issues.where((i) => i.kind == FluentIssueKind.unsentChangesDiscarded), isEmpty);
    expect(await FluentAccountRegistry.instance.drainKeysOf('a'), [copy], reason: 'its change was not sent yet');
    api.down = false;
    await sync!.syncNow();
    await eventually(() => api.calls.contains('status:a:1'), reason: 'the change of the earlier sign-in is sent');
  });

  test('the secrets stay while a copy of an earlier sign-in still sends', () async {
    final Set<String> failing = {'1'};
    await init();
    sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], routes: const [], stableFor: Duration.zero, accountRoutes: (a) => [
      FluentRoute.event<Order>('status', when: (o, n) => n != null, window: FluentWindow.immediate, send: FluentSend.one((e) async {
        if (failing.contains('${e.model!.id}')) return const FluentSendResult.retryLater();
        api.calls.add('status:${e.account}:${e.model!.id}');
        return const FluentSendResult.sent();
      })),
    ]));
    await FluentDb.signIn('a');
    await Order(id: 1, status: 'new').save();
    await sync!.syncNow();
    await FluentDb.signOut();
    await FluentDb.signIn('a', fresh: true);
    failing.add('2');
    await Order(id: 2, status: 'new').save();
    await sync!.syncNow();
    await FluentDb.signOut(); // retired too, one change of its own
    failing.remove('2');
    clock.advance(const Duration(hours: 1));
    failing.add('1');
    await sync!.syncNow();
    await eventually(() async => await FluentAccountRegistry.instance.get('a') == null, reason: 'the second sign-in is drained and deleted');
    expect(await FluentAccountRegistry.instance.drainKeysOf('a'), [copy], reason: 'the first one still sends');
    expect(secretsRemoved, isEmpty, reason: 'its token is needed for that');
  });

  test('moveAccount(from) with a copy still sending keeps the secrets of from', () async {
    await withUnsent();
    await FluentDb.signOut();
    await FluentDb.signIn('a', fresh: true);
    await FluentDb.signIn('b');
    await FluentDb.moveAccount(from: 'a', to: 'b');
    expect(await FluentAccountRegistry.instance.drainKeysOf('a'), [copy]);
    expect(secretsRemoved, isEmpty);
  });

  test('a deletion a worker held up: the id can sign in again once the worker is done, without an app restart', () async {
    await init();
    await start();
    await FluentDb.signIn('a');
    await Order(id: 1, status: 'x').save();
    await sync!.syncNow();
    await sync!.stop();
    sync = null;
    final Database raw = await databaseFactory.openDatabase(await fileOf('a'), options: OpenDatabaseOptions(singleInstance: false));
    await raw.rawUpdate("UPDATE __fluent_sync_owner SET owner = 'w', kind = 'worker', alive_until = ?", [FluentClock.millis + 60000]);
    await raw.close();
    await FluentDb.removeAccount('a');
    await expectLater(FluentDb.signIn('a'), failsWith(FluentErrorCode.accountBusy)); // right: the worker still sends
    clock.advance(const Duration(minutes: 30)); // the worker is long gone
    await FluentDb.signIn('a');
    expect(await FluentDb.count<Order>(), 0);
  });

  test('moveAccount whose last write fails: the source stays blocked, the next start finishes it', () async {
    await init();
    await start();
    api.down = true;
    await FluentDb.signIn('guest');
    await Order(id: 1, status: 'new').save();
    await sync!.syncNow();
    await FluentDb.signIn('a');
    final Database registry = await databaseFactory.openDatabase(await FluentAccountRegistry.pathOf(), options: OpenDatabaseOptions(singleInstance: false));
    // The move ends in the same write that marks the source for deletion: both or none.
    await registry.execute("CREATE TRIGGER full BEFORE DELETE ON __fluent_account_moves BEGIN SELECT RAISE(ABORT, 'disk full'); END");
    await expectLater(FluentDb.moveAccount(from: 'guest', to: 'a'), throwsA(isA<FluentException>()));
    expect((await registry.rawQuery("SELECT state FROM __fluent_accounts WHERE id = 'guest'")).single['state'], isNot('deleting'));
    expect(await registry.rawQuery('SELECT * FROM __fluent_account_moves'), hasLength(1));
    await expectLater(FluentDb.count<Order>(account: 'guest'), failsWith(FluentErrorCode.accountBusy));
    await registry.execute('DROP TRIGGER full');
    await registry.close();
    await stop();
    await init();
    expect(await stateOf('guest'), isNull, reason: 'its data is in a; it would be sent twice');
    await FluentDb.switchTo('a');
    expect(await FluentDb.count<Order>(), 1);
  });

  test('an account group an update no longer declares: removeAccount deletes its file too', () async {
    await init(names: ['user', 'extra']);
    await FluentDb.signIn('a');
    final String old = '${await getDatabasesPath()}/${FluentAccountIds.fileName('extra', 'a')}';
    expect(File(old).existsSync(), isTrue);
    await stop();
    await init();
    await FluentDb.switchTo('a');
    await FluentDb.removeAccount('a');
    expect(File(old).existsSync(), isFalse, reason: 'data of a removed user');
  });

  test('signed in again, changed and signed out while onDrained runs: the new change is not deleted', () async {
    final Completer<void> inside = Completer<void>(), go = Completer<void>();
    await init();
    await start(onDrained: (a, r) async {
      if (inside.isCompleted) return;
      inside.complete();
      await go.future;
    });
    await FluentDb.signIn('a');
    api.down = true;
    await Order(id: 1, status: 'new').save();
    await sync!.syncNow();
    await FluentDb.signOut();
    api.down = false;
    unawaited(sync!.syncNow().then((_) {}, onError: (Object _) {}));
    await inside.future.timeout(const Duration(seconds: 5));
    api.down = true;
    await FluentDb.signIn('a');
    await Order(id: 2, status: 'new').save();
    await FluentDb.signOut(); // retired again, order 2 unsent
    go.complete();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(issues.where((i) => i.kind == FluentIssueKind.unsentChangesDiscarded).map((i) => i.title), isEmpty);
    expect(File(await fileOf('a')).existsSync(), isTrue, reason: 'order 2 waits to be sent');
  });

  test('after deleteDatabases a call into a removed account makes no file', () async {
    await init();
    await FluentDb.signIn('a');
    await FluentDb.deleteDatabases();
    await init();
    Object? error;
    try {
      await FluentDb.count<Order>(account: 'a');
    } catch (e) {
      error = e;
    }
    expect(File(await fileOf('a')).existsSync(), isFalse, reason: 'error: $error');
  });

  test('a damaged registry: the app can start (or gets a clear typed error)', () async {
    await init();
    await FluentDb.signIn('a');
    await stop();
    await FluentAccountRegistry.instance.reset();
    final String path = await FluentAccountRegistry.pathOf();
    File(path).writeAsBytesSync(List.filled(8192, 7));
    Object? error;
    try {
      await init();
      await FluentDb.signIn('a');
    } catch (e) {
      error = e;
    }
    expect(error, isNull);
  });

  test('signOut() whose close fails: the account does not stay as an ordinary closed one', () async {
    await init();
    await FluentDb.signIn('a');
    await Order(id: 1, status: 'x').save();
    // The registry write that marks the deletion fails once (disk full): the sign-out fails, what then?
    final Database registry = await databaseFactory.openDatabase(await FluentAccountRegistry.pathOf(), options: OpenDatabaseOptions(singleInstance: false));
    await registry.execute("CREATE TRIGGER full BEFORE UPDATE ON __fluent_accounts WHEN NEW.state = 'deleting' BEGIN SELECT RAISE(ABORT, 'disk full'); END");
    Object? error;
    try {
      await FluentDb.signOut();
    } catch (e) {
      error = e;
    }
    await registry.execute('DROP TRIGGER full');
    await registry.close();
    expect(error, isNotNull);
    expect(FluentDb.account, 'a', reason: 'a failed sign-out changes nothing: the app can call it again');
  });

  test('default signOut() while a worker syncs, then the same user signs in again after it', () async {
    await init();
    await start();
    await FluentDb.signIn('a');
    await Order(id: 1, status: 'x').save();
    await sync!.syncNow();
    await sync!.stop();
    sync = null;
    final Database raw = await databaseFactory.openDatabase(await fileOf('a'), options: OpenDatabaseOptions(singleInstance: false));
    await raw.rawUpdate("UPDATE __fluent_sync_owner SET owner = 'w', kind = 'worker', alive_until = ?", [FluentClock.millis + 60000]);
    await raw.close();
    await FluentDb.signOut();
    clock.advance(const Duration(hours: 5));
    await FluentDb.signIn('a');
  });

  test('fresh install: a call into an account that never signed in fails and makes no file', () async {
    await init();
    Object? error;
    try {
      await Order(id: 1, status: 'x').save(account: 'nobody');
    } catch (e) {
      error = e;
    }
    expect(File(await fileOf('nobody')).existsSync(), isFalse);
    expect(error, isA<FluentException>());
  });

  test('a damaged registry: what its hint says (resetOnSchemaError) works', () async {
    Future<void> go() => FluentDb.init([FluentGroup.account(name: 'user', providers: [OrderProvider.new], resetOnSchemaError: true)],
        accounts: const FluentAccountsConfig(startAccount: FluentStartAccount.none));
    await go();
    await FluentDb.signIn('a');
    await stop();
    await FluentAccountRegistry.instance.reset();
    File(await FluentAccountRegistry.pathOf()).writeAsBytesSync(List.filled(8192, 7));
    final List<String> tried = [];
    for (final (String n, Future<void> Function() f) in [('init', go), ('init again', go), ('signIn', () => FluentDb.signIn('a')), ('next start', () async { await stop(); await go(); }), ('deleteDatabases', () => FluentDb.deleteDatabases()), ('start after it', () async { await stop(); await go(); })]) {
      try {
        await f();
        tried.add('$n: ok');
      } catch (e) {
        tried.add('$n: ${(e as FluentException).code.name}');
      }
    }
    expect(tried, isNot(contains('next start: databaseCorrupt')), reason: 'the hint of the error names resetOnSchemaError, which is set here');
  });

  test('a sign-in whose old secrets cannot be removed now does not forget that removal', () async {
    FluentLifecycleHooks.accountDeleted.remove(removeSecrets);
    Future<void> failing(String id) async => throw StateError('key store locked');
    FluentLifecycleHooks.accountDeleted.add(failing);
    await init();
    await FluentDb.signIn('a');
    await FluentDb.removeAccount('a');
    expect(await FluentAccountRegistry.instance.pendingRemovals(), ['a']);
    Object? error;
    try {
      await FluentDb.signIn('a');
    } catch (e) {
      error = e;
    }
    FluentLifecycleHooks.accountDeleted.remove(failing);
    expect(error != null || (await FluentAccountRegistry.instance.pendingRemovals()).isNotEmpty, isTrue, reason: 'the new sign-in reads the old secrets, and nothing will remove them');
  });

  test('moveAccount keeps workers off the source while it moves', () async {
    await init();
    await start();
    api.down = true;
    await FluentDb.signIn('guest');
    await Order(id: 1, status: 'new').save();
    await sync!.syncNow();
    await FluentDb.signIn('a');
    Map<String, Object?>? claim;
    // Runs after the sync engine left the source, before its rows move: a worker that listed the accounts earlier may
    // come to it now.
    FluentDbInternals.hooksOf(FluentSpace.app).beforeCloseDatabase.add((String db) async {
      if (claim != null) return;
      final Database raw = await databaseFactory.openDatabase(await fileOf('guest'), options: OpenDatabaseOptions(singleInstance: false));
      claim = (await raw.rawQuery('SELECT kind, alive_until, wanted FROM __fluent_sync_owner WHERE id = 1')).first;
      await raw.close();
    });
    await FluentDb.moveAccount(from: 'guest', to: 'a');
    expect(claim!['alive_until'], greaterThan(FluentClock.millis), reason: 'free: a worker takes it and sends the guest changes that are moved now');
  });

  test('a listener of accountChanges never reads the previous user in a watch', () async {
    await init();
    await FluentDb.signIn('a');
    await Order(id: 1, status: 'of a').save();
    await FluentDb.signIn('b');
    await FluentDb.switchTo('a');
    final List<String> seen = [];
    List<Order> last = const [];
    final StreamSubscription<List<Order>> w = FluentDb.watch<Order>().listen((l) {
      last = l;
      if (FluentDb.account == 'b' && l.isNotEmpty) seen.add('rows of a while b is active');
    });
    await eventually(() => last.isNotEmpty);
    for (int i = 0; i < 20; i++) {
      unawaited(Order(id: 10 + i, status: 'of a').save(account: 'a').then((_) {}));
      await FluentDb.switchTo('b');
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await FluentDb.switchTo('a');
    }
    await w.cancel();
    expect(seen, isEmpty);
  });

  test('the secrets go with the last copy that sends, once', () async {
    await withUnsent();
    await FluentDb.signOut();
    await FluentDb.signIn('a', fresh: true);
    await FluentDb.signOut(); // nothing of its own to send: deleted
    expect(await stateOf('a'), isNull);
    expect(secretsRemoved, isEmpty);
    api.down = false;
    clock.advance(const Duration(hours: 1));
    await sync!.syncNow();
    await eventually(() => secretsRemoved.isNotEmpty, reason: 'the copy is drained');
    expect(secretsRemoved, ['a']);
    await eventually(() async => (await FluentAccountRegistry.instance.drainKeysOf('a')).isEmpty, reason: 'its record goes after the secrets');
    expect(secretsRemoved, ['a']);
  });

  test('the last copy ends while the user is signed in again: the secrets stay', () async {
    await withUnsent();
    await FluentDb.signOut();
    await FluentDb.signIn('a', fresh: true);
    api.down = false;
    clock.advance(const Duration(hours: 1));
    await sync!.syncNow();
    await eventually(() async => (await FluentAccountRegistry.instance.drainKeysOf('a')).isEmpty, reason: 'the copy is drained');
    expect(secretsRemoved, isEmpty);
  });

  test('removeAccount and deleteDatabases take the copies too, the secrets once', () async {
    for (final bool all in [true, false]) {
      await withUnsent();
      await FluentDb.signOut();
      await FluentDb.signIn('a', fresh: true);
      secretsRemoved.clear();
      if (all) {
        await sync!.stop();
        sync = null;
        await FluentDb.deleteDatabases();
      } else {
        await FluentDb.removeAccount('a');
      }
      expect(secretsRemoved, ['a']);
      expect([for (final String f in (await snapshot()).keys) if (f.contains('user_')) f], isEmpty);
      api.calls.clear();
      await stop();
      await wipe();
    }
  });

  test('deleteDatabases killed at the first account: the next start finishes every account', () async {
    await init();
    for (final String id in ['a', 'b', 'c']) {
      await FluentDb.signIn(id);
      await Order(id: 1, status: 'x').save();
    }
    FluentLifecycleHooks.accountDeleted.add(onClosing);
    await FluentDb.deleteDatabases();
    FluentLifecycleHooks.accountDeleted.remove(onClosing);
    expect(atClose!.keys.where((f) => f.contains('user_') && f.endsWith('.db')), hasLength(3));
    await restartFrom(atClose!);
    expect(await FluentDb.accounts(), isEmpty);
    expect([for (final String f in (await snapshot()).keys) if (f.contains('user_')) f], isEmpty);
  });

  test('a deletion takes only files with the hash of its account', () async {
    await init();
    await FluentDb.signIn('a');
    await FluentDb.signIn('b');
    final String folder = await getDatabasesPath();
    final List<String> others = ['${FluentAccountIds.short('a')}.db', 'x_${FluentAccountIds.short('a')}.txt', 'x_${FluentAccountIds.short('a')}0.db'];
    for (final String f in others) {
      File('$folder/$f').writeAsStringSync('of the app');
    }
    await FluentDb.removeAccount('a');
    expect(File(await fileOf('a')).existsSync(), isFalse);
    expect(File(await fileOf('b')).existsSync(), isTrue);
    expect(others.where((f) => !File('$folder/$f').existsSync()), isEmpty);
  });

  test('a damaged registry: the data of the user is there after signing in again', () async {
    await init();
    await FluentDb.signIn('a');
    await Order(id: 1, status: 'x').save();
    await stop();
    await FluentAccountRegistry.instance.reset();
    File(await FluentAccountRegistry.pathOf()).writeAsBytesSync(List.filled(8192, 7));
    await init();
    expect(await FluentDb.accounts(), isEmpty);
    await FluentDb.signIn('a');
    expect(await FluentDb.count<Order>(), 1);
  });

  test('a sign-in refused for old secrets works once they are gone', () async {
    bool locked = true;
    FluentLifecycleHooks.accountDeleted.remove(removeSecrets);
    Future<void> store(String id) async => locked ? throw StateError('key store locked') : null;
    FluentLifecycleHooks.accountDeleted.add(store);
    addTearDown(() => FluentLifecycleHooks.accountDeleted.remove(store));
    await init();
    await FluentDb.signIn('a');
    await FluentDb.removeAccount('a');
    await expectLater(FluentDb.signIn('a'), failsWith(FluentErrorCode.accountBusy));
    expect(await FluentDb.accounts(), isEmpty);
    locked = false;
    await FluentDb.signIn('a');
    expect(await FluentAccountRegistry.instance.pendingRemovals(), isEmpty);
  });

  Future<Database> raw(String path) => databaseFactory.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));

  /// A background run holds [id]'s file until [until] (epoch ms).
  Future<void> workerHolds(String id, int until) async {
    final Database w = await raw(await fileOf(id));
    await w.rawUpdate("UPDATE __fluent_sync_owner SET owner = 'w', kind = 'worker', alive_until = ?", [until]);
    await w.close();
  }

  /// Calls into account 'a' (by type and on a provider held from before) without a pause while [body] runs; completes with what they answered.
  Future<Map<String, int>> callsDuring(Future<void> Function() body) async {
    final List<Future<Object?>> late = [];
    final OrderProvider held = FluentDb.provider<OrderProvider>(account: 'a');
    bool over = false;
    Future<void> flood() async {
      while (!over && late.length < 3000) {
        late.add((late.length.isEven ? FluentDb.count<Order>(account: 'a') : held.count(account: 'a')).then<Object?>((n) => n, onError: (Object e) => e is FluentException ? e.code.name : e));
        await Future<void>.delayed(Duration.zero);
      }
    }

    final Future<void> flooding = flood();
    await body();
    over = true;
    await flooding;
    final Map<String, int> got = {};
    for (final Object? r in await Future.wait(late).timeout(const Duration(seconds: 10))) {
      got['$r'] = (got['$r'] ?? 0) + 1;
    }
    return got;
  }

  group('a split of a fresh sign-in that could not be finished', () {
    /// 'a' signed out with one unsent change; the split was stored, then the app was killed and a worker held the file at
    /// the next start: the split waits.
    Future<void> splitWaits() async {
      await withUnsent();
      await FluentDb.signOut();
      await stop();
      await workerHolds('a', FluentClock.millis + 60000);
      expect(await FluentAccountRegistry.instance.beginSplit('a', copy), isTrue);
      await init();
    }

    /// The files were moved to the copy's name, but another connection holds them, so they cannot be claimed for it.
    Future<void> splitFails() async {
      clock.reset(); // the wait for a busy file runs on the real clock
      await withUnsent();
      await FluentDb.signOut();
      await stop();
      final (String from, String to) = (await fileOf('a'), await fileOf(copy));
      expect(await FluentAccountRegistry.instance.beginSplit('a', copy), isTrue);
      for (final String part in ['-wal', '-shm', '']) {
        if (File('$from$part').existsSync()) File('$from$part').renameSync('$to$part');
      }
      final Database lock = await raw(to);
      await lock.execute('BEGIN IMMEDIATE');
      await init(busyTimeout: const Duration(milliseconds: 300));
      await lock.execute('ROLLBACK');
      await lock.close();
      expect(await FluentAccountRegistry.instance.pendingSplits(), [copy]);
      expect((File(from).existsSync(), File(to).existsSync()), (false, true));
    }

    test('signed in again: the user keeps the database, also after the next starts', () async {
      await splitWaits();
      await FluentDb.signIn('a');
      await Order(id: 7, status: 'mine').save();
      expect(await FluentDb.count<Order>(), 2);
      expect(await FluentAccountRegistry.instance.pendingSplits(), isEmpty);
      await stop();
      clock.advance(const Duration(minutes: 30));
      await init();
      await FluentDb.switchTo('a');
      expect(await FluentDb.count<Order>(), 2);
      api.down = false;
      await start();
      await sync!.syncNow();
      await eventually(() => api.calls.length >= 2);
      expect(api.calls, ['status:a:1', 'status:a:7'], reason: '7 was saved before auto sync started again');
    });

    test('taken back with switchTo, then signed out with sendAndKeep: the data stays', () async {
      await splitWaits();
      await FluentDb.switchTo('a');
      await FluentDb.signOut(data: FluentAccountData.sendAndKeep);
      await stop();
      clock.advance(const Duration(minutes: 30));
      api.down = false;
      await init();
      await start();
      await sync!.syncNow();
      await eventually(() async => await stateOf('a') == FluentAccountState.closed);
      expect(api.calls, ['status:a:1']);
      expect(await FluentDb.count<Order>(account: 'a'), 1);
    });

    test('a fresh sign-in again: refused while the worker holds the file, then the same split ends', () async {
      await splitWaits();
      await expectLater(FluentDb.signIn('a', fresh: true), failsWith(FluentErrorCode.accountBusy));
      expect(await stateOf('a'), FluentAccountState.retired);
      clock.advance(const Duration(minutes: 2));
      await FluentDb.signIn('a', fresh: true);
      expect(await FluentAccountRegistry.instance.drainKeysOf('a'), [copy]);
      expect(await FluentDb.count<Order>(), 0);
      await Order(id: 7, status: 'mine').save();
      await stop();
      await init();
      await FluentDb.switchTo('a');
      expect(await FluentDb.count<Order>(), 1, reason: 'the new sign-in keeps its own file');
      api.down = false;
      await start();
      await sync!.syncNow();
      await eventually(() async => api.calls.isNotEmpty && !File(await fileOf(copy)).existsSync());
      expect(api.calls, ['status:a:1']);
      expect(await FluentDb.count<Order>(), 1);
    });

    test('its file was set aside but not claimed: signing in without fresh takes it back', () async {
      await splitFails();
      await FluentDb.signIn('a');
      expect((await FluentDb.find<Order>()).map((o) => o.id), [1]);
      expect(File(await fileOf(copy)).existsSync(), isFalse);
      expect(await FluentAccountRegistry.instance.drainKeysOf('a'), isEmpty);
      await stop();
      await init();
      await FluentDb.switchTo('a');
      expect(await FluentDb.count<Order>(), 1);
    });

    test('its file was set aside but not claimed: until a sign-in nothing makes an empty file at the old name', () async {
      await splitFails();
      await expectLater(FluentDb.count<Order>(account: 'a'), failsWith(FluentErrorCode.accountBusy));
      await start();
      await sync!.syncNow();
      expect(File(await fileOf('a')).existsSync(), isFalse);
      clock.advance(const Duration(days: 8)); // its deadline too is looked at only once it is settled
      await sync!.syncNow();
      expect(await stateOf('a'), FluentAccountState.retired);
      expect(issues.where((i) => i.kind == FluentIssueKind.unsentChangesDiscarded), isEmpty);
      await FluentDb.signIn('a');
      expect(await FluentDb.count<Order>(), 1);
    });

    test('its file was set aside but not claimed: a fresh sign-in ends the split and the change is sent', () async {
      await splitFails();
      await FluentDb.signIn('a', fresh: true);
      expect(await FluentDb.count<Order>(), 0);
      expect(await FluentAccountRegistry.instance.drainKeysOf('a'), [copy]);
      api.down = false;
      await start();
      await sync!.syncNow();
      await eventually(() => api.calls.isNotEmpty);
      expect(api.calls, ['status:a:1']);
    });

    for (final bool moved in [false, true]) {
      test('removeAccount ${moved ? 'after' : 'before'} the file was set aside: nothing is sent or left', () async {
        moved ? await splitFails() : await splitWaits();
        clock.advance(const Duration(minutes: 2));
        await FluentDb.removeAccount('a');
        expect(secretsRemoved, ['a']);
        await stop();
        api.down = false;
        await init();
        await start();
        await sync!.syncNow();
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(api.calls, isEmpty, reason: 'the user asked to drop the changes');
        expect(await FluentAccountRegistry.instance.list(), isEmpty);
        expect((File(await fileOf('a')).existsSync(), File(await fileOf(copy)).existsSync()), (false, false));
      });
    }

    test('left by an earlier version next to a signed-in user: the user keeps the file, the split is forgotten', () async {
      await init();
      await FluentDb.signIn('a');
      await Order(id: 7, status: 'mine').save();
      await stop();
      final Database r = await raw(await FluentAccountRegistry.instance.path());
      final Map<String, Object?> row = (await r.rawQuery("SELECT * FROM __fluent_accounts WHERE id = 'a'")).single;
      await r.insert('__fluent_accounts', {...row, 'id': copy, 'hash': FluentAccountIds.short(copy), 'state': 'splitting'});
      await r.close();
      expect(await FluentAccountRegistry.instance.pendingSplits(), [copy]);
      await init();
      await FluentDb.switchTo('a');
      expect(await FluentDb.count<Order>(), 1);
      expect(await FluentAccountRegistry.instance.drainKeysOf('a'), isEmpty);
    });

    test('its drain ended under the user\'s own name: the secrets go with it', () async {
      await splitWaits();
      clock.advance(const Duration(minutes: 2));
      api.down = false;
      await start();
      await sync!.syncNow();
      await eventually(() async => (await FluentAccountRegistry.instance.list()).isEmpty);
      expect(api.calls, ['status:a:1']);
      await eventually(() => secretsRemoved.isNotEmpty);
      expect(secretsRemoved, ['a']);
    });
  });

  group('calls with account: at the wrong moment', () {
    test('while the account is deleted: they fail, and nothing of it comes back', () async {
      await init();
      await FluentDb.signIn('a');
      await Order(id: 1, status: 'secret').save();
      final Map<String, int> got = await callsDuring(() => FluentDb.removeAccount('a'));
      expect(got.keys, everyElement(isIn(['0', '1', 'unknownAccount', 'cancelled'])), reason: '$got');
      expect(got.containsKey('0'), isFalse, reason: 'an empty new database answered: $got');
      expect((FluentDbInternals.openAccounts.length, File(await fileOf('a')).existsSync()), (0, false));
      await FluentDb.signIn('a');
      await Order(id: 5, status: 'after').save();
      await stop();
      await init();
      await FluentDb.switchTo('a');
      expect((await FluentDb.find<Order>()).map((o) => o.id), [5]);
    });

    test('while a closed account opens again: they wait for the open', () async {
      await init();
      await FluentDb.signIn('a');
      await Order(id: 1, status: 'x').save();
      for (int i = 0; i < 3; i++) {
        final Map<String, int> got = await callsDuring(() async {
          await FluentDb.signOut(data: FluentAccountData.keep);
          await FluentDb.switchTo('a');
        });
        expect(got.keys, everyElement(isIn(['1', 'cancelled'])), reason: '$got');
      }
    });

    test('while a fresh sign-in sets its files aside: they wait, and both databases are whole', () async {
      await withUnsent();
      await FluentDb.signOut();
      final Map<String, int> got = await callsDuring(() => FluentDb.signIn('a', fresh: true));
      expect(got.keys, everyElement(isIn(['0', '1', 'cancelled'])), reason: '$got');
      expect(await FluentDb.count<Order>(), 0);
      api.down = false;
      await sync!.syncNow();
      await eventually(() => api.calls.isNotEmpty);
      expect(api.calls, ['status:a:1']);
    });
  });

  group('a drain that ran out while the app was closed', () {
    Future<FluentIssue> dropped() async {
      await stop();
      clock.advance(const Duration(days: 8));
      await init();
      expect(await stateOf('a'), isNull);
      return issues.singleWhere((i) => i.kind == FluentIssueKind.unsentChangesDiscarded);
    }

    test('the warning names how many changes were dropped', () async {
      await withUnsent();
      await Order(id: 2, status: 'new').save();
      await FluentDb.signOut();
      final FluentIssue i = await dropped();
      expect(i.title, contains('could not send 2 change(s)'));
    });

    test('a file that does not open: the number is not known, and the warning says so', () async {
      await withUnsent();
      await FluentDb.signOut();
      await stop();
      final String file = await fileOf('a');
      for (final String part in ['-wal', '-shm']) {
        if (File('$file$part').existsSync()) File('$file$part').deleteSync();
      }
      File(file).writeAsStringSync('no database ' * 1000);
      final FluentIssue i = await dropped();
      expect(i.title, allOf(contains('its changes'), isNot(contains('0 change'))));
      expect(File(file).existsSync(), isFalse);
    });
  });

  test('a claim of a background run written before the clock went back holds nothing up', () async {
    await init();
    await start();
    await FluentDb.signIn('a');
    await Order(id: 1, status: 'x').save();
    await sync!.syncNow();
    await sync!.stop();
    sync = null;
    await workerHolds('a', FluentClock.millis + const Duration(days: 365).inMilliseconds);
    await FluentDb.removeAccount('a');
    expect(await stateOf('a'), isNull);
    expect(File(await fileOf('a')).existsSync(), isFalse);
    await FluentDb.signIn('a');
    expect(await FluentDb.count<Order>(), 0);
  });

  test('a claim within the time a real one can have is kept, one past it is not', () async {
    for (final (int minutes, bool held) in [(1, true), (19, true), (21, false)]) {
      await init();
      await start();
      await FluentDb.signIn('a');
      await sync!.stop();
      sync = null;
      await workerHolds('a', FluentClock.millis + minutes * 60000);
      await FluentDb.removeAccount('a');
      expect(File(await fileOf('a')).existsSync(), held, reason: '$minutes min');
      await stop();
      await wipe();
    }
  });
}

class _Extra extends FluentStorable {
  _Extra({this.id});
  final int? id;
  @override
  Map<String, dynamic> buildJson() => {'id': id};
}

class _ExtraProvider extends FluentProvider<_Extra> {
  @override
  String get tableName => 'extras';
  @override
  _Extra get modelSample => _Extra();
  @override
  _Extra fromJson(Map<String, dynamic> json) => _Extra(id: json['id'] as int?);
}
