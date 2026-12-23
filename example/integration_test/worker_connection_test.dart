// dev.8 audit, open path on a device (probes E1, E2, E3): a background worker (`FluentDb.runSync`) in a second isolate
// of the app's process, both on the sqflite plugin. Before: the worker's open got the app's native connection
// (singleInstance) and its close at the end of the run closed it, so the app's next save failed `database_closed`; a
// worker opening while the app held a transaction rolled that transaction back (debug default of
// rollbackActiveTransactionOnOpen), so the app's COMMIT failed and its rows were lost; Android switched the WAL file to
// truncate before onConfigure when a connection opened it without androidWalEnabled. Also checks that the settings of
// the group (synchronous, foreign keys, busy timeout) still win after an androidWalEnabled open.
// Busy handling V4: a connection in a second isolate holds a write transaction for 3 s; the app's save waits for it in
// Dart (native busy_timeout 100 ms, so the holder's COMMIT is not stuck behind the app's native wait) and succeeds in
// about 3 s; with busyTimeout 1 s it fails typed (databaseBusy) after about 1 s; FluentDb.close while it waits stops
// it with FluentCancelledException.
//
// Runs only on the plugin (the subject is the plugin's shared native connection):
//   fvm flutter test integration_test/worker_connection_test.dart -d <device> --dart-define=FLUENT_TEST_PLATFORM=true
import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:fluent_sqflite/fluent_sqflite.dart';
import 'package:fluent_sqflite/sync.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart' show BackgroundIsolateBinaryMessenger, RootIsolateToken;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:sqflite/sqflite.dart';

const bool _onPlatform = bool.fromEnvironment('FLUENT_TEST_PLATFORM');

class Note extends FluentStorable {
  Note({this.id, required this.title});

  final int? id;
  final String title;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title};
}

class NoteProvider extends FluentProvider<Note> with FluentSyncable<Note> {
  @override
  String get tableName => 'notes';

  @override
  Note get modelSample => Note(title: '');

  @override
  Note fromJson(Map<String, dynamic> json) => Note(id: json['id'] as int?, title: json['title'] as String);
}

FluentGroup _group(String db) => FluentGroup(dbKey: FluentDbKey(db), providerList: [NoteProvider()]);

/// What the worker isolate needs: the plugin's channel, the app's databases path and the database name.
class _WorkerArgs {
  _WorkerArgs(this.token, this.dir, this.db, this.reply);

  final RootIsolateToken token;
  final String dir;
  final String db;
  final SendPort reply;
}

/// The sync setup of the app and of the worker: one state route that takes everything.
FluentSyncSetup _setup(FluentGroup group) => FluentSyncSetup(
  groups: [group],
  routes: [FluentRoute.state<Note>(onPush: (b) async => const FluentPushResult.accepted(), onPull: (q) async => const FluentPullResult())],
);

/// Opens [db] in the app with its sync bookkeeping (auto sync started once and stopped, as an app that syncs leaves
/// the file), so a worker finds the schema it expects and really syncs.
Future<NoteProvider> _openApp(String db, {FluentDbConfig config = const FluentDbConfig()}) async {
  final NoteProvider notes = NoteProvider();
  final FluentGroup group = FluentGroup(dbKey: FluentDbKey(db), providerList: [notes], config: config);
  await FluentDb.init([group]);
  final FluentAutoSync sync = await FluentDb.autoSync(() => _setup(group));
  await sync.stop();
  return notes;
}

Future<void> _workerMain(_WorkerArgs a) async {
  BackgroundIsolateBinaryMessenger.ensureInitialized(a.token);
  await databaseFactory.setDatabasesPath(a.dir);
  a.reply.send('started');
  final FluentSyncRunReport r = await FluentDb.runSync(() => _setup(_group(a.db)));
  a.reply.send(<Object?>[r.skipped?.name, r.sent, r.errors]);
}

/// Starts one worker (`FluentDb.runSync`) in a second isolate of this process; [started] completes when it calls
/// runSync, the returned future with its report (skipped, sent, errors).
Future<List<Object?>> _startWorker(String db, {Completer<void>? started}) async {
  final ReceivePort port = ReceivePort();
  final Completer<List<Object?>> done = Completer<List<Object?>>();
  port.listen((Object? m) {
    if (m == 'started') {
      started?.complete();
    } else if (!done.isCompleted) {
      done.complete(m! as List<Object?>);
      port.close();
    }
  });
  await Isolate.spawn(_workerMain, _WorkerArgs(RootIsolateToken.instance!, await getDatabasesPath(), db, port.sendPort));
  return done.future.timeout(const Duration(seconds: 60));
}

/// What the lock-holding isolate needs.
class _HolderArgs {
  _HolderArgs(this.token, this.path, this.hold, this.reply);

  final RootIsolateToken token;
  final String path;
  final Duration hold;
  final SendPort reply;
}

