// The sign-out drain (dev.6 A10): signOut() deletes at once without unsent changes, retires the account with some
// (push only, afterSignOut: drop routes drop theirs), deletes it once drained (onDrained) or after drainFor (warning),
// signing in again takes it back, deletions a crash or a background worker interrupted are finished at the next start.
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
  StreamSubscription<FluentIssue>? listening;

  List<FluentGroup> groups() => [FluentGroup.account(name: 'user', providers: [OrderProvider.new, TodoProvider.new])];

  Future<void> init({Duration? drainFor = const Duration(days: 7)}) =>
      FluentDb.init(groups(), accounts: FluentAccountsConfig(startAccount: FluentStartAccount.none, drainFor: drainFor));

  final List<String> routeIds = [];

  List<FluentRoute> routes(FluentAccount a) {
    routeIds.add(a.id);
    return [
    FluentRoute.event<Order>('status', when: (o, n) => n != null && o?.status != n.status, send: api.sender('status'), window: FluentWindow.immediate),
    FluentRoute.event<Order>('analytics', when: (o, n) => n != null, send: api.sender('analytics'), window: FluentWindow.immediate, afterSignOut: FluentAfterSignOut.drop),
    FluentRoute.state<Todo>(onPush: api.push, onPull: api.pull, window: FluentWindow.immediate),
  ];
  }

  Future<FluentAutoSync> start({FutureOr<void> Function(FluentAccount a, FluentDrainReport r)? onDrained}) async {
    sync = await FluentDb.autoSync(
      () => FluentSyncSetup(
        groups: const [],
        routes: const [],
        accountRoutes: routes,
        onDrained: onDrained ?? (a, r) => drained.add((a, r)),
        stableFor: Duration.zero,
      ),
    );
    return sync!;
  }

  Future<FluentAccountState?> stateOf(String id) async => (await FluentDb.accounts()).where((a) => a.id == id).firstOrNull?.state;

  setUp(() async {
    api = Api();
    clock = FluentTestClock()..set(DateTime(2026, 12, 1, 12));
    issues.clear();
    drained.clear();
    routeIds.clear();
    listening = FluentDb.onIssue().listen(issues.add);
    await FluentAccountRegistry.instance.reset();
  });

  tearDown(() async {
    await sync?.stop();
    sync = null;
    await listening?.cancel();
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

  /// Signs 'a' in with sync running and leaves one unsent status change (the server is down).
  Future<void> withUnsent() async {
    await init();
    await start();
    await FluentDb.signIn('a');
    api.down = true;
    await Order(id: 1, status: 'new').save();
    await sync!.syncNow();
    expect(api.calls, isEmpty);
  }

  group('nothing to send', () {
    test('signOut() deletes the account at once: files, record, active account', () async {
      await init();
      await FluentDb.signIn('a');
      await Order(id: 1, status: 'new').save(); // no sync: nothing is captured, nothing unsent
      await FluentDb.signOut();
      expect(FluentDb.account, isNull);
      expect(await FluentDb.accounts(), isEmpty);
      expect(File(await fileOf('a')).existsSync(), isFalse);
      expect(drained, isEmpty);
    });

    test('only changes of afterSignOut.drop routes: dropped, deleted at once', () async {
      await init();
      await start();
      await FluentDb.signIn('a');
      api.down = true;
      await Order(id: 1, status: 'new').save();
      await sync!.syncNow();
      api.down = false;
      await Order(id: 1, status: 'new').save(); // no status change: only an analytics entry waits... plus the first status one
      await sync!.syncNow(); // the status entry goes; the analytics ones too
      api.down = true;
      await FluentDb.providerOf<Order>().updateById(1, {'status': 'new'}); // analytics only (status unchanged)
      await FluentDb.signOut();
      expect(await stateOf('a'), isNull, reason: 'the waiting analytics entry is dropped, nothing else waited');
      expect(File(await fileOf('a')).existsSync(), isFalse);
    });
  });

  group('drain', () {
    test('unsent changes: the account is retired, sent push only, then deleted and onDrained called', () async {
      await withUnsent();
      final int pulls = api.pulls;
      await FluentDb.signOut();
      expect(FluentDb.account, isNull);
      expect(await stateOf('a'), FluentAccountState.retired);
      expect(FluentDb.isOpen(dbKey: FluentDbKey(dbOf('a'))), isTrue, reason: 'it stays open to send');
      expect(api.calls, isEmpty, reason: 'analytics (drop) entries are discarded at the sign-out');
      api.down = false;
      await sync!.syncNow();
      expect(api.calls, ['status:a:1']);
      expect(api.pulls, pulls, reason: 'a retired account never pulls');
      await eventually(() async => await stateOf('a') == null, reason: 'deleted once drained');
      expect(File(await fileOf('a')).existsSync(), isFalse);
      expect(drained.single.$1.id, 'a');
      expect(drained.single.$2.sent, 1);
      expect(drained.single.$2.expired, isFalse);
    });

    test('pending rows of a state route are drained too', () async {
      await init();
      await start();
      await FluentDb.signIn('a');
      api.down = true;
      await Todo(title: 'x').save();
      await sync!.syncNow();
      await FluentDb.signOut();
      expect(await stateOf('a'), FluentAccountState.retired);
      api.down = false;
      await sync!.syncNow();
      expect(api.pushed, ['x']);
      await eventually(() async => await stateOf('a') == null);
    });

    test('without auto sync the retired account waits (nothing deletes it)', () async {
      await withUnsent();
      await sync!.stop();
      sync = null;
      await FluentDb.signOut();
      expect(await stateOf('a'), FluentAccountState.retired);
      await pumpEventQueue();
      expect(File(await fileOf('a')).existsSync(), isTrue);
    });

    test('a failing onDrained is reported; the account is deleted all the same', () async {
      await init();
      await start(onDrained: (a, r) => throw StateError('revoke failed'));
      await FluentDb.signIn('a');
      api.down = true;
      await Order(id: 1, status: 'new').save();
      await sync!.syncNow();
      await FluentDb.signOut();
      api.down = false;
      await sync!.syncNow();
      await eventually(() async => await stateOf('a') == null);
    });

    test('another account keeps working while one drains', () async {
      await withUnsent();
      await FluentDb.signOut();
      await FluentDb.signIn('b');
      api.down = false;
      await Order(id: 7, status: 'new').save();
      await sync!.syncNow();
      expect(api.calls, containsAll(['status:a:1', 'status:b:7']));
      await eventually(() async => await stateOf('a') == null);
      expect(await stateOf('b'), FluentAccountState.active);
    });
  });

  group('signing in again', () {
    test('takes the retired database back: active, its changes kept and sent as its own, not deleted', () async {
      await withUnsent();
      await FluentDb.signOut();
      await FluentDb.signIn('a');
      expect(await stateOf('a'), FluentAccountState.active);
      expect(FluentDbInternals.isRetired('a'), isFalse);
      api.down = false;
      await sync!.syncNow();
      expect(api.calls, contains('status:a:1'));
      await pumpEventQueue();
      expect(await stateOf('a'), FluentAccountState.active, reason: 'a drained re-signed-in account is not deleted');
      expect(drained, isEmpty);
    });

    test('fresh: true for an account that is not retired changes nothing', () async {
      await init();
      await FluentDb.signIn('a', fresh: true);
      expect(FluentDb.account, 'a');
      await Todo(title: 'kept').save();
      await FluentDb.signOut(data: FluentAccountData.keep);
      await FluentDb.signIn('a', fresh: true);
      expect((await FluentDb.find<Todo>()).single.title, 'kept');
    });

    test('signOut(keep) of a retired account ends its drain and keeps its data', () async {
      await withUnsent();
      await FluentDb.signOut();
      await FluentDb.signOut(account: 'a', data: FluentAccountData.keep);
      expect(await stateOf('a'), FluentAccountState.closed);
      expect(FluentDbInternals.isRetired('a'), isFalse);
      expect(File(await fileOf('a')).existsSync(), isTrue);
    });

    test('removeAccount deletes a retired account at once, unsent changes dropped', () async {
      await withUnsent();
      await FluentDb.signOut();
      await FluentDb.removeAccount('a');
      expect(await stateOf('a'), isNull);
      expect(File(await fileOf('a')).existsSync(), isFalse);
      expect(FluentDbInternals.isRetired('a'), isFalse);
    });
  });

  group('fresh sign-in while retired', () {
    final String copy = FluentAccountIds.drainKey('a', 1);

    test('starts empty; the unsent changes of the last sign-out are still sent from a copy, which then goes', () async {
      await withUnsent();
      await FluentDb.signOut();
      await FluentDb.signIn('a', fresh: true);
      expect(FluentDb.account, 'a');
      expect(await FluentDb.count<Order>(), 0, reason: 'a clean start');
      expect([for (final FluentAccount x in await FluentDb.accounts()) (x.id, x.state)], [('a', FluentAccountState.active)], reason: 'the copy is no account of the app');
      expect(File(await fileOf(copy)).existsSync(), isTrue);
      expect(FluentDbInternals.isRetired(copy), isTrue);
      expect(FluentDbInternals.isRetired('a'), isFalse);
      await Order(id: 5, status: 'new').save();
      api.down = false;
      await sync!.syncNow();
      expect(api.calls, containsAll(['status:a:1', 'status:a:5']), reason: 'both carry the user id: the app picks credentials by it');
      // The record goes last, after the files: a crash between them is finished at the next start.
      await eventually(() async => (await FluentAccountRegistry.instance.drainKeysOf('a')).isEmpty, reason: 'the copy is deleted once drained');
      expect(File(await fileOf(copy)).existsSync(), isFalse);
      expect(drained.single.$1.id, 'a');
      expect(drained.single.$1.state, FluentAccountState.retired);
      expect(drained.single.$2.sent, 1);
      expect(await stateOf('a'), FluentAccountState.active, reason: 'the new account stays');
      expect(await FluentDb.count<Order>(), 1);
      expect(routeIds.where((id) => id.contains('\u0000') || id.contains('\u0001')), isEmpty, reason: 'accountRoutes never sees an internal key');
    });

    test('twice: two copies drain at once, each from its own file, entries never mixed', () async {
      await withUnsent(); // a: order 1 unsent
      await FluentDb.signOut();
      await FluentDb.signIn('a', fresh: true);
      await Order(id: 2, status: 'new').save();
      await sync!.syncNow();
      await FluentDb.signOut();
      await FluentDb.signIn('a', fresh: true);
      expect(await FluentAccountRegistry.instance.drainKeysOf('a'), unorderedEquals([copy, FluentAccountIds.drainKey('a', 2)]));
      expect(await FluentDb.count<Order>(), 0);
      api.down = false;
      await sync!.syncNow();
      expect(api.calls.where((c) => c.startsWith('status:')), unorderedEquals(['status:a:1', 'status:a:2']));
      await eventually(() async => (await FluentAccountRegistry.instance.drainKeysOf('a')).isEmpty, reason: 'both copies deleted');
      expect(drained, hasLength(2));
      expect(await stateOf('a'), FluentAccountState.active);
    });

    test('removeAccount drops the copies too; the user is gone entirely', () async {
      await withUnsent();
      await FluentDb.signOut();
      await FluentDb.signIn('a', fresh: true);
      await FluentDb.removeAccount('a');
      expect(await FluentDb.accounts(), isEmpty);
      expect(File(await fileOf(copy)).existsSync(), isFalse);
      expect(File(await fileOf('a')).existsSync(), isFalse);
      expect(await FluentAccountRegistry.instance.drainKeysOf('a'), isEmpty);
      expect(FluentDbInternals.isRetired(copy), isFalse);
    });

    test('signing out the new account (keep) leaves the copy draining', () async {
      await withUnsent();
      await FluentDb.signOut();
      await FluentDb.signIn('a', fresh: true);
      await FluentDb.signOut(data: FluentAccountData.keep);
      api.down = false;
      await sync!.syncNow();
      expect(api.calls, contains('status:a:1'));
      await eventually(() async => !File(await fileOf(copy)).existsSync());
      expect(await stateOf('a'), FluentAccountState.closed);
    });

    test('the copy keeps the drain deadline of the sign-out: at the next start a copy that ran out is deleted, the user stays', () async {
      await withUnsent();
      await FluentDb.signOut();
      clock.advance(const Duration(days: 6));
      await FluentDb.signIn('a', fresh: true);
      await Order(id: 9, status: 'kept').save();
      await sync!.stop();
      sync = null;
      await FluentDb.close();
      clock.advance(const Duration(days: 1, hours: 1)); // the sign-out was 7 days and 1 hour ago
      await init();
      expect(File(await fileOf(copy)).existsSync(), isFalse);
      expect(issues.where((i) => i.kind == FluentIssueKind.unsentChangesDiscarded), isNotEmpty);
      expect(await stateOf('a'), FluentAccountState.closed, reason: 'kept (startAccount: none signs nobody in)');
      await FluentDb.switchTo('a');
      expect((await FluentDb.findAll<Order>()).map((o) => o.status), ['kept']);
    });

    test('a copy still draining is opened again at the next start and drains there', () async {
      await withUnsent();
      await FluentDb.signOut();
      await FluentDb.signIn('a', fresh: true);
      await sync!.stop();
      sync = null;
      await FluentDb.close();
      await init();
      expect(FluentDb.isOpen(dbKey: FluentDbKey(dbOf(copy))), isTrue);
      api.down = false;
      await start();
      await sync!.syncNow();
      expect(api.calls, contains('status:a:1'));
      await eventually(() async => !File(await fileOf(copy)).existsSync());
    });

    test('a background worker syncing the retired database: accountBusy, nothing changes', () async {
      await withUnsent();
      await FluentDb.signOut();
      final Database db = FluentDb.providerOf<Order>(account: 'a').db;
      await db.execute('CREATE TABLE IF NOT EXISTS __fluent_sync_owner (id INTEGER PRIMARY KEY CHECK (id = 1), owner TEXT NOT NULL, kind TEXT NOT NULL, alive_until INTEGER NOT NULL, wanted INTEGER NOT NULL DEFAULT 0)');
      await db.execute('DELETE FROM __fluent_sync_owner');
      await db.insert('__fluent_sync_owner', {'id': 1, 'owner': 'w', 'kind': 'worker', 'alive_until': FluentClock.millis + 60000});
      await expectLater(FluentDb.signIn('a', fresh: true), failsWith(FluentErrorCode.accountBusy));
      expect(await stateOf('a'), FluentAccountState.retired);
      expect(FluentDbInternals.isRetired('a'), isTrue);
      expect(await FluentAccountRegistry.instance.drainKeysOf('a'), isEmpty);
      expect(File(await fileOf(copy)).existsSync(), isFalse);
    });

    test('a file that cannot be moved: everything goes back, accountBusy, the account still drains', () async {
      await withUnsent();
      await FluentDb.signOut();
      Directory(await fileOf(copy)).createSync(); // the main file cannot be renamed onto a directory
      await expectLater(FluentDb.signIn('a', fresh: true), failsWith(FluentErrorCode.accountBusy));
      Directory(await fileOf(copy)).deleteSync();
      expect(await stateOf('a'), FluentAccountState.retired);
      expect(FluentDbInternals.isRetired('a'), isTrue);
      expect(await FluentAccountRegistry.instance.drainKeysOf('a'), isEmpty);
      expect(await FluentDb.count<Order>(account: 'a'), 1, reason: 'its rows are back in place');
      api.down = false;
      await sync!.syncNow();
      expect(api.calls, contains('status:a:1'));
      await eventually(() async => await stateOf('a') == null);
    });

    test('a crash after the split was stored: the next start moves the files and the copy drains', () async {
      await withUnsent();
      await FluentDb.signOut();
      await sync!.stop();
      sync = null;
      await FluentDb.close();
      expect(await FluentAccountRegistry.instance.beginSplit('a', copy), isTrue); // crashed right after this write
      await init();
      expect(await stateOf('a'), FluentAccountState.closed, reason: 'a new account, nothing in it');
      expect(FluentDbInternals.isRetired(copy), isTrue);
      expect(File(await fileOf('a')).existsSync(), isFalse);
      api.down = false;
      await start();
      await sync!.syncNow();
      expect(api.calls, contains('status:a:1'));
      await eventually(() async => !File(await fileOf(copy)).existsSync());
      await FluentDb.signIn('a');
      expect(await FluentDb.count<Order>(), 0);
    });

    test('a crash after the main file moved: the next start keeps it at the copy and claims it for the copy', () async {
      await withUnsent();
      await FluentDb.signOut();
      await sync!.stop();
      sync = null;
      await FluentDb.close();
      expect(await FluentAccountRegistry.instance.beginSplit('a', copy), isTrue);
      File(await fileOf('a')).renameSync(await fileOf(copy)); // crashed before the copy was claimed
      await init();
      expect(FluentDbInternals.isRetired(copy), isTrue);
      expect(await FluentDb.count<Order>(account: 'a'), 0, reason: 'the user is a new, empty account');
      expect(FluentDb.isOpen(dbKey: FluentDbKey(dbOf(copy))), isTrue, reason: 'opened for its own key: no account mismatch');
    });

    test('ids with NUL or SOH are refused; a drain key cannot be signed in or switched to', () async {
      await init();
      await expectLater(FluentDb.signIn('x\u0000y'), failsWith(FluentErrorCode.invalidArgument));
      await expectLater(FluentDb.signIn('x\u0001y'), failsWith(FluentErrorCode.invalidArgument));
      await expectLater(FluentDb.signIn(copy), failsWith(FluentErrorCode.unknownAccount));
      await expectLater(FluentDb.switchTo(copy), failsWith(FluentErrorCode.unknownAccount));
    });
  });

  group('deadline', () {
    test('the sync engine ends a drain that ran out: onDrained (expired, left), then deleted with a warning', () async {
      await FluentDb.init(groups(), accounts: const FluentAccountsConfig(startAccount: FluentStartAccount.none, drainFor: Duration(hours: 1)));
      await start();
      await FluentDb.signIn('a');
      api.down = true;
      await Order(id: 1, status: 'new').save();
      await sync!.syncNow();
      await FluentDb.signOut();
      await sync!.syncNow();
      expect(await stateOf('a'), FluentAccountState.retired);
      clock.advance(const Duration(minutes: 59));
      await sync!.syncNow();
      await pumpEventQueue();
      expect(await stateOf('a'), FluentAccountState.retired, reason: 'one minute left');
      clock.advance(const Duration(minutes: 1));
      await sync!.syncNow();
      await eventually(() async => await stateOf('a') == null);
      expect(drained.single.$2.expired, isTrue);
      expect(drained.single.$2.left, 1);
      expect(issues.where((i) => i.kind == FluentIssueKind.unsentChangesDiscarded), isNotEmpty);
    });

    test('drainFor null keeps trying: never deleted while something waits', () async {
      await FluentDb.init(groups(), accounts: const FluentAccountsConfig(startAccount: FluentStartAccount.none, drainFor: null));
      await start();
      await FluentDb.signIn('a');
      api.down = true;
      await Order(id: 1, status: 'new').save();
      await sync!.syncNow();
      await FluentDb.signOut();
      clock.advance(const Duration(days: 3650));
      await sync!.syncNow();
      await pumpEventQueue();
      expect(await stateOf('a'), FluentAccountState.retired);
    });

    test('at the next start: a drain that ran out is deleted (warning), one that did not is opened to go on', () async {
      await withUnsent();
      await FluentDb.signOut();
      await FluentDb.signIn('b');
      api.down = true;
      await Order(id: 2, status: 'new').save();
      await sync!.syncNow();
      clock.advance(const Duration(days: 1));
      await FluentDb.signOut(); // b retired a day later than a
      await sync!.stop();
      sync = null;
      await FluentDb.close();
      clock.advance(const Duration(days: 6, hours: 1)); // a: 7 days and 1 hour, b: 6 days and 1 hour
      await init();
      expect(await stateOf('a'), isNull);
      expect(File(await fileOf('a')).existsSync(), isFalse);
      expect(issues.where((i) => i.kind == FluentIssueKind.unsentChangesDiscarded), isNotEmpty);
      expect(await stateOf('b'), FluentAccountState.retired);
      expect(FluentDb.isOpen(dbKey: FluentDbKey(dbOf('b'))), isTrue, reason: 'opened so sync can drain it');
      api.down = false;
      await start();
      await sync!.syncNow();
      expect(api.calls, contains('status:b:2'));
      await eventually(() async => await stateOf('b') == null);
    });

    test('a clock set back never deletes early', () async {
      await withUnsent();
      await FluentDb.signOut();
      await sync!.stop();
      sync = null;
      await FluentDb.close();
      clock.set(DateTime(2020));
      await init();
      expect(await stateOf('a'), FluentAccountState.retired);
    });
  });

  // dev.8.4: signOut(sendAndKeep) sends the unsent changes like a drain, then closes the account and keeps its data.
  group('signOut(sendAndKeep)', () {
    Future<void> leave({String? account}) => FluentDb.signOut(account: account, data: FluentAccountData.sendAndKeep);

    Future<void> closed(String id) => eventually(() async => await stateOf(id) == FluentAccountState.closed && !FluentDb.isOpen(dbKey: FluentDbKey(dbOf(id))), reason: 'closed once drained');

    Future<void> restart({Duration? drainFor = const Duration(days: 7)}) async {
      await sync?.stop();
      sync = null;
      await FluentDb.close();
      FluentDbInternals.reset();
      await init(drainFor: drainFor);
    }

    test('unsent changes are sent push only, then the account closes with its data; onDrained says so', () async {
      await withUnsent();
      final int pulls = api.pulls;
      await leave();
      expect(FluentDb.account, isNull);
      expect(await stateOf('a'), FluentAccountState.retired);
      await expectLater(FluentDb.save(Order(id: 9, status: 'x'), account: 'a'), failsWith(FluentErrorCode.accountClosed));
      api.down = false;
      await sync!.syncNow();
      await closed('a');
      expect(api.calls, ['status:a:1']);
      expect(api.pulls, pulls);
      expect((drained.single.$1.id, drained.single.$2.sent, drained.single.$2.left, drained.single.$2.expired, drained.single.$2.kept), ('a', 1, 0, false, true));
      expect(issues.where((i) => i.kind == FluentIssueKind.unsentChangesDiscarded), isEmpty);
      await FluentDb.signIn('a');
      expect((await FluentDb.find<Order>()).map((o) => (o.id, o.status)), [(1, 'new')]);
      await sync!.syncNow();
      expect(api.calls, ['status:a:1'], reason: 'nothing is sent twice');
    });

    test('nothing unsent, or only changes of drop routes: closed at once, no onDrained', () async {
      await init();
      await start();
      await FluentDb.signIn('a');
      await Order(id: 1, status: 'new').save();
      await sync!.syncNow();
      final int calls = api.calls.length;
      await leave();
      expect(await stateOf('a'), FluentAccountState.closed);
      expect(File(await fileOf('a')).existsSync(), isTrue);
      await FluentDb.signIn('a');
      api.down = true;
      await Order(id: 1, status: 'new').save(); // no status change: analytics (drop) only
      await leave();
      expect(await stateOf('a'), FluentAccountState.closed);
      api.down = false;
      await sync!.syncNow();
      expect((api.calls.length, drained.length), (calls, 0));
    });

    test('drainFor over: sending stops, nothing is deleted, the changes go after the next sign-in', () async {
      await withUnsent();
      await leave();
      clock.advance(const Duration(days: 7, seconds: 1));
      await sync!.syncNow();
      await closed('a');
      expect((drained.single.$2.expired, drained.single.$2.left, drained.single.$2.kept), (true, 1, true));
      expect(issues.where((i) => i.kind == FluentIssueKind.unsentChangesDiscarded), isEmpty);
      api.down = false;
      await sync!.syncNow();
      expect(api.calls, isEmpty);
      await FluentDb.signIn('a');
      await sync!.syncNow();
      expect(api.calls, contains('status:a:1'));
    });

    test('over a restart: still draining it goes on and is kept; run out it is closed at the start', () async {
      await withUnsent();
      await leave();
      await restart();
      expect(await stateOf('a'), FluentAccountState.retired);
      clock.advance(const Duration(days: 8));
      await restart();
      expect(await stateOf('a'), FluentAccountState.closed);
      expect(FluentDb.isOpen(dbKey: FluentDbKey(dbOf('a'))), isFalse);
      await FluentDb.signIn('a');
      expect(await FluentDb.count<Order>(), 1);
      await leave();
      await restart();
      api.down = false;
      await start();
      await sync!.syncNow();
      await closed('a');
      expect(api.calls, ['status:a:1']);
    });

    test('the last sign-out decides: delete after it deletes, it after delete keeps, removeAccount deletes', () async {
      await withUnsent();
      await leave();
      await FluentDb.signOut(account: 'a');
      await leave(account: 'a');
      expect(await stateOf('a'), FluentAccountState.retired);
      api.down = false;
      await sync!.syncNow();
      await closed('a');
      await FluentDb.signIn('a');
      api.down = true;
      await Order(id: 2, status: 'new').save();
      await leave();
      await FluentDb.signOut(account: 'a');
      api.down = false;
      await sync!.syncNow();
      await eventually(() async => await stateOf('a') == null, reason: 'deleted once drained');
      expect(drained.map((d) => d.$2.kept), [true, false]);
      await FluentDb.signIn('a');
      api.down = true;
      await Order(id: 3, status: 'new').save();
      await leave();
      await FluentDb.removeAccount('a');
      expect(File(await fileOf('a')).existsSync(), isFalse);
    });

    test('signed in again while it sends: active, nothing lost; a later delete is a delete', () async {
      await withUnsent();
      await leave();
      await FluentDb.signIn('a');
      expect(await stateOf('a'), FluentAccountState.active);
      await FluentDb.signOut();
      api.down = false;
      await sync!.syncNow();
      await eventually(() async => await stateOf('a') == null);
    });

    test('signIn(fresh: true) while it sends: empty; the old database is sent from its copy, then deleted', () async {
      await withUnsent();
      await leave();
      await FluentDb.signIn('a', fresh: true);
      expect(await FluentDb.count<Order>(), 0);
      api.down = false;
      await sync!.syncNow();
      expect(api.calls, contains('status:a:1'));
      await eventually(() => drained.isNotEmpty);
      expect(drained.single.$2.kept, isFalse);
      await eventually(() async => (await FluentAccountRegistry.instance.drainKeysOf('a')).isEmpty);
      expect(await stateOf('a'), FluentAccountState.active);
    });

    test('an account without a route: nothing could send it, so it closes with its changes', () async {
      await init();
      await start();
      await FluentDb.signIn('a');
      api.down = true;
      await Todo(title: 'x').save();
      await sync!.stop();
      sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], routes: const [], accountRoutes: (a) => const [], stableFor: Duration.zero));
      await leave();
      await sync!.syncNow();
      await closed('a');
      await FluentDb.signIn('a');
      expect(await FluentDb.count<Todo>(), 1);
    });
  });

  // dev.8.4: after signOut(keep) nothing of the account is sent until it signs in again.
  group('signOut(keep) sends nothing', () {
    test('opened with account: it is read and written, not sent or pulled; signed in again everything goes', () async {
      await withUnsent();
      api.down = false;
      await FluentDb.signOut(data: FluentAccountData.keep);
      final int pulls = api.pulls;
      expect(await FluentDb.count<Order>(account: 'a'), 1);
      await FluentDb.save(Order(id: 2, status: 'new'), account: 'a');
      await sync!.syncNow();
      clock.advance(const Duration(hours: 1));
      await sync!.syncNow();
      expect(api.calls, isEmpty);
      expect(api.pulls, pulls);
      await FluentDb.signIn('a');
      await eventually(() => api.calls.contains('status:a:1') && api.calls.contains('status:a:2'), reason: 'sent without a further call');
      await eventually(() => api.pulls > pulls, reason: 'pulled too');
    });

    test('a sign-out that cannot be stored fails and changes nothing: still signed in and syncing', () async {
      await withUnsent();
      final Database registry = await databaseFactory.openDatabase('${await getDatabasesPath()}/${FluentAccountRegistry.fileName}', options: OpenDatabaseOptions(singleInstance: false));
      addTearDown(registry.close);
      await registry.execute("CREATE TRIGGER full BEFORE UPDATE ON ${FluentAccountRegistry.table} WHEN NEW.state = 'signed_out' BEGIN SELECT RAISE(ABORT, 'disk full'); END");
      await expectLater(FluentDb.signOut(data: FluentAccountData.keep), throwsA(isA<FluentException>()));
      expect(FluentDb.account, 'a');
      expect(await stateOf('a'), FluentAccountState.active);
      api.down = false;
      clock.advance(const Duration(hours: 1));
      await sync!.syncNow();
      expect(api.calls, contains('status:a:1'));
      await registry.execute('DROP TRIGGER full');
      await FluentDb.signOut(data: FluentAccountData.keep);
      expect(await stateOf('a'), FluentAccountState.closed);
    });

    test('syncWithServer(account:) of the app still syncs it', () async {
      await init();
      await start();
      await FluentDb.signIn('a');
      api.down = true;
      await Todo(id: 1, title: 'x').save();
      await sync!.syncNow();
      api.down = false;
      await FluentDb.signOut(data: FluentAccountData.keep);
      final FluentSyncResult<Todo> r = await FluentDb.syncWithServer<Todo>(strategy: FluentSyncStrategy.push, onPush: api.push, account: 'a');
      expect((r.isSuccess, r.pushed), (true, 1));
      expect(api.pushed, ['x']);
    });

    test('over a restart too; switchTo counts as a sign-in', () async {
      await withUnsent();
      api.down = false;
      await FluentDb.signOut(data: FluentAccountData.keep);
      await sync!.stop();
      await FluentDb.close();
      FluentDbInternals.reset();
      await init();
      await start();
      expect(await FluentDb.count<Order>(account: 'a'), 1);
      clock.advance(const Duration(hours: 1)); // past the wait after the failed try
      await sync!.syncNow();
      expect(api.calls, isEmpty);
      await FluentDb.switchTo('a');
      await eventually(() => api.calls.contains('status:a:1'));
    });

    test('its unsent changes do not hold its database open; other accounts still send', () async {
      await withUnsent();
      api.down = false;
      await FluentDb.signOut(data: FluentAccountData.keep);
      expect(await FluentDb.count<Order>(account: 'a'), 1);
      await FluentDb.signIn('b');
      await Order(id: 5, status: 'new').save();
      await sync!.syncNow();
      expect(api.calls, ['status:b:5', 'analytics:b:5']);
      for (int i = 0; i < 50 && FluentDb.isOpen(dbKey: FluentDbKey(dbOf('a'))); i++) {
        clock.advance(const Duration(minutes: 6));
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(FluentDb.isOpen(dbKey: FluentDbKey(dbOf('a'))), isFalse, reason: 'idle: closed');
      expect(api.calls, ['status:b:5', 'analytics:b:5']);
    });
  });

  // dev.8.4: the calls of auto sync itself (its claim is renewed every 2 min, routes are run) are no use of an account.
  group('closeIdleAfter while auto sync runs', () {
    for (final bool pulls in [false, true]) {
      test('an open account nobody uses closes (state route: $pulls); a call of the app opens it again', () async {
        await init();
        sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], routes: const [], stableFor: Duration.zero, accountRoutes: (a) => [
          FluentRoute.event<Order>('status', when: (o, n) => n != null, send: api.sender('status'), window: FluentWindow.immediate),
          if (pulls) FluentRoute.state<Todo>(onPush: api.push, onPull: api.pull, window: FluentWindow.immediate),
        ]));
        await FluentDb.signIn('a');
        await FluentDb.save(Order(id: 1, status: 'x'));
        await sync!.syncNow();
        await FluentDb.signIn('b');
        await sync!.syncNow();
        for (int m = 0; m < 4; m++) {
          clock.advance(const Duration(minutes: 1));
          await Future<void>.delayed(const Duration(milliseconds: 15));
        }
        expect(FluentDbInternals.openAccounts, contains('a'), reason: 'not before closeIdleAfter (5 min)');
        for (int m = 0; m < 30 && FluentDbInternals.openAccounts.contains('a'); m++) {
          clock.advance(const Duration(minutes: 1));
          await Future<void>.delayed(const Duration(milliseconds: 15));
        }
        expect(FluentDbInternals.openAccounts, isNot(contains('a')));
        expect(FluentDbInternals.openAccounts, contains('b'), reason: 'the active one stays');
        expect(await FluentDb.count<Order>(account: 'a'), 1);
      });
    }

    test('an account the app reads every 2 min stays open', () async {
      await init();
      await start();
      await FluentDb.signIn('a');
      await FluentDb.signIn('b');
      await sync!.syncNow();
      for (int m = 0; m < 30; m++) {
        clock.advance(const Duration(minutes: 1));
        if (m.isEven) await FluentDb.count<Order>(account: 'a');
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(FluentDbInternals.openAccounts, contains('a'));
      }
    });
  });

  // dev.8.4: a file that cannot be asked who syncs it may be a worker's: it is not deleted under it.
  group('removeAccount of a file another connection holds', () {
    for (final bool open in [true, false]) {
      test('its files stay (${open ? 'open' : 'closed'}) and go at the start after', () async {
        await FluentDb.init([
          FluentGroup.account(name: 'user', providers: [OrderProvider.new, TodoProvider.new], config: const FluentDbConfig(busyTimeout: Duration(milliseconds: 300))),
        ], accounts: const FluentAccountsConfig(startAccount: FluentStartAccount.none));
        await start();
        await FluentDb.signIn('a');
        await FluentDb.save(Order(id: 1, status: 'x'));
        await sync!.syncNow();
        await sync!.stop();
        sync = null;
        if (!open) {
          await FluentDb.signIn('b');
          await FluentDbInternals.closeAccount('a');
        }
        final Database raw = await databaseFactory.openDatabase(await fileOf('a'), options: OpenDatabaseOptions(singleInstance: false));
        await raw.execute('BEGIN IMMEDIATE');
        clock.reset(); // the real one: Android waits 2.5 s in each open of a locked file, which counts as waiting
        await FluentDb.removeAccount('a').timeout(const Duration(seconds: 12));
        final bool there = File(await fileOf('a')).existsSync();
        await raw.execute('ROLLBACK');
        await raw.close();
        expect(there, isTrue);
        expect(await stateOf('a'), FluentAccountState.deleting);
        await FluentDb.close();
        await init();
        expect(File(await fileOf('a')).existsSync(), isFalse);
        expect(await stateOf('a'), isNull);
      });
    }

    test('a damaged file is deleted at once: no worker syncs it', () async {
      await init();
      await FluentDb.signIn('a');
      await FluentDb.save(Order(id: 1, status: 'x'));
      await FluentDb.signIn('b');
      await FluentDbInternals.closeAccount('a');
      File(await fileOf('a')).writeAsStringSync('not a database ' * 400);
      await FluentDb.removeAccount('a');
      expect(File(await fileOf('a')).existsSync(), isFalse);
    });
  });

  group('interrupted deletions', () {
    test('a background worker holding the claim keeps the files, also over a start; the start after its claim ran out deletes them', () async {
      await init();
      await FluentDb.signIn('a');
      final Database db = FluentDb.providerOf<Order>().db;
      await db.execute('CREATE TABLE IF NOT EXISTS __fluent_sync_owner (id INTEGER PRIMARY KEY CHECK (id = 1), owner TEXT NOT NULL, kind TEXT NOT NULL, alive_until INTEGER NOT NULL, wanted INTEGER NOT NULL DEFAULT 0)');
      await db.insert('__fluent_sync_owner', {'id': 1, 'owner': 'w', 'kind': 'worker', 'alive_until': FluentClock.millis + 60000});
      await FluentDb.signOut(data: FluentAccountData.deleteNow);
      expect(File(await fileOf('a')).existsSync(), isTrue);
      expect(await stateOf('a'), FluentAccountState.deleting);
      await expectLater(FluentDb.signIn('a'), failsWith(FluentErrorCode.accountBusy));
      await FluentDb.close();
      await init();
      expect(File(await fileOf('a')).existsSync(), isTrue, reason: 'the worker may still be sending from it');
      expect(await stateOf('a'), FluentAccountState.deleting);
      await FluentDb.close();
      clock.advance(const Duration(minutes: 2));
      await init();
      expect(File(await fileOf('a')).existsSync(), isFalse);
      expect(await stateOf('a'), isNull);
      await FluentDb.signIn('a');
      expect(await FluentDb.count<Order>(), 0, reason: 'a new, empty account');
    });

    test("a worker's claim that ran out does not keep the files", () async {
      await init();
      await FluentDb.signIn('a');
      final Database db = FluentDb.providerOf<Order>().db;
      await db.execute('CREATE TABLE IF NOT EXISTS __fluent_sync_owner (id INTEGER PRIMARY KEY CHECK (id = 1), owner TEXT NOT NULL, kind TEXT NOT NULL, alive_until INTEGER NOT NULL, wanted INTEGER NOT NULL DEFAULT 0)');
      await db.insert('__fluent_sync_owner', {'id': 1, 'owner': 'w', 'kind': 'worker', 'alive_until': FluentClock.millis - 1});
      await FluentDb.signOut(data: FluentAccountData.deleteNow);
      expect(File(await fileOf('a')).existsSync(), isFalse);
    });

    test('a crash after the files were marked: the next start finishes the deletion', () async {
      await init();
      await FluentDb.signIn('a');
      await FluentDb.signOut(data: FluentAccountData.keep);
      await FluentAccountRegistry.instance.markDeleting('a', [await fileOf('a')]);
      await FluentDb.close();
      await init();
      expect(await stateOf('a'), isNull);
      expect(File(await fileOf('a')).existsSync(), isFalse);
    });
  });
}
