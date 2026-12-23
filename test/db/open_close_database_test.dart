// Opening and closing one database while the app runs (FluentDbInternals.openDatabase / closeDatabase): the other
// databases keep working, calls made before a close finish, calls made after it fail with a typed error, and nothing
// of a closed database stays in the engine.
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';
import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../helpers/schema_models.dart';
import '_helpers.dart';

/// A group opened at run time: one table `items` of [Gadget] in database [name] (a file unless [inMemory]).
FluentGroup runtimeGroup(String name, {GadgetProvider? provider, bool inMemory = false, bool resetOnSchemaError = false, FluentDbConfig config = const FluentDbConfig()}) =>
    FluentGroup(dbKey: FluentDbKey(name), providerList: [provider ?? GadgetProvider('items')], inMemory: inMemory, resetOnSchemaError: resetOnSchemaError, config: config);

Matcher notOpen() => throwsA(isA<FluentConfigException>().having((e) => e.code, 'code', FluentErrorCode.databaseNotOpen));

Future<String> pathOf(String name) async => '${await getDatabasesPath()}/$name.db';

/// The first value of the first row of [rows] as an int (a COUNT).
int? firstInt(List<Map<String, Object?>> rows) => rows.isEmpty ? null : rows.first.values.first as int?;

void main() {
  setUpFluentTests();

  late FluentTestDb base;
  late GadgetProvider baseGadgets;
  final List<String> opened = [];

  setUp(() async {
    base = FluentTestDb(name: 'base', persistent: true);
    baseGadgets = GadgetProvider();
    await base.open([baseGadgets]);
    opened.clear();
  });

  tearDown(() async {
    FluentLifecycleHooks.afterOpenDatabase.clear();
    FluentLifecycleHooks.beforeCloseDatabase.clear();
    FluentEngine().resumeQueue();
    await base.close();
    for (final String name in opened) {
      await databaseFactory.deleteDatabase(await pathOf(name));
    }
  });

  /// Opens [group] at run time and deletes its file after the test.
  Future<void> open(FluentGroup group) async {
    opened.add(group.dbKey.dbName);
    await FluentDbInternals.openDatabase(group);
    await FluentDbInternals.readersSettled(); // the read pool opens behind it
  }

  group('open at run time', () {
    test('a second database opens next to the first: both work, the first keeps its connection', () async {
      await baseGadgets.save(Gadget(name: 'base row'));
      final Database baseConnection = baseGadgets.db;
      final GadgetProvider items = GadgetProvider('items');

      await open(runtimeGroup('acc_a', provider: items));

      expect(FluentDb.isOpen(dbKey: FluentDbKey('acc_a')), isTrue);
      expect(FluentDb.isOpen(dbKey: base.key), isTrue);
      expect(identical(baseGadgets.db, baseConnection), isTrue, reason: 'the open never touches the other databases');
      await items.save(Gadget(name: 'account row'));
      expect((await items.findAll()).map((g) => g.name), ['account row']);
      expect((await baseGadgets.findAll()).map((g) => g.name), ['base row']);
      expect((await FluentDb.find<Gadget>(dbKey: FluentDbKey('acc_a'))).single.name, 'account row');
      expect(FluentEngine().dbConfig('acc_a'), isNotNull);
      expect(FluentEngine().readConnectionCount('acc_a'), greaterThan(0), reason: 'a file in WAL mode gets its read pool');
      expect(File(await pathOf('acc_a')).existsSync(), isTrue);
    });

    test('a read on the first database made while the second opens completes', () async {
      for (int i = 0; i < 20; i++) {
        await baseGadgets.save(Gadget(name: 'g$i'));
      }
      final Future<void> opening = open(runtimeGroup('acc_a'));
      final List<Gadget> rows = await baseGadgets.findAll();
      await opening;
      expect(rows, hasLength(20));
    });

    test('an in-memory database opens at run time without a file and without a read pool', () async {
      final GadgetProvider items = GadgetProvider('items');
      await open(runtimeGroup('mem_a', provider: items, inMemory: true));
      await items.save(Gadget(name: 'x'));
      expect(await items.count(), 1);
      expect(FluentEngine().readConnectionCount('mem_a'), 0);
      expect(File(await pathOf('mem_a')).existsSync(), isFalse);
    });

    test('opening an open database again changes nothing; concurrent opens open it once', () async {
      final GadgetProvider items = GadgetProvider('items');
      await Future.wait([open(runtimeGroup('acc_a', provider: items)), open(runtimeGroup('acc_a', provider: items))]);
      final Database connection = items.db;
      await items.save(Gadget(name: 'x'));

      await open(runtimeGroup('acc_a', provider: GadgetProvider('items')));

      expect(identical(items.db, connection), isTrue);
      expect(FluentDbInternals.providersOf('acc_a'), [items], reason: 'the second group was not registered');
      expect(await items.count(), 1);
    });

    test('five databases open one after another and each keeps its own rows', () async {
      final List<GadgetProvider> providers = [for (int i = 0; i < 5; i++) GadgetProvider('items')];
      for (int i = 0; i < 5; i++) {
        await open(runtimeGroup('acc_$i', provider: providers[i]));
        await providers[i].saveAll([for (int r = 0; r <= i; r++) Gadget(name: 'acc$i-$r')]);
      }
      for (int i = 0; i < 5; i++) {
        expect(await providers[i].count(), i + 1);
      }
      expect(await baseGadgets.count(), 0);
    });

    test('before init completed it fails with notInitialized', () async {
      await base.close();
      FluentDbInternals.reset();
      await expectLater(
        FluentDbInternals.openDatabase(runtimeGroup('acc_a')),
        throwsA(isA<FluentConfigException>().having((e) => e.code, 'code', FluentErrorCode.notInitialized)),
      );
      expect(FluentDb.isOpen(dbKey: FluentDbKey('acc_a')), isFalse);
    });

    test('an invalid name fails with invalidDatabaseName and opens nothing', () async {
      await expectLater(
        FluentDbInternals.openDatabase(runtimeGroup('bad-name')),
        throwsA(isA<FluentConfigException>().having((e) => e.code, 'code', FluentErrorCode.invalidDatabaseName)),
      );
      expect(FluentDbInternals.providersOf('bad-name'), isEmpty);
    });

    test('a group without providers is not opened (noGroups issue)', () async {
      await FluentDbInternals.openDatabase(FluentGroup(dbKey: FluentDbKey('empty_db'), providerList: const []));
      expect(FluentDb.isOpen(dbKey: FluentDbKey('empty_db')), isFalse);
      expect(base.issues.map((i) => i.kind), isNot(contains(FluentIssueKind.noGroups)), reason: 'the issue belongs to the empty database');
    });

    test('a provider instance of an open database is refused; the open database keeps working', () async {
      await expectLater(FluentDbInternals.openDatabase(FluentGroup(dbKey: FluentDbKey('acc_a'), providerList: [baseGadgets])), throwsA(isA<FluentConfigException>()));
      expect(FluentDb.isOpen(dbKey: FluentDbKey('acc_a')), isFalse);
      expect(baseGadgets.dbName, 'base');
      await baseGadgets.save(Gadget(name: 'still works'));
      expect(await baseGadgets.count(), 1);
    });

    test('a schema that fails leaves nothing behind; the other database and a later fixed open work', () async {
      final broken = DynamicProvider.spec('broken', TableSpec(columns: () => [FluentDbColumn.primary()], checks: const [FluentCheck('this is not sql')]));
      opened.add('acc_bad');
      await expectLater(FluentDbInternals.openDatabase(FluentGroup(dbKey: FluentDbKey('acc_bad'), providerList: [broken])), throwsA(isA<FluentException>()));

      expect(FluentDb.isOpen(dbKey: FluentDbKey('acc_bad')), isFalse);
      expect(FluentDbInternals.providersOf('acc_bad'), isEmpty);
      expect(FluentEngine().dbConfig('acc_bad'), isNull);
      expect(broken.dbOrNull?.isOpen ?? false, isFalse, reason: 'the connection the failed open made is closed');
      await baseGadgets.save(Gadget(name: 'still works'));
      expect(await baseGadgets.count(), 1);

      final GadgetProvider items = GadgetProvider('items');
      await FluentDbInternals.openDatabase(runtimeGroup('acc_bad', provider: items));
      await items.save(Gadget(name: 'fixed'));
      expect(await items.count(), 1);
    });

    test('a damaged file fails with databaseCorrupt and stays; with resetOnSchemaError it is recreated', () async {
      opened.add('acc_dmg');
      await File(await pathOf('acc_dmg')).writeAsString('this is not a database file at all, just text');

      await expectLater(
        FluentDbInternals.openDatabase(runtimeGroup('acc_dmg')),
        throwsA(isA<FluentConfigException>().having((e) => e.code, 'code', FluentErrorCode.databaseCorrupt)),
      );
      expect(await File(await pathOf('acc_dmg')).readAsString(), startsWith('this is not'), reason: 'never deleted on its own');

      final GadgetProvider items = GadgetProvider('items');
      await FluentDbInternals.openDatabase(runtimeGroup('acc_dmg', provider: items, resetOnSchemaError: true));
      await items.save(Gadget(name: 'fresh'));
      expect(await items.count(), 1);
      final List<FluentIssue> all = FluentLog.seen.where((i) => i.database == 'acc_dmg').toList();
      expect(all.map((i) => i.kind), contains(FluentIssueKind.databaseRecreated));
    });

    test('from inside a transaction it fails with deadlock and opens nothing', () async {
      await expectLater(
        FluentDb.transaction(() => FluentDbInternals.openDatabase(runtimeGroup('acc_a')), dbKey: base.key),
        throwsA(isA<FluentConfigException>().having((e) => e.code, 'code', FluentErrorCode.deadlock)),
      );
      expect(FluentDb.isOpen(dbKey: FluentDbKey('acc_a')), isFalse);
    });
  });

  group('close at run time', () {
    test('calls made before the close finish; later calls fail with databaseNotOpen; the other database works', () async {
      final GadgetProvider items = GadgetProvider('items');
      await open(runtimeGroup('acc_a', provider: items));

      final List<Future<FluentSaveResult>> writes = [for (int i = 0; i < 10; i++) items.save(Gadget(name: 'w$i'))];
      final Future<int> read = items.count();
      final bool wasOpen = await FluentDbInternals.closeDatabase(FluentDbKey('acc_a'));

      expect(wasOpen, isTrue);
      await Future.wait(writes);
      expect(await read, inInclusiveRange(0, 10));
      expect(FluentDb.isOpen(dbKey: FluentDbKey('acc_a')), isFalse);
      await expectLater(items.save(Gadget(name: 'late')), notOpen());
      await expectLater(items.findAll(), notOpen());
      await expectLater(FluentDb.find<Gadget>(dbKey: FluentDbKey('acc_a')), notOpen());
      await baseGadgets.save(Gadget(name: 'base'));
      expect(await baseGadgets.count(), 1);

      // The rows reached the file: a plain connection reads them.
      final Database raw = await openDatabase(await pathOf('acc_a'), readOnly: true, singleInstance: false);
      expect(firstInt(await raw.rawQuery('SELECT COUNT(*) FROM items')), 10);
      await raw.close();
    });

    test('a running transaction commits before the close completes; a call made during the drain is refused', () async {
      final GadgetProvider items = GadgetProvider('items');
      await open(runtimeGroup('acc_a', provider: items));
      final Completer<void> inside = Completer<void>();
      final Completer<void> release = Completer<void>();
      final Future<void> tx = FluentDb.transaction(() async {
        await items.save(Gadget(name: 'in tx'));
        inside.complete();
        await release.future;
      }, dbKey: FluentDbKey('acc_a'));
      await inside.future;

      bool closed = false;
      final Future<bool> closing = FluentDbInternals.closeDatabase(FluentDbKey('acc_a')).whenComplete(() => closed = true);
      await pumpEventQueue();
      expect(closed, isFalse, reason: 'the close waits for the running transaction');
      await expectLater(items.count(), notOpen());
      release.complete();
      await tx;
      expect(await closing, isTrue);

      final Database raw = await openDatabase(await pathOf('acc_a'), readOnly: true, singleInstance: false);
      expect(firstInt(await raw.rawQuery('SELECT COUNT(*) FROM items')), 1);
      await raw.close();
    });

    test('the other database runs its calls while one drains', () async {
      final GadgetProvider items = GadgetProvider('items');
      await open(runtimeGroup('acc_a', provider: items));
      final Completer<void> release = Completer<void>();
      final Completer<void> inside = Completer<void>();
      final Future<void> tx = FluentDb.transaction(() async {
        inside.complete();
        await release.future;
      }, dbKey: FluentDbKey('acc_a'));
      await inside.future;
      final Future<bool> closing = FluentDbInternals.closeDatabase(FluentDbKey('acc_a'));

      await baseGadgets.save(Gadget(name: 'during drain'));
      expect(await baseGadgets.count(), 1);

      release.complete();
      await tx;
      expect(await closing, isTrue);
    });

    test('calls still queued after drainTimeout fail without running; the started transaction is awaited', () async {
      final GadgetProvider items = GadgetProvider('items');
      await open(runtimeGroup('acc_a', provider: items));
      final Completer<void> release = Completer<void>();
      final Completer<void> inside = Completer<void>();
      final Future<void> tx = FluentDb.transaction(() async {
        await items.save(Gadget(name: 'in tx'));
        inside.complete();
        await release.future;
      }, dbKey: FluentDbKey('acc_a'));
      await inside.future;
      final Future<void> queued = expectLater(items.save(Gadget(name: 'queued')), throwsA(isA<FluentCancelledException>()));
      final Future<bool> closing = FluentDbInternals.closeDatabase(FluentDbKey('acc_a'), drainTimeout: const Duration(milliseconds: 50));

      await queued;
      release.complete();
      await tx;
      expect(await closing, isTrue);
      expect(FluentLog.seen.where((i) => i.database == 'acc_a').map((i) => i.kind), contains(FluentIssueKind.shutdownTimeout));

      final Database raw = await openDatabase(await pathOf('acc_a'), readOnly: true, singleInstance: false);
      expect([for (final Map<String, Object?> r in await raw.rawQuery('SELECT name FROM items')) r['name']], ['in tx']);
      await raw.close();
    });

    test('a paused database: queued calls fail at once, the pause ends, the other database is not paused', () async {
      final GadgetProvider items = GadgetProvider('items');
      await open(runtimeGroup('acc_a', provider: items));
      await FluentDb.pauseQueue(dbKey: FluentDbKey('acc_a'));
      final Future<void> queued = expectLater(items.save(Gadget(name: 'never')), throwsA(isA<FluentCancelledException>()));

      expect(await FluentDbInternals.closeDatabase(FluentDbKey('acc_a')), isTrue);

      await queued;
      FluentDb.resumeQueue(dbKey: FluentDbKey('acc_a')); // harmless after the close
      await baseGadgets.save(Gadget(name: 'base'));
      expect(await baseGadgets.count(), 1);
    });

    test('a database closed while the whole engine is paused: its queued calls fail, the others wait for the resume', () async {
      final GadgetProvider items = GadgetProvider('items');
      await open(runtimeGroup('acc_a', provider: items));
      await FluentDb.pauseQueue();
      final Future<void> closedCall = expectLater(items.save(Gadget(name: 'never')), throwsA(isA<FluentCancelledException>()));
      final Future<FluentSaveResult> baseCall = baseGadgets.save(Gadget(name: 'later'));

      expect(await FluentDbInternals.closeDatabase(FluentDbKey('acc_a')), isTrue);
      await closedCall;

      FluentDb.resumeQueue();
      await baseCall;
      expect(await baseGadgets.count(), 1);
    });

    test('nothing of the closed database stays in the engine', () async {
      final GadgetProvider items = GadgetProvider('items');
      await open(runtimeGroup('acc_a', provider: items));
      await items.save(Gadget(name: 'x'));
      await items.findAll();
      await FluentDbInternals.closeDatabase(FluentDbKey('acc_a'));

      expect(FluentEngine().dbConfig('acc_a'), isNull);
      expect(FluentEngine().readConnectionCount('acc_a'), 0);
      expect(FluentEngine().isClosedDatabase('acc_a'), isTrue);
      expect(FluentDbInternals.providersOf('acc_a'), isEmpty);
      expect(FluentDb.queryStats(dbKey: FluentDbKey('acc_a')).queries, isEmpty, reason: 'measurements are dropped from memory');
      expect(items.db.isOpen, isFalse);
      expect(FluentEngine().isIdle, isTrue);
    });

    test('measured query costs are written to the file on close and loaded again on open', () async {
      final GadgetProvider items = GadgetProvider('items');
      await open(runtimeGroup('acc_a', provider: items));
      await items.save(Gadget(name: 'x'));
      for (int i = 0; i < 3; i++) {
        await items.findAll();
      }
      await FluentDbInternals.closeDatabase(FluentDbKey('acc_a'));

      final Database raw = await openDatabase(await pathOf('acc_a'), readOnly: true, singleInstance: false);
      final int stored = firstInt(await raw.rawQuery('SELECT COUNT(*) FROM ${FluentTableStatsTracker.table}')) ?? 0;
      await raw.close();
      expect(stored, greaterThan(0));

      await FluentDbInternals.openDatabase(runtimeGroup('acc_a', provider: GadgetProvider('items')));
      expect(FluentDb.queryStats(dbKey: FluentDbKey('acc_a')).queries, isNotEmpty);
    });

    test('closing a database that is not open does nothing and completes with false', () async {
      expect(await FluentDbInternals.closeDatabase(FluentDbKey('never_opened')), isFalse);
      final GadgetProvider items = GadgetProvider('items');
      await open(runtimeGroup('acc_a', provider: items));
      expect(await FluentDbInternals.closeDatabase(FluentDbKey('acc_a')), isTrue);
      expect(await FluentDbInternals.closeDatabase(FluentDbKey('acc_a')), isFalse);
    });

    test('two closes at the same time: one closes, the other finds it closed', () async {
      await open(runtimeGroup('acc_a'));
      final List<bool> results = await Future.wait([FluentDbInternals.closeDatabase(FluentDbKey('acc_a')), FluentDbInternals.closeDatabase(FluentDbKey('acc_a'))]);
      expect(results, [true, false]);
    });

    test('from inside a transaction it is ignored (ignoredCall) and the database stays open', () async {
      final GadgetProvider items = GadgetProvider('items');
      await open(runtimeGroup('acc_a', provider: items));
      final bool result = await FluentDb.transaction(() => FluentDbInternals.closeDatabase(FluentDbKey('acc_a')), dbKey: FluentDbKey('acc_a'));
      expect(result, isFalse);
      expect(FluentDb.isOpen(dbKey: FluentDbKey('acc_a')), isTrue);
      await items.save(Gadget(name: 'still open'));
      expect(base.issues.where((i) => i.kind == FluentIssueKind.ignoredCall && i.title.contains('closeDatabase')), isNotEmpty);
    });

    test('the database that init opened can be closed alone too', () async {
      final GadgetProvider items = GadgetProvider('items');
      await open(runtimeGroup('acc_a', provider: items));
      expect(await FluentDbInternals.closeDatabase(base.key), isTrue);
      await expectLater(baseGadgets.count(), notOpen());
      await items.save(Gadget(name: 'x'));
      expect(await items.count(), 1);
    });
  });

  group('open again, restart, close everything', () {
    test('a closed database opens again with its rows; the same provider instance works again', () async {
      final GadgetProvider items = GadgetProvider('items');
      await open(runtimeGroup('acc_a', provider: items));
      await items.save(Gadget(name: 'kept'));
      await FluentDbInternals.closeDatabase(FluentDbKey('acc_a'));

      await FluentDbInternals.openDatabase(runtimeGroup('acc_a', provider: items));

      expect(FluentEngine().isClosedDatabase('acc_a'), isFalse);
      expect((await items.findAll()).single.name, 'kept');
      await items.save(Gadget(name: 'new'));
      expect(await items.count(), 2);
    });

    test('20 open / close cycles over three databases leave no connection or engine state behind', () async {
      final List<GadgetProvider> providers = [for (int i = 0; i < 3; i++) GadgetProvider('items')];
      for (int round = 0; round < 20; round++) {
        final int i = round % 3;
        await open(runtimeGroup('cyc_$i', provider: providers[i]));
        await providers[i].save(Gadget(name: 'r$round'));
        await FluentDbInternals.closeDatabase(FluentDbKey('cyc_$i'));
        expect(providers[i].db.isOpen, isFalse);
        expect(FluentEngine().readConnectionCount('cyc_$i'), 0);
      }
      for (int i = 0; i < 3; i++) {
        await FluentDbInternals.openDatabase(runtimeGroup('cyc_$i', provider: providers[i]));
        expect(await providers[i].count(), i == 0 ? 7 : (i == 1 ? 7 : 6));
      }
      expect(FluentDbInternals.providersOf('base'), [baseGadgets]);
    });

    test('restart opens the databases opened at run time again, but not the ones closed at run time', () async {
      final GadgetProvider kept = GadgetProvider('items');
      final GadgetProvider closed = GadgetProvider('items');
      await open(runtimeGroup('acc_kept', provider: kept));
      await open(runtimeGroup('acc_closed', provider: closed));
      await kept.save(Gadget(name: 'k'));
      await FluentDbInternals.closeDatabase(FluentDbKey('acc_closed'));

      await FluentDb.restart();

      expect(FluentDb.isOpen(dbKey: FluentDbKey('acc_kept')), isTrue);
      expect(FluentDb.isOpen(dbKey: FluentDbKey('acc_closed')), isFalse);
      expect(FluentDb.isOpen(dbKey: base.key), isTrue);
      expect(await kept.count(), 1);
      await expectLater(closed.count(), notOpen());
    });

    test('close() closes the databases opened at run time too; init opens a fresh set', () async {
      final GadgetProvider items = GadgetProvider('items');
      await open(runtimeGroup('acc_a', provider: items));
      await FluentDb.close();

      expect(FluentDb.isOpen(dbKey: FluentDbKey('acc_a')), isFalse);
      expect(items.db.isOpen, isFalse);
      await expectLater(items.count(), throwsA(isA<FluentCancelledException>()));
      await base.open([baseGadgets]);
      expect(FluentDb.isOpen(dbKey: FluentDbKey('acc_a')), isFalse);
      await FluentDbInternals.openDatabase(runtimeGroup('acc_a', provider: items));
      expect(await items.count(), 0);
    });

    test('deleteDatabases removes the file of a database opened at run time', () async {
      final GadgetProvider items = GadgetProvider('items');
      await open(runtimeGroup('acc_a', provider: items));
      await items.save(Gadget(name: 'x'));

      await FluentDb.deleteDatabases(dbKey: FluentDbKey('acc_a'), reopen: false);

      expect(File(await pathOf('acc_a')).existsSync(), isFalse);
      expect(FluentDb.isOpen(dbKey: FluentDbKey('acc_a')), isFalse);
      expect(FluentDb.isOpen(dbKey: base.key), isTrue);
    });
  });

  group('per-database hooks', () {
    test('afterOpenDatabase runs once the database works; beforeCloseDatabase while it still accepts calls', () async {
      final GadgetProvider items = GadgetProvider('items');
      final List<String> log = [];
      FluentLifecycleHooks.afterOpenDatabase.add((name) async {
        log.add('opened $name');
        if (name == 'acc_a') await items.save(Gadget(name: 'from open hook'));
      });
      FluentLifecycleHooks.beforeCloseDatabase.add((name) async {
        log.add('closing $name');
        await items.save(Gadget(name: 'from close hook'));
      });

      await open(runtimeGroup('acc_a', provider: items));
      await FluentDbInternals.closeDatabase(FluentDbKey('acc_a'));

      expect(log, ['opened acc_a', 'closing acc_a']);
      final Database raw = await openDatabase(await pathOf('acc_a'), readOnly: true, singleInstance: false);
      expect(firstInt(await raw.rawQuery('SELECT COUNT(*) FROM items')), 2);
      await raw.close();
    });

    test('a failing hook is reported and never stops the open or the close', () async {
      FluentLifecycleHooks.afterOpenDatabase.add((_) async => throw StateError('open hook'));
      FluentLifecycleHooks.beforeCloseDatabase.add((_) async => throw StateError('close hook'));
      final GadgetProvider items = GadgetProvider('items');

      await open(runtimeGroup('acc_a', provider: items));
      await items.save(Gadget(name: 'x'));
      expect(await FluentDbInternals.closeDatabase(FluentDbKey('acc_a')), isTrue);
      expect(items.db.isOpen, isFalse);
    });

    test('init, restart and close() do not run the per-database hooks', () async {
      final List<String> log = [];
      FluentLifecycleHooks.afterOpenDatabase.add((name) async => log.add('opened $name'));
      FluentLifecycleHooks.beforeCloseDatabase.add((name) async => log.add('closing $name'));
      await FluentDb.restart();
      await FluentDb.close();
      await base.open([baseGadgets]);
      expect(log, isEmpty);
    });
  });
}
