// Files of rows in the sync engine: state and event routes, the network rule, priorities, a stop between two files, a
// background worker, online-only tables, the counters.
@Timeout(Duration(seconds: 30))
library;

import 'dart:async';
import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' show getDatabasesPath;

import 'files_models.dart';
import 'sync_todo_models.dart';

late FileServer server;
late String workerDb;

/// The setup of a background run: its own providers, the same server.
FluentSyncSetup workerSetup() => FluentSyncSetup(
  groups: [FluentGroup(dbKey: FluentDbKey(workerDb), providerList: [Pics(), TodoProvider()])],
  stableFor: Duration.zero,
  routes: [FluentRoute.state<Pic>(onPush: server.push, onUpload: server.upload, window: FluentWindow.immediate)],
);

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late Pics pics;
  late TodoProvider todos;
  late Picked picked;
  FluentAutoSync? sync;
  bool free = true;

  setUp(() async {
    db = FluentTestDb(persistent: true);
    workerDb = db.name;
    pics = Pics();
    todos = TodoProvider();
    server = FileServer();
    picked = Picked();
    free = true;
    await db.open([pics, todos]);
  });
  tearDown(() async {
    await sync?.stop();
    sync = null;
    await db.close();
    picked.delete();
  });

  Future<FluentAutoSync> start(List<FluentRoute> routes, {void Function(FluentSyncError e)? onError}) async =>
      sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], stableFor: Duration.zero, routes: routes, unmetered: () => free, onError: onError));

  Future<String> keep(String name) => pics.keepFile(picked.file(name).path);
  Future<void> until(FutureOr<bool> Function() done) async {
    while (!await done()) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  FluentRoute mirror({bool unmeteredOnly = false, int priority = 0, FluentWindow window = hold, FluentTableMode mode = FluentTableMode.offlineFirst, bool upload = true}) =>
      FluentRoute.state<Pic>(onPush: server.push, onUpload: upload ? server.upload : null, window: window, sendUnmeteredOnly: unmeteredOnly, priority: priority, mode: mode);
  FluentRoute events(String name, {int maxAttempts = 10, int concurrency = 1, bool unmeteredOnly = false, bool upload = true, FluentSend<Pic>? send}) =>
      FluentRoute.event<Pic>(name, when: (o, n) => true, window: hold, send: send ?? server.send, onUpload: upload ? server.upload : null, maxAttempts: maxAttempts, concurrency: concurrency, sendUnmeteredOnly: unmeteredOnly);

  group('state route', () {
    test('sends by itself after the save, and counts the files', () async {
      await start([mirror(window: FluentWindow.immediate)]);
      await pics.save(Pic(id: 1, title: 'a', photo: await keep('a'), album: [await keep('b')]));
      await until(() async => await pics.pendingChanges() == 0);
      await until(() async => (await sync!.stats()).files == 2);
      expect(server.log, ['file', 'file', 'row 1']);
      expect((await sync!.stats()).routes.single.files, 2);
    });

    test('a refused file reaches onError and the counters', () async {
      final List<FluentSyncError> errors = [];
      await start([mirror()], onError: errors.add);
      await pics.save(Pic(id: 1, title: 'a', photo: await keep('a')));
      server.onFile = (_) async => throw FluentSyncException('too big', statusCode: 413);
      final FluentSyncRunReport r = await sync!.syncNow();
      expect((r.sent, r.dead, (await sync!.stats()).dead, (await sync!.stats()).files), (0, 1, 1, 0));
      expect('${errors.single.error}', contains('too big'));
    });

    test('without onUpload: the row waits, the error says it, and the engine does not spin', () async {
      final List<FluentSyncError> errors = [];
      await start([mirror(window: FluentWindow.immediate, upload: false)], onError: errors.add);
      await pics.save(Pic(id: 1, title: 'a', photo: await keep('a')));
      await until(() => errors.isNotEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(errors.length, lessThan(3));
      expect((errors.first.error as FluentException).hint, contains('onUpload'));
      expect(server.log.length, 0);
    });

    test('401 on a file pauses the route', () async {
      await start([mirror()]);
      await pics.save(Pic(id: 1, title: 'a', photo: await keep('a')));
      server.onFile = (_) async => throw FluentSyncException('who?', statusCode: 401);
      await sync!.syncNow();
      expect((await sync!.stats()).routes.single.needsAttention, isTrue);
      server.onFile = null;
      expect((await sync!.syncNow()).sent, 1);
    });

    test('Wi-Fi only: nothing goes on mobile data; Wi-Fi lost between two files keeps the rest', () async {
      await start([mirror(unmeteredOnly: true)]);
      free = false;
      await pics.save(Pic(id: 1, title: 'a', photo: await keep('a')));
      await pics.save(Pic(id: 2, title: 'b', photo: await keep('b')));
      await sync!.syncNow();
      expect((server.uploads.length, sync!.current.waitingForUnmetered), (0, 2));
      free = true;
      server.onFile = (_) async => free = false;
      await sync!.syncNow();
      expect((server.uploads.length, server.rows.length), (1, 0));
      server.onFile = null;
      free = true;
      await sync!.syncNow();
      expect((server.uploads.length, server.rows.length, server.files.length), (2, 2, 2));
    });

    test('priority: an urgent text goes before the photos', () async {
      await start([
        mirror(priority: -1),
        FluentRoute.state<Todo>(window: hold, onPush: (b) async {
          server.log.add('todo');
          return const FluentPushResult.accepted();
        }),
      ]);
      await pics.save(Pic(id: 1, title: 'a', photo: await keep('a')));
      await todos.save(Todo(id: 1, title: 't'));
      await sync!.syncNow();
      expect(server.log, ['todo', 'file', 'row 1']);
    });
  });

  group('event route', () {
    test('the file goes before its entry, the entry and the row get the URL', () async {
      await start([events('pics')]);
      await pics.save(Pic(id: 1, title: 'a', photo: await keep('a')));
      final FluentSyncRunReport r = await sync!.syncNow();
      expect((r.sent, server.log.join(' ')), (1, 'file row 1'));
      expect(server.rows[1]!.photo, startsWith('https://'));
      expect((await pics.findById(1))!.photo, server.rows[1]!.photo);
      expect((await sync!.stats()).files, 1);
      expect((await sync!.syncNow()).sent, 0, reason: 'the URL in the row is no change');
    });

    test('a photo replaced offline: both entries go in order, each with its file; the row keeps the new one', () async {
      await start([events('pics')]);
      await pics.save(Pic(id: 1, title: 'a', photo: await keep('old')));
      await pics.save(Pic(id: 1, title: 'a', photo: await keep('new')));
      await sync!.syncNow();
      expect(server.log, ['file', 'row 1', 'file', 'row 1']);
      expect((await pics.findById(1))!.photo, server.rows[1]!.photo);
      expect(server.files.values.last, 'content of new');
    });

    test('created and deleted offline: nothing goes', () async {
      await start([events('pics')]);
      final Pic p = Pic(id: 1, title: 'a', photo: await keep('a'));
      await pics.save(p);
      await pics.trash.deleteForever(p);
      await sync!.syncNow();
      expect((server.log.length, server.deleted.length), (0, 0));
    });

    test('two routes and the mirror share one upload', () async {
      await start([events('one'), events('two', concurrency: 2), mirror()]);
      await pics.save(Pic(id: 1, title: 'a', photo: await keep('a')));
      await sync!.syncNow();
      expect(server.uploads.length, 1);
      expect((await sync!.stats()).files, 1);
      expect(server.log.where((l) => l == 'row 1').length, 3);
    });

    test('a lost answer: the same key again, one file on the server', () async {
      await start([events('pics')]);
      await pics.save(Pic(id: 1, title: 'a', photo: await keep('a')));
      db.network.loseAnswers(calls: 1);
      await sync!.syncNow();
      expect(server.rows.length, 0);
      await sync!.syncNow();
      expect((server.uploads.length, server.uploads.toSet().length, server.files.length, server.rows.length), (2, 1, 1, 1));
    });

    test('a missing copy or a 4xx makes only that entry dead; others of a batch go', () async {
      final List<int> batches = [];
      await start([
        events('pics', send: FluentSend.batch(max: 10, (entries) async {
          batches.add(entries.length);
          return [for (final FluentOutboxEntry<Pic> _ in entries) const FluentSendResult.sent()];
        })),
      ]);
      final String gone = await keep('gone');
      await pics.save(Pic(id: 1, title: 'gone', photo: gone));
      await pics.save(Pic(id: 2, title: 'b'));
      await pics.save(Pic(id: 3, title: 'c'));
      (await pics.fileOf(gone))!.deleteSync();
      final FluentSyncRunReport r = await sync!.syncNow();
      expect((r.sent, r.dead, batches.join(',')), (2, 1, '2'));
      expect((await sync!.entries()).where((e) => e.status == FluentOutboxStatus.dead).single.lastError, contains('not on this device'));
    });

    test('a server that fails on a file: the entry is tried maxAttempts times, no network never counts', () async {
      await start([events('pics', maxAttempts: 2)]);
      await pics.save(Pic(id: 1, title: 'a', photo: await keep('a')));
      db.network.offline();
      for (int i = 0; i < 4; i++) {
        await sync!.syncNow();
      }
      db.network.online();
      server.onFile = (_) async => throw FluentSyncException('oops', statusCode: 500);
      await sync!.syncNow();
      expect((await sync!.stats()).dead, 0);
      await sync!.syncNow();
      expect((await sync!.stats()).dead, 1);
    });

    test('Wi-Fi lost between two files of one entry: it goes back untried', () async {
      await start([events('pics', unmeteredOnly: true)]);
      await pics.save(Pic(id: 1, title: 'a', photo: await keep('a'), album: [await keep('b')]));
      server.onFile = (_) async => free = false;
      await sync!.syncNow();
      final FluentOutboxEntry<Object?> e = (await sync!.entries()).single;
      expect((e.status, e.attempts, server.uploads.length, server.rows.length), (FluentOutboxStatus.pending, 0, 1, 0));
      server.onFile = null;
      free = true;
      expect((await sync!.syncNow()).sent, 1);
      expect((server.uploads.length, server.files.length), (2, 2));
    });

    test('without onUpload the entry goes as it is, with a warning', () async {
      await start([events('pics', upload: false)]);
      final String ref = await keep('a');
      await pics.save(Pic(id: 1, title: 'a', photo: ref));
      await sync!.syncNow();
      expect(server.rows[1]!.photo, ref);
      await db.settle();
      expect(db.issues.map((i) => i.title).join('\n'), contains('has no onUpload'));
    });
  });

  group('background worker', () {
    // A worker only runs on a file the app has started auto sync on; `hold` keeps the app from sending by itself.
    setUp(() => start([mirror()]));
    Future<void> leaveApp() async {
      await sync!.stop();
      sync = null;
      await db.close(keepFile: true);
    }

    test('sends the file and its row, deletes nothing; the app finds the URL', () async {
      final String ref = await keep('a');
      await pics.save(Pic(id: 1, title: 'a', photo: ref));
      await leaveApp();
      expect((await FluentDb.runSync(workerSetup)).sent, 1);
      expect(server.log, ['file', 'row 1']);
      await db.open([pics = Pics(), todos = TodoProvider()]);
      final String url = (await pics.findById(1))!.photo!;
      expect(url, startsWith('https://'));
      expect((await pics.fileOf(url))!.existsSync(), isTrue);
    });

    test('stopped by the system in the middle of a file: nothing is lost, the next run sends it once', () async {
      await pics.save(Pic(id: 1, title: 'a', photo: await keep('a')));
      await leaveApp();
      final FluentCancelToken stop = FluentCancelToken();
      final Completer<void> never = Completer<void>();
      server.onFile = (_) {
        stop.cancel();
        return never.future;
      };
      expect((await FluentDb.runSync(workerSetup, cancel: stop)).sent, 0);
      server.onFile = null;
      FluentDbInternals.reset(); // the process ended
      expect((await FluentDb.runSync(workerSetup)).sent, 1);
      expect((server.files.length, server.rows.length), (1, 1));
      await db.open([pics = Pics(), todos = TodoProvider()]);
      expect(await pics.pendingChanges(), 0);
    });

    test('its budget ends between two files: the rest goes with the next run, no file twice', () async {
      for (int i = 1; i <= 3; i++) {
        await pics.save(Pic(id: i, title: '$i', photo: await keep('$i')));
      }
      await leaveApp();
      server.onFile = (_) async => db.clock.advance(const Duration(seconds: 30));
      final FluentSyncRunReport r = await FluentDb.runSync(workerSetup, budget: const Duration(seconds: 20));
      expect((r.sent, server.uploads.length), (0, 1));
      server.onFile = null;
      expect((await FluentDb.runSync(workerSetup)).sent, 3);
      expect((server.uploads.length, server.files.length), (3, 3));
      await db.open([pics = Pics(), todos = TodoProvider()]);
    });
  });

  group('online-only table', () {
    test('the file goes first, then the row with the URL, then it is saved', () async {
      await start([mirror(mode: FluentTableMode.onlineOnly)]);
      await pics.save(Pic(id: 1, title: 'a', photo: await keep('a')));
      expect(server.log, ['file', 'row 1']);
      expect(server.rows[1]!.photo, startsWith('https://'));
      expect((await FluentDb.rawQuery<Pic>('SELECT photo FROM pics')).single['photo'], server.rows[1]!.photo);
      expect(await pics.pendingChanges(), 0);
    });

    test('a refused or missing file saves nothing', () async {
      await start([mirror(mode: FluentTableMode.onlineOnly)]);
      server.onFile = (_) async => throw FluentSyncException('too big', statusCode: 413);
      final String ref = await keep('a');
      await expectLater(pics.save(Pic(id: 1, title: 'a', photo: ref)), throwsA(isA<FluentException>()));
      server.onFile = null;
      (await pics.fileOf(ref))!.deleteSync();
      await expectLater(pics.save(Pic(id: 1, title: 'a', photo: ref)), throwsA(isA<FluentException>()));
      expect(server.rows.length, 0);
      expect(await FluentDb.rawQuery<Pic>('SELECT id FROM pics'), isEmpty);
    });

    test('without onUpload the write fails and says why', () async {
      await start([mirror(mode: FluentTableMode.onlineOnly, upload: false)]);
      final String ref = await keep('a');
      await expectLater(pics.save(Pic(id: 1, title: 'a', photo: ref)), throwsA(predicate((e) => '$e'.contains('onUpload'))));
      expect(server.log.length, 0);
    });
  });

  test('the folder stays next to the database file', () async {
    final File copy = (await pics.fileOf(await keep('a')))!;
    expect(copy.parent.path, '${await getDatabasesPath()}/${db.name}.db-files');
  });
}
