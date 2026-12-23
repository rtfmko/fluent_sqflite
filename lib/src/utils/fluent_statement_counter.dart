// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

import 'package:meta/meta.dart';
import 'package:sqflite/sqflite.dart';

/// Counts the SQL statements the library sends to SQLite while it is installed, e.g. to guard a call against N+1 reads
/// or to see what a screen costs. The library hands every connection it opens (the main one and the read pool) to the
/// installed counter, which wraps it with public sqflite types only; nothing is swapped globally, so it works on every
/// platform and with `sqflite_common_ffi` in tests.
///
/// Install it **before** the databases are opened (a connection opened earlier is not counted), and remove it with
/// [uninstall]:
///
/// ```dart
/// final FluentStatementCounter sql = FluentStatementCounter.install();
/// await FluentDb.init(groups);
/// sql.reset();
/// await todos.findById(1);
/// expect(sql.count, 1);
/// sql.uninstall();
/// ```
///
/// A batch counts one statement per operation; a query cursor counts once (the rows it fetches later are not
/// statements). The SQL text of every statement is kept in [statements], in the order they were sent. Statements the
/// app sends through its own sqflite connections are not seen.
class FluentStatementCounter {
  FluentStatementCounter._();

  static FluentStatementCounter? _installed;

  /// `false` after [uninstall]: connections that are already wrapped stay usable but no longer record.
  bool _active = true;

  /// Statements counted since the last [reset] (reads and writes).
  int get count => statements.length;

  /// How many of them read (`SELECT`, query cursors).
  int reads = 0;

  /// How many of them wrote or changed something (`INSERT`, `UPDATE`, `DELETE`, `execute`, batches).
  int writes = 0;

  /// The statements, in order: `query: SELECT …`, `execute: …`, `insert: <table>` / `update: <table>` /
  /// `delete: <table>` for the helpers that take a table, `batch: …` for the operations of a batch.
  final List<String> statements = [];

  /// Starts counting the connections opened from now on. A counter that is already installed is replaced.
  static FluentStatementCounter install() => _installed = FluentStatementCounter._();

  /// Hands [db], a connection the library just opened, to the installed counter: the connection itself when none is.
  @internal
  static Database track(Database db) => _installed == null ? db : _CountingDatabase(db, _installed!);

  /// Starts counting from zero.
  void reset() {
    reads = 0;
    writes = 0;
    statements.clear();
  }

  /// Stops counting: new connections are no longer wrapped and the ones already wrapped stop recording into this
  /// object (the numbers and [statements] stay as they were). Calling it again does nothing.
  void uninstall() {
    _active = false;
    if (identical(_installed, this)) _installed = null;
  }

  void _read(String what) {
    if (!_active) return;
    reads++;
    statements.add('query: $what');
  }

  void _write(String kind, String what) {
    if (!_active) return;
    writes++;
    statements.add('$kind: $what');
  }

  /// A raw statement of `execute` (or a batch): counted as a read when it only reads (`SELECT`, `EXPLAIN`, `VALUES`,
  /// a `PRAGMA` that sets nothing, a `WITH` without a write), else as a write; recorded as `[kind]: sql` either way.
  void _raw(String kind, String sql) {
    if (!_isRead(sql)) {
      _write(kind, sql);
      return;
    }
    if (!_active) return;
    reads++;
    statements.add('$kind: $sql');
  }

  static final RegExp _leading = RegExp(r'^(?:\s+|--[^\n]*(?:\n|$)|/\*[\s\S]*?\*/)*', caseSensitive: false);
  static final RegExp _firstWord = RegExp(r'^[a-z]+', caseSensitive: false);
  static final RegExp _writeWord = RegExp(r'\b(INSERT|UPDATE|DELETE|REPLACE)\b', caseSensitive: false);

  static bool _isRead(String sql) {
    final String body = sql.substring(_leading.firstMatch(sql)?.end ?? 0);
    final String word = (_firstWord.firstMatch(body)?.group(0) ?? '').toUpperCase();
    return switch (word) {
      'SELECT' || 'EXPLAIN' || 'VALUES' => true,
      'PRAGMA' => !body.contains('='),
      'WITH' => !_writeWord.hasMatch(body),
      _ => false,
    };
  }
}

