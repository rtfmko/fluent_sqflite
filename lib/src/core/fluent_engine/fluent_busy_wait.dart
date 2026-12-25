// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../fluent_sqflite_internal.dart';

/// The one way the library waits for a database file that another connection (a background worker, another isolate
/// or process) holds: `SQLITE_BUSY`.
///
/// SQLite itself only waits a short [nativeTimeout] (`PRAGMA busy_timeout`, set on every connection of the library);
/// the longer wait is a loop here: a call that fails busy before it started anything is tried again after a short
/// sleep (10 ms, doubling up to 200 ms). A long native wait is not safe: on Android the native wait blocks the
/// plugin's worker thread, and a lock holder in the same process (a worker isolate) can only commit after that wait
/// ended, so the wait always ran out; the FFI isolate of the desktop is blocked the same way. Short native waits keep
/// the thread free for the holder's `COMMIT`.
///
/// One operation ([run]: the open of a connection with all its statements, one transaction, one statement outside a
/// transaction) has one deadline, the database's `FluentDbConfig.busyTimeout`: `null` waits as long as it takes,
/// a duration is the total wait of that operation, then the call fails with the last busy error (the callers make it
/// a typed `databaseBusy`); `Duration.zero` tries once. A long wait is never silent: a `databaseLocked` warning
/// after [firstWarning], then every [warningEvery], once each per operation. A background worker never waits past
/// its run budget ([workerDeadline]; storing an answer has a small reserve, [storing]), and without `busyTimeout` never longer than [workerLimit]: it gives way to the
/// app (`skipped: appActive`).
///
/// No wait outlives its database: [cancel] (`FluentDb.close`, `restart`, `deleteDatabases`, closing one database)
/// wakes every waiter of the database at once with a [FluentCancelledException]; a call that meets a busy file while
/// its database closes fails the same way instead of starting to wait. A file that is no database of `FluentDb` (the
/// secrets store, [apart]) is not touched by a cancel of all databases.
@internal
final class FluentBusyWait {
  FluentBusyWait._(this.key, this.limit, this.path, this._isOpen, this._cancelsWaitsOnly) : _startedAt = FluentClock.millis;

  /// The native `PRAGMA busy_timeout` of every connection of the library (see the class comment for why it is short).
  static const Duration nativeTimeout = Duration(milliseconds: 100);

  /// The first sleep between two tries; it doubles up to [maxPause].
  static const Duration firstPause = Duration(milliseconds: 10);

  /// The longest sleep between two tries.
  static const Duration maxPause = Duration(milliseconds: 200);

  /// How long an operation waits before the first `databaseLocked` warning.
  static const Duration firstWarning = Duration(seconds: 5);

  /// How often the warning repeats while the operation keeps waiting.
  static const Duration warningEvery = Duration(seconds: 30);

  /// The longest wait of a background worker whose database has no `busyTimeout` (a shorter run budget cuts it; a
  /// worker never waits without a limit: the app holding the file comes first).
  static const Duration workerLimit = Duration(seconds: 3);

  /// Tests only (set by `fluent_sqflite_test`): the longest wait of any operation, so a test that meets a lock nobody
  /// releases fails with a typed error instead of hanging. A test of the unlimited wait sets it to `null`.
  static Duration? testCap;

  /// The end of the running background worker's budget ([FluentClock.millis]), or `null`: no worker wait goes past it.
  static int? workerDeadline;

  /// How long a worker whose budget is over may still wait for a busy file to store what the server already answered,
  /// and to give its claim back ([storing]): without it the entries would be sent again.
  static const Duration workerReserve = Duration(seconds: 2);

  static int _storing = 0;

  /// Runs [store], the storing of an answer the server gave: its waits may take [workerReserve] whatever is left of the worker's budget.
  static Future<R> storing<R>(Future<R> Function() store) async {
    _storing++;
    try {
      return await store();
    } finally {
      _storing--;
    }
  }

  /// The native `busy_timeout` for a database whose operations wait at most [limit]: [nativeTimeout], or [limit]
  /// when it is shorter (`Duration.zero`: SQLite does not wait at all).
  static Duration nativeTimeoutFor(Duration? limit) => limit != null && limit < nativeTimeout ? limit : nativeTimeout;

  static final Object _zoneKey = Object();

  /// The operations running now, by database key.
  static final Map<String, Set<FluentBusyWait>> _live = {};

  /// Database keys being closed ([cancel]); `*` stands for all of them.
  static final Set<String> _closing = {};

