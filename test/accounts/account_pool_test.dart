// Open account databases (dev.6 A6): the open limit (maxOpen), the idle close (closeIdleAfter), read pools only for
// the active account and the shared zone while the app is in the foreground, the small page cache of inactive
// accounts, memory warnings, and closes that never leave a connection on a file.
@Timeout(Duration(seconds: 30))
library;

import 'dart:async';
import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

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
  Item fromJson(Map<String, dynamic> json) => Item(id: json['id'] as int?, title: json['title'] as String);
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

/// Lets the idle checks (alarms, account operations) and the read pool changes run to their end.
Future<void> settle() async {
  for (int round = 0; round < 4; round++) {
    await FluentEngine().whenIdle(const Duration(seconds: 5));
    await FluentDbInternals.readersSettled();
    await FluentDbInternals.accountsSettled(); // an idle close runs as an account operation: wait for it, not for a fixed time
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

int readers(String dbName) => FluentEngine().readConnectionCount(dbName);

void main() {
  setUpFluentTests();
  final FluentTestClock clock = FluentTestClock();
  final List<FluentIssue> issues = [];
  StreamSubscription<FluentIssue>? listening;

  Future<void> init({int maxOpen = 4, Duration? closeIdleAfter = const Duration(minutes: 5), int readConnections = 2}) async {
    listening = FluentDb.onIssue().listen(issues.add);
    await FluentDb.init(
      [
        FluentGroup.account(name: 'user', providers: [ItemProvider.new], config: FluentDbConfig(readConnections: readConnections)),
        FluentGroup(dbKey: catalog, providerList: [ProductProvider()], config: FluentDbConfig(readConnections: readConnections)),
      ],
      accounts: FluentAccountsConfig(startAccount: FluentStartAccount.none, maxOpen: maxOpen, closeIdleAfter: closeIdleAfter),
    );
  }

  setUp(() async {
    issues.clear();
    FluentLog.forgetIssues(); // warnings are raised once per run
    await FluentAccountRegistry.instance.reset();
  });

  tearDown(() async {
    FluentDbInternals.appLifecycle(AppLifecycleState.resumed);
    await listening?.cancel();
    await FluentDb.close();
    FluentDbInternals.reset();
    clock.reset();
    await FluentAccountRegistry.instance.reset();
    final Directory dir = Directory(await getDatabasesPath());
    if (dir.existsSync()) {
      for (final FileSystemEntity f in dir.listSync()) {
        if (f is File) f.deleteSync();
      }
    }
  });

  group('settings', () {
    test('maxOpen out of range is clamped with a configFallback warning', () async {
      await init(maxOpen: 0);
      await FluentDb.signIn('a');
      await FluentDb.signIn('b');
      await settle();
      expect(FluentDbInternals.openAccounts, {'b'}, reason: 'maxOpen 0 is 1: only the active account stays open');
      expect(issues.where((i) => i.kind == FluentIssueKind.configFallback && '${i.title} ${i.details}'.contains('maxOpen')), hasLength(1));
    });

    test('maxOpen over 16 is used, with a costlySetting warning; below 1 is 1', () async {
      await init(maxOpen: 40);
      expect(issues.where((i) => i.kind == FluentIssueKind.costlySetting && i.subject == 'maxOpen'), hasLength(1));
      expect(issues.where((i) => i.kind == FluentIssueKind.configFallback), isEmpty);
      for (int i = 0; i < 20; i++) {
        await FluentDb.signIn('a$i');
      }
      await settle();
      expect(FluentDbInternals.openAccounts, hasLength(20), reason: 'more than the old 16 stay open');
    });

    test('maxOpen of 16 warns nothing', () async {
      await init(maxOpen: 16);
      expect(issues.where((i) => i.kind == FluentIssueKind.costlySetting), isEmpty);
    });

    test('maxOpen 0 is 1, with a warning', () async {
      await init(maxOpen: 0);
      expect(issues.where((i) => i.kind == FluentIssueKind.configFallback && '${i.title} ${i.details}'.contains('1 is used')), hasLength(1));
    });

    test('closeIdleAfter over 10 min is used, with a costlySetting warning', () async {
      await init(closeIdleAfter: const Duration(hours: 1));
      expect(issues.where((i) => i.kind == FluentIssueKind.costlySetting && i.subject == 'closeIdleAfter'), hasLength(1));
      clock.set(DateTime(2026, 6, 1, 12));
      await FluentDb.signIn('a');
      await FluentDb.signIn('b');
      await settle();
      clock.advance(const Duration(minutes: 59, seconds: 59));
      await settle();
      expect(FluentDbInternals.openAccounts, {'a', 'b'});
      clock.advance(const Duration(seconds: 2));
      await settle();
      expect(FluentDbInternals.openAccounts, {'b'});
    });

    test('defaults: 4 open, 5 min idle; no warning', () async {
      await init();
      expect(issues.where((i) => i.kind == FluentIssueKind.configFallback), isEmpty);
      expect(const FluentAccountsConfig().maxOpen, 4);
      expect(const FluentAccountsConfig().closeIdleAfter, const Duration(minutes: 5));
    });
  });

  group('open limit', () {
    test('opening one more closes the idle account used longest ago', () async {
      await init(maxOpen: 2);
      await FluentDb.signIn('a');
      await FluentDb.signIn('b');
      await FluentDb.save(Item(title: 'b1'));
      await FluentDb.switchTo('a'); // b was used after a's sign-in... but a is active now
      await FluentDb.signIn('c');
      await settle();
      expect(FluentDbInternals.openAccounts, {'c', 'a'}, reason: 'b was left longest ago of the inactive ones');
      final List<FluentAccount> all = await FluentDb.accounts();
      expect(all.firstWhere((x) => x.id == 'b').state, FluentAccountState.closed);
      expect(await FluentDb.find<Item>(account: 'b'), hasLength(1), reason: 'a closed account opens on its next call');
    });

    test('the active account counts and is never closed (maxOpen 1)', () async {
      await init(maxOpen: 1);
      for (final String id in ['a', 'b', 'c']) {
        await FluentDb.signIn(id);
        await settle();
        expect(FluentDbInternals.openAccounts, {id});
      }
    });

    test('a busy account stays open over the limit (one warning) and closes once idle', () async {
      await init(maxOpen: 1);
      await FluentDb.signIn('a');
      await FluentDb.signIn('b');
      await settle();
      // The first event proves the watch is running (no fixed wait: a phone is slower than the wait was).
      final Completer<void> first = Completer<void>();
      final StreamSubscription<List<Item>> pinned = FluentDb.watch<Item>(account: 'a').listen((_) {
        if (!first.isCompleted) first.complete();
      });
      addTearDown(pinned.cancel);
      await first.future.timeout(const Duration(seconds: 10));
      await settle();
      expect(FluentDbInternals.openAccounts, {'a', 'b'}, reason: 'a watch keeps a open');
      expect(issues.where((i) => i.kind == FluentIssueKind.accountsOverLimit), hasLength(1));
      await pinned.cancel();
      await settle();
      for (int i = 0; i < 300 && FluentDbInternals.openAccounts.length > 1; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10)); // the idle close is an account operation of its own
      }
      expect(FluentDbInternals.openAccounts, {'b'}, reason: 'over the limit: closed as soon as idle');
    });

    test('a call running on an account over the limit is not cut off', () async {
      await init(maxOpen: 1);
      await FluentDb.signIn('a');
      await FluentDb.signIn('b');
      final List<Future<FluentSaveResult>> saves = [for (int i = 0; i < 30; i++) FluentDb.save(Item(title: 'a$i'), account: 'a')];
      await Future.wait(saves);
      await settle();
      expect(FluentDbInternals.openAccounts, {'b'});
      expect(await FluentDb.count<Item>(account: 'a'), 30);
    });

    test('an account with unsent changes stays open (looked at again a minute later), then closes', () async {
      await init(maxOpen: 1);
      clock.set(DateTime(2026, 6, 1, 12));
      await FluentDb.signIn('a');
      Future<void> outbox(String sql) => FluentDb.providerOf<Item>(account: 'a').bookkeeping((ex) => ex.execute(sql), write: true);
      await outbox(
        "INSERT INTO __fluent_outbox (tbl, kind, row_key, route, status, attempts, created_at, entry_key, payload, op) VALUES ('items', 'event', '1', 'r', 'pending', 0, 0, 'k', '{}', 'insert')",
      );
      await FluentDb.signIn('b');
      await settle();
      expect(FluentDbInternals.openAccounts, {'a', 'b'}, reason: 'its unsent change keeps it open for the sync engine');
      expect(issues.where((i) => i.kind == FluentIssueKind.accountsOverLimit), hasLength(1));
      await outbox("DELETE FROM __fluent_outbox WHERE kind = 'event'"); // sent
      await settle();
      expect(FluentDbInternals.openAccounts, {'a', 'b'}, reason: 'not looked at again before the minute passed');
      clock.advance(const Duration(minutes: 1, seconds: 1));
      await settle();
      expect(FluentDbInternals.openAccounts, {'b'});
    });

    test('many accounts one after another: never more than maxOpen stay open', () async {
      await init(maxOpen: 3);
      for (int i = 0; i < 10; i++) {
        await FluentDb.signIn('u$i');
        await FluentDb.save(Item(title: 'x'));
        await settle();
        expect(FluentDbInternals.openAccounts.length, lessThanOrEqualTo(3));
      }
      expect(FluentDbInternals.connectionCount, lessThanOrEqualTo(32));
      for (int i = 0; i < 10; i++) {
        expect(await FluentDb.count<Item>(account: 'u$i'), 1, reason: 'every closed account opens again with its data');
      }
    });
  });

  group('idle close', () {
    test('an inactive idle account closes after closeIdleAfter; the active one never', () async {
      await init();
      clock.set(DateTime(2026, 6, 1, 12));
      await FluentDb.signIn('a');
      await FluentDb.signIn('b');
      await settle();
      clock.advance(const Duration(minutes: 4));
      await settle();
      expect(FluentDbInternals.openAccounts, {'a', 'b'});
      clock.advance(const Duration(minutes: 1, seconds: 1));
      await settle();
      expect(FluentDbInternals.openAccounts, {'b'});
      clock.advance(const Duration(hours: 1));
      await settle();
      expect(FluentDbInternals.openAccounts, {'b'}, reason: 'the active account stays open');
    });

    // The flaky idle-close tests: settle() waited for the engine and fixed pauses, not for the idle close itself (an
    // account operation whose file closes take real time under load).
    test('accountsSettled returns once a due idle close has finished; with nothing queued at once', () async {
      await init();
      clock.set(DateTime(2026, 6, 1, 12));
      await FluentDb.signIn('a');
      await FluentDb.signIn('b');
      await settle();
      await FluentDbInternals.accountsSettled().timeout(const Duration(seconds: 5)); // nothing queued
      clock.advance(const Duration(minutes: 5, seconds: 1)); // the alarm fires now and queues the close
      await FluentDbInternals.accountsSettled().timeout(const Duration(seconds: 10));
      expect(FluentDbInternals.openAccounts, {'b'});
    });

    test('a call restarts the idle time', () async {
      await init();
      clock.set(DateTime(2026, 6, 1, 12));
      await FluentDb.signIn('a');
      await FluentDb.signIn('b');
      clock.advance(const Duration(minutes: 4));
      await FluentDb.count<Item>(account: 'a');
      await settle();
      clock.advance(const Duration(minutes: 4));
      await settle();
      expect(FluentDbInternals.openAccounts, {'a', 'b'}, reason: 'used 4 min ago');
      clock.advance(const Duration(minutes: 2));
      await settle();
      expect(FluentDbInternals.openAccounts, {'b'});
    });

    test('closeIdleAfter null closes an inactive account as soon as it is idle', () async {
      await init(closeIdleAfter: null);
      await FluentDb.signIn('a');
      await FluentDb.signIn('b');
      await settle();
      expect(FluentDbInternals.openAccounts, {'b'});
      expect(await FluentDb.count<Item>(account: 'a'), 0);
      await settle();
      expect(FluentDbInternals.openAccounts, {'b'});
    });

    test('a switch back to a closed account opens it again with its data; switching is fast', () async {
      await init(closeIdleAfter: Duration.zero);
      await FluentDb.signIn('a');
      await FluentDb.save(Item(title: 'a1'));
      await FluentDb.signIn('b');
      await settle();
      expect(FluentDbInternals.openAccounts, {'b'});
      await FluentDb.switchTo('a');
      expect((await FluentDb.find<Item>()).map((i) => i.title), ['a1']);
      await settle();
      expect(FluentDbInternals.openAccounts, {'a'});
    });

    test('a call that races the idle close waits for it and opens the account again', () async {
      await init(closeIdleAfter: Duration.zero);
      await FluentDb.signIn('a');
      await FluentDb.signIn('b');
      // Calls into a while it is being closed: none fails with databaseNotOpen.
      final List<Future<int>> counts = [];
      for (int i = 0; i < 20; i++) {
        counts.add(FluentDb.count<Item>(account: 'a'));
        await Future<void>.delayed(Duration.zero);
      }
      expect(await Future.wait(counts), everyElement(0));
    });

    test('memory warning closes every idle inactive account at once', () async {
      await init(closeIdleAfter: const Duration(minutes: 10));
      await FluentDb.signIn('a');
      await FluentDb.signIn('b');
      await FluentDb.signIn('c');
      await settle();
      expect(FluentDbInternals.openAccounts, {'a', 'b', 'c'});
      await FluentDbInternals.memoryPressure();
      expect(FluentDbInternals.openAccounts, {'c'});
    });

    // The flaky "five accounts with maxOpen 2" scenario: an idle check that ran while an account database was still
    // being opened took it for an idle open account. Its unsent count ran on a database the engine had not attached
    // yet (databaseNotOpen), the account was put off for `unsentRecheck` and stayed open over the limit.
    test('an idle check during an open leaves the opening account alone; it closes once open and idle', () async {
      await init(maxOpen: 1, closeIdleAfter: Duration.zero);
      await FluentDb.signIn('a');
      await FluentDb.signIn('b');
      await settle();
      expect(FluentDbInternals.openAccounts, {'b'});
      // A call into a (closed) opens it; idle checks run at every step of that open. Under load the polling loop may get
      // no turn inside the open's window: then a closes again and the open is tried once more.
      final List<Future<void>> checks = [];
      for (int attempt = 0; attempt < 20 && checks.isEmpty; attempt++) {
        bool done = false;
        final Future<int> count = FluentDb.count<Item>(account: 'a').whenComplete(() => done = true);
        for (int i = 0; i < 500 && !done; i++) {
          if (FluentDbInternals.openAccounts.contains('a')) checks.add(FluentDbInternals.memoryPressure());
          await Future<void>.delayed(Duration.zero);
        }
        expect(await count, 0);
        await Future.wait(checks);
        await settle();
        expect(FluentDbInternals.openAccounts, {'b'}, reason: 'a closed once its call was done, without waiting for unsentRecheck (the clock stands still)');
      }
      expect(checks, isNotEmpty, reason: 'the open had a window in which a is listed as open');
    });
  });

  group('switch', () {
    test('switchTo stores the active account behind the switch: a close right after keeps it for the next start', () async {
      await init();
      await FluentDb.signIn('a');
      await FluentDb.signIn('b');
      await FluentDb.switchTo('a');
      expect(FluentDb.account, 'a');
      expect((await FluentDb.accounts()).firstWhere((x) => x.id == 'a').state, FluentAccountState.active);
      await FluentDb.close();
      expect(await FluentAccountRegistry.instance.activeId(), 'a', reason: 'the registry write landed before its file closed');
    });

    test('switchTo then signOut at once: the sign-out wins (registry writes in call order)', () async {
      await init();
      await FluentDb.signIn('a');
      await FluentDb.signIn('b');
      final Future<void> switched = FluentDb.switchTo('a');
      final Future<void> out = FluentDb.signOut(data: FluentAccountData.keep);
      await switched;
      await out;
      expect(FluentDb.account, isNull);
      expect(await FluentAccountRegistry.instance.activeId(), isNull);
    });

    test('many switches back and forth: the last one is stored', () async {
      await init();
      await FluentDb.signIn('a');
      await FluentDb.signIn('b');
      await Future.wait([for (int i = 0; i < 30; i++) FluentDb.switchTo(i.isEven ? 'a' : 'b')]);
      expect(FluentDb.account, 'b');
      expect(await FluentAccountRegistry.instance.activeId(), 'b');
    });
  });

  group('read pools', () {
    test('only the active account and the shared zone have readers', () async {
      await init();
      await FluentDb.signIn('a');
      await settle();
      expect(readers(dbOf('a')), 2);
      expect(readers('catalog'), 2);
      await FluentDb.signIn('b');
      await settle();
      expect(readers(dbOf('a')), 0, reason: 'inactive: main connection only');
      expect(readers(dbOf('b')), 2);
      await FluentDb.switchTo('a');
      await settle();
      expect(readers(dbOf('a')), 2);
      expect(readers(dbOf('b')), 0);
    });

    test('a database opened for a call into an inactive account gets no readers', () async {
      await init();
      await FluentDb.signIn('a');
      await FluentDb.signIn('b');
      await FluentDbInternals.closeAccount('a');
      expect(await FluentDb.count<Item>(account: 'a'), 0);
      await settle();
      expect(readers(dbOf('a')), 0);
    });

    test('background closes every read pool; resume opens them again', () async {
      await init();
      await FluentDb.signIn('a');
      await settle();
      FluentDbInternals.appLifecycle(AppLifecycleState.paused);
      await settle();
      expect(readers(dbOf('a')), 0);
      expect(readers('catalog'), 0);
      expect(await FluentDb.count<Item>(), 0, reason: 'reads run on the main connection meanwhile');
      FluentDbInternals.appLifecycle(AppLifecycleState.inactive); // on the way back: foreground
      await settle();
      expect(readers(dbOf('a')), 2);
      expect(readers('catalog'), 2);
    });

    test('a switch while in the background opens no readers; resume opens the new active account\'s', () async {
      await init();
      await FluentDb.signIn('a');
      await FluentDb.signIn('b');
      FluentDbInternals.appLifecycle(AppLifecycleState.hidden);
      await FluentDb.switchTo('a');
      await settle();
      expect(readers(dbOf('a')), 0);
      FluentDbInternals.appLifecycle(AppLifecycleState.resumed);
      await settle();
      expect(readers(dbOf('a')), 2);
      expect(readers(dbOf('b')), 0);
    });

    test('pause / resume many times: no connection grows', () async {
      await init();
      await FluentDb.signIn('a');
      await settle();
      final int before = FluentDbInternals.connectionCount;
      for (int i = 0; i < 20; i++) {
        FluentDbInternals.appLifecycle(i.isEven ? AppLifecycleState.paused : AppLifecycleState.resumed);
        if (i % 3 == 0) await settle();
      }
      FluentDbInternals.appLifecycle(AppLifecycleState.resumed);
      await settle();
      expect(FluentDbInternals.connectionCount, before);
    });

    test('a read that holds a reader while its pool closes: its connection is closed after the read (file free)', () async {
      await init(closeIdleAfter: const Duration(minutes: 10));
      await FluentDb.signIn('a');
      await settle();
      expect(readers(dbOf('a')), 2);
      final FluentProvider<Item> items = FluentDb.providerOf<Item>();
      final Completer<void> gate = Completer<void>();
      final Future<int> held = items.bookkeeping((ex) async {
        await gate.future;
        return 1;
      }, write: false);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await FluentDb.signIn('b'); // a's pool closes while the read holds one of its connections
      gate.complete();
      expect(await held, 1);
      await FluentDb.removeAccount('a'); // deletes the files: fails on Windows if a connection were left open
      expect((await FluentDb.accounts()).map((x) => x.id), ['b']);
    });

    test('readConnections 0: no readers, nothing tried again', () async {
      await init(readConnections: 0);
      await FluentDb.signIn('a');
      await settle();
      expect(readers(dbOf('a')), 0);
      FluentDbInternals.appLifecycle(AppLifecycleState.paused);
      FluentDbInternals.appLifecycle(AppLifecycleState.resumed);
      await settle();
      expect(readers(dbOf('a')), 0);
      expect(issues.where((i) => i.kind == FluentIssueKind.readPoolFallback), isEmpty);
    });

    test('close right after a switch: no connection is left opening (the files can be deleted)', () async {
      await init();
      await FluentDb.signIn('a');
      await FluentDb.signIn('b');
      await FluentDb.switchTo('a'); // a's readers open in the background now
      await FluentDb.close(); // tearDown deletes every file
      expect(FluentDbInternals.connectionCount, 1, reason: 'only the registry is counted');
    });
  });

  group('page cache', () {
    test('inactive accounts run with a small page cache, the active one with its own', () async {
      await init();
      await FluentDb.signIn('a');
      await FluentDb.signIn('b');
      await settle();
      expect(FluentDbInternals.hasSmallCache(dbOf('a')), isTrue);
      expect(FluentDbInternals.hasSmallCache(dbOf('b')), isFalse);
      Future<int> cacheOf(String id) => FluentDb.providerOf<Item>(account: id).bookkeeping((ex) async => (await ex.rawQuery('PRAGMA cache_size')).first.values.first! as int, write: true);
      expect(await cacheOf('a'), -256);
      await FluentDb.switchTo('a');
      await settle();
      expect(FluentDbInternals.hasSmallCache(dbOf('a')), isFalse);
      expect(await cacheOf('a'), isNot(-256));
      expect(await cacheOf('b'), -256);
    });
  });
}
