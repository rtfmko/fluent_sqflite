// dev.9: fast takeover after a crash. A claim (and the lease of an entry) names the process that took it; when that
// process is surely gone, the next executor goes on at once. In any doubt — an old claim without a mark, another isolate
// of the same process, a mark that cannot be read — it waits until the claim runs out, as before.
@Timeout(Duration(seconds: 60))
library;

import 'dart:io' show FileSystemException, OSError, pid;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common/sqflite.dart' show Database, OpenDatabaseOptions, databaseFactory;

import '../../helpers/query_counter.dart';
import 'sync_todo_models.dart';

/// `/proc/<n>/stat` as Android writes it: the name may hold spaces and brackets.
String stat(int number, int start, {String name = 'my (app) x', String state = 'S'}) =>
    '$number ($name) $state 1 $number 0 0 -1 4194624 100 0 0 0 5 6 0 0 20 0 15 0 $start 1000 200 18446744073709551615';

/// The files of `/proc` an app of user 10077 sees: its own process 500 (started at 9000) and [others] (number → start).
class FakeProc {
  FakeProc(this.others, {this.error});

  final Map<int, String> others;
  final Object? error;
  final List<String> asked = [];

  String read(String path) {
    asked.add(path);
    if (path == '/proc/self/stat') return stat(500, 9000);
    if (path == '/proc/self/status') return 'Name:\tapp\nState:\tR\nUid:\t10077\t10077\t10077\t10077\nGid:\t10077\n';
    if (error != null) throw error!;
    final String? s = others[int.parse(path.split('/')[2])];
    if (s == null) throw FileSystemException('Cannot open file', path, const OSError('No such file or directory', 2));
    return s;
  }
}

/// Processes by name: this one is `me`; those in [gone] ended.
class FakePlatform implements FluentProcessPlatform {
  FakePlatform({this.own = 'me', this.gone = const {}});

  @override
  String? own;
  Set<String> gone;
  int asked = 0;

  @override
  bool isGone(String mark, String path) {
    asked++;
    return gone.contains(mark);
  }
}