  /// Spaces being closed ([cancelSpace]; `''`: the app).
  static final Set<String> _closingSpaces = {};

  /// The keys of files that live apart from the databases of `FluentDb`: closing all of them does not stop these waits.
  static final Set<String> apart = {};

  /// The database (its name, or the file name of a connection of its own) the operation belongs to.
  final String key;

  /// The configured total wait of the operation (`null`: no limit).
  final Duration? limit;

  /// The database file, for the signal that tells a background worker to give way; `null` in memory.
  final String? path;

  final int _startedAt;

  /// The open of a connection: its statements share the deadline ([retry]).
  final bool _isOpen;

  /// A cancel stops a wait of this operation, never a step that meets a free file (a read-only open: see
  /// `openConnection`). Such a connection is closed by whoever asked for it once it sees its database closing.
  final bool _cancelsWaitsOnly;
  Duration _slept = Duration.zero;
  Duration _nextWarning = firstWarning;
  bool _done = false;
  File? _signal;
  FluentCancelledException? _cancelled;
  Completer<void>? _wake;
  Timer? _timer;

  /// Operations running now (all databases, or the one of [key]); tests check that none is left behind.
  @visibleForTesting
  static int liveCount([String? key]) => key == null ? _live.values.fold(0, (n, s) => n + s.length) : _live[key]?.length ?? 0;

  /// Runs [attempt], one operation of database [key] with the total wait [limit], and tries it again while it fails
  /// busy before it [started] anything (a transaction calls `started` when its body runs: nothing that started is
  /// ever repeated). [what] names the call in the warning. With [isOpen] (the open of a connection) the statements
  /// of the open run through [retry] within the same deadline.
  static Future<R> run<R>(String key, Duration? limit, Future<R> Function(void Function() started) attempt, {String? path, String what = 'call', bool isOpen = false, bool cancelsWaitsOnly = false}) {
    final FluentBusyWait op = FluentBusyWait._(key, limit, path == inMemoryDatabasePath ? null : path, isOpen, cancelsWaitsOnly);
    (_live[key] ??= {}).add(op);
    return runZoned(() => op._loop(attempt, what), zoneValues: {_zoneKey: op}).whenComplete(op._end);
  }

  /// Runs [step] of the open running now ([run] with `isOpen`), tried again within its deadline; runs it as it is
  /// outside an open.
  static Future<T> retry<T>(Future<T> Function() step) {
    final FluentBusyWait? current = Zone.current[_zoneKey] as FluentBusyWait?;
    if (current == null || current._done || !current._isOpen) return step();
    return current._loop((_) => step(), 'open');
  }

  /// Stops the waits of database [key] (of every database when `null`): each waiter fails at once with a
  /// [FluentCancelledException], and calls of it that meet a busy file fail the same way until [closed] is called.
  static void cancel([String? key]) {
    _closing.add(key ?? '*');
    for (final FluentBusyWait op in [for (final MapEntry<String, Set<FluentBusyWait>> e in _live.entries) if (key == null ? !apart.contains(e.key) : e.key == key) ...e.value]) {
      op._cancel();
    }
  }

  /// [cancel] for every database of [space] (`''`: the app); the waits of other spaces go on. Ends with [closedSpace].
  static void cancelSpace(String space) {
    _closingSpaces.add(space);
    for (final FluentBusyWait op in [for (final MapEntry<String, Set<FluentBusyWait>> e in _live.entries) if (!apart.contains(e.key) && fluentSpaceOf(e.key) == space) ...e.value]) {
      op._cancel();
    }
  }

  /// The close of [space] is over ([closed]).
  static void closedSpace(String space) {
    _closingSpaces.remove(space);
    _closing.removeWhere((key) => key != '*' && fluentSpaceOf(key) == space);
  }

  /// The close of database [key] (of all when `null`) is over: later calls wait again like before (an open after it).
  static void closed([String? key]) {
    if (key == null) {
      _closing.clear();
      _closingSpaces.clear();
    } else {
      _closing.remove(key);
    }
  }

  /// Wraps [db], a connection of database [key] the library just opened: every call it makes outside a transaction,
  /// and the start of every transaction and batch, waits through [run] with the total wait [limit]. [silentWindow]: its
  /// reads are checked for rows the platform lost ([FluentSilentWindow]), also in memory, where nothing is ever busy.
  static Database wrap(Database db, String key, Duration? limit, {bool silentWindow = false}) =>
      db.path == inMemoryDatabasePath && !silentWindow ? db : _FluentBusyDatabase(db, key, limit, silentWindow: silentWindow);

