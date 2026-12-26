// The app killed at any moment while rows with files are kept, saved, replaced, sent and cleaned up. Every write is a
// possible end: the database and its folder of files are copied as they are then, the server as it is then. Each copy is
// started again and synced. Checked: no saved row lost its file, no file or change is on the server twice, no local name got there.
@Timeout(Duration(minutes: 3))
library;

import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' show getDatabasesPath;

import '../../helpers/faults.dart';
import '../../helpers/guarantees.dart';
import 'files_models.dart';

typedef Moment = ({Directory files, Map<String, String> uploaded, Map<int, Pic> rows, Set<String> applied});

void main() {
  setUpFluentTests();

  late FaultyDatabaseFactory faults;
  late Directory scratch;
  late Picked picked;
  late FileServer server;

  setUp(() async {
    faults = await FaultyDatabaseFactory.install();
    scratch = Directory.systemTemp.createTempSync('fluent_files_crash_');
    picked = Picked();
    server = FileServer();
  });
  tearDown(() async {
    faults.heal();
    await FluentDb.close();
    faults.uninstall();
    scratch.deleteSync(recursive: true);
    picked.delete();
    FluentDbInternals.reset();
  });

  void copyFolder(Directory from, Directory to) {
    to.createSync(recursive: true);
    if (!from.existsSync()) return;
    for (final File f in from.listSync().whereType<File>()) {
      f.copySync('${to.path}/${f.uri.pathSegments.last}');
    }
  }

  for (final bool events in [false, true]) {
    test('${events ? 'event' : 'state'} route', () async {
      final String root = await getDatabasesPath();
      Future<Pics> open(String name) async {
        final Pics pics = Pics();
        await FluentDb.init([FluentGroup(dbKey: FluentDbKey(name), providerList: [pics])]);
        return pics;
      }

      Future<FluentAutoSync> start() => FluentDb.autoSync(
        () => FluentSyncSetup(
          groups: const [],
          stableFor: Duration.zero,
          routes: [
            if (events)
              FluentRoute.event<Pic>('pics', when: (o, n) => true, send: server.send, onUpload: server.upload, window: FluentWindow.immediate)
            else
              FluentRoute.state<Pic>(onPush: server.push, onUpload: server.upload, window: FluentWindow.immediate),
          ],
        ),
      );

      final String original = 'files_crash_$events';
      final Directory live = Directory('$root/$original.db-files');
      final Pics pics = await open(original);
      final FluentAutoSync sync = await start();
      final List<Moment> moments = [];
      void remember() {
        final Directory copy = Directory('${scratch.path}/files_${moments.length}');
        copyFolder(live, copy);
        moments.add((files: copy, uploaded: {...server.files}, rows: {...server.rows}, applied: {...server.applied}));
      }

      final List<Map<String, String>> states = await captureCrashStates(
        faults,
        scratch.path,
        () async {
          final String a = await pics.keepFile(picked.file('a.jpg').path);
          await pics.save(Pic(id: 1, title: 'one', photo: a, album: [await pics.keepFile(picked.file('b.jpg').path)]));
          await sync.syncNow();
          await pics.save(Pic(id: 1, title: 'two', photo: await pics.keepFile(picked.file('c.jpg').path)));
          await pics.save(Pic(id: 2, title: 'three', photo: await pics.keepFile(picked.file('d.jpg').path)));
          await sync.syncNow();
          await pics.purgeFiles();
        },
        at: (c) {
          final bool hit = c.isWrite || c.isCommit;
          if (hit) remember();
          return hit;
        },
      );
      remember();
      await sync.stop();
      await FluentDb.close();
      expect(states.length, moments.length);
      expect(states.length, greaterThan(20));

      for (int k = 0; k < states.length; k++) {
        final String where = 'crash #$k of ${states.length}';
        final String name = '${original}_$k';
        final String main = states[k].values.firstWhere((p) => p.contains(original));
        for (final String part in ['', '-wal', '-journal']) {
          final File f = File('$main$part');
          if (f.existsSync()) f.copySync('$root/$name.db$part');
        }
        copyFolder(moments[k].files, Directory('$root/$name.db-files'));
        server = FileServer()
          ..files.addAll(moments[k].uploaded)
          ..rows.addAll(moments[k].rows)
          ..applied.addAll(moments[k].applied);
        FluentDbInternals.reset(); // a new process
        final Pics again = await open(name);
        final FluentAutoSync restarted = await start();
        if (await again.db.rawQuery("SELECT 1 FROM sqlite_master WHERE name = '__fluent_outbox'") case [_, ...]) {
          await again.db.rawUpdate('UPDATE __fluent_outbox SET lease_until = 0 WHERE lease_until IS NOT NULL');
        }
        for (int i = 0; i < 4; i++) {
          await restarted.syncNow();
        }
        await expectIntegrity(again.db, reason: where);
        final FluentSyncStats stats = await restarted.stats();
        expect((stats.pending, stats.dead), (0, 0), reason: '$where: everything saved went, nothing lost its file');
        final List<Pic> rows = await again.findAll();
        expect({for (final Pic p in rows) p.id: '${p.buildJson()}'}, {for (final Pic p in server.rows.values) p.id: '${p.buildJson()}'}, reason: '$where: device and server agree');
        for (final Pic p in rows) {
          for (final String name in [?p.photo, ...?p.album]) {
            final MapEntry<String, String> file = server.files.entries.singleWhere((e) => FileServer.urlOf(e.key) == name);
            expect(file.value, startsWith('content of '), reason: where);
          }
        }
        expect(server.files.values.toSet().length, server.files.length, reason: '$where: no picture is on the server under two keys');
        await restarted.stop();
        await FluentDb.close();
      }
    });
  }
}
