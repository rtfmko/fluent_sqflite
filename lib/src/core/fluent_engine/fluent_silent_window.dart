// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../fluent_sqflite_internal.dart';

/// Finds the rows Android 7.0 to 8.1 loses.
///
/// Those versions hand over a row that does not fit into the 2 MB `CursorWindow` as a row of `NULL`s, the key included,
/// without an error; Android 9 and later throw "Row too big to fit into CursorWindow". The connections of the library
/// ([_FluentBusyDatabase]) turn the first into the second here, so everything above them (the reading in chunks, the
/// typed `rowTooBig` error) knows one behaviour, and a lost value can never be taken for `null` and saved back.
///
/// A row of `NULL`s can also be real (`SELECT note ...`, `MAX(x)` of no rows). Only when a result holds one does one more
/// statement count the rows of the same query that really are `NULL` in every column; more of them in the result means
/// that rows were lost. A result without such a row costs a look at the first value of each row, and a connection of any
/// other platform nothing ([needed] is asked once, when it opens).
@internal
// ignore: avoid_classes_with_only_static_members
abstract final class FluentSilentWindow {
  /// Tests: whether connections opened from now on check their reads. `null`: Android before 9.
  @visibleForTesting
  static bool? override;

  /// Whether the platform loses big rows without an error. The version of SQLite tells the versions of Android apart
  /// (8.1 has 3.19, 9 has 3.22) and also knows an app that brings its own SQLite; [db] is asked for it once per factory.
  static Future<bool> needed(Database db) async {
    final bool? set = override;
    if (set != null) return set;
    if (!Platform.isAndroid) return false;
    fluentSqliteVersions[databaseFactory] ??= (await db.rawQuery('SELECT sqlite_version() AS v')).first['v']! as String;
    return !fluentSqliteAtLeast(22);
  }

  /// [rows], the whole result of [sql] on [ex], or a [FluentRowLostError] when the platform lost some of them.
  static Future<List<Map<String, Object?>>> check(DatabaseExecutor ex, List<Map<String, Object?>> rows, String sql, List<Object?>? arguments) async {
    int empty = 0;
    Map<String, Object?>? sample;
    for (final Map<String, Object?> row in rows) {
      if (!isEmpty(row)) continue;
      empty++;
      sample = row;
    }
    if (sample != null) await verify(ex, empty, _values(sample).length, sql, arguments);
    return rows;
  }

  /// Whether every column of [row] is `NULL`.
  static bool isEmpty(Map<String, Object?> row) {
    for (final Object? v in row.values) {
      if (v != null) return false;
    }
    return row.isNotEmpty && _values(row).every((Object? v) => v == null);
  }

  /// The values of [row], one per column of the statement: a map shows only the last of several columns of one name
  /// (`SELECT a.id, b.id`). sqflite's row keeps them all in `row`, which is not public API; any other map gives its own
  /// values. Guarded by "two columns of one name" in test/provider/crud/silent_window_test.dart.
  static List<Object?> _values(Map<String, Object?> row) {
    try {
      // ignore: avoid_dynamic_calls
      return (row as dynamic).row as List<Object?>;
    } catch (_) {
      return row.values.toList();
    }
  }

  /// Throws a [FluentRowLostError] when fewer than [empty] rows of [sql] (of [columns] columns) are `NULL` in every column.
  static Future<void> verify(DatabaseExecutor ex, int empty, int columns, String sql, List<Object?>? arguments) async {
    if (!_select.hasMatch(sql)) return; // PRAGMA, EXPLAIN: no rows of megabytes, and no part of another statement
    final List<String> names = [for (int i = 0; i < columns; i++) 'c$i'];
    // COALESCE takes 100 arguments at most and a chain of AND 1000: nested, any number of columns fits.
    List<String> terms = names;
    while (terms.length > 1) {
      terms = [
        for (int i = 0; i < terms.length; i += 100)
          if (i + 1 == terms.length) terms[i] else 'COALESCE(${terms.sublist(i, math.min(i + 100, terms.length)).join(', ')})',
      ];
    }
    final List<Map<String, Object?>> counted = await ex.rawQuery(
      'WITH "__fluent_rows"(${names.join(', ')}) AS (\n${sql.replaceFirst(_end, '')}\n) SELECT COUNT(*) AS n FROM "__fluent_rows" WHERE ${terms.single} IS NULL',
      arguments,
    );
    if (empty > (counted.first['n']! as int)) throw FluentRowLostError();
  }

  /// A statement that can stand inside another one, after any leading whitespace and comments.
  static final RegExp _select = RegExp(r'^(?:\s+|--[^\n]*(?:\n|$)|/\*.*?\*/)*(?:SELECT|WITH|VALUES)\b', caseSensitive: false, dotAll: true);

  static final RegExp _end = RegExp(r'[;\s]+$');

  /// The SQL sqflite makes of a `query` call.
  static String sqlOf(String table, {bool? distinct, List<String>? columns, String? where, String? groupBy, String? having, String? orderBy, int? limit, int? offset}) => [
    distinct ?? false ? 'SELECT DISTINCT' : 'SELECT',
    if (columns == null || columns.isEmpty) '*' else columns.map(escapeName).join(', '),
    'FROM ${escapeName(table)}',
    if (where != null && where.isNotEmpty) 'WHERE $where',
    if (groupBy != null && groupBy.isNotEmpty) 'GROUP BY $groupBy',
    if (having != null && having.isNotEmpty) 'HAVING $having',
    if (orderBy != null && orderBy.isNotEmpty) 'ORDER BY $orderBy',
    if (limit != null) 'LIMIT $limit',
    if (offset != null) 'OFFSET $offset',
  ].join(' ');
}

/// A row Android before 9 read as `NULL`s: carries the message later versions give, so it is handled like theirs.
@internal
class FluentRowLostError extends DatabaseException {
  /// The error of a result that misses rows.
  FluentRowLostError() : super('Row too big to fit into CursorWindow (this Android version returns such a row as NULLs, without an error)');

  @override
  int? getResultCode() => null;

  @override
  Object? get result => null;
}

/// A cursor whose lost rows ([FluentSilentWindow]) are found when its last row was read.
final class _FluentCheckedCursor implements QueryCursor {
  _FluentCheckedCursor(this._cursor, this._ex, this._sql, this._arguments);

  final QueryCursor _cursor;
  final DatabaseExecutor _ex;
  final String _sql;
  final List<Object?>? _arguments;
  int _empty = 0;
  int _columns = 0;

  @override
  Map<String, Object?> get current => _cursor.current;

  @override
  Future<bool> moveNext() async {
    if (await _cursor.moveNext()) {
      final Map<String, Object?> row = _cursor.current;
      if (FluentSilentWindow.isEmpty(row)) {
        _empty++;
        _columns = FluentSilentWindow._values(row).length;
      }
      return true;
    }
    final int empty = _empty;
    _empty = 0; // checked once, however often the end is asked for
    if (empty > 0) await FluentSilentWindow.verify(_ex, empty, _columns, _sql, _arguments);
    return false;
  }

  @override
  Future<void> close() => _cursor.close();
}
