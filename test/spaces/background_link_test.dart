// What the core gives the shared background run: the signal to the open app, the look at closed files, the hook before
// the first unsent commit, a database held open for a function, a space opened before its own object exists, and the
// watch of one worker sync.
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import 'space_models.dart';

FluentGroup notes({bool account = false}) => account
    ? FluentGroup.account(name: 'box', providers: [PackNoteProvider.new])
    : FluentGroup(dbKey: mainKey, providerList: [PackNoteProvider()]);

bool down = false;
final List<String> sent = [];

FluentRoute created() => FluentRoute.event<PackNote>(
  'created',
  when: (old, now) => old == null && now != null,
  send: FluentSend.one((e) async {
    if (down) return const FluentSendResult.retryLater(after: Duration(seconds: 7));
    sent.add(e.model!.text);
    return const FluentSendResult.sent();
  }),
  window: const FluentWindow(quiet: Duration(milliseconds: 20)),
);

FluentSyncSetup setup() => FluentSyncSetup(groups: [notes()], routes: [created()]);

void main() {
  setUpFluentTests();

  setUp(() async {
    await resetSpaces();
    down = false;
    sent.clear();
  });
  tearDown(() async {
    FluentLifecycleHooks.beforeUnsent = null;
    FluentBackgroundLink.onRunEnds = null;
    FluentBackgroundLink.stopListening();
    await resetSpaces();
    expect(FluentLifecycleHooks.workerMode, isFalse);
  });

  Future<void> until(bool Function() done) async {
    while (!done()) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  /// A commit of another connection, as a background isolate makes it.
  Future<void> foreignInsert(String text) async {
    final db = await FluentLifecycleHooks.openConnection(await FluentLifecycleHooks.databasePath(null, 'main'));
    await db.rawInsert('INSERT INTO "notes" ("text") VALUES (?)', [text]);
    await db.close();
  }

  group('the signal to the open app', () {
    test('only watches of the named tables read again', () async {
      await FluentDb.init([
        FluentGroup(dbKey: mainKey, providerList: [PackNoteProvider(), DocProvider()]),
      ]);
      final List<int> seen = [];
      int docReads = 0;
      final a = FluentDb.watch<PackNote>().listen((List<PackNote> l) => seen.add(l.length));
      final b = FluentDb.watch<Doc>().listen((_) => docReads++);
      await until(() => seen.isNotEmpty && docReads > 0);
      await foreignInsert('from a worker');
      IsolateNameServer.lookupPortByName(FluentBackgroundLink.portName)!.send({
        'main': ['notes'],
      });
      await until(() => seen.last == 1);
      expect(docReads, 1);
      await a.cancel();
      await b.cancel();
    });

    test('an unknown database, a table that is not there and a broken message change nothing', () async {
      await FluentDb.init([notes()]);
      final SendPort port = IsolateNameServer.lookupPortByName(FluentBackgroundLink.portName)!;
      final List<FluentChangeEvent<PackNote>> events = [];
      final sub = FluentDb.onEvent<PackNote>().listen(events.add);
      port
        ..send({'other': ['notes']})
        ..send({'main': ['nothing']})
        ..send(5)
        ..send({1: 2});
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(events, isEmpty);
      await sub.cancel();
    });

    test('what a background function wrote is sent by the running auto sync', () async {
      final FluentAutoSync auto = await FluentDb.autoSync(setup);
      final db = await FluentLifecycleHooks.openConnection(await FluentLifecycleHooks.databasePath(null, 'main'));
      // The started auto sync may write now. A busy_timeout would not help: the desktop runs every connection in one
      // isolate, so the wait would hold up the very write it waits for.
      Future<void> write(String sql, List<Object?> args) async {
        for (int i = 0; ; i++) {
          try {
            return await db.rawInsert(sql, args).then((_) {});
          } on Object catch (e) {
            if (i == 200 || !'$e'.contains('locked')) rethrow;
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
        }
      }

      await write('INSERT INTO "notes" ("text") VALUES (?)', ['bg']);
      await write(
        "INSERT INTO __fluent_outbox (tbl, kind, row_key, route, status, attempts, created_at, entry_key, payload, op) VALUES ('notes', 'event', '1', 'created', 'pending', 0, ?, 'k', '{\"id\":1,\"text\":\"bg\"}', 'insert')",
        [FluentClock.millis],
      );
      await db.close();
      await FluentBackgroundLink.tablesChanged('main', ['notes']);
      await until(() => sent.isNotEmpty);
      expect(sent, ['bg']);
      await auto.stop();
    });

    test('another isolate reaches the app; the end of the run too', () async {
      int ends = 0;
      FluentBackgroundLink.onRunEnds = () => ends++;
      await FluentDb.init([notes()]);
      final Completer<void> read = Completer<void>();
      final sub = FluentDb.onEvent<PackNote>().listen((_) => read.complete());
      await Isolate.run(() {
        IsolateNameServer.lookupPortByName('fluent_sqflite.app')!
          ..send({
            'main': ['notes'],
          })
          ..send(null);
      });
      await read.future;
      await until(() => ends == 1);
      await sub.cancel();
    });

    /// Fills the names of the open apps from [from] on; the ports answer like an app does when [alive].
    List<RawReceivePort> others(int from, int to, {required bool alive, List<Object?>? heard}) => [
      for (int i = from; i < to; i++)
        () {
          final RawReceivePort port = RawReceivePort((Object? m) {
            if (m is List && alive) return (m[0] as SendPort).send(m[1]);
            if (m is! List) heard?.add(m);
          });
          expect(IsolateNameServer.registerPortWithName(port.sendPort, FluentBackgroundLink.nameOf(i)), isTrue);
          addTearDown(() {
            IsolateNameServer.removePortNameMapping(FluentBackgroundLink.nameOf(i));
            port.close();
          });
          return port;
        }(),
    ];

    test('a second engine that listens takes nothing away: every open one hears a run', () async {
      int ends = 0;
      FluentBackgroundLink.onRunEnds = () => ends++;
      final List<Object?> first = [], third = [];
      others(0, 1, alive: true, heard: first); // the app
      await FluentDb.init([notes()]); // this isolate: a second engine, started later
      others(2, 3, alive: true, heard: third);
      final List<int> seen = [];
      final sub = FluentDb.watch<PackNote>().listen((List<PackNote> l) => seen.add(l.length));
      await until(() => seen.isNotEmpty);
      await foreignInsert('from a worker');
      // A run in another isolate.
      await Isolate.run(() async {
        FluentBackgroundLink.debugSend({
          'main': ['notes'],
        });
        FluentBackgroundLink.debugSend(null);
      });
      await until(() => seen.last == 1 && ends == 1 && first.length == 2 && third.length == 2);
      expect(first, [
        {
          'main': ['notes'],
        },
        null,
      ]);
      expect(third, first);
      await sub.cancel();
    });

    test('init, close and init again keep one name; stopping gives back only its own', () async {
      others(0, 1, alive: true);
      int taken() => [for (int i = 0; i < FluentBackgroundLink.maxApps; i++) if (IsolateNameServer.lookupPortByName(FluentBackgroundLink.nameOf(i)) != null) i].length;
      await FluentDb.init([notes()]);
      expect(taken(), 2);
      await FluentDb.close();
      await FluentDb.init([notes()]);
      expect(taken(), 2);
      FluentBackgroundLink.stopListening();
      expect(taken(), 1);
      expect(IsolateNameServer.lookupPortByName(FluentBackgroundLink.portName), isNotNull);
    });

    test('one name left is taken at once; with none left those of ended engines are given up, the open ones stay', () async {
      FluentBackgroundLink.answerWithin = const Duration(milliseconds: 200);
      addTearDown(() => FluentBackgroundLink.answerWithin = const Duration(seconds: 5));
      const int last = FluentBackgroundLink.maxApps - 1;
      final List<RawReceivePort> open = others(0, 1, alive: true);
      others(1, last, alive: false);
      SendPort? at(int i) => IsolateNameServer.lookupPortByName(FluentBackgroundLink.nameOf(i));
      await FluentDb.init([notes()]);
      expect(at(last), isNotNull);
      FluentBackgroundLink.stopListening();
      others(last, last + 1, alive: false);
      FluentBackgroundLink.listen();
      await until(() => at(1) != null && at(2) == null);
      expect(at(0), open.single.sendPort);
      expect([for (int i = 2; i <= last; i++) at(i)], everyElement(isNull));
    });

    test('with every name in use by an open engine nobody is pushed out', () async {
      FluentBackgroundLink.answerWithin = const Duration(milliseconds: 100);
      addTearDown(() => FluentBackgroundLink.answerWithin = const Duration(seconds: 5));
      final List<RawReceivePort> open = others(0, FluentBackgroundLink.maxApps, alive: true);
      await FluentDb.init([notes()]);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect([for (int i = 0; i < open.length; i++) IsolateNameServer.lookupPortByName(FluentBackgroundLink.nameOf(i))], [for (final RawReceivePort p in open) p.sendPort]);
    });

    test('a background isolate sends the tables it changed, once per burst, and its end last', () async {
      final ReceivePort app = ReceivePort();
      IsolateNameServer.registerPortWithName(app.sendPort, FluentBackgroundLink.portName);
      addTearDown(() => IsolateNameServer.removePortNameMapping(FluentBackgroundLink.portName));
      FluentBackgroundLink.inTask = true;
      addTearDown(() => FluentBackgroundLink.inTask = false);
      await FluentDb.init([notes()]);
      final Future<void> Function({bool runEnds}) stop = FluentBackgroundLink.forward();
      await PackNote(text: '1').save();
      await PackNote(text: '2').save();
      await stop(runEnds: true);
      expect(await app.take(2).toList(), [
        {
          'main': ['notes'],
        },
        null,
      ]);
    });

    test('in the app\'s own isolate nothing is sent, the end is told directly', () async {
      int ends = 0;
      FluentBackgroundLink.onRunEnds = () => ends++;
      await FluentDb.init([notes()]);
      final stop = FluentBackgroundLink.forward();
      await PackNote(text: '1').save();
      await stop(runEnds: true);
      expect(ends, 1);
    });

    test('a background task never takes the app\'s place', () async {
      FluentBackgroundLink.inTask = true;
      addTearDown(() => FluentBackgroundLink.inTask = false);
      await FluentDb.init([notes()]);
      expect(IsolateNameServer.lookupPortByName(FluentBackgroundLink.portName), isNull);
    });
  });

  group('the look at closed files', () {
    Future<bool> unsent([List<FluentGroup>? groups, FluentSpace? space]) => FluentDbInternals.hasUnsentFiles(groups ?? [notes()], space: space ?? FluentSpace.app);

    test('no file: nothing, and none is made', () async {
      expect(await unsent(), isFalse);
      expect(File(await FluentLifecycleHooks.databasePath(null, 'main')).existsSync(), isFalse);
      expect(await unsent([notes(account: true)]), isFalse);
      expect(File(await FluentAccountRegistry.instance.path()).existsSync(), isFalse);
    });

    test('a waiting entry, a sent one, a refused one', () async {
      down = true;
      final FluentAutoSync auto = await FluentDb.autoSync(setup);
      await auto.stop();
      await FluentDb.close();
      // The captures end with auto sync; a row saved without them leaves a waiting row of the synced table only.
      final FluentAutoSync again = await FluentDb.autoSync(setup);
      await PackNote(text: '1').save();
      await again.stop();
      await FluentDb.close();
      expect(await unsent(), isTrue);
      final db = await FluentLifecycleHooks.openConnection(await FluentLifecycleHooks.databasePath(null, 'main'));
      await db.rawUpdate('UPDATE "notes" SET synced_version = sync_version');
      expect(await unsent(), isTrue, reason: 'the entry still waits');
      await db.rawUpdate("UPDATE __fluent_outbox SET status = 'dead'");
      expect(await unsent(), isFalse, reason: 'refused: only the app can help');
      await db.rawUpdate("UPDATE __fluent_outbox SET status = 'sent'");
      expect(await unsent(), isFalse);
      await db.close();
    });

    test('a space has its own files; an account signed out with its data kept is left out', () async {
      final FluentSpace pack = FluentSpace('pack');
      await pack.init([notes(account: true)]);
      await pack.signIn('anna');
      await pack.save(PackNote(text: 'a'));
      await pack.close();
      expect(await unsent([notes(account: true)], pack), isTrue);
      expect(await unsent([notes(account: true)]), isFalse, reason: 'the app has no such account');
      await pack.init([notes(account: true)]);
      await pack.signIn('anna');
      await pack.signOut(data: FluentAccountData.keep);
      await pack.close();
      expect(await unsent([notes(account: true)], pack), isFalse);
    });
  });

  group('before the first unsent commit', () {
    test('called inside the transaction, for local writes of synced tables only', () async {
      await FluentDb.init([
        FluentGroup(dbKey: mainKey, providerList: [PackNoteProvider(), DocProvider()]),
      ]);
      final List<String> calls = [];
      int visible = -1;
      final other = await FluentLifecycleHooks.openConnection(await FluentLifecycleHooks.databasePath(null, 'main'), readOnly: true);
      FluentLifecycleHooks.beforeUnsent = (db) async {
        calls.add(db);
        visible = (await other.rawQuery('SELECT COUNT(*) AS n FROM "notes"')).first['n']! as int;
      };
      await FluentDb.save(Doc(title: 'local only'));
      expect(calls, isEmpty);
      await PackNote(text: '1').save();
      expect(calls, isNotEmpty);
      expect(calls.toSet(), {'main'});
      expect(visible, 0, reason: 'not committed yet');
      for (final (String what, Future<Object?> Function() write) in <(String, Future<Object?> Function())>[
        ('updateWhere', () => FluentDb.updateWhere<PackNote>(const FluentFilter('id = ?', [1]), {'text': '2'})),
        // Of a row the server has: deleting one it never saw leaves nothing to send.
        ('delete', () async {
          final db = await FluentLifecycleHooks.openConnection(await FluentLifecycleHooks.databasePath(null, 'main'));
          await db.rawUpdate('UPDATE "notes" SET synced_version = sync_version');
          await db.close();
          return FluentDb.deleteWhere<PackNote>(const FluentFilter('id = ?', [1]));
        }),
        ('transaction', () => FluentDb.transaction(() => PackNote(text: '3').save())),
      ]) {
        calls.clear();
        await write();
        expect(calls, isNotEmpty, reason: what);
      }
      await other.close();
    });
  });

  test('a table that only has event routes (no sync columns) announces its changes too', () async {
    final FluentAutoSync auto = await FluentDb.autoSync(
      () => FluentSyncSetup(
        groups: [FluentGroup(dbKey: mainKey, providerList: [AppNoteProvider()])],
        routes: [FluentRoute.event<AppNote>('any', when: (old, now) => true, send: FluentSend.one((e) async => const FluentSendResult.sent()), window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 100))],
      ),
    );
    int calls = 0;
    FluentLifecycleHooks.beforeUnsent = (_) async => calls++;
    for (final (String what, Future<Object?> Function() write) in <(String, Future<Object?> Function())>[
      ('save', () => AppNote(text: '1').save()),
      ('updateWhere', () => FluentDb.updateWhere<AppNote>(const FluentFilter('id = ?', [1]), {'text': '2'})),
      ('delete', () => FluentDb.deleteWhere<AppNote>(const FluentFilter('id = ?', [1]))),
    ]) {
      calls = 0;
      await write();
      expect(calls, greaterThan(0), reason: what);
    }
    await auto.stop();
  });

  test('a worker on a file the app never synced is skipped without an issue', () async {
    await FluentDb.init([notes()]);
    await FluentDb.close();
    final List<FluentIssue> issues = [];
    final sub = FluentDb.onIssue().listen(issues.add);
    final FluentSyncRunReport r = await FluentDb.runSync(setup);
    expect(r.skipped, FluentSyncSkip.schemaOutdated);
    await Future<void>.delayed(Duration.zero);
    expect(issues.where((i) => i.kind != FluentIssueKind.initFailed), isEmpty);
    await sub.cancel();
  });

  test('held open for a function: writes are recorded, the files close, a failing setup leaves nothing open', () async {
    final FluentAutoSync auto = await FluentDb.autoSync(setup);
    await auto.stop();
    await FluentDb.close();
    final Future<void> Function() close = await FluentSyncEngine.openForTask(setup, space: FluentSpace.app);
    expect(FluentLifecycleHooks.workerMode, isTrue);
    await PackNote(text: 'fn').save();
    final FluentSyncRunReport r = await FluentDb.runSync(setup);
    expect(r.errors, isEmpty);
    expect(sent, ['fn']);
    expect(FluentDb.isOpen(), isTrue, reason: 'the sync did not open it');
    await close();
    expect(FluentDb.isOpen(), isFalse);
    expect(FluentLifecycleHooks.workerMode, isFalse);
    await expectLater(FluentSyncEngine.openForTask(() => throw StateError('setup'), space: FluentSpace.app), throwsStateError);
    expect(FluentLifecycleHooks.workerMode, isFalse);
  });

  test('a space opened by a background run is the one its package makes later; a second one still fails', () async {
    final FluentSpace early = FluentDbInternals.spaceForTask('pack');
    expect(identical(FluentDbInternals.spaceForTask('pack'), early), isTrue);
    final FluentSpace own = FluentSpace('pack', private: true, previousName: 'old_pack');
    expect(identical(own, early), isTrue);
    expect(own.isPrivate, isTrue);
    expect(own.previousName, 'old_pack');
    expect(() => FluentSpace('pack'), throwsA(isA<FluentConfigException>().having((e) => e.code, 'code', FluentErrorCode.spaceTaken)));
    expect(identical(FluentDbInternals.spaceForTask(''), FluentSpace.app), isTrue);
  });

  group('the watch of a worker sync', () {
    Future<void> leftBehind() async {
      down = true;
      final FluentAutoSync auto = await FluentDb.autoSync(setup);
      await PackNote(text: '1').save();
      await auto.stop();
      await FluentDb.close();
    }

    test('moves when the files are open and per answer; keeps the longest wait a server asked for', () async {
      await leftBehind();
      final List<bool> moved = [];
      await FluentSyncEngine.runWorker(setup, watch: FluentWorkerWatch(onMoved: moved.add));
      expect(moved, [false, false], reason: 'open, and an answer that is no progress');
      moved.clear();
      down = false;
      await FluentSyncEngine.runWorker(setup, watch: FluentWorkerWatch(onMoved: moved.add));
      expect(moved, [false, false, true]);
      final FluentWorkerWatch watch = FluentWorkerWatch()
        ..wait(const Duration(seconds: 3))
        ..wait(const Duration(seconds: 1));
      expect(watch.retryAfter, const Duration(seconds: 3));
    });

    test('tried again in the same wake-up, a failed entry waits for its time', () async {
      await leftBehind();
      expect((await FluentSyncEngine.runWorker(setup, watch: FluentWorkerWatch())).failed, 1);
      down = false;
      expect((await FluentSyncEngine.runWorker(setup, watch: FluentWorkerWatch(again: true))).sent, 0);
      expect((await FluentSyncEngine.runWorker(setup, watch: FluentWorkerWatch())).sent, 1);
    });
  });
}
