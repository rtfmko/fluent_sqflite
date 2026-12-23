// dev.8 audit, how the library opens its connections (device probes E1, E2, E3, E10): every open passes
// `rollbackActiveTransactionOnOpen: false` (sqflite's debug default rolled back another isolate's transaction), except
// the app's own single-instance main connection outside a worker, which keeps sqflite's default (it recovers a hot
// restart in the middle of a transaction); a
// background worker opens its own connection (`singleInstance: false`), so its close never closes the app's; Android
// opens WAL groups with `androidWalEnabled` (no switch to truncate before onConfigure); the file's version is stamped
// only when it is 0; planMigrations waits for a busy file like the other connections; a worker that cannot open the
// file at all (iOS before the first unlock) asks to be tried again.
// ignore_for_file: implementation_imports, depend_on_referenced_packages
@Timeout(Duration(seconds: 30))
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' show join;
import 'package:sqflite_common/src/database.dart' show SqfliteDatabase, SqfliteDatabaseOpenHelper;
import 'package:sqflite_common/src/exception.dart' show SqfliteDatabaseException;
import 'package:sqflite_common/src/factory.dart' show SqfliteDatabaseFactory;
import 'package:sqflite_common/src/open_options.dart' show SqfliteOpenDatabaseOptions;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../helpers/faults.dart';
import '../helpers/schema_models.dart';
import '_helpers.dart';

/// One open the library made: the path and the options sqflite got.
typedef _Open = ({String path, SqfliteOpenDatabaseOptions options});

/// A global factory that records every open and passes everything to the factory it wraps (a sqflite factory itself,
/// which the global setter requires).
class _RecordingFactory implements SqfliteDatabaseFactory {
  _RecordingFactory(DatabaseFactory inner) : inner = inner as SqfliteDatabaseFactory;

  final SqfliteDatabaseFactory inner;
  final List<_Open> opens = [];

  /// The opens of the file named [file] (`<name>.db`).
  List<_Open> of(String file) => [for (final _Open o in opens) if (o.path.endsWith('${Platform.pathSeparator}$file') || o.path == file) o];

  @override
  Future<Database> openDatabase(String path, {OpenDatabaseOptions? options}) {
    opens.add((path: path, options: options! as SqfliteOpenDatabaseOptions));
    return inner.openDatabase(path, options: options);
  }

  @override
  Future<String> getDatabasesPath() => inner.getDatabasesPath();

  @override
  Future<void> setDatabasesPath(String path) => inner.setDatabasesPath(path);

  @override
  Future<void> deleteDatabase(String path) => inner.deleteDatabase(path);

  @override
  Future<bool> databaseExists(String path) => inner.databaseExists(path);

  @override
  Future<Uint8List> readDatabaseBytes(String path) => inner.readDatabaseBytes(path);

  @override
  Future<void> writeDatabaseBytes(String path, Uint8List bytes) => inner.writeDatabaseBytes(path, bytes);

  @override
  Future<T> wrapDatabaseException<T>(Future<T> Function() action) => inner.wrapDatabaseException(action);

  @override
  SqfliteDatabase newDatabase(SqfliteDatabaseOpenHelper openHelper, String path) => inner.newDatabase(openHelper, path);

  @override
  void removeDatabaseOpenHelper(String path) => inner.removeDatabaseOpenHelper(path);

  @override
  Future<void> closeDatabase(SqfliteDatabase database) => inner.closeDatabase(database);

