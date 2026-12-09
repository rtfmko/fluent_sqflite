// Fixes from the audit of dev.3 / dev.4 (KNOWN_BUGS 19, 20): a damaged file and a busy database are recognized by
// SQLite's result code or its own message, never by the statement, its arguments or an app's error text; a table lock
// of the same connection (SQLITE_LOCKED) is not "another connection holds the lock" and is not retried.
@Timeout(Duration(seconds: 20))
library;

import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common/sqflite.dart' show databaseFactory, getDatabasesPath;
import 'package:sqflite_common/sqlite_api.dart';
import 'package:sqflite_common/src/exception.dart' show SqfliteDatabaseException;

SqfliteDatabaseException sqlite(String message, {String? sql, List<Object?>? args, int? code}) =>
    SqfliteDatabaseException(message, sql == null ? null : {'sql': sql, 'arguments': args ?? const []}, resultCode: code);

void main() {
  setUpFluentTests(); // FFI on the host, the platform's sqflite on a device (FLUENT_TEST_PLATFORM)
  late Directory dir;

  setUp(() async => dir = await Directory(await getDatabasesPath()).createTemp('fluent_errors_'));
  tearDown(() async {
    try {
      await dir.delete(recursive: true);
    } catch (_) {}
  });

  group('damaged file (19)', () {
    test('SQLite saying so, by message or by code (also the extended codes)', () {
      expect(TableHelper.isCorrupt(sqlite('file is not a database (code 26 SQLITE_NOTADB)')), isTrue);
      expect(TableHelper.isCorrupt(sqlite('database disk image is malformed (code 11)')), isTrue);
      expect(TableHelper.isCorrupt(sqlite('whatever', code: 11)), isTrue);
      expect(TableHelper.isCorrupt(sqlite('whatever', code: 26)), isTrue);
      expect(TableHelper.isCorrupt(sqlite('whatever', code: 11 | (1 << 8))), isTrue, reason: 'SQLITE_CORRUPT_VTAB (extended)');
    });

    test('a known code that is not corruption wins over words in the text', () {
      expect(TableHelper.isCorrupt(sqlite('file is not a database', code: 19)), isFalse);
      expect(TableHelper.isCorrupt(sqlite('x', code: 1)), isFalse);
    });

    test('the statement or its arguments never count', () {
      final SqfliteDatabaseException e = sqlite(
        'UNIQUE constraint failed: notes.text (code 2067)',
        sql: "INSERT INTO notes (text) VALUES ('database disk image is malformed (code 11)')",
        args: ['file is not a database (code 26)'],
      );
      expect(TableHelper.isCorrupt(e), isFalse);
      expect(TableHelper.isCorrupt(e.toString()), isFalse, reason: 'the text form too: only what comes before sql / args');
      expect(TableHelper.isCorrupt("DatabaseException(no such table: x) sql 'SELECT ''(code 11)''' args []"), isFalse);
    });

    test("an app's own error never counts, also inside a library error", () {
      expect(TableHelper.isCorrupt(StateError('migration 3 failed (code 11)')), isFalse);
      expect(TableHelper.isCorrupt(FluentSchemaException('Migration of "notes" failed: (code 11) in my step', cause: StateError('(code 26)'))), isFalse);
      expect(TableHelper.isCorrupt(FluentSchemaException('Migration failed', cause: sqlite('database disk image is malformed'))), isTrue, reason: 'the cause is SQLite');
      expect(TableHelper.isCorrupt(FluentQueryException('x', code: FluentErrorCode.databaseCorrupt)), isTrue);
      expect(TableHelper.isCorrupt(null), isFalse);
    });

    test('a real damaged file', () async {
      final String path = p.join(dir.path, 'bad.db');
      File(path).writeAsBytesSync(List<int>.generate(8192, (i) => (i * 7) & 0xff));
      Object? error;
      try {
        // Read-only: Android's default error handler (used for read-write opens) deletes a damaged file instead of
        // reporting it; a read-only open keeps the file, so SQLite's own error reaches the app on every platform.
        final Database db = await databaseFactory.openDatabase(path, options: OpenDatabaseOptions(readOnly: true));
        await db.rawQuery('SELECT * FROM sqlite_master');
        await db.close();
      } catch (e) {
        error = e;
      }
      expect(error, isA<DatabaseException>());
      expect(TableHelper.isCorrupt(error), isTrue);
      expect(fluentIsBusy(error), isFalse);
      expect(File(path).existsSync(), isTrue, reason: 'the damaged file is kept');
    });
  });

  group('busy database (20)', () {
    test('SQLITE_BUSY counts; SQLITE_LOCKED (same connection) does not', () {
      expect(fluentIsBusy(sqlite('database is locked (code 5 SQLITE_BUSY)')), isTrue);
      expect(fluentIsBusy(sqlite('x', code: 5)), isTrue);
      expect(fluentIsBusy(sqlite('x', code: 5 | (2 << 8))), isTrue, reason: 'SQLITE_BUSY_SNAPSHOT (extended)');
      expect(fluentIsBusy(sqlite('database table is locked (code 6 SQLITE_LOCKED)')), isFalse);
      expect(fluentIsBusy(sqlite('x', code: 6)), isFalse);
      expect(fluentIsBusy('database table is locked: notes'), isFalse);
      expect(fluentIsBusy('SQLITE_LOCKED'), isFalse);
    });

    test('the statement, its arguments and app errors never count', () {
      expect(fluentIsBusy(sqlite('constraint failed (code 19)', sql: "SELECT 'database is locked'", args: ['SQLITE_BUSY'])), isFalse);
      expect(fluentIsBusy(StateError('database is locked')), isFalse);
      expect(fluentIsBusy(FluentSyncException('server: database is locked', statusCode: 503)), isFalse);
      expect(fluentIsBusy(FluentQueryException('busy', cause: sqlite('database is locked'))), isTrue, reason: 'the cause is SQLite');
      expect(fluentIsBusy(null), isFalse);
    });

    test('a real lock held by another connection is busy; the typed error says so', () async {
      final String path = p.join(dir.path, 'busy.db');
      final Database a = await databaseFactory.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
      await a.execute('CREATE TABLE t (x)');
      // b opens after the table exists: on Android a connection whose schema is older than the file's answers
      // "no such table" (not "busy") while another connection holds the lock, since it cannot reload the schema.
      final Database b = await databaseFactory.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
      expect(await b.rawQuery('SELECT count(*) AS n FROM t'), [{'n': 0}]);
      await b.rawQuery('PRAGMA busy_timeout = 0');
      await a.execute('BEGIN IMMEDIATE');
      Object? error;
      try {
        await b.execute('INSERT INTO t VALUES (1)');
      } catch (e) {
        error = e;
      }
      await a.execute('ROLLBACK');
      await a.close();
      await b.close();
      expect(fluentIsBusy(error), isTrue);
      expect(TableHelper.isCorrupt(error), isFalse);
      expect(FluentTransactionScope.sqlError('busy', error! as DatabaseException, StackTrace.current).code, FluentErrorCode.databaseBusy);
    });

    test('a locked table is a plain SQL error, not databaseBusy', () {
      expect(FluentTransactionScope.sqlError('busy', sqlite('database table is locked (code 6)'), StackTrace.current).code, FluentErrorCode.sqlError);
    });
  });
}