/// A connection of its own in a second isolate (like a background worker): takes the write lock (BEGIN IMMEDIATE and a
/// write), says 'held', keeps it for [_HolderArgs.hold], commits and says 'released'.
Future<void> _holderMain(_HolderArgs a) async {
  BackgroundIsolateBinaryMessenger.ensureInitialized(a.token);
  // Android opens a WAL file as one only with androidWalEnabled (a plain open would switch it to truncate).
  final DatabaseFactory f = Platform.isAndroid ? databaseFactory.withDefaultOpenOptions(const DefaultOpenDatabaseOptionsSqflitePlugin(androidWalEnabled: true)) : databaseFactory;
  final Database db = await f.openDatabase(a.path, options: OpenDatabaseOptions(singleInstance: false, rollbackActiveTransactionOnOpen: false));
  await db.execute('BEGIN IMMEDIATE');
  await db.rawInsert("INSERT INTO notes (title) VALUES ('holder')");
  a.reply.send('held');
  await Future<void>.delayed(a.hold);
  await db.execute('COMMIT');
  a.reply.send('released');
  await db.close();
}

/// Starts the holder of [path]; completes when it holds the lock, with a future of its release.
Future<({Future<void> released})> _holdLock(String path, Duration hold) async {
  final ReceivePort port = ReceivePort();
  final Completer<void> held = Completer<void>();
  final Completer<void> released = Completer<void>();
  port.listen((Object? m) {
    if (m == 'held') held.complete();
    if (m == 'released') {
      released.complete();
      port.close();
    }
  });
  await Isolate.spawn(_holderMain, _HolderArgs(RootIsolateToken.instance!, path, hold, port.sendPort));
  await held.future.timeout(const Duration(seconds: 20));
  return (released: released.future.timeout(const Duration(seconds: 60)));
}