  /// The sqflite connection under [db] (tests that talk to the native connection directly).
  @visibleForTesting
  static Database unwrap(Database db) => db is _FluentBusyDatabase ? db._db : db;

  /// The typed error of an operation of [dbName] that stayed busy: the configured wait ran out, or SQLite refused a
  /// write inside a transaction that already started (a `COMMIT` of a rollback journal, a snapshot that went stale),
  /// which is never tried again (it would repeat the transaction's work). Nothing of it was written.
  static FluentQueryException busyError(String dbName, DatabaseException e, StackTrace stackTrace, {String what = 'The call'}) {
    final Duration? limit = FluentEngine().dbConfig(dbName)?.busyTimeout;
    return FluentQueryException(
      '$what on database "$dbName" failed: another connection held the database file',
      code: FluentErrorCode.databaseBusy,
      hint: 'Another connection (a background worker, another isolate or process) held the write lock '
          '${limit == null ? 'while this transaction needed it' : 'longer than FluentDbConfig.busyTimeout (${limit.inMilliseconds} ms)'}. '
          'Nothing was written: try again (it is transient). If it repeats, look for a transaction that never ends in the '
          'other connection${limit == null ? '' : ', or raise busyTimeout (null waits as long as it takes)'}.',
      cause: e,
      stackTrace: stackTrace,
    );
  }

  /// The effective total wait: [limit], cut to the worker's budget in a background worker and to [testCap] in tests.
  Duration? get _limit {
    Duration? l = limit;
    if (FluentLifecycleHooks.workerMode) {
      final int? end = workerDeadline;
      Duration worker = l ?? workerLimit;
      if (end != null) {
        final Duration budget = Duration(milliseconds: math.max(end - _startedAt, _storing > 0 ? workerReserve.inMilliseconds : 0));
        if (budget < worker) worker = budget.isNegative ? Duration.zero : budget;
      }
      l = worker;
    }
    final Duration? cap = testCap;
    if (cap != null && (l == null || cap < l)) l = cap;
    return l;
  }

  /// How long the operation has waited: the library's clock (a test moves it), at least the sleeps asked for (a test
  /// that replaces [fluentBusySleep] still reaches the deadline).
  Duration get _elapsed {
    final Duration clock = Duration(milliseconds: FluentClock.millis - _startedAt);
    return clock > _slept ? clock : _slept;
  }

  bool get _closingNow =>
      _closing.contains(key) || (!apart.contains(key) && (_closing.contains('*') || (_closingSpaces.isNotEmpty && _closingSpaces.contains(fluentSpaceOf(key)))));

  Future<R> _loop<R>(Future<R> Function(void Function() started) attempt, String what) async {
    bool began = false;
    for (int i = 0;; i++) {
      if (!_cancelsWaitsOnly) _throwIfCancelled(null);
      try {
        return await attempt(() => began = true);
      } on DatabaseException catch (e) {
        if (began || !fluentIsBusy(e)) rethrow;
        if (_closingNow) _cancel();
        _throwIfCancelled(e);
        final Duration? limit = _limit;
        final Duration elapsed = _elapsed;
        final Duration? left = limit == null ? null : limit - elapsed;
        if (left != null && left <= Duration.zero) {
          FluentLog.debug('Database "$key" stayed locked by another connection for ${elapsed.inMilliseconds} ms; the $what fails', tag: 'FluentDb:busy');
          rethrow;
        }
        _signalApp();
        _warnIfDue(what, elapsed);
        final Duration pause = i >= 5 ? maxPause : firstPause * (1 << i);
        await _sleep(left != null && left < pause ? left : pause);
      }
    }
  }

  /// Leaves a mark next to the file (the app waits, not a worker): a worker gives way before its next call.
  void _signalApp() {
    final String? file = path;
    if (_signal != null || file == null || FluentLifecycleHooks.workerMode) return;
    try {
      _signal = File(fluentAppWaitingSignal(file))..writeAsStringSync('${FluentClock.millis}');
    } catch (_) {
      // no file system access: nothing to signal
    }
  }

  void _warnIfDue(String what, Duration elapsed) {
    if (elapsed < _nextWarning) return;
    while (_nextWarning <= elapsed) {
      _nextWarning += warningEvery;
    }
    FluentLog.issue(
      FluentIssueKind.databaseLocked,
      'Database "$key" is held by another connection (a background worker? another isolate or process?); a $what has waited ${elapsed.inSeconds} s for it.',
      database: key,
      subject: what,
      tag: 'FluentDb:busy',
      hint: 'The call goes on as soon as the other connection ends its transaction. Look for a transaction that does not end '
          '(a worker that hangs, a debugger stopped inside a transaction). To fail instead of waiting, set '
          'FluentDbConfig(busyTimeout: ...): the call then fails with databaseBusy after that time.',
      context: {'waitedMs': elapsed.inMilliseconds},
    );
  }

