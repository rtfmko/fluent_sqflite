// Lifecycle behaviour (plan, init, close, deleteDatabases, journal mode, read pool) found missing by mutation testing.
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';
import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' show join;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../helpers/faults.dart';
import '../helpers/old_sqlite.dart';
import '../helpers/relation_models.dart' show CategoryProvider, Comment, CommentProvider;
import '../helpers/schema_models.dart';

DynamicProvider items(String table) => DynamicProvider(table, () => [FluentDbColumn.primary(), FluentDbColumn.text('t')]);

/// A model holding another stored model without declaring a relation (an `auto` relation).
class Owner extends FluentStorable {
  Owner({this.id, this.pet});

  final int? id;
  final Pet? pet;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'pet': pet};
}

class Pet extends FluentStorable {
  Pet({this.id, this.name = ''});

  final int? id;
  final String name;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};
}

class OwnerProvider extends FluentProvider<Owner> {
  @override
  String get tableName => 'lm_owners';

  @override
  Owner get modelSample => Owner(pet: Pet());

  @override
  Owner fromJson(Map<String, dynamic> json) => Owner(id: json['id'] as int?);
}

class TablePetProvider extends FluentProvider<Pet> {
  TablePetProvider(this.table);

  final String table;

  @override
  String get tableName => table;

  @override
  Pet get modelSample => Pet();

  @override
  Pet fromJson(Map<String, dynamic> json) => Pet(id: json['id'] as int?, name: (json['name'] as String?) ?? '');
}

class PetProvider extends FluentProvider<Pet> {
  @override
  String get tableName => 'lm_pets';

  @override
  Pet get modelSample => Pet();

  @override
  Pet fromJson(Map<String, dynamic> json) => Pet(id: json['id'] as int?, name: (json['name'] as String?) ?? '');
}

Future<String> fileOf(String name) async => join(await databaseFactory.getDatabasesPath(), '$name.db');