/// Runs one worker to its end and returns its report.
Future<List<Object?>> _runWorker(String db) => _startWorker(db);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpFluentTests();

  int counter = 0;
  String name(String base) => 'wc_${base}_${counter++}_${DateTime.now().millisecondsSinceEpoch}';

  tearDown(() async {
    await FluentDb.close();
  });

  Future<Object?> pragma(NoteProvider p, String name) async => (await p.rawQuery('PRAGMA $name')).first.values.first;

  test('the app saves and runs a transaction after a worker in another isolate synced and closed', () async {
    final String db = name('after');
    final NoteProvider notes = await _openApp(db);
    await notes.save(Note(title: 'before'));

    final List<Object?> report = await _runWorker(db);
    debugPrintReport('after', report);
    expect(report[2], isEmpty, reason: 'the worker ran without errors: $report');
    expect(report[1], 1, reason: 'the worker really opened the file and sent the row: $report');

    // Before: database_closed here (the worker's close closed the shared native connection).
    await notes.save(Note(title: 'after'));
    await FluentDb.transaction(() async {
      await notes.save(Note(title: 'in transaction'));
    });
    expect((await notes.findAll()).map((n) => n.title), unorderedEquals(['before', 'after', 'in transaction']));
    expect('${await pragma(notes, 'journal_mode')}'.toLowerCase(), 'wal');
  }, skip: !_onPlatform, timeout: const Timeout(Duration(seconds: 90)));

  test('a worker that opens while the app holds a transaction: the app\'s commit keeps its rows', () async {
    final String db = name('during');
    final NoteProvider notes = await _openApp(db);
    await notes.save(Note(title: 'before'));

    late Future<List<Object?>> report;
    final Stopwatch held = Stopwatch();
    await FluentDb.transaction(() async {
      await notes.save(Note(title: 'held'));
      // The worker opens while this transaction is open (and then waits for the write lock); before, its open rolled
      // the transaction back. Its open takes milliseconds: 2 s after it called runSync it is open.
      final Completer<void> started = Completer<void>();
      report = _startWorker(db, started: started);
      await started.future.timeout(const Duration(seconds: 20));
      await Future<void>.delayed(const Duration(seconds: 2));
      await notes.save(Note(title: 'after worker'));
      held.start();
    });
    final List<Object?> r = await report;
    debugPrint('worker_connection: during, the worker ended ${held.elapsedMilliseconds} ms after the app committed');
    debugPrintReport('during', r);

    expect((await notes.findAll()).map((n) => n.title), unorderedEquals(['before', 'held', 'after worker']));
    await notes.save(Note(title: 'later'));
    expect((await notes.findAll()).length, 4);
  }, skip: !_onPlatform, timeout: const Timeout(Duration(seconds: 90)));

  test('after an androidWalEnabled open the group\'s pragmas win and the file stays in WAL while a worker opens it', () async {
    final String db = name('pragmas');
    final NoteProvider notes = await _openApp(db, config: const FluentDbConfig(synchronous: FluentSynchronous.full, busyTimeout: Duration(milliseconds: 4321)));
    await notes.save(Note(title: 'a'));
    final String path = '${await getDatabasesPath()}/$db.db';

    Future<Map<String, Object?>> read() async => {
      for (final String p in ['synchronous', 'foreign_keys', 'busy_timeout', 'journal_mode']) p: await pragma(notes, p),
    };
    // Outside a transaction a read may run on a read-pool connection (no foreign_keys there: it never writes); inside
    // one it runs on the main connection, the one that writes.
    final Map<String, Object?> outside = await read();
    final Map<String, Object?> inside = await FluentDb.transaction(read);
    debugPrint('worker_connection: platform=${Platform.operatingSystem} outside=$outside inside=$inside');
    for (final Map<String, Object?> m in [outside, inside]) {
      expect(m['synchronous'], 2, reason: 'FULL of the group, not the NORMAL Android sets for WAL: $m');
      expect(m['busy_timeout'], 100, reason: 'native wait stays short (FluentBusyWait.nativeTimeout); 4321 ms is the total wait in Dart');
      expect('${m['journal_mode']}'.toLowerCase(), 'wal');
    }
    expect(inside['foreign_keys'], 1);

    final List<Object?> report = await _runWorker(db);
    debugPrintReport('pragmas', report);
    // Before (Android): the worker's plain open switched the file to truncate and deleted the -wal file.
    expect('${await pragma(notes, 'journal_mode')}'.toLowerCase(), 'wal');
    expect(File('$path-wal').existsSync(), isTrue);
    await notes.save(Note(title: 'b'));
    expect((await notes.findAll()).length, 2);
  }, skip: !_onPlatform, timeout: const Timeout(Duration(seconds: 90)));

  group('a write lock held by another isolate (busy handling V4)', () {
    test('the app\'s save waits for it and succeeds when it is released (about 3 s, not 5 or 20 s)', () async {
      final String db = name('busy_wait');
      final NoteProvider notes = await _openApp(db);
      await notes.save(Note(title: 'before'));
      final Future<void> released = (await _holdLock('${await getDatabasesPath()}/$db.db', const Duration(seconds: 3))).released;
      final Stopwatch waited = Stopwatch()..start();
      await notes.save(Note(title: 'waited'));
      waited.stop();
      await released;
      debugPrint('worker_connection: busy_wait platform=${Platform.operatingSystem} save waited ${waited.elapsedMilliseconds} ms');
      expect(waited.elapsedMilliseconds, inInclusiveRange(2000, 4500), reason: 'released after 3 s: the save goes on right after it');
      expect((await notes.findAll()).map((n) => n.title), unorderedEquals(['before', 'holder', 'waited']));
    }, skip: !_onPlatform, timeout: const Timeout(Duration(seconds: 60)));

    test('with busyTimeout 1 s the save fails typed (databaseBusy) after about 1 s; nothing written', () async {
      final String db = name('busy_limit');
      final NoteProvider notes = await _openApp(db, config: const FluentDbConfig(busyTimeout: Duration(seconds: 1)));
      final Future<void> released = (await _holdLock('${await getDatabasesPath()}/$db.db', const Duration(seconds: 4))).released;
      final Stopwatch waited = Stopwatch()..start();
      Object? error;
      try {
        await notes.save(Note(title: 'refused'));
      } catch (e) {
        error = e;
      }
      waited.stop();
      debugPrint('worker_connection: busy_limit platform=${Platform.operatingSystem} failed after ${waited.elapsedMilliseconds} ms: $error');
      expect(error, isA<FluentException>().having((e) => e.code, 'code', FluentErrorCode.databaseBusy));
      expect(waited.elapsedMilliseconds, inInclusiveRange(800, 2500));
      await released;
      expect((await notes.findAll()).map((n) => n.title), ['holder']);
    }, skip: !_onPlatform, timeout: const Timeout(Duration(seconds: 60)));

    test('FluentDb.close while the save waits stops it with FluentCancelledException', () async {
      final String db = name('busy_close');
      final NoteProvider notes = await _openApp(db);
      final Future<void> released = (await _holdLock('${await getDatabasesPath()}/$db.db', const Duration(seconds: 5))).released;
      final Future<Object?> save = notes.save(Note(title: 'cancelled')).then<Object?>((_) => null, onError: (Object e) => e);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      final Stopwatch closing = Stopwatch()..start();
      await FluentDb.close();
      closing.stop();
      final Object? error = await save.timeout(const Duration(seconds: 5));
      debugPrint('worker_connection: busy_close platform=${Platform.operatingSystem} close took ${closing.elapsedMilliseconds} ms: $error');
      expect(error, isA<FluentCancelledException>());
      expect(closing.elapsedMilliseconds, lessThan(3000), reason: 'the close does not wait for the holder (5 s)');
      await released;
    }, skip: !_onPlatform, timeout: const Timeout(Duration(seconds: 60)));
  });
}

void debugPrintReport(String test, List<Object?> report) => debugPrint('worker_connection: $test worker report skipped=${report[0]} sent=${report[1]} errors=${report[2]}');