  Future<void> _sleep(Duration d) async {
    _slept += d;
    final Completer<void> wake = _wake = Completer<void>();
    if (identical(fluentBusySleep, _realBusySleep)) {
      _timer = Timer(d, () {
        if (!wake.isCompleted) wake.complete();
      });
    } else {
      unawaited(fluentBusySleep(d).then((_) {
        if (!wake.isCompleted) wake.complete();
      }, onError: (Object e, StackTrace s) {
        if (!wake.isCompleted) wake.completeError(e, s);
      }));
    }
    try {
      await wake.future;
    } finally {
      _timer?.cancel();
      _timer = null;
      _wake = null;
    }
    _throwIfCancelled(null);
  }

  void _cancel() {
    _cancelled ??= FluentCancelledException(
      'Database "$key" was closed while a call waited for another connection to release it; the call did not run',
      hint: 'Nothing of the call was written. Run it again once the database is open (FluentDb.init / FluentDb.restart / signIn).',
    );
    _timer?.cancel();
    _timer = null;
    final Completer<void>? wake = _wake;
    if (wake != null && !wake.isCompleted) wake.complete();
  }

  void _throwIfCancelled(Object? cause) {
    final FluentCancelledException? c = _cancelled;
    if (c == null) return;
    throw FluentCancelledException(c.message, hint: c.hint, cause: cause);
  }

  void _end() {
    _done = true;
    _timer?.cancel();
    final Set<FluentBusyWait>? ops = _live[key];
    ops?.remove(this);
    if (ops != null && ops.isEmpty) _live.remove(key);
    try {
      if (_signal?.existsSync() ?? false) _signal!.deleteSync();
    } catch (_) {}
  }
}

Future<void> _realBusySleep(Duration d) => Future<void>.delayed(d);

/// How [FluentBusyWait] sleeps between two tries. Tests replace it to record the sleeps (and move the clock) without
/// taking the time; the real one is a timer that a close cancels at once.
@visibleForTesting
Future<void> Function(Duration) fluentBusySleep = _realBusySleep;

