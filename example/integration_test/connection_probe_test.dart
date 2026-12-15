// Connection probe for dev.6 (several accounts): what open connections cost on a device, how fast a database
// reopens, whether opening and closing readers leaks, and where the process runs out of connections.
// Not part of the device suite; run it alone, in profile mode:
//   fvm flutter drive --profile -d <device> --driver=test_driver/integration_test.dart \
//     --target=integration_test/connection_probe_test.dart
// The numbers go to build/integration_response_data.json and to the log (`fluent_probe:`).
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

void main() {
  final IntegrationTestWidgetsFlutterBinding binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final Map<String, Object?> data = {};
  late String dir;

  // Open file descriptors of this process (Android: /proc/self/fd, iOS: /dev/fd); -1 when not readable.
  int fds() {
    for (final String d in ['/proc/self/fd', '/dev/fd']) {
      try {
        return Directory(d).listSync(followLinks: false).length;
      } on Object {
        // Try the next location.
      }
    }
    return -1;
  }

  int rssKb() => ProcessInfo.currentRss ~/ 1024;

  void log(String key, Object? value) {
    data[key] = value;
    debugPrint('fluent_probe: $key = $value');
  }

  double median(List<int> us) {
    final List<int> s = [...us]..sort();
    return s[s.length ~/ 2] / 1000;
  }

  // A database file in WAL with ~400 KB of rows, so every connection reads real pages.
  Future<String> makeFile(String name) async {
    final String path = p.join(dir, '$name.db');
    final Database db = await openDatabase(path, singleInstance: false);
    await db.rawQuery('PRAGMA journal_mode=WAL');
    await db.execute('CREATE TABLE IF NOT EXISTS t (id INTEGER PRIMARY KEY, v TEXT)');
    final Batch b = db.batch();
    for (int i = 0; i < 2000; i++) {
      b.insert('t', {'v': 'x' * 200});
    }
    await b.commit(noResult: true);
    await db.close();
    return path;
  }

  Future<Database> openMain(String path) async {
    final Database db = await openDatabase(path, singleInstance: false);
    await db.rawQuery('PRAGMA journal_mode=WAL');
    await db.rawQuery('SELECT count(*), sum(length(v)) FROM t');
    return db;
  }

  Future<Database> openReader(String path) async {
    final Database db = await openDatabase(path, readOnly: true, singleInstance: false);
    await db.rawQuery('SELECT count(*), sum(length(v)) FROM t');
    return db;
  }

  setUpAll(() async {
    dir = p.join(await getDatabasesPath(), 'fluent_probe');
    final Directory d = Directory(dir);
    if (d.existsSync()) d.deleteSync(recursive: true);
    d.createSync(recursive: true);
  });

  tearDownAll(() {
    binding.reportData = data;
    final Directory d = Directory(dir);
    if (d.existsSync()) d.deleteSync(recursive: true);
  });

  test('environment', () async {
    final Database db = await openDatabase(inMemoryDatabasePath, singleInstance: false);
    log('sqlite', (await db.rawQuery('SELECT sqlite_version() AS v')).single['v']);
    await db.close();
    log('platform', '${Platform.operatingSystem} ${Platform.operatingSystemVersion}');
    log('baselineFds', fds());
    log('baselineRssKb', rssKb());
    try {
      log('fdLimit', File('/proc/self/limits').readAsLinesSync().firstWhere((String l) => l.startsWith('Max open files')));
    } on Object {
      log('fdLimit', 'not readable');
    }
  });

  test('cost per account: K databases, main connection only, then +2 readers each', () async {
    final List<Map<String, Object?>> rows = [];
    final List<Database> open = [];
    final int fd0 = fds(), rss0 = rssKb();
    for (int k = 1; k <= 8; k++) {
      final String path = await makeFile('acc$k');
      final Stopwatch sw = Stopwatch()..start();
      open.add(await openMain(path));
      final int mainUs = sw.elapsedMicroseconds;
      rows.add({'k': k, 'readers': 0, 'openMs': mainUs / 1000, 'fds': fds() - fd0, 'rssKb': rssKb() - rss0});
    }
    for (int k = 1; k <= 8; k++) {
      final Stopwatch sw = Stopwatch()..start();
      open.add(await openReader(p.join(dir, 'acc$k.db')));
      open.add(await openReader(p.join(dir, 'acc$k.db')));
      rows.add({'k': k, 'readers': 2, 'openMs': sw.elapsedMicroseconds / 1000, 'fds': fds() - fd0, 'rssKb': rssKb() - rss0});
    }
    for (final Database db in open) {
      await db.close();
    }
    log('perAccount', rows);
    log('fdsAfterClose', fds() - fd0);
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('reopen: close and open one account database 30 times', () async {
    final String path = await makeFile('reopen');
    final List<int> open = [], openAndCheck = [];
    for (int i = 0; i < 30; i++) {
      final Stopwatch sw = Stopwatch()..start();
      final Database db = await openDatabase(path, singleInstance: false);
      await db.rawQuery('PRAGMA journal_mode=WAL');
      open.add(sw.elapsedMicroseconds);
      // What a fast start reads: user_version and the schema.
      await db.rawQuery('PRAGMA user_version');
      await db.rawQuery('SELECT name, sql FROM sqlite_master');
      openAndCheck.add(sw.elapsedMicroseconds);
      await db.close();
    }
    log('reopenMedianMs', median(open));
    log('reopenWithSchemaMedianMs', median(openAndCheck));
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('reader churn: open 2 readers, read, close; 50 cycles; no leak', () async {
    final String path = await makeFile('churn');
    final Database main = await openMain(path);
    final int fd0 = fds(), rss0 = rssKb();
    final List<int> cycle = [];
    for (int i = 0; i < 50; i++) {
      final Stopwatch sw = Stopwatch()..start();
      final Database r1 = await openReader(path), r2 = await openReader(path);
      cycle.add(sw.elapsedMicroseconds);
      await r1.close();
      await r2.close();
    }
    log('readerPairOpenMedianMs', median(cycle));
    log('readerChurnFdDelta', fds() - fd0);
    log('readerChurnRssDeltaKb', rssKb() - rss0);
    await main.close();
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('limit: open connections over 40 files until one fails (max 400)', () async {
    final List<String> files = [for (int i = 0; i < 40; i++) await makeFile('lim$i')];
    final List<Database> open = [];
    final int fd0 = fds(), rss0 = rssKb();
    Object? failure;
    try {
      for (int i = 0; i < 400; i++) {
        open.add(await openMain(files[i % files.length]));
      }
    } on Object catch (e) {
      failure = e;
    }
    log('limitOpened', open.length);
    log('limitFailure', failure?.toString() ?? 'none up to 400');
    log('limitFds', fds() - fd0);
    log('limitRssKb', rssKb() - rss0);
    for (final Database db in open) {
      try {
        await db.close();
      } on Object {
        // Count only; a close failure here does not matter.
      }
    }
    log('limitFdsAfterClose', fds() - fd0);
  }, timeout: const Timeout(Duration(minutes: 10)));
}
