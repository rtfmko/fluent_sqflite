// dev.8 audit, busy handling and lifecycle edges (busy handling V4, FluentBusyWait): the statements of one open and a
// busy native open share one deadline (busyTimeout), the sleeps never pass it, zero tries once, null waits past 5 s
// with a warning, a close stops a waiting init; read-only connections and the read pool retry too; the file's version
// is stamped inside that retry; FluentDbConfig.busyTimeout is the total wait of a write's BEGIN, a busy COMMIT is
// never retried; a background worker that finds the file held skips without an initFailed warning; a purge of
// archived columns is awaited by close or fails typed. Waits are recorded (moving the clock), never slept.
@Timeout(Duration(seconds: 30))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../helpers/faults.dart';
import '../helpers/old_sqlite.dart';
import '../helpers/schema_models.dart';
import '_helpers.dart';

DynamicProvider items(String table) => DynamicProvider(table, () => [FluentDbColumn.primary(), FluentDbColumn.text('t')]);

void main() {
  setUpFluentTests();

  final List<FluentIssue> issues = [];
  StreamSubscription<FluentIssue>? listening;
  int counter = 0;
  String name(String base) => 'ob_${base}_${counter++}';

  setUp(() {
    issues.clear();
    listening = FluentDb.onIssue().listen(issues.add);
  });

  tearDown(() async {
    await listening?.cancel();
    FluentLifecycleHooks.workerMode = false;
    await FluentDb.close();
    FluentDbInternals.reset();
  });

  group('one deadline for the open', () {
    late FaultyDatabaseFactory faults;
    late List<Duration> sleeps;
    late FluentTestClock clock;

    setUp(() async {
      faults = await FaultyDatabaseFactory.install();
      sleeps = [];
      clock = FluentTestClock()..set(DateTime(2026, 2, 3)); // stopped: only the sleeps move it
      // Recorded, not slept: each sleep moves the library's clock by what it asked for.
      fluentBusySleep = (Duration d) async {
        sleeps.add(d);
        clock.advance(d);
      };
    });
    tearDown(() async {
      faults.heal();
      await FluentDb.close();
      faults.uninstall();
      clock.reset();
    });

    bool pragmaOf(String pragma, SqlCall c) => (c.method == 'execute' || c.method == 'query') && (c.sql ?? '').contains('PRAGMA $pragma');
    // Android 9 and newer open every file in WAL, so no journal mode is set there: the last statement before it stands in.
    String journal = 'journal_mode =';
    setUpAll(() async => journal = await opensInWal() ? 'foreign_keys =' : 'journal_mode =');
    bool setsJournal(SqlCall c) => pragmaOf(journal, c);
    bool opens(SqlCall c) => c.method == 'openDatabase';
    Duration total() => sleeps.fold(Duration.zero, (a, b) => a + b);

    test('the statements of one open share busyTimeout: the sleeps of all of them stay within it', () async {
      const Duration limit = Duration(milliseconds: 300);
      faults.failWhere((c) => pragmaOf('synchronous', c), times: 4, kind: FaultKind.busy); // 10 + 20 + 40 + 80 ms
      faults.failWhere(setsJournal, kind: FaultKind.busy); // never goes away
      await expectLater(
        FluentDb.init([FluentGroup(dbKey: FluentDbKey(name('deadline')), providerList: [items('deadline')], config: const FluentDbConfig(busyTimeout: limit))]),
        throwsA(isA<FluentException>()),
      );
      expect(total(), limit, reason: 'one deadline for the whole open, the last sleep cut to it');
      expect(sleeps.take(4), [10, 20, 40, 80].map((ms) => Duration(milliseconds: ms)));
      expect(faults.injected.where(setsJournal), isNotEmpty);
    });

    test('a sleep never passes the deadline, and one last try follows it', () async {
      const Duration limit = Duration(milliseconds: 300);
      int journalTries = 0;
      faults.failWhere((c) {
        if (!setsJournal(c)) return false;
        journalTries++;
        return true;
      }, kind: FaultKind.busy);
      await expectLater(
        FluentDb.init([FluentGroup(dbKey: FluentDbKey(name('last')), providerList: [items('last')], config: const FluentDbConfig(busyTimeout: limit))]),
        throwsA(isA<FluentException>()),
      );
      expect(total(), lessThanOrEqualTo(limit));
      expect(sleeps.last, lessThan(const Duration(milliseconds: 200)), reason: 'the last sleep is cut to what was left');
      expect(journalTries, sleeps.length + 1, reason: 'a try after every sleep, also the one that reached the deadline');
    });

    test('the retries are bounded by the deadline alone (no try cap)', () async {
      FluentBusyWait.testCap = null;
      faults.failWhere((c) => pragmaOf('synchronous', c), times: 70, kind: FaultKind.busy);
      await FluentDb.init([FluentGroup(dbKey: FluentDbKey(name('many')), providerList: [items('many')], config: const FluentDbConfig(busyTimeout: Duration(seconds: 30)))]);
      expect(faults.injected, hasLength(70));
      expect(total(), lessThanOrEqualTo(const Duration(seconds: 30)));
    });

    test('no busyTimeout (the default): the open waits past the old 5 s, warns, and opens when the file is free', () async {
      FluentBusyWait.testCap = null;
      faults.failWhere((c) => pragmaOf('synchronous', c), times: 40, kind: FaultKind.busy); // about 7 s of sleeps
      final DynamicProvider p = items('dflt');
      await FluentDb.init([FluentGroup(dbKey: FluentDbKey(name('dflt')), providerList: [p])]);
      expect(total(), greaterThan(const Duration(seconds: 5)));
      await pumpEventQueue();
      expect(issues.where((i) => i.kind == FluentIssueKind.databaseLocked), hasLength(1), reason: 'at 5 s; the next one is due at 35 s');
      await p.save(p.row({'t': 'x'}));
      expect(await p.count(), 1);
    });

    test('busyTimeout: Duration.zero fails a busy journal_mode at once (one try)', () async {
      faults.failWhere(setsJournal, kind: FaultKind.busy);
      await expectLater(
        FluentDb.init([FluentGroup(dbKey: FluentDbKey(name('zero')), providerList: [items('zero')], config: const FluentDbConfig(busyTimeout: Duration.zero))]),
        throwsA(isA<FluentException>()),
      );
      expect(faults.injected, hasLength(1));
      expect(sleeps, isEmpty);
    });

    test('the native open itself failing busy (Android, a rollback-journal file another connection writes) is tried again as a whole', () async {
      faults.failWhere(opens, times: 3, kind: FaultKind.busy);
      final String n = name('native');
      final DynamicProvider p = items('native');
      await FluentDb.init([FluentGroup(dbKey: FluentDbKey(n), providerList: [p], config: const FluentDbConfig(busyTimeout: Duration(seconds: 5)))]);
      expect(faults.injected.where(opens), hasLength(3), reason: 'three busy opens, then one that works');
      expect(sleeps, hasLength(3));
      await p.save(p.row({'t': 'x'}));
      expect(await p.count(), 1);
    });

    test('a native open that stays busy fails at the deadline with the typed open error (busy as its cause)', () async {
      faults.failWhere(opens, kind: FaultKind.busy);
      Object? error;
      try {
        await FluentDb.init([FluentGroup(dbKey: FluentDbKey(name('native_stays')), providerList: [items('ns')], config: const FluentDbConfig(busyTimeout: Duration(milliseconds: 500)))]);
      } catch (e) {
        error = e;
      }
      expect(error, isA<FluentException>().having((e) => fluentIsBusy(e), 'busy cause', isTrue));
      expect(total(), const Duration(milliseconds: 500));
    });

    test('FluentDb.close stops an init that waits for a busy file (no wait outlives its database)', () async {
      FluentBusyWait.testCap = null;
      fluentBusySleep = (Duration d) => Future<void>.delayed(const Duration(milliseconds: 2));
      faults.failWhere(setsJournal, kind: FaultKind.busy);
      final Future<Object?> init = FluentDb.init([FluentGroup(dbKey: FluentDbKey(name('close_open')), providerList: [items('co')])]).then<Object?>((_) => null, onError: (Object e) => e);
      for (int i = 0; i < 200 && faults.injected.length < 3; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      await FluentDb.close().timeout(const Duration(seconds: 5));
      final Object? error = await init.timeout(const Duration(seconds: 5));
      expect(error, isA<FluentException>());
      expect(FluentBusyWait.liveCount(), 0);
    });

    test('the read pool retries a busy pragma of its connections and keeps them', () async {
      int cacheSizes = 0;
      // The first cache_size is the main connection's; the next two are the first reader's.
      faults.failWhere((c) {
        if (!pragmaOf('cache_size', c)) return false;
        cacheSizes++;
        return cacheSizes == 2 || cacheSizes == 3;
      }, kind: FaultKind.busy);
      final String n = name('pool');
      final DynamicProvider p = items('pool');
      await FluentDb.init([FluentGroup(dbKey: FluentDbKey(n), providerList: [p], config: const FluentDbConfig(readConnections: 2))]);
      await FluentDbInternals.readersSettled();
      expect(faults.injected, hasLength(2));
      expect(FluentEngine().readConnectionCount(n), 2);
      expect(issues.where((i) => i.kind == FluentIssueKind.readPoolFallback), isEmpty);
    });

    test('a read-only database retries a busy pragma of its open', () async {
      final String n = name('ro');
      final DynamicProvider writer = items('ro_items');
      await FluentDb.init([FluentGroup(dbKey: FluentDbKey(n), providerList: [writer])]);
      await writer.save(writer.row({'t': 'x'}));
      await FluentDb.close();
      FluentDbInternals.reset();
      faults.failWhere((c) => pragmaOf('cache_size', c), times: 2, kind: FaultKind.busy);
      final DynamicProvider reader = items('ro_items');
      await FluentDb.init([FluentGroup(dbKey: FluentDbKey(n), providerList: [reader], readOnly: true)]);
      expect(faults.injected, hasLength(2));
      expect(await reader.count(), 1);
    });

    test('the version of a new file is stamped inside the retry; an existing file keeps it without a write', () async {
      faults.failWhere((c) => pragmaOf('user_version = 1', c), times: 2, kind: FaultKind.busy);
      final String n = name('version');
      final DynamicProvider p = items('version');
      await FluentDb.init([FluentGroup(dbKey: FluentDbKey(n), providerList: [p])]);
      expect(faults.injected, hasLength(2), reason: 'retried: before, sqflite stamped it after onConfigure, outside any retry');
      expect((await p.db.rawQuery('PRAGMA user_version')).first.values.first, 1);
      await FluentDb.close();
      FluentDbInternals.reset();
      final int from = faults.calls.length;
      await FluentDb.init([FluentGroup(dbKey: FluentDbKey(n), providerList: [items('version')])]);
      expect(faults.calls.skip(from).where((c) => pragmaOf('user_version = 1', c)), isEmpty, reason: 'stamped already');
    });

    test('a file already in WAL is not switched again (no journal_mode write, so no lock needed)', () async {
      final String n = name('wal_again');
      await FluentDb.init([FluentGroup(dbKey: FluentDbKey(n), providerList: [items('wa')])]);
      await FluentDb.close();
      FluentDbInternals.reset();
      final int from = faults.calls.length;
      await FluentDb.init([FluentGroup(dbKey: FluentDbKey(n), providerList: [items('wa')])]);
      expect(faults.calls.skip(from).where((c) => pragmaOf('journal_mode =', c)), isEmpty);
    });

    test('a busy statement after the open (outside a transaction) is tried again within busyTimeout; a busy batch commit too', () async {
      final String n = name('auto');
      final DynamicProvider p = items('auto');
      await FluentDb.init([FluentGroup(dbKey: FluentDbKey(n), providerList: [p], config: const FluentDbConfig(busyTimeout: Duration(seconds: 2)))]);
      faults.failWhere((c) => c.isRead && c.matches('"auto"'), times: 2, kind: FaultKind.busy);
      expect(await p.count(), 0);
      expect(faults.injected, hasLength(2));
      faults.heal();
      faults.failWhere((c) => c.method == 'batch', times: 2, kind: FaultKind.busy);
      final Batch b = p.db.batch()..rawInsert('INSERT INTO "auto" ("t") VALUES (?)', ['b']);
      await b.commit(noResult: true);
      expect(faults.injected.where((c) => c.method == 'batch'), hasLength(2));
      expect(await p.count(), 1, reason: 'written once');
    });
  });

  group('busyTimeout reaches the write wait', () {
    late FluentTestDb db;
    late GadgetProvider gadgets;
    late FaultyDatabaseFactory faults;
    late List<Duration> sleeps;

    setUp(() async {
      faults = await FaultyDatabaseFactory.install();
      db = FluentTestDb(persistent: true);
      gadgets = GadgetProvider();
      await db.open([gadgets], config: const FluentDbConfig(busyTimeout: Duration(milliseconds: 300)));
      db.clock.set(DateTime(2026, 2, 3)); // stopped: only the sleeps move it
      sleeps = [];
      fluentBusySleep = (Duration d) async {
        sleeps.add(d);
        db.clock.advance(d);
      };
    });

    tearDown(() async {
      faults.heal();
      await db.close();
      faults.uninstall();
    });

    bool begins(SqlCall c) => c.method == 'execute' && (c.sql ?? '').toUpperCase().startsWith('BEGIN');

    test('a save waits for a busy BEGIN within FluentDbConfig.busyTimeout, then fails typed (not 4 x)', () async {
      faults.failWhere(begins, kind: FaultKind.busy);
      await expectLater(gadgets.save(Gadget(id: 1, name: 'a')), throwsA(isA<FluentException>().having((e) => e.code, 'code', FluentErrorCode.databaseBusy)));
      expect(sleeps.fold(Duration.zero, (Duration a, Duration b) => a + b), const Duration(milliseconds: 300));
    });

    test('FluentDb.transaction: a BEGIN that gets through after two busy answers runs the body once', () async {
      faults.failWhere(begins, times: 2, kind: FaultKind.busy);
      int runs = 0;
      await FluentDb.transaction(() async {
        runs++;
        await gadgets.save(Gadget(id: 2, name: 'b'));
      }, dbKey: db.key);
      expect(runs, 1);
      expect(sleeps, hasLength(2));
      expect((await gadgets.findById(2))?.name, 'b');
    });

    test('a busy COMMIT (rollback journal: readers hold it) is never tried again: typed error, nothing kept', () async {
      faults.failWhere((c) => c.isCommit && !(c.sql ?? '').toUpperCase().startsWith('RELEASE'), times: 1, kind: FaultKind.busy);
      int runs = 0;
      await expectLater(
        FluentDb.transaction(() async {
          runs++;
          await gadgets.save(Gadget(id: 3, name: 'c'));
        }, dbKey: db.key),
        throwsA(isA<FluentException>().having((e) => e.code, 'code', FluentErrorCode.databaseBusy)),
      );
      expect(runs, 1);
      expect(sleeps, isEmpty);
      expect(await gadgets.findById(3), isNull, reason: 'sqflite rolls back a transaction whose COMMIT failed');
    });
  });

  group('planMigrations and a busy file', () {
    late FaultyDatabaseFactory faults;

    setUp(() async => faults = await FaultyDatabaseFactory.install());
    tearDown(() async {
      faults.heal();
      await FluentDb.close();
      faults.uninstall();
    });

    test('a busy plan transaction is reported as databaseBusy with its hint, not as a problem of the model', () async {
      final String n = name('plan');
      await FluentDb.init([FluentGroup(dbKey: FluentDbKey(n), providerList: [items('plan')])]);
      await FluentDb.close();
      FluentDbInternals.reset();
      faults.failWhere((c) => c.method == 'execute' && (c.sql ?? '').toUpperCase().startsWith('BEGIN'), kind: FaultKind.busy);
      final DynamicProvider changed = DynamicProvider('plan', () => [FluentDbColumn.primary(), FluentDbColumn.text('t'), FluentDbColumn.text('extra')]);
      final List<FluentMigrationPlan> plans = await FluentDb.planMigrations([
        FluentGroup(dbKey: FluentDbKey(n), providerList: [changed], config: const FluentDbConfig(busyTimeout: Duration(milliseconds: 100))),
      ]);
      final FluentException? failure = plans.single.failure;
      expect(failure?.code, FluentErrorCode.databaseBusy);
      expect(failure?.hint, isNot(contains('Fix the model')));
    });

    test('a plan whose open stays busy fails with databaseBusy', () async {
      final String n = name('plan_open');
      await FluentDb.init([FluentGroup(dbKey: FluentDbKey(n), providerList: [items('po')])]);
      await FluentDb.close();
      FluentDbInternals.reset();
      faults.failWhere((c) => c.method == 'openDatabase', kind: FaultKind.busy);
      await expectLater(
        FluentDb.planMigrations([FluentGroup(dbKey: FluentDbKey(n), providerList: [items('po')], config: const FluentDbConfig(busyTimeout: Duration(milliseconds: 100)))]),
        throwsA(isA<FluentException>().having((e) => e.code, 'code', FluentErrorCode.databaseBusy)),
      );
    });
  });

  group('a background worker that finds the file held', () {
    late FaultyDatabaseFactory faults;

    setUp(() async => faults = await FaultyDatabaseFactory.install());
    tearDown(() async {
      faults.heal();
      FluentLifecycleHooks.workerMode = false;
      await FluentDb.close();
      faults.uninstall();
    });

    // Android 9 and newer open every file in WAL, so no journal mode is set there: the last statement before it stands in.
    String journal = 'journal_mode =';
    setUpAll(() async => journal = await opensInWal() ? 'foreign_keys =' : 'journal_mode =');

    List<FluentGroup> held(String n) {
      faults.failWhere((c) => (c.method == 'query' || c.method == 'execute') && (c.sql ?? '').contains('PRAGMA $journal'), kind: FaultKind.busy);
      return [FluentGroup(dbKey: FluentDbKey(n), providerList: [items('w')], config: const FluentDbConfig(busyTimeout: Duration(milliseconds: 50)))];
    }

    test('skips without an initFailed warning', () async {
      FluentLifecycleHooks.workerMode = true;
      await expectLater(FluentDb.init(held(name('worker'))), throwsA(isA<FluentException>()));
      await pumpEventQueue();
      expect(issues.where((i) => i.kind == FluentIssueKind.initFailed), isEmpty);
    });

    test('the app still gets the warning', () async {
      await expectLater(FluentDb.init(held(name('app'))), throwsA(isA<FluentException>()));
      await pumpEventQueue();
      expect(issues.where((i) => i.kind == FluentIssueKind.initFailed), hasLength(1));
    });

    test('a worker still warns for a failure that is not a lock', () async {
      FluentLifecycleHooks.workerMode = true;
      faults.failWhere((c) => (c.method == 'query' || c.method == 'execute') && (c.sql ?? '').contains('PRAGMA synchronous'));
      await expectLater(FluentDb.init([FluentGroup(dbKey: FluentDbKey(name('io')), providerList: [items('io')])]), throwsA(isA<FluentException>()));
      await pumpEventQueue();
      expect(issues.where((i) => i.kind == FluentIssueKind.initFailed), hasLength(1));
    });
  });

  group('purgeArchivedColumns and close', () {
    late FluentTestDb db;

    List<FluentDbColumn> v1() => [FluentDbColumn.primary(), FluentDbColumn.text('old')];
    List<FluentDbColumn> v2() => [FluentDbColumn.primary()];

    Future<DynamicProvider> archived() async {
      db = FluentTestDb(persistent: true);
      await db.open([DynamicProvider('p', v1)]);
      final DynamicProvider p = DynamicProvider('p', v2);
      await db.restart([p]);
      return p;
    }

    Future<List<Object?>> columnsOfFile(String path) async {
      final Database raw = await databaseFactory.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false, readOnly: true));
      try {
        return (await raw.rawQuery("PRAGMA table_info('p')")).map((r) => r['name']).toList();
      } finally {
        await raw.close();
      }
    }

    test('a purge that has not started when the database closes fails with a typed error; nothing changed', () async {
      final DynamicProvider p = await archived();
      final String path = p.db.path;
      await FluentDb.pauseQueue(dbKey: db.key);
      final Future<Object?> purge = FluentDb.purgeArchivedColumns(olderThan: Duration.zero, dbKey: db.key).then<Object?>((_) => null, onError: (Object e) => e);
      await FluentDb.close();
      expect(await purge.timeout(const Duration(seconds: 10)), isA<FluentException>());
      expect(await columnsOfFile(path), contains(startsWith('__fluent_removed_old')));
    });

    test('a purge queued by a transaction is awaited by a close right after the commit', () async {
      final DynamicProvider p = await archived();
      final String path = p.db.path;
      await FluentDb.transaction(() async {
        await FluentDb.purgeArchivedColumns(olderThan: Duration.zero, dbKey: db.key); // runs after the commit
      }, dbKey: db.key);
      await FluentDb.close();
      expect(await columnsOfFile(path), isNot(contains(startsWith('__fluent_removed_old'))));
      expect(issues.where((i) => i.error != null), isEmpty, reason: 'nothing failed');
    });
  });
}