/// The statements of a connection or transaction of [_FluentBusyDatabase], passed on through [_call].
mixin _FluentBusyExecutor implements DatabaseExecutor {
  DatabaseExecutor get _inner;

  /// Runs one call: through the busy wait on the connection, as it is in a transaction.
  Future<T> _call<T>(String what, Future<T> Function() call);

  /// Whether the results of reads are checked for rows the platform lost ([FluentSilentWindow]).
  bool get silentWindow;

  @override
  Future<void> execute(String sql, [List<Object?>? arguments]) => _call('statement', () => _inner.execute(sql, arguments));

  @override
  Future<int> rawInsert(String sql, [List<Object?>? arguments]) => _call('write', () => _inner.rawInsert(sql, arguments));

  @override
  Future<int> insert(String table, Map<String, Object?> values, {String? nullColumnHack, ConflictAlgorithm? conflictAlgorithm}) =>
      _call('write', () => _inner.insert(table, values, nullColumnHack: nullColumnHack, conflictAlgorithm: conflictAlgorithm));

  @override
  Future<List<Map<String, Object?>>> query(String table, {bool? distinct, List<String>? columns, String? where, List<Object?>? whereArgs, String? groupBy, String? having, String? orderBy, int? limit, int? offset}) => _call('read', () async {
    final List<Map<String, Object?>> rows = await _inner.query(table, distinct: distinct, columns: columns, where: where, whereArgs: whereArgs, groupBy: groupBy, having: having, orderBy: orderBy, limit: limit, offset: offset);
    return silentWindow ? FluentSilentWindow.check(_inner, rows, FluentSilentWindow.sqlOf(table, distinct: distinct, columns: columns, where: where, groupBy: groupBy, having: having, orderBy: orderBy, limit: limit, offset: offset), whereArgs) : rows;
  });

  @override
  Future<List<Map<String, Object?>>> rawQuery(String sql, [List<Object?>? arguments]) => _call('read', () async {
    final List<Map<String, Object?>> rows = await _inner.rawQuery(sql, arguments);
    return silentWindow ? FluentSilentWindow.check(_inner, rows, sql, arguments) : rows;
  });

  @override
  Future<QueryCursor> rawQueryCursor(String sql, List<Object?>? arguments, {int? bufferSize}) => _call('read', () async {
    final QueryCursor cursor = await _inner.rawQueryCursor(sql, arguments, bufferSize: bufferSize);
    return silentWindow ? _FluentCheckedCursor(cursor, _inner, sql, arguments) : cursor;
  });

  @override
  Future<QueryCursor> queryCursor(String table, {bool? distinct, List<String>? columns, String? where, List<Object?>? whereArgs, String? groupBy, String? having, String? orderBy, int? limit, int? offset, int? bufferSize}) => _call('read', () async {
    final QueryCursor cursor = await _inner.queryCursor(table, distinct: distinct, columns: columns, where: where, whereArgs: whereArgs, groupBy: groupBy, having: having, orderBy: orderBy, limit: limit, offset: offset, bufferSize: bufferSize);
    return silentWindow ? _FluentCheckedCursor(cursor, _inner, FluentSilentWindow.sqlOf(table, distinct: distinct, columns: columns, where: where, groupBy: groupBy, having: having, orderBy: orderBy, limit: limit, offset: offset), whereArgs) : cursor;
  });

  @override
  Future<int> rawUpdate(String sql, [List<Object?>? arguments]) => _call('write', () => _inner.rawUpdate(sql, arguments));

  @override
  Future<int> update(String table, Map<String, Object?> values, {String? where, List<Object?>? whereArgs, ConflictAlgorithm? conflictAlgorithm}) =>
      _call('write', () => _inner.update(table, values, where: where, whereArgs: whereArgs, conflictAlgorithm: conflictAlgorithm));

  @override
  Future<int> rawDelete(String sql, [List<Object?>? arguments]) => _call('write', () => _inner.rawDelete(sql, arguments));

  @override
  Future<int> delete(String table, {String? where, List<Object?>? whereArgs}) => _call('write', () => _inner.delete(table, where: where, whereArgs: whereArgs));
}

/// A connection of the library that waits for a busy file ([FluentBusyWait]): a statement outside a transaction is
/// tried again (SQLite did nothing when it answered busy); a transaction is tried again only while its body has not
/// started (`BEGIN IMMEDIATE` was refused), never after; a batch's commit is tried again as a whole (sqflite rolls the
/// batch back when any part of it fails).
final class _FluentBusyDatabase with _FluentBusyExecutor implements Database {
  _FluentBusyDatabase(this._db, this._key, this._limit, {this.silentWindow = false});

  @override
  final bool silentWindow;

  final Database _db;
  final String _key;
  final Duration? _limit;

  @override
  DatabaseExecutor get _inner => _db;

  @override
  Future<T> _call<T>(String what, Future<T> Function() call) => FluentBusyWait.run(_key, _limit, (_) => call(), path: _db.path, what: what);

  @override
  Database get database => this;

  @override
  String get path => _db.path;

  @override
  bool get isOpen => _db.isOpen;

  @override
  Future<void> close() => _db.close();

  @override
  Future<T> transaction<T>(Future<T> Function(Transaction txn) action, {bool? exclusive}) => FluentBusyWait.run(
    _key,
    _limit,
    (started) => _db.transaction((Transaction txn) {
      started();
      return action(_FluentBusyTxn(txn, this));
    }, exclusive: exclusive),
    path: _db.path,
    what: 'transaction',
  );

  @override
  Future<T> readTransaction<T>(Future<T> Function(Transaction txn) action) => FluentBusyWait.run(
    _key,
    _limit,
    (started) => _db.readTransaction((Transaction txn) {
      started();
      return action(_FluentBusyTxn(txn, this));
    }),
    path: _db.path,
    what: 'read',
  );

  @override
  Batch batch() => _FluentBusyBatch(_db.batch(), this);

  @override
  // ignore: deprecated_member_use
  Future<T> devInvokeMethod<T>(String method, [Object? arguments]) => _db.devInvokeMethod<T>(method, arguments);

  @override
  // ignore: deprecated_member_use
  Future<T> devInvokeSqlMethod<T>(String method, String sql, [List<Object?>? arguments]) => _db.devInvokeSqlMethod<T>(method, sql, arguments);
}

/// A transaction of a [_FluentBusyDatabase]: its statements run as they are (the transaction holds the lock), and its
/// [database] is the waiting connection (code that keys caches by connection sees one object).
final class _FluentBusyTxn with _FluentBusyExecutor implements Transaction {
  _FluentBusyTxn(this._txn, this._database);