void main() {
  setUpFluentTests();

  group('Android', () {
    const String path = '/data/user/0/app/databases/a.db';

    test('the mark: user, number and start, behind a name with spaces and brackets', () {
      expect(FluentAndroidProcesses(read: FakeProc({}).read).own, 'a10077.500.9000');
    });

    test('gone: no process has the number, it ended during the read, or the number belongs to another one now', () {
      expect(FluentAndroidProcesses(read: FakeProc({}).read).isGone('a10077.400.100', path), isTrue);
      expect(FluentAndroidProcesses(read: FakeProc({}, error: const FileSystemException('', '', OSError('No such process', 3))).read).isGone('a10077.400.100', path), isTrue);
      expect(FluentAndroidProcesses(read: FakeProc({400: stat(400, 101)}).read).isGone('a10077.400.100', path), isTrue);
      // After a reboot this process may have the number of the dead one.
      expect(FluentAndroidProcesses(read: FakeProc({500: stat(500, 9000)}).read).isGone('a10077.500.100', path), isTrue);
    });

    test('not gone: it runs, it is still ending, or nothing certain is known', () {
      bool gone(String mark, {Map<int, String> others = const {}, Object? error}) => FluentAndroidProcesses(read: FakeProc(others, error: error).read).isGone(mark, path);
      expect(gone('a10077.400.100', others: {400: stat(400, 100)}), isFalse);
      expect(gone('a10077.400.100', others: {400: stat(400, 100, state: 'Z')}), isFalse);
      expect(gone('a10099.400.100'), isFalse, reason: 'the process of another user cannot be seen');
      expect(gone('a10077.400.100', error: const FileSystemException('', '', OSError('Permission denied', 13))), isFalse);
      expect(gone('a10077.400.100', error: const FileSystemException('no os error')), isFalse);
      expect(gone('a10077.400.100', error: const FormatException('bad text')), isFalse);
      for (final String text in ['', '400', '400 (x) S 1 2', '400 (x) ${'S ' * 30}']) {
        expect(gone('a10077.400.100', others: {400: text}), isFalse, reason: '"$text"');
      }
      for (final String mark in ['', 'i400.100', 'a10077.400', 'a10077.400.100.5', 'ax.400.100', '../../etc']) {
        expect(gone(mark), isFalse, reason: '"$mark"');
      }
    });

    test('a system that hides its own process: no mark, nobody is gone', () {
      for (final String Function(String) read in [
        (String p) => throw const FileSystemException('denied'),
        (String p) => '',
        (String p) => p.endsWith('status') ? 'Name: x' : stat(500, 9000),
      ]) {
        final FluentAndroidProcesses p = FluentAndroidProcesses(read: read);
        expect(p.own, isNull);
        expect(p.isGone('a10077.400.100', path), isFalse);
      }
    });
  });

  group('iOS', () {
    const String own = '/var/mobile/Containers/Data/Application/8A/Library/a.db';
    const String shared = '/var/mobile/Containers/Shared/AppGroup/8A/a.db';

    test('another process of the own container is gone; in an app group it may be an extension', () {
      final FluentIosProcesses p = FluentIosProcesses(startOf: () => '77');
      expect(p.own, 'i$pid.77');
      expect(p.isGone('i1.5', own), isTrue);
      expect(p.isGone('i1.5', shared), isFalse);
      expect(p.isGone('a1.2.3', own), isFalse);
      expect(p.isGone('', own), isFalse);
    });

    test('no start time: no mark, nobody is gone', () {
      final FluentIosProcesses p = FluentIosProcesses(startOf: () => null);
      expect(p.own, isNull);
      expect(p.isGone('i1.5', own), isFalse);
    });
  });

  group('the owner text', () {
    tearDown(() => FluentSyncProcess.testPlatform = null);

    test('signed with the mark, plain without one', () {
      FluentSyncProcess.testPlatform = FakePlatform();
      expect(FluentSyncProcess.sign('app-1'), 'app-1@me');
      FluentSyncProcess.testPlatform = FakePlatform(own: null);
      expect(FluentSyncProcess.sign('app-1'), 'app-1');
    });

    test('gone only for another mark the platform calls gone', () {
      FluentSyncProcess.testPlatform = FakePlatform(gone: {'dead', 'me', ''});
      expect(FluentSyncProcess.isGone('app-1@dead', 'p'), isTrue);
      expect(FluentSyncProcess.isGone('a@b@dead', 'p'), isTrue);
      for (final String? owner in [null, '', 'app-1', 'app-1@alive', 'app-1@me']) {
        expect(FluentSyncProcess.isGone(owner, 'p'), isFalse, reason: '$owner');
      }
      FluentSyncProcess.testPlatform = FakePlatform(own: null, gone: {'dead'});
      expect(FluentSyncProcess.isGone('app-1@dead', 'p'), isFalse);
    });
  });

  group('claims', () {
    late QueryCounter counter;
    late FluentTestDb db;
    late TodoProvider todos;
    late FakePlatform platform;
    late String path;
    final List<String> keys = [];

    setUp(() async {
      counter = await QueryCounter.install();
      keys.clear();
      FluentSyncProcess.testPlatform = platform = FakePlatform(gone: {'dead'});
      db = FluentTestDb(persistent: true);
      db.clock.set(DateTime.utc(2026, 12, 25, 12));
      todos = TodoProvider();
      await db.open([OrderProvider(), todos]);
      path = todos.db.path;
    });

    tearDown(() async {
      await db.close();
      counter.uninstall();
      FluentSyncProcess.testPlatform = null;
    });

    Future<R> outside<R>(Future<R> Function(Database raw) body) async {
      final Database raw = await databaseFactory.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
      try {
        return await body(raw);
      } finally {
        await raw.close();
      }
    }

    Future<Map<String, Object?>> claim() => outside((raw) async => (await raw.rawQuery('SELECT * FROM __fluent_sync_owner')).single);
    Future<void> claimBy(String owner, String kind) => outside(
      (raw) => raw.rawUpdate('UPDATE __fluent_sync_owner SET owner = ?, kind = ?, alive_until = ?, wanted = 0 WHERE id = 1', [owner, kind, FluentClock.millis + 300000]),
    );
    Future<void> leaseBy(String owner) =>
        outside((raw) => raw.rawUpdate("UPDATE __fluent_outbox SET status = 'sending', lease_owner = ?, lease_until = ?", [owner, FluentClock.millis + 300000]));

    FluentSyncSetup setup() => FluentSyncSetup(
      groups: const [],
      stableFor: Duration.zero,
      routes: [
        FluentRoute.event<Order>('orders', when: (o, n) => true, window: hold, send: FluentSend.one((e) async {
          keys.add(e.key);
          return const FluentSendResult.sent();
        })),
      ],
    );

    /// The app wrote [n] orders under auto sync and went away; nothing is sent.
    Future<void> waiting([int n = 1]) async {
      final FluentAutoSync s = await FluentDb.autoSync(setup);
      await FluentDb.saveAll<Order>([for (int i = 1; i <= n; i++) Order(id: i, status: 'a')]);
      await s.stop();
    }

    test('claims carry the mark of the process', () async {
      final FluentAutoSync s = await FluentDb.autoSync(setup);
      expect((await claim())['owner'], endsWith('@me'));
      await s.stop();
      Object? during;
      await todos.save(Todo(id: 1, title: 'a'));
      await todos.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (b) async {
        during = (await claim())['owner'];
        return const FluentPushResult.accepted();
      });
      expect(during, endsWith('@me'));
    });

    test('a worker goes on at once after a killed app, and sends the entry that was in flight with the same key', () async {
      await waiting();
      await claimBy('app-1@dead', 'app');
      await leaseBy('app-1@dead');
      final String key = await outside((raw) async => (await raw.rawQuery('SELECT entry_key FROM __fluent_outbox')).single['entry_key']! as String);
      final FluentSyncRunReport r = await FluentDb.runSync(setup);
      expect((r.sent, r.skipped), (1, null), reason: '$r');
      expect(keys, [key]);
    });

    test('the app goes on at once after a killed worker', () async {
      await waiting();
      await claimBy('worker-1@dead', 'worker');
      await leaseBy('worker-1@dead');
      final FluentAutoSync s = await FluentDb.autoSync(setup);
      final FluentSyncRunReport r = await s.syncNow();
      expect(r.sent, 1, reason: '$r');
      expect(((await claim())['kind'], (await claim())['wanted']), ('app', 0));
      await s.stop();
    });

    for (final (String owner, String why) in [('app-1@alive', 'its process runs'), ('app-1@me', 'another isolate of this process'), ('app-1', 'a claim of an older version')]) {
      test('a worker waits for the claim of the app: $why', () async {
        await waiting();
        await claimBy(owner, 'app');
        final FluentSyncRunReport r = await FluentDb.runSync(setup);
        expect(r.sent, 0);
        expect((await claim())['owner'], owner);
        db.clock.advance(const Duration(minutes: 5, seconds: 1));
        expect((await FluentDb.runSync(setup)).sent, 1, reason: 'the claim ran out');
      });
    }

    test('the lease of a process that runs holds, though the claim is free', () async {
      await waiting();
      await leaseBy('app-1@alive');
      expect((await FluentDb.runSync(setup)).sent, 0);
      db.clock.advance(const Duration(minutes: 5, seconds: 1));
      expect((await FluentDb.runSync(setup)).sent, 1);
    });

    test('leases of several processes: only those of the dead are freed', () async {
      platform.gone = {'dead', 'dead2'};
      await waiting(4);
      await leaseBy('x');
      await outside((raw) async {
        for (final (int row, String owner) in [(1, 'app-1@dead'), (2, 'app-2@alive'), (3, 'worker-3@dead2')]) {
          await raw.rawUpdate('UPDATE __fluent_outbox SET lease_owner = ? WHERE row_key = ?', [owner, '$row']);
        }
      });
      expect((await FluentDb.runSync(setup)).sent, 2);
      final List<Map<String, Object?>> left = await outside((raw) => raw.rawQuery("SELECT lease_owner FROM __fluent_outbox WHERE status = 'sending' ORDER BY id"));
      expect([for (final Map<String, Object?> r in left) r['lease_owner']], ['app-2@alive', 'x']);
    });

    test('syncWithServer and a sign-out do not wait for a dead worker', () async {
      await waiting();
      await claimBy('worker-1@dead', 'worker');
      expect(await FluentManualClaim.workerHolds(todos.db), isFalse);
      expect(await FluentManualClaim.keepWorkersOff(todos.db), isFalse);
      await claimBy('worker-1@dead', 'worker');
      await todos.save(Todo(id: 1, title: 'a'));
      final Stopwatch time = Stopwatch()..start();
      expect((await todos.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (b) async => const FluentPushResult.accepted())).pushed, 1);
      expect(time.elapsed, lessThan(FluentManualClaim.maxWait));

      await claimBy('worker-1@alive', 'worker');
      expect(await FluentManualClaim.workerHolds(todos.db), isTrue);
      expect(await FluentManualClaim.keepWorkersOff(todos.db), isTrue);
      expect((await claim())['wanted'], 1);
    });

    test('a sign-out keeps workers off for its whole time, also when the app ends', () async {
      await waiting();
      expect(await FluentManualClaim.keepWorkersOff(todos.db), isFalse);
      expect((await claim())['owner'], isNot(contains('@')));
      expect((await FluentDb.runSync(setup)).sent, 0);
    });

    test('the cost: a free claim asks nothing about processes; the leases are looked for once, by the index', () async {
      await waiting(3);
      platform.asked = 0;
      counter.reset();
      expect((await FluentDb.runSync(setup)).sent, 3);
      expect(platform.asked, 0);
      final List<String> looks = counter.statements.where((s) => s.contains('DISTINCT lease_owner')).toList();
      expect(looks, hasLength(1));
      final List<Map<String, Object?>> plan = await outside(
        (raw) => raw.rawQuery("EXPLAIN QUERY PLAN SELECT DISTINCT lease_owner FROM __fluent_outbox WHERE kind = 'event' AND status IN ('failed', 'sending') AND lease_until >= 5"),
      );
      expect(plan.map((r) => r['detail']).join(), contains('__fluent_outbox_retry'));
    });
  });
}