/// The statements of one executor (a database or a transaction), counted, then passed on.
mixin _CountingExecutor implements DatabaseExecutor {
  DatabaseExecutor get inner;
  FluentStatementCounter get counter;

  @override
  Future<void> execute(String sql, [List<Object?>? arguments]) {
    counter._raw('execute', sql);
    return inner.execute(sql, arguments);
  }

  @override
  Future<int> rawInsert(String sql, [List<Object?>? arguments]) {
    counter._write('execute', sql);
    return inner.rawInsert(sql, arguments);
  }

  @override
  Future<int> insert(String table, Map<String, Object?> values, {String? nullColumnHack, ConflictAlgorithm? conflictAlgorithm}) {
    counter._write('insert', table);
    return inner.insert(table, values, nullColumnHack: nullColumnHack, conflictAlgorithm: conflictAlgorithm);
  }

  @override
  Future<List<Map<String, Object?>>> query(String table, {bool? distinct, List<String>? columns, String? where, List<Object?>? whereArgs, String? groupBy, String? having, String? orderBy, int? limit, int? offset}) {
    counter._read(where == null ? table : '$table WHERE $where');
    return inner.query(table, distinct: distinct, columns: columns, where: where, whereArgs: whereArgs, groupBy: groupBy, having: having, orderBy: orderBy, limit: limit, offset: offset);
  }

  @override
  Future<List<Map<String, Object?>>> rawQuery(String sql, [List<Object?>? arguments]) {
    counter._read(sql);
    return inner.rawQuery(sql, arguments);
  }

  @override
  Future<QueryCursor> rawQueryCursor(String sql, List<Object?>? arguments, {int? bufferSize}) {
    counter._read(sql);
    return inner.rawQueryCursor(sql, arguments, bufferSize: bufferSize);
  }

  @override
  Future<QueryCursor> queryCursor(String table, {bool? distinct, List<String>? columns, String? where, List<Object?>? whereArgs, String? groupBy, String? having, String? orderBy, int? limit, int? offset, int? bufferSize}) {
    counter._read(where == null ? table : '$table WHERE $where');
    return inner.queryCursor(table, distinct: distinct, columns: columns, where: where, whereArgs: whereArgs, groupBy: groupBy, having: having, orderBy: orderBy, limit: limit, offset: offset, bufferSize: bufferSize);
  }

  @override
  Future<int> rawUpdate(String sql, [List<Object?>? arguments]) {
    counter._write('execute', sql);
    return inner.rawUpdate(sql, arguments);
  }

  @override
  Future<int> update(String table, Map<String, Object?> values, {String? where, List<Object?>? whereArgs, ConflictAlgorithm? conflictAlgorithm}) {
    counter._write('update', table);
    return inner.update(table, values, where: where, whereArgs: whereArgs, conflictAlgorithm: conflictAlgorithm);
  }

  @override
  Future<int> rawDelete(String sql, [List<Object?>? arguments]) {
    counter._write('execute', sql);
    return inner.rawDelete(sql, arguments);
  }

  @override
  Future<int> delete(String table, {String? where, List<Object?>? whereArgs}) {
    counter._write('delete', table);
    return inner.delete(table, where: where, whereArgs: whereArgs);
  }

  @override
  Batch batch() => _CountingBatch(inner.batch(), counter);
}

class _CountingTransaction with _CountingExecutor implements Transaction {
  _CountingTransaction(this.inner, this.counter, this._database);

  @override
  final Transaction inner;
  @override
  final FluentStatementCounter counter;
  final Database _database;

  /// sqflite's own mark of a transaction SQLite ended itself, passed on for the rollback guard
  /// (`FluentTransactionScope.sqliteEnded` reads it dynamically: every wrapper of a transaction must have it).
  // ignore: avoid_dynamic_calls
  Object? get closed => (inner as dynamic).closed;

  /// The counting connection, so statements sent through `txn.database` are counted too.
  @override
  Database get database => _database;
}

class _CountingDatabase with _CountingExecutor implements Database {
  _CountingDatabase(this.inner, this.counter);

  @override
  final Database inner;
  @override
  final FluentStatementCounter counter;

  @override
  Database get database => this;

  @override
  String get path => inner.path;

  @override
  bool get isOpen => inner.isOpen;

  @override
  Future<void> close() => inner.close();