  final Transaction _txn;
  final _FluentBusyDatabase _database;

  @override
  DatabaseExecutor get _inner => _txn;

  @override
  bool get silentWindow => _database.silentWindow;

  @override
  Future<T> _call<T>(String what, Future<T> Function() call) => call();

  @override
  Database get database => _database;

  /// sqflite's own mark of a transaction SQLite ended itself, passed on for the rollback guard
  /// (`FluentTransactionScope.sqliteEnded` reads it dynamically: every wrapper of a transaction must have it).
  // ignore: avoid_dynamic_calls
  Object? get closed => (_txn as dynamic).closed;

  @override
  Batch batch() => silentWindow ? _FluentBusyBatch(_txn.batch(), this) : _txn.batch();
}

/// A batch of a [_FluentBusyDatabase]: [commit] runs in a transaction of its own, so it is tried again as a whole
/// while the file is busy; [apply] runs in the open transaction as it is. Where the platform loses big rows
/// ([FluentSilentWindow]) a batch of a transaction is wrapped too, and the results of the queries are checked.
final class _FluentBusyBatch implements Batch {
  _FluentBusyBatch(this._batch, this._ex);

  final Batch _batch;
  final _FluentBusyExecutor _ex;

  /// The queries to check, by their place in the batch.
  final Map<int, ({String sql, List<Object?>? arguments})> _reads = {};

  Future<List<Object?>> _checked(List<Object?> results) async {
    for (final MapEntry<int, ({String sql, List<Object?>? arguments})> read in _reads.entries) {
      // no results asked for (`noResult`), or an error kept by `continueOnError`
      if (read.key >= results.length) break;
      final Object? rows = results[read.key];
      if (rows is List<Map<String, Object?>>) await FluentSilentWindow.check(_ex._inner, rows, read.value.sql, read.value.arguments);
    }
    return results;
  }

  @override
  int get length => _batch.length;

  @override
  Future<List<Object?>> commit({bool? exclusive, bool? noResult, bool? continueOnError}) =>
      _ex._call('batch', () => _batch.commit(exclusive: exclusive, noResult: noResult, continueOnError: continueOnError)).then(_checked);

  @override
  Future<List<Object?>> apply({bool? noResult, bool? continueOnError}) => _batch.apply(noResult: noResult, continueOnError: continueOnError).then(_checked);

  @override
  void rawInsert(String sql, [List<Object?>? arguments]) => _batch.rawInsert(sql, arguments);

  @override
  void insert(String table, Map<String, Object?> values, {String? nullColumnHack, ConflictAlgorithm? conflictAlgorithm}) =>
      _batch.insert(table, values, nullColumnHack: nullColumnHack, conflictAlgorithm: conflictAlgorithm);

  @override
  void rawUpdate(String sql, [List<Object?>? arguments]) => _batch.rawUpdate(sql, arguments);

  @override
  void update(String table, Map<String, Object?> values, {String? where, List<Object?>? whereArgs, ConflictAlgorithm? conflictAlgorithm}) =>
      _batch.update(table, values, where: where, whereArgs: whereArgs, conflictAlgorithm: conflictAlgorithm);

  @override
  void rawDelete(String sql, [List<Object?>? arguments]) => _batch.rawDelete(sql, arguments);

  @override
  void delete(String table, {String? where, List<Object?>? whereArgs}) => _batch.delete(table, where: where, whereArgs: whereArgs);

  @override
  void execute(String sql, [List<Object?>? arguments]) => _batch.execute(sql, arguments);

  @override
  void query(String table, {bool? distinct, List<String>? columns, String? where, List<Object?>? whereArgs, String? groupBy, String? having, String? orderBy, int? limit, int? offset}) {
    if (_ex.silentWindow) _reads[_batch.length] = (sql: FluentSilentWindow.sqlOf(table, distinct: distinct, columns: columns, where: where, groupBy: groupBy, having: having, orderBy: orderBy, limit: limit, offset: offset), arguments: whereArgs);
    _batch.query(table, distinct: distinct, columns: columns, where: where, whereArgs: whereArgs, groupBy: groupBy, having: having, orderBy: orderBy, limit: limit, offset: offset);
  }

  @override
  void rawQuery(String sql, [List<Object?>? arguments]) {
    if (_ex.silentWindow) _reads[_batch.length] = (sql: sql, arguments: arguments);
    _batch.rawQuery(sql, arguments);
  }
}