  @override
  Future<T> invokeMethod<T>(String method, [Object? arguments]) => inner.invokeMethod<T>(method, arguments);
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

void main() {
  setUpFluentTests();

  int counter = 0;
  String name(String base) => 'op_${base}_${counter++}';
  late DatabaseFactory previous;
  late _RecordingFactory rec;
  final List<FluentIssue> issues = [];
  StreamSubscription<FluentIssue>? listening;

  setUp(() async {
    previous = databaseFactory;
    rec = _RecordingFactory(previous);
    databaseFactoryOrNull = rec;
    issues.clear();
    listening = FluentDb.onIssue().listen(issues.add);
  });

  tearDown(() async {
    await listening?.cancel();
    FluentLifecycleHooks.workerMode = false;
    FluentLifecycleHooks.androidWalOption = null;
    debugDefaultTargetPlatformOverride = null;
    await FluentDb.close();
    await FluentAccountRegistry.instance.closeFile();
    FluentDbInternals.reset();
    databaseFactoryOrNull = previous;
  });

  Future<String> pathOf(String db) async => join(await getDatabasesPath(), '$db.db');

  /// A raw connection of the test (not through the library), on the factory the test started with.
  Future<Database> raw(String path, {bool singleInstance = false}) => previous.openDatabase(path, options: OpenDatabaseOptions(singleInstance: singleInstance));

  Future<int> userVersion(String path) async {
    final Database db = await raw(path);
    try {
      return (await db.rawQuery('PRAGMA user_version')).first.values.first! as int;
    } finally {
      await db.close();
    }
  }

  FluentGroup grp(String db, {FluentDbConfig config = const FluentDbConfig(), bool readOnly = false, bool inMemory = false, GadgetProvider? provider}) =>
      FluentGroup(dbKey: FluentDbKey(db), providerList: [provider ?? GadgetProvider()], config: config, readOnly: readOnly, inMemory: inMemory);

  group('rollbackActiveTransactionOnOpen and singleInstance per open', () {
    test('the app: main connection single instance with sqflite\'s default rollback (hot restart), the read pool own connections without it', () async {
      final String db = name('app');
      await FluentDb.init([grp(db, config: const FluentDbConfig(readConnections: 2))]);
      final List<_Open> opens = rec.of('$db.db');
      expect(opens, hasLength(3), reason: 'main + 2 readers');
      expect(opens.first.options.rollbackActiveTransactionOnOpen, isTrue, reason: 'sqflite\'s default in debug builds (tests): recovers a hot restart mid-transaction');
      expect(opens.skip(1).map((o) => o.options.rollbackActiveTransactionOnOpen), everyElement(isFalse), reason: 'before: the debug default (true) on every open');
      expect(opens.first.options.singleInstance, isTrue);
      expect(opens.first.options.readOnly, isFalse);
      expect(opens.skip(1).map((o) => (o.options.singleInstance, o.options.readOnly)), everyElement((false, true)));
    });

    test('a background worker opens its own main connection (singleInstance: false)', () async {
      final String db = name('worker');
      await FluentDb.init([grp(db)]);
      await FluentDb.close();
      rec.opens.clear();
      FluentLifecycleHooks.workerMode = true;
      await FluentDb.init([grp(db)]);
      final _Open main = rec.of('$db.db').single;
      expect(main.options.singleInstance, isFalse, reason: 'before: true, so the plugin handed the worker the app\'s native connection');
      expect(main.options.rollbackActiveTransactionOnOpen, isFalse);
    });

    test('a worker closing its databases leaves a single-instance connection of the same file open', () async {
      final String db = name('foreign');
      final GadgetProvider first = GadgetProvider();
      await FluentDb.init([grp(db, provider: first)]);
      await first.save(Gadget(name: 'a'));
      await FluentDb.close();
      FluentDbInternals.reset();
      // The app's connection: the one sqflite hands out for the path (single instance), like the plugin does across
      // the isolates of one process.
      final Database app = await raw(await pathOf(db), singleInstance: true);
      try {
        FluentLifecycleHooks.workerMode = true;
        final GadgetProvider worker = GadgetProvider();
        await FluentDb.init([grp(db, provider: worker)]);
        expect((await worker.findAll()).single.name, 'a');
        await FluentDb.close();
        FluentLifecycleHooks.workerMode = false;
        expect(app.isOpen, isTrue, reason: 'before: the worker got the same instance and its close closed the app\'s connection');
        await app.insert('gadgets', {'name': 'b', 'qty': 0});
        await app.transaction((txn) => txn.insert('gadgets', {'name': 'c', 'qty': 0}));
        expect((await app.rawQuery('SELECT COUNT(*) AS n FROM gadgets')).first['n'], 3);
      } finally {
        await app.close();
      }
    });

    test('an in-memory group gets its own database; a read-only group keeps one instance', () async {
      final String mem = name('mem');
      final String ro = name('ro');
      await FluentDb.init([grp(ro)]);
      await FluentDb.close();
      rec.opens.clear();
      await FluentDb.init([grp(mem, inMemory: true), grp(ro, readOnly: true)]);
      final _Open memOpen = rec.opens.firstWhere((o) => o.path == inMemoryDatabasePath);
      expect(memOpen.options.singleInstance, isFalse);
      expect(memOpen.options.rollbackActiveTransactionOnOpen, isFalse);
      final _Open roOpen = rec.of('$ro.db').first;
      expect((roOpen.options.readOnly, roOpen.options.singleInstance), (true, true));
      expect(roOpen.options.rollbackActiveTransactionOnOpen, isTrue, reason: 'single instance of the app: sqflite\'s default (it skips the rollback for read-only files itself)');
    });

    test('the account registry: own connections, no rollback on open (read-write and the read-only legacy check)', () async {
      await FluentAccountRegistry.instance.list();
      await FluentAccountRegistry.instance.closeFile();
      final List<_Open> opens = rec.of('fluent_system.db');
      expect(opens, isNotEmpty);
      expect(opens.map((o) => (o.options.singleInstance, o.options.rollbackActiveTransactionOnOpen)), everyElement((false, false)));
    });

    test('planMigrations: an own connection without rollback on open, for a file and for a new (in-memory) plan', () async {
      final String db = name('plan');
      final String fresh = name('plan_new');
      await FluentDb.init([grp(db)]);
      await FluentDb.close();
      FluentDbInternals.reset();
      rec.opens.clear();
      await FluentDb.planMigrations([grp(db), grp(fresh)]);
      final _Open file = rec.of('$db.db').single;
      expect((file.options.singleInstance, file.options.rollbackActiveTransactionOnOpen), (false, false));
      final _Open mem = rec.opens.firstWhere((o) => o.path == inMemoryDatabasePath);
      expect((mem.options.singleInstance, mem.options.rollbackActiveTransactionOnOpen), (false, false));
      expect(File(await pathOf(fresh)).existsSync(), isFalse, reason: 'planning never creates a file');
    });
  });

  group('Android: androidWalEnabled', () {
    Map<String, Object?>? extra(_Open o) => o.options.extraOpenArguments;

    test('a WAL group opens with androidWalEnabled: true, a non-WAL one with false, read connections without it', () async {
      FluentLifecycleHooks.androidWalOption = true;
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final String wal = name('wal');
      final String del = name('delete');
      final GadgetProvider walGadgets = GadgetProvider();
      await FluentDb.init([
        grp(wal, config: const FluentDbConfig(readConnections: 1), provider: walGadgets),
        grp(del, config: const FluentDbConfig(journalMode: FluentJournalMode.delete)),
      ]);
      final List<_Open> walOpens = rec.of('$wal.db');
      expect(extra(walOpens.first), {'androidWalEnabled': true}, reason: 'before: a plain open, which Android switches to truncate');
      expect(walOpens.first.options.rollbackActiveTransactionOnOpen, isTrue, reason: 'the plugin options keep every option of the open (the app\'s main connection: sqflite\'s default)');
      expect(walOpens.first.options.singleInstance, isTrue);
      expect(walOpens.skip(1).map(extra), everyElement(isNull), reason: 'read-only connections: Android ignores it');
      expect(extra(rec.of('$del.db').single), {'androidWalEnabled': false});
      // The settings of the group still win: onConfigure ran after the open.
      final Map<String, Object?> pragmas = (await walGadgets.rawQuery('PRAGMA journal_mode')).first;
      expect('${pragmas.values.first}'.toLowerCase(), 'wal');
    });

    test('off the plugin (FFI, desktop) and on iOS nothing is added', () async {
      final String db = name('desktop');
      await FluentDb.init([grp(db)]);
      expect(extra(rec.of('$db.db').first), isNull);
      await FluentDb.close();
      FluentDbInternals.reset();
      rec.opens.clear();
      // The option asked for, but the platform is iOS: sqflite sends nothing there.
      FluentLifecycleHooks.androidWalOption = true;
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      await FluentDb.init([grp(db)]);
      expect(extra(rec.of('$db.db').first), isNull);
    });

    test('own connections and planMigrations follow the journal mode of the file itself', () async {
      final String wal = name('own_wal');
      final String del = name('own_delete');
      await FluentDb.init([grp(wal), grp(del, config: const FluentDbConfig(journalMode: FluentJournalMode.delete))]);
      await FluentDb.close();
      FluentDbInternals.reset();
      expect(await FluentLifecycleHooks.isWalFile(await pathOf(wal)), isTrue);
      expect(await FluentLifecycleHooks.isWalFile(await pathOf(del)), isFalse);
      FluentLifecycleHooks.androidWalOption = true;
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      rec.opens.clear();
      await FluentDb.planMigrations([grp(wal), grp(del, config: const FluentDbConfig(journalMode: FluentJournalMode.delete))]);
      expect(extra(rec.of('$wal.db').single), {'androidWalEnabled': true}, reason: 'a plan keeps a WAL file in WAL');
      expect(extra(rec.of('$del.db').single), isNull, reason: 'a non-WAL file is left to the platform, as before');
    });

    test('isWalFile: missing, empty, short and non-database files are not WAL', () async {
      final String dir = await getDatabasesPath();
      expect(await FluentLifecycleHooks.isWalFile(join(dir, 'nope_${counter++}.db')), isFalse);
      final File empty = File(join(dir, 'empty_${counter++}.db'))..writeAsBytesSync(const []);
      final File short = File(join(dir, 'short_${counter++}.db'))..writeAsBytesSync(List<int>.filled(19, 2));
      final File text = File(join(dir, 'text_${counter++}.db'))..writeAsStringSync('not a database at all, long enough');
      for (final File f in [empty, short, text]) {
        expect(await FluentLifecycleHooks.isWalFile(f.path), isFalse, reason: f.path);
        f.deleteSync();
      }
    });
  });

  group('user_version is stamped only when it is 0', () {
    Future<String> fileWithVersion(String db, int version) async {
      final String path = await pathOf(db);
      final Database d = await raw(path);
      await d.execute('PRAGMA user_version = $version');
      await d.close();
      return path;
    }

    test('a new file and a file at 0 get 1', () async {
      final String fresh = name('v_new');
      final String zero = name('v_zero');
      final String zeroPath = await fileWithVersion(zero, 0);
      await FluentDb.init([grp(fresh), grp(zero)]);
      await FluentDb.close();
      expect(await userVersion(await pathOf(fresh)), 1);
      expect(await userVersion(zeroPath), 1);
    });

    test('1 stays 1; another value of the app (5) stays as it is and the database works', () async {
      final String one = name('v_one');
      final String five = name('v_five');
      final String onePath = await fileWithVersion(one, 1);
      final String fivePath = await fileWithVersion(five, 5);
      final GadgetProvider fives = GadgetProvider('five_gadgets');
      await FluentDb.init([grp(one), grp(five, provider: fives)]);
      await fives.save(Gadget(name: 'x'));
      await FluentDb.close();
      FluentDbInternals.reset();
      expect(await userVersion(onePath), 1);
      expect(await userVersion(fivePath), 5, reason: 'before: turned into 1');
      // A second start leaves it too, and finds the rows.
      final GadgetProvider again = GadgetProvider('five_gadgets');
      await FluentDb.init([grp(five, provider: again)]);
      expect((await again.findAll()).single.name, 'x');
      await FluentDb.close();
      expect(await userVersion(fivePath), 5);
    });

    test('a read-only group never writes the version (0 stays 0)', () async {
      final String db = name('v_ro');
      await FluentDb.init([grp(db)]);
      await FluentDb.close();
      FluentDbInternals.reset();
      final String path = await fileWithVersion(db, 0);
      await FluentDb.init([grp(db, readOnly: true)]);
      await FluentDb.close();
      expect(await userVersion(path), 0);
    });
  });

  test('planMigrations waits for a file another connection writes to (busy_timeout), like the other connections', () async {
    final String db = name('plan_busy');
    await FluentDb.init([grp(db)]);
    await FluentDb.close();
    FluentDbInternals.reset();
    // The holder runs in this isolate (the library's connections share the FFI isolate, where a busy wait blocks
    // every other call of it): its COMMIT can come while the plan waits.
    final Database holder = await databaseFactoryFfiNoIsolate.openDatabase(await pathOf(db), options: OpenDatabaseOptions(singleInstance: false));
    await holder.execute('BEGIN IMMEDIATE');
    await holder.insert('gadgets', {'name': 'held', 'qty': 0});
    // The lock goes away after a moment: the plan waits for it instead of failing at once.
    final Future<void> release = Future<void>.delayed(const Duration(milliseconds: 300), () => holder.execute('COMMIT'));
    final DynamicProvider changed = DynamicProvider('gadgets', () => [FluentDbColumn.primary(), FluentDbColumn.text('name'), FluentDbColumn.integer('qty'), FluentDbColumn.text('note')]);
    try {
      final List<FluentMigrationPlan> plans = await FluentDb.planMigrations([FluentGroup(dbKey: FluentDbKey(db), providerList: [changed])]).timeout(const Duration(seconds: 10));
      expect(plans.single.failure, isNull, reason: 'before: "database is locked" at once (no busy_timeout on the plan\'s connection)');
      expect(plans.single.changes, isNotEmpty);
    } finally {
      await release;
      await holder.close();
    }
    final _Open open = rec.of('$db.db').last;
    expect(open.options.rollbackActiveTransactionOnOpen, isFalse);
  });

  group('runWorker: a file the platform does not open (open_failed)', () {
    FluentSyncSetup setup(String db) => FluentSyncSetup(
      groups: [FluentGroup(dbKey: FluentDbKey(db), providerList: [TodoProvider()])],
      routes: [FluentRoute.state<Todo>(onPush: (b) async => const FluentPushResult.accepted(), onPull: (q) async => const FluentPullResult())],
    );

    test('is tried again later with a hint, no initFailed warning, nothing reported as an error', () async {
      final FaultyDatabaseFactory faults = await FaultyDatabaseFactory.install();
      final List<FluentLogRecord> errors = [];
      FluentDb.setupLogging(enabled: true, level: FluentLogLevel.debug, onRecord: (r) {
        if (r.level == FluentLogLevel.error) errors.add(r);
      });
      try {
        final String db = name('open_failed');
        // What iOS answers for a protected file before the first unlock.
        faults.failWhere((c) => c.method == 'openDatabase' && (c.sql == null), message: 'open_failed /private/var/mobile/$db.db');
        final FluentSyncRunReport r = await FluentDb.runSync(() => setup(db)).timeout(const Duration(seconds: 10));
        expect(r.retryLater, isTrue);
        expect(r.skipped, isNull);
        expect(r.errors.single, contains(FluentSyncEngine.openFailedHint));
        expect(issues.where((i) => i.kind == FluentIssueKind.initFailed), isEmpty, reason: 'before: an initFailed warning on every such run');
        expect(errors, isEmpty, reason: 'before: FluentLog.report (error level)');
        expect(FluentDb.isOpen(), isFalse);
        expect(FluentLifecycleHooks.workerMode, isFalse);
      } finally {
        FluentDb.setupLogging(enabled: false);
        faults.uninstall();
      }
    });

    test('isOpenFailed: open_failed alone, as such or as the cause; not busy, corrupt or other errors', () {
      final SqfliteDatabaseException open = SqfliteDatabaseException('open_failed /data/x.db', null);
      expect(FluentSyncEngine.isOpenFailed(open), isTrue);
      expect(FluentSyncEngine.isOpenFailed(FluentConfigException('could not be opened', cause: open)), isTrue);
      expect(FluentSyncEngine.isOpenFailed(SqfliteDatabaseException('database is locked', null, resultCode: 5)), isFalse);
      expect(FluentSyncEngine.isOpenFailed(SqfliteDatabaseException('open_failed file is not a database', null, resultCode: 26)), isFalse);
      expect(FluentSyncEngine.isOpenFailed(FluentConfigException('other')), isFalse);
      expect(FluentSyncEngine.isOpenFailed(StateError('open_failed')), isFalse);
    });

    test('a busy open still ends as appActive (unchanged)', () async {
      final FaultyDatabaseFactory faults = await FaultyDatabaseFactory.install();
      try {
        final String db = name('busy_open');
        faults.failWhere((c) => c.method == 'openDatabase', kind: FaultKind.busy);
        final FluentSyncRunReport r = await FluentDb.runSync(() => setup(db)).timeout(const Duration(seconds: 10));
        expect(r.skipped, FluentSyncSkip.appActive);
      } finally {
        faults.uninstall();
      }
    });
  });
}