void main() {
  setUpFluentTests();

  late List<FluentIssue> issues;
  late StreamSubscription<FluentIssue> listener;
  int counter = 0;
  String name(String base) => 'lm_${base}_${counter++}';

  setUp(() async {
    await FluentDb.close();
    FluentDbInternals.reset();
    FluentLog.forgetIssues();
    issues = [];
    listener = FluentLog.issues.listen(issues.add);
  });

  tearDown(() async {
    FluentLifecycleHooks.deleteFile = (String path) => databaseFactory.deleteDatabase(path);
    FluentLifecycleHooks.beforeClose.clear();
    FluentLifecycleHooks.workerMode = false;
    await listener.cancel();
    await FluentDb.close();
    FluentDbInternals.reset();
    FluentLog.reset();
  });

  List<FluentIssue> ofKind(FluentIssueKind kind) => [for (final FluentIssue i in issues) if (i.kind == kind) i];

  group('planMigrations settings', () {
    Future<Set<String>> indexes(FluentDbConfig groupConfig, FluentConfig global) async {
      final FluentTestDb db = FluentTestDb(name: name('plan'));
      final FluentMigrationPlan plan = await db.plan([OwnerProvider(), PetProvider()], config: groupConfig, fluentConfig: global);
      return {for (final FluentSchemaChange c in plan.changes) if (c.kind == FluentSchemaChangeKind.createIndex) c.subject ?? ''};
    }

    test('the global indexReferences / autoRelations settings decide the planned reference indexes', () async {
      expect(await indexes(const FluentDbConfig(), const FluentConfig()), contains('idx_lm_owners_pet_id'));
      expect(await indexes(const FluentDbConfig(), const FluentConfig(indexReferences: false)), isNot(contains('idx_lm_owners_pet_id')));
      expect((await indexes(const FluentDbConfig(), const FluentConfig(autoRelations: false))).where((s) => s.contains('pet_id')), isEmpty, reason: 'no relation, no reference column, no index');
    });

    test('the settings of the database win over the global ones', () async {
      expect(await indexes(const FluentDbConfig(indexReferences: false), const FluentConfig()), isNot(contains('idx_lm_owners_pet_id')));
      expect(await indexes(const FluentDbConfig(indexReferences: true), const FluentConfig(indexReferences: false)), contains('idx_lm_owners_pet_id'));
      expect((await indexes(const FluentDbConfig(autoRelations: false), const FluentConfig())).where((s) => s.contains('pet_id')), isEmpty);
      expect(await indexes(const FluentDbConfig(autoRelations: true), const FluentConfig(autoRelations: false)), contains('idx_lm_owners_pet_id'));
    });

    test('planning an open database with its own providers is empty and reports that it is ignored', () async {
      final String n = name('open');
      final DynamicProvider own = items('plan_open');
      await FluentDb.init([FluentGroup(dbKey: FluentDbKey(n), providerList: [own], inMemory: true)]);
      final List<FluentMigrationPlan> plans = await FluentDb.planMigrations([FluentGroup(dbKey: FluentDbKey(n), providerList: [own], inMemory: true)]);
      expect(plans.single.changes, isEmpty);
      await pumpEventQueue();
      expect(ofKind(FluentIssueKind.ignoredCall), hasLength(1));
    });
  });

  test('a provider of an open database cannot be planned for another database', () async {
    final DynamicProvider own = items('plan_shared');
    await FluentDb.init([FluentGroup(dbKey: FluentDbKey(name('owner')), providerList: [own], inMemory: true)]);
    await expectLater(
      FluentDb.planMigrations([FluentGroup(dbKey: FluentDbKey(name('other')), providerList: [own], inMemory: true)]),
      throwsA(isA<FluentConfigException>().having((e) => e.message, 'message', contains('listed in two databases'))),
    );
  });

  group('init', () {
    test('a non-corruption failure is not reported as a damaged file', () async {
      final String n = name('notcorrupt');
      // A directory where the file should be: the open fails, but the file is not "damaged".
      Directory(await fileOf(n)).createSync(recursive: true);
      Object? error;
      try {
        await FluentDb.init([FluentGroup(dbKey: FluentDbKey(n), providerList: [items('nc')])]);
      } catch (e) {
        error = e;
      }
      expect(error, isA<FluentException>());
      expect((error! as FluentException).code, isNot(FluentErrorCode.databaseCorrupt));
    });
  });

  group('resetOnSchemaError', () {
    test('a read-only (prebuilt) damaged file is never deleted', () async {
      final String n = name('ro_damaged');
      final File file = File(await fileOf(n))..writeAsBytesSync(List<int>.filled(4096, 0x41));
      int deletes = 0;
      FluentLifecycleHooks.deleteFile = (String path) async => deletes++;
      await expectLater(
        FluentDb.init([FluentGroup(dbKey: FluentDbKey(n), providerList: [items('ro_t')], readOnly: true, resetOnSchemaError: true)]),
        throwsA(isA<FluentException>()),
      );
      expect(deletes, 0);
      expect(file.readAsBytesSync(), List<int>.filled(4096, 0x41));
      expect(ofKind(FluentIssueKind.databaseRecreated), isEmpty);
    });

    test('a file another connection holds (busy) is not deleted: its data is not damaged', () async {
      final String n = name('busy');
      final FluentTestDb seed = FluentTestDb(name: n, persistent: true);
      final DynamicProvider first = items('busy_t');
      await seed.open([first]);
      await first.save(first.row({'t': 'precious'}));
      await seed.close(keepFile: true);
      final FaultyDatabaseFactory faults = await FaultyDatabaseFactory.install();
      try {
        faults.failWhere((c) => (c.sql ?? '').contains('PRAGMA synchronous'), kind: FaultKind.busy);
        int deletes = 0;
        FluentLifecycleHooks.deleteFile = (String path) async => deletes++;
        await expectLater(
          FluentDb.init([FluentGroup(dbKey: FluentDbKey(n), providerList: [items('busy_t')], resetOnSchemaError: true, config: const FluentDbConfig(busyTimeout: Duration(milliseconds: 50)))]),
          throwsA(isA<FluentException>()),
        );
        expect(deletes, 0);
      } finally {
        faults.heal();
        faults.uninstall();
      }
      final DynamicProvider again = items('busy_t');
      await FluentDb.init([FluentGroup(dbKey: FluentDbKey(n), providerList: [again])]);
      expect((await again.findAll()).map((r) => r['t']), ['precious']);
    });
  });

  group('background worker mode', () {
    List<FluentDbColumn> v1() => [FluentDbColumn.primary(), FluentDbColumn.text('t')];
    List<FluentDbColumn> v2() => [FluentDbColumn.primary(), FluentDbColumn.text('t'), FluentDbColumn.text('extra')];

    test('a schema that differs from the models is refused and the file stays as it was', () async {
      final String n = name('worker_schema');
      final FluentTestDb seed = FluentTestDb(name: n, persistent: true);
      final DynamicProvider old = DynamicProvider('worker_t', v1);
      await seed.open([old]);
      await old.save(old.row({'t': 'x'}));
      await seed.close(keepFile: true);

      FluentLifecycleHooks.workerMode = true;
      await expectLater(
        FluentDb.init([FluentGroup(dbKey: FluentDbKey(n), providerList: [DynamicProvider('worker_t', v2)])]),
        throwsA(isA<FluentSchemaException>().having((e) => e.code, 'code', FluentErrorCode.migrationRefused)),
      );
      FluentLifecycleHooks.workerMode = false;
      final Database raw = await openDatabase(await fileOf(n), singleInstance: false);
      final List<String> columns = [for (final Map<String, Object?> r in await raw.rawQuery('PRAGMA table_info("worker_t")')) r['name']! as String];
      await raw.close();
      expect(columns, isNot(contains('extra')));
      await File(await fileOf(n)).delete();
    });

    test('a worker opens an up-to-date file without read pool, timers, legacy-file clean-up or trash purge', () async {
      final String n = name('worker_ok');
      final FluentTestDb seed = FluentTestDb(name: n, persistent: true);
      await seed.open([CommentProvider()], fluentConfig: const FluentConfig(trashRetention: Duration(days: 1), trashPurgeInterval: null, optimizeInterval: null));
      await FluentDb.saveAll<Comment>([Comment(text: 'a'), Comment(text: 'b')]);
      await FluentDb.delete<Comment>((await FluentDb.findFirst<Comment>(orderBy: 'id'))!);
      seed.clock.advance(const Duration(days: 3));
      await FluentDb.close(); // the clock stays moved: the trash is past its retention when the worker opens the file
      FluentDbInternals.reset();
      final File legacy = File(join(await databaseFactory.getDatabasesPath(), legacyStatsDbName))..writeAsBytesSync([1, 2, 3]);

      FluentLifecycleHooks.workerMode = true;
      final CommentProvider comments = CommentProvider();
      await FluentDb.init(
        [FluentGroup(dbKey: FluentDbKey(n), providerList: [comments], config: const FluentDbConfig(readConnections: 2))],
        config: const FluentConfig(trashRetention: Duration(days: 1)),
      );
      await FluentEngine().whenIdle(const Duration(seconds: 5));
      await pumpEventQueue();
      expect(FluentEngine().readConnectionCount(n), 0);
      expect(FluentEngine().diagnosticsOf(n), FluentDiagnostics.none, reason: 'a worker measures, hints and tunes nothing');
      expect(FluentDbInternals.maintenanceTimers, (purge: false, optimize: false));
      expect(legacy.existsSync(), isTrue, reason: 'a worker deletes nothing on its own');
      expect(await comments.withTrash.count(), 2, reason: 'the expired trash is not purged by a worker');
      FluentLifecycleHooks.workerMode = false;
      await FluentDb.close();
      legacy.deleteSync();
      await seed.close();
    });

    test('a damaged file is not recreated by a worker, whatever resetOnSchemaError says', () async {
      final String n = name('worker_damaged');
      final File file = File(await fileOf(n))..writeAsBytesSync(List<int>.filled(4096, 0x41));
      FluentLifecycleHooks.workerMode = true;
      int deletes = 0;
      FluentLifecycleHooks.deleteFile = (String path) async => deletes++;
      await expectLater(FluentDb.init([FluentGroup(dbKey: FluentDbKey(n), providerList: [items('wd_t')], resetOnSchemaError: true)]), throwsA(isA<FluentException>()));
      expect(deletes, 0);
      expect(file.readAsBytesSync(), List<int>.filled(4096, 0x41));
    });
  });

  group('registration details', () {
    test('two providers of one model type in one database are reported once, with both tables', () async {
      final String n = name('shared_type');
      await FluentDb.init([FluentGroup(dbKey: FluentDbKey(n), providerList: [TablePetProvider('pets_a'), TablePetProvider('pets_b')], inMemory: true)]);
      await pumpEventQueue();
      final List<FluentIssue> found = ofKind(FluentIssueKind.sharedModelType);
      expect(found, hasLength(1));
      expect(found.single.title, allOf(contains('pets_a'), contains('pets_b')));
    });

    test('a table that references itself is not reported as a circular dependency', () async {
      await FluentDb.init([FluentGroup(dbKey: FluentDbKey(name('selfref')), providerList: [CategoryProvider()], inMemory: true)]);
      await pumpEventQueue();
      expect(ofKind(FluentIssueKind.circularReference), isEmpty);
    });
  });

  group('file delete reports', () {
    test('the error of a delete that throws is the reported error; a delete that does nothing is reported too', () async {
      final DynamicProvider p = items('del_report');
      await FluentDb.init([FluentGroup(dbKey: FluentDbKey(name('delrep')), providerList: [p])]);
      FluentLifecycleHooks.deleteFile = (String _) async => throw StateError('locked by someone');
      await FluentDb.deleteDatabases(reopen: false);
      await pumpEventQueue();
      expect('${ofKind(FluentIssueKind.fileDeleteFailed).single.error}', contains('locked by someone'));

      FluentLog.forgetIssues();
      issues.clear();
      FluentLifecycleHooks.deleteFile = (String _) async {};
      await FluentDb.deleteDatabases(reopen: false);
      await pumpEventQueue();
      expect(ofKind(FluentIssueKind.fileDeleteFailed).single.error, isNotNull, reason: 'the issue says why: the file is still there');
      expect(await p.count(), 0);
    });

    test('a before-close hook that throws is logged as an error', () async {
      final List<FluentLogRecord> records = [];
      FluentLog.configure(enabled: true, level: FluentLogLevel.warning, onRecord: records.add, console: false);
      await FluentDb.init([FluentGroup(dbKey: FluentDbKey(name('hooklog')), providerList: [items('hook_log')], inMemory: true)]);
      FluentLifecycleHooks.beforeClose.add(() async => throw StateError('hook failed'));
      await FluentDb.close();
      expect(records.where((r) => '${r.error}'.contains('hook failed')), isNotEmpty);
    });
  });

  group('close', () {
    test('close waits for the before-close hooks to finish', () async {
      await FluentDb.init([FluentGroup(dbKey: FluentDbKey(name('hook')), providerList: [items('hook_items')], inMemory: true)]);
      bool finished = false;
      FluentLifecycleHooks.beforeClose.add(() async {
        for (int i = 0; i < 5; i++) {
          await Future<void>.delayed(Duration.zero);
        }
        finished = true;
      });
      await FluentDb.close();
      expect(finished, isTrue);
    });
  });

  group('deleteDatabases', () {
    test('a close that takes longer than a frame: watchers do not keep the deleted rows', () async {
      final String n = name('slow');
      final DynamicProvider p = items('slow_items');
      await FluentDb.init([FluentGroup(dbKey: FluentDbKey(n), providerList: [p])]);
      await p.save(p.row({'t': 'x'}));
      final List<int> sizes = [];
      final StreamSubscription<List<DynamicModel>> sub = p.watch().listen((rows) => sizes.add(rows.length));
      addTearDown(sub.cancel);
      for (int k = 0; k < 500 && sizes.isEmpty; k++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(sizes, [1]);
      Future<void> slow() => Future<void>.delayed(const Duration(milliseconds: 200));
      FluentLifecycleHooks.beforeClose.add(slow);
      addTearDown(() => FluentLifecycleHooks.beforeClose.remove(slow));
      await FluentDb.deleteDatabases();
      for (int k = 0; k < 100 && sizes.last != 0; k++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(sizes.last, 0, reason: '$sizes');
    });

    test('watchers are told the tables are empty', () async {
      final String n = name('watch');
      final DynamicProvider p = items('watch_items');
      await FluentDb.init([FluentGroup(dbKey: FluentDbKey(n), providerList: [p])]);
      await p.save(p.row({'t': 'x'}));
      final List<Object> errors = [];
      final List<int> sizes = [];
      final StreamSubscription<List<DynamicModel>> sub = p.watch().listen((rows) => sizes.add(rows.length), onError: errors.add);
      await FluentEngine().whenIdle(const Duration(seconds: 5));
      await pumpEventQueue();
      expect(sizes.last, 1);
      await FluentDb.deleteDatabases();
      for (int k = 0; k < 500 && sizes.last != 0; k++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(sizes.last, 0, reason: sizes.toString());
      expect(errors, isEmpty);
      await p.save(p.row({'t': 'next user'}));
      for (int k = 0; k < 500 && sizes.last != 1; k++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(sizes.last, 1, reason: 'the watch goes on in the reopened database');
      await sub.cancel();
    });

    test('with reopen the error of a file that stays is the cause, nothing is logged twice, and the other databases are open', () async {
      final String a = name('stay_a');
      final String b = name('stay_b');
      final DynamicProvider pa = items('stay_a');
      final DynamicProvider pb = items('stay_b');
      await FluentDb.init([
        FluentGroup(dbKey: FluentDbKey(a), providerList: [pa]),
        FluentGroup(dbKey: FluentDbKey(b), providerList: [pb]),
      ]);
      await pa.save(pa.row({'t': 'old'}));
      await pb.save(pb.row({'t': 'old'}));
      final String pathA = await fileOf(a);
      FluentLifecycleHooks.deleteFile = (String path) async {
        if (path == pathA) throw StateError('locked by someone');
        await databaseFactory.deleteDatabase(path);
      };
      await expectLater(
        FluentDb.deleteDatabases(),
        throwsA(isA<FluentConfigException>().having((e) => '${e.cause}', 'cause', contains('locked by someone')).having((e) => e.message, 'message', contains('"$a"'))),
      );
      expect(ofKind(FluentIssueKind.fileDeleteFailed), isEmpty, reason: 'the exception reports it; no second report');
      expect(FluentDb.isOpen(dbKey: FluentDbKey(b)), isTrue, reason: 'the database whose file went is opened again, empty');
      expect(await pb.count(), 0);
      expect(FluentDb.isOpen(dbKey: FluentDbKey(a)), isFalse, reason: 'its old rows must not be served as deleted');
      // The file is free again: a restart opens it (it is still a database of the app) with the old rows.
      FluentLifecycleHooks.deleteFile = (String path) => databaseFactory.deleteDatabase(path);
      await FluentDb.restart();
      expect(FluentDb.isOpen(dbKey: FluentDbKey(a)), isTrue);
      expect(await pa.count(), 1);
    });

    test('deleting the only database without reopen reports no "no groups" problem', () async {
      final DynamicProvider p = items('only_one');
      await FluentDb.init([FluentGroup(dbKey: FluentDbKey(name('only')), providerList: [p])]);
      await FluentDb.deleteDatabases(reopen: false);
      await pumpEventQueue();
      expect(ofKind(FluentIssueKind.noGroups), isEmpty);
      expect(FluentDb.isOpen(), isFalse);
    });
  });

  group('journal mode and read pool', () {
    late FaultyDatabaseFactory faults;

    setUp(() async => faults = await FaultyDatabaseFactory.install());
    tearDown(() async {
      faults.heal();
      await FluentDb.close();
      faults.uninstall();
    });

    // Android 9 and newer open every file in WAL, so no journal mode is set there: the last statement before it stands in.
    String journal = 'journal_mode =';
    setUpAll(() async => journal = await opensInWal() ? 'foreign_keys =' : 'journal_mode =');
    bool setsJournal(SqlCall c) => c.method == 'execute' || c.method == 'query' ? ((c.sql ?? '').contains(journal)) : false;

    test('a busy file while setting the journal mode is retried until it works', () async {
      final DynamicProvider p = items('jm_retry');
      faults.failWhere(setsJournal, times: 2, kind: FaultKind.busy);
      await FluentDb.init([FluentGroup(dbKey: FluentDbKey(name('jm')), providerList: [p])]);
      expect(faults.injected, hasLength(2));
      await p.save(p.row({'t': 'x'}));
      expect(await p.count(), 1);
    });

    bool pragmaOf(String name, SqlCall c) => (c.method == 'execute' || c.method == 'query') && (c.sql ?? '').contains('PRAGMA $name');

    for (final String pragma in ['synchronous', 'cache_size', 'busy_timeout', 'foreign_keys']) {
      test('a busy file at PRAGMA $pragma of the open is retried until it works', () async {
        final DynamicProvider p = items('open_$pragma');
        faults.failWhere((c) => pragmaOf(pragma, c), times: 2, kind: FaultKind.busy);
        await FluentDb.init([FluentGroup(dbKey: FluentDbKey(name('o_$pragma')), providerList: [p])]);
        expect(faults.injected, hasLength(2));
        await p.save(p.row({'t': 'x'}));
        expect(await p.count(), 1);
      });
    }

    test('the open waits between tries with the busy sleep; the default waits without a limit, so a test gives up at the test cap (no real time spent)', () async {
      final Future<void> Function(Duration) real = fluentBusySleep;
      final List<Duration> sleeps = [];
      fluentBusySleep = (Duration d) async => sleeps.add(d);
      addTearDown(() => fluentBusySleep = real);
      faults.failWhere((c) => pragmaOf('synchronous', c), kind: FaultKind.busy);
      await expectLater(
        FluentDb.init([FluentGroup(dbKey: FluentDbKey(name('o_fake')), providerList: [items('o_fake')])]),
        throwsA(isA<FluentException>()),
      );
      expect(sleeps, isNotEmpty);
      expect(sleeps.fold(Duration.zero, (Duration a, Duration b) => a + b), busyWaitCap, reason: 'bounded in tests: a lock that never goes away ends the start at the cap');
      expect(sleeps.every((d) => d > Duration.zero && d <= const Duration(milliseconds: 200)), isTrue);
    });

    for (final FaultKind kind in [FaultKind.ioError, FaultKind.full, FaultKind.readOnly]) {
      test('${kind.name} at an open PRAGMA is not retried: one try, a typed error', () async {
        faults.failWhere((c) => pragmaOf('synchronous', c), kind: kind);
        await expectLater(
          FluentDb.init([FluentGroup(dbKey: FluentDbKey(name('o_${kind.name}')), providerList: [items('o_${kind.name}')])]),
          throwsA(isA<FluentException>()),
        );
        expect(faults.injected, hasLength(1));
      });
    }

    test('a file that stays busy past busyTimeout fails the start instead of waiting forever', () async {
      final DynamicProvider p = items('jm_forever');
      faults.failWhere(setsJournal, kind: FaultKind.busy);
      await expectLater(
        FluentDb.init([FluentGroup(dbKey: FluentDbKey(name('jm3')), providerList: [p], config: const FluentDbConfig(busyTimeout: Duration(milliseconds: 100)))]),
        throwsA(isA<FluentException>()),
      );
      expect(faults.injected.length, greaterThan(1), reason: 'it was retried first');
    });

    test('read connections that cannot be opened: a warning, and reads use the main connection', () async {
      final DynamicProvider p = items('pool_fail');
      final String n = name('pool');
      // The first open is the main connection; the next ones are the read pool.
      faults.failWhere((c) => c.method == 'openDatabase' && faults.calls.where((x) => x.method == 'openDatabase').length > 1);
      await FluentDb.init([FluentGroup(dbKey: FluentDbKey(n), providerList: [p], config: const FluentDbConfig(readConnections: 2))]);
      await FluentDbInternals.readersSettled();
      await pumpEventQueue(); // the issue stream delivers behind the caller
      expect(ofKind(FluentIssueKind.readPoolFallback), hasLength(1));
      expect(FluentEngine().readConnectionCount(n), 0);
      await p.save(p.row({'t': 'x'}));
      expect(await p.count(), 1);
    });

    test('a file that is not in WAL mode gets no pool, and no warning', () async {
      final DynamicProvider p = items('pool_nowal');
      final String n = name('pool_nowal');
      await FluentDb.init([FluentGroup(dbKey: FluentDbKey(n), providerList: [p], config: const FluentDbConfig(readConnections: 2, journalMode: FluentJournalMode.delete))]);
      await FluentDbInternals.readersSettled();
      expect(FluentEngine().readConnectionCount(n), 0);
      expect(ofKind(FluentIssueKind.readPoolFallback), isEmpty);
    });
  });
}
