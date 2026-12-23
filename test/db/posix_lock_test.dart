// dev.8.2 audit M3: closing any plain file descriptor of a database file drops the POSIX locks SQLite holds on it in the
// whole process (https://sqlite.org/howtocorrupt.html). `FluentDb.backup` (File.copy) does that while the
// database is open. Another process is the `sqlite3` command line tool.
@Timeout(Duration(seconds: 30))
library;

import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/platform.dart';
import '../helpers/schema_models.dart';

void main() {
  setUpFluentTests();

  // Needs a second process on the app's file: a desktop with POSIX locks.
  final String? skip = desktopOnly('needs a second process') ?? (Platform.isWindows ? 'POSIX locks' : null);

  Future<String> otherProcess(String path, String sql) async {
    final ProcessResult r = await Process.run('sqlite3', [path, sql]).timeout(const Duration(seconds: 10));
    return '${r.stdout}${r.stderr}'.trim();
  }

  for (final (String label, Future<void> Function(FluentTestDb, String) touch) in <(String, Future<void> Function(FluentTestDb, String))>[
    ('nothing (control)', (_, _) async {}),
    ('FluentDb.backup', (db, path) async => FluentDb.backup('$path.backup', dbKey: db.key)),
  ]) {
    test('after $label another process cannot take the -wal away from the open database', () async {
      final FluentTestDb db = FluentTestDb(name: 'locks_${DateTime.now().microsecondsSinceEpoch}', persistent: true);
      final DynamicProvider p = DynamicProvider('t', () => [FluentDbColumn.text('a')]);
      await db.open([p]);
      addTearDown(db.close);
      final String path = p.db.path;
      await p.save(p.row({'a': 'one'}));

      await touch(db, path);
      // Another process opens the file and closes it: as the "last" connection it merges and deletes the -wal, which
      // SQLite only allows when nobody holds the file.
      expect(await otherProcess(path, 'SELECT count(*) FROM t;'), '1');
      final bool walKept = File('$path-wal').existsSync();
      await p.save(p.row({'a': 'two'}));
      final String seen = await otherProcess(path, 'SELECT count(*) FROM t;');
      // ignore: avoid_print
      print('[dev82] $label: -wal kept after the other process closed: $walKept; rows the other process sees after one more save: $seen (app: ${await p.count()})');
      expect(walKept, isTrue, reason: 'the app holds the file, its -wal must stay');
      expect(seen, '2', reason: 'the app\'s write is in the file other processes read');
    }, skip: skip);
  }
}