  /// sqflite sends BEGIN and COMMIT / ROLLBACK itself: they are statements too (a merged save is cheaper by them).
  /// BEGIN counts when it has succeeded (the action starts); a transaction that never began counts nothing.
  Future<T> _counted<T>(Future<T> Function(void Function() began) run) async {
    bool begun = false;
    void began() {
      begun = true;
      counter._write('execute', 'BEGIN');
    }

    try {
      final T result = await run(began);
      if (begun) counter._write('execute', 'COMMIT');
      return result;
    } catch (_) {
      if (begun) counter._write('execute', 'ROLLBACK');
      rethrow;
    }
  }

  @override
  Future<T> transaction<T>(Future<T> Function(Transaction txn) action, {bool? exclusive}) => _counted(
    (void Function() began) => inner.transaction((Transaction txn) {
      began();
      return action(_CountingTransaction(txn, counter, this));
    }, exclusive: exclusive),
  );

  @override
  Future<T> readTransaction<T>(Future<T> Function(Transaction txn) action) => _counted(
    (void Function() began) => inner.readTransaction((Transaction txn) {
      began();
      return action(_CountingTransaction(txn, counter, this));
    }),
  );

  @override
  // ignore: deprecated_member_use
  Future<T> devInvokeMethod<T>(String method, [Object? arguments]) => inner.devInvokeMethod<T>(method, arguments);

  @override
  // ignore: deprecated_member_use
  Future<T> devInvokeSqlMethod<T>(String method, String sql, [List<Object?>? arguments]) => inner.devInvokeSqlMethod<T>(method, sql, arguments);
}

/// A batch: each operation counts when it is added (a batch that is never committed is rare and still shows what the
/// code built).
class _CountingBatch implements Batch {
  _CountingBatch(this._inner, this._counter);

  final Batch _inner;
  final FluentStatementCounter _counter;

  @override
  int get length => _inner.length;

  @override
  Future<List<Object?>> commit({bool? exclusive, bool? noResult, bool? continueOnError}) => _inner.commit(exclusive: exclusive, noResult: noResult, continueOnError: continueOnError);

  @override
  Future<List<Object?>> apply({bool? noResult, bool? continueOnError}) => _inner.apply(noResult: noResult, continueOnError: continueOnError);

  @override
  void rawInsert(String sql, [List<Object?>? arguments]) {
    _counter._write('batch', sql);
    _inner.rawInsert(sql, arguments);
  }

  @override
  void insert(String table, Map<String, Object?> values, {String? nullColumnHack, ConflictAlgorithm? conflictAlgorithm}) {
    _counter._write('batch', 'insert $table');
    _inner.insert(table, values, nullColumnHack: nullColumnHack, conflictAlgorithm: conflictAlgorithm);
  }

  @override
  void rawUpdate(String sql, [List<Object?>? arguments]) {
    _counter._write('batch', sql);
    _inner.rawUpdate(sql, arguments);
  }

  @override
  void update(String table, Map<String, Object?> values, {String? where, List<Object?>? whereArgs, ConflictAlgorithm? conflictAlgorithm}) {
    _counter._write('batch', 'update $table');
    _inner.update(table, values, where: where, whereArgs: whereArgs, conflictAlgorithm: conflictAlgorithm);
  }

  @override
  void rawDelete(String sql, [List<Object?>? arguments]) {
    _counter._write('batch', sql);
    _inner.rawDelete(sql, arguments);
  }

  @override
  void delete(String table, {String? where, List<Object?>? whereArgs}) {
    _counter._write('batch', 'delete $table');
    _inner.delete(table, where: where, whereArgs: whereArgs);
  }

  @override
  void execute(String sql, [List<Object?>? arguments]) {
    _counter._raw('batch', sql);
    _inner.execute(sql, arguments);
  }

  @override
  void query(String table, {bool? distinct, List<String>? columns, String? where, List<Object?>? whereArgs, String? groupBy, String? having, String? orderBy, int? limit, int? offset}) {
    _counter._write('batch', 'query $table');
    _inner.query(table, distinct: distinct, columns: columns, where: where, whereArgs: whereArgs, groupBy: groupBy, having: having, orderBy: orderBy, limit: limit, offset: offset);
  }

  @override
  void rawQuery(String sql, [List<Object?>? arguments]) {
    _counter._write('batch', sql);
    _inner.rawQuery(sql, arguments);
  }
}
