/// What differs on older phones (the SQLite of Android 7 to 10, the WAL default of Android 9), for tests that run on a
/// device: how to ask, and the statements a test needs where the newer SQL does not exist there.
library;

import 'dart:convert';

import 'package:sqflite_common/sqflite.dart' show databaseFactory, inMemoryDatabasePath;
import 'package:sqflite_common/sqlite_api.dart';

import 'platform.dart';

/// Whether the SQLite the tests run on is 3.[minor] or newer (`RENAME COLUMN` 3.25, `DROP COLUMN` and `RETURNING` 3.35).
Future<bool> sqliteAtLeast(int minor) async {
  final Database probe = await databaseFactory.openDatabase(inMemoryDatabasePath, options: OpenDatabaseOptions(singleInstance: false));
  try {
    final String version = (await probe.rawQuery('SELECT sqlite_version() AS v')).first['v']! as String;
    return int.parse(version.split('.')[1]) >= minor;
  } finally {
    await probe.close();
  }
}

/// Whether the platform opens a new file in WAL by itself (Android 9 and newer): the library then has no journal mode
/// to set, and a file cannot be taken out of WAL.
Future<bool> opensInWal() async {
  if (!onPlatform) return false;
  final String path = '${await databaseFactory.getDatabasesPath()}/wal_default_probe.db';
  await databaseFactory.deleteDatabase(path);
  final Database probe = await databaseFactory.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
  try {
    return '${(await probe.rawQuery('PRAGMA journal_mode')).first.values.first}'.toLowerCase() == 'wal';
  } finally {
    await probe.close();
    await databaseFactory.deleteDatabase(path);
  }
}

/// `ALTER TABLE ... DROP COLUMN` from outside the library; before SQLite 3.35 the table is rebuilt without the column
/// (its other columns, rules, rows and indexes stay; an index on the column goes).
Future<void> dropColumn(DatabaseExecutor db, String table, String column) async {
  if (await sqliteAtLeast(35)) {
    await db.execute('ALTER TABLE $table DROP COLUMN $column');
    return;
  }
  final RegExp named = RegExp('(?<![A-Za-z0-9_])${RegExp.escape(column)}(?![A-Za-z0-9_])');
  final List<Map<String, Object?>> schema = await db.rawQuery('SELECT type, sql FROM sqlite_master WHERE tbl_name = ? AND sql IS NOT NULL', [table]);
  final String create = schema.firstWhere((r) => r['type'] == 'table')['sql']! as String;

  // The definitions between the outer brackets, split at the commas that are not inside further brackets.
  final String body = create.substring(create.indexOf('(') + 1, create.lastIndexOf(')'));
  final List<String> parts = [];
  int depth = 0;
  int start = 0;
  for (int i = 0; i < body.length; i++) {
    if (body[i] == '(') depth++;
    if (body[i] == ')') depth--;
    if (body[i] == ',' && depth == 0) {
      parts.add(body.substring(start, i));
      start = i + 1;
    }
  }
  parts.add(body.substring(start));
  parts.removeWhere(named.hasMatch); // the column itself and the constraints that name it

  final List<String> kept = [
    for (final Map<String, Object?> r in await db.rawQuery('PRAGMA table_info($table)'))
      if (r['name'] != column) '"${r['name']}"',
  ];
  final Object? foreignKeys = (await db.rawQuery('PRAGMA foreign_keys')).first.values.first;
  await db.execute('PRAGMA foreign_keys = OFF'); // dropping the old table must not cascade into the rows that refer to it
  await db.execute('CREATE TABLE drop_column_tmp (${parts.join(',')})');
  await db.execute('INSERT INTO drop_column_tmp (${kept.join(',')}) SELECT ${kept.join(',')} FROM $table');
  await db.execute('DROP TABLE $table');
  await db.execute('ALTER TABLE drop_column_tmp RENAME TO $table');
  for (final Map<String, Object?> r in schema) {
    if (r['type'] == 'index' && !named.hasMatch(r['sql']! as String)) await db.execute(r['sql']! as String);
  }
  await db.execute('PRAGMA foreign_keys = $foreignKeys');
}

/// Changes the stored schema snapshot of [table] (of every table without one) as [edit] says. In Dart, since the SQL
/// JSON functions are missing on older phones.
Future<void> editSchemaSnapshot(DatabaseExecutor db, void Function(Map<String, dynamic> snapshot) edit, {String? table}) async {
  final List<Map<String, Object?>> rows = await db.rawQuery('SELECT "table_name", "snapshot" FROM "__fluent_schema"');
  for (final Map<String, Object?> row in rows) {
    if (table != null && row['table_name'] != table) continue;
    final Map<String, dynamic> snapshot = jsonDecode(row['snapshot']! as String) as Map<String, dynamic>;
    edit(snapshot);
    await db.rawUpdate('UPDATE "__fluent_schema" SET "snapshot" = ? WHERE "table_name" = ?', [jsonEncode(snapshot), row['table_name']]);
  }
}
