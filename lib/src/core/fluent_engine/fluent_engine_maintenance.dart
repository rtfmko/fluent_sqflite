// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../fluent_sqflite_internal.dart';

// Owns the work around the tasks: stats writes, change events, completing merged batches, clearing a database and the shutdown helpers.

extension _FluentEngineMaintenance on FluentEngine {
  bool get _hasStatsToWrite => FluentTableStatsTracker().dirtyDatabases.any(_persistStats.contains);

  bool _isIdle(String db) => (_queues[db]?.isEmpty ?? true) && (_activeReadsPerDb[db] ?? 0) == 0 && (_activeWritesPerDb[db] ?? 0) == 0;

  /// Writes the changed query costs of every database (only idle ones with [onlyIdle]) in one small transaction each.
  /// Changes of databases that are not written ([_persistStats]) are dropped.
  ///
  /// A flush while another one runs: an idle flush is skipped (the running one writes), a full flush waits for it and
  /// then writes what changed meanwhile, so the close never loses measurements nor races the running flush.
  Future<void> _flushStats({required bool onlyIdle}) async {
    while (_flushing != null) {
      if (onlyIdle) return;
      await _flushing;
    }
    if (onlyIdle && !_accepting) return;
    final Completer<void> flushing = Completer<void>();
    _flushing = flushing.future;
    try {
      await _writeStats(onlyIdle: onlyIdle);
    } finally {
      _flushing = null;
      flushing.complete();
      if (_accepting) _observe('flushStats', _maybeFlushStats); // a timer that fired during this flush was dropped: arm it again
    }
  }

  Future<void> _writeStats({required bool onlyIdle}) async {
    final FluentTableStatsTracker tracker = FluentTableStatsTracker();
    _lastStatsFlush = _nowMs;
    for (final String db in tracker.dirtyDatabases.toList()) {
      await _writeDbStats(db, tracker, onlyIdle: onlyIdle);
    }
  }

  /// Writes the changed query costs of [db] to its `__fluent_stats` table in one small transaction (not while it is
  /// busy with [onlyIdle]); changes of a database whose costs are not kept in the file are dropped.
  Future<void> _writeDbStats(String db, FluentTableStatsTracker tracker, {required bool onlyIdle}) async {
    final Database? database = _databases[db];
    if (!_persistStats.contains(db) || database == null || !database.isOpen) {
      tracker.takeChanges(db); // in-memory / read-only: kept in memory only
      return;
    }
    if (onlyIdle && !_isIdle(db)) return; // busy: the next flush
    final ({List<Map<String, Object?>> upserts, List<String> deletes}) changes = tracker.takeChanges(db);
    await FluentEngine.statsWriteGate?.call(db);
    try {
      await database.transaction((txn) async {
        final Batch batch = txn.batch();
        // Deletes first: a shape forgotten and measured again since the last flush is in both lists, and its
        // current row must win.
        for (final String key in changes.deletes) {
          batch.delete(FluentTableStatsTracker.table, where: 'key = ?', whereArgs: [key]);
        }
        for (final Map<String, Object?> row in changes.upserts) {
          batch.insert(FluentTableStatsTracker.table, row, conflictAlgorithm: ConflictAlgorithm.replace);
        }
        await batch.commit(noResult: true);
      });
    } catch (e) {
      tracker.restoreChanges(db, changes);
      FluentLog.debug('Query stats of "$db" not saved, retried later: $e', tag: 'FluentEngine:stats');
    }
  }

  /// Runs a started [task] (no time limit) and completes its caller(s).
  ///
  /// 1. **Telemetry:** times the task for the cost model and the analyzer (which decides about slow-query hints).
  /// 2. **Change Propagation:** publishes change events on [_changeEventBus] (also for touched tables); a listener
  ///    that throws reports to its own zone and never fails the call.
  /// 3. **Errors** go to the caller (logged once by the provider call) and to the cost model.
  ///
  /// A merged batch completes every call with its own share of the result; when it fails, its calls run again one by
  /// one ([_runSeparately]), so only the failing call gets the error.
  Future<dynamic> _executeInMain(FluentTask task) async {
    final String tableName = task.table;

    if (_writeGroupTasks.remove(task)) return _executeWriteGroup(task.mergedTasks!);

    // A user transaction: its body runs here while the task holds the database's write slot.
    if (task.action == FluentDbAction.transaction) {
      try {
        final Object? result = await (task.data! as Future<Object?> Function())();
        _pendingRequests.remove(task.id)?.complete(result);
        return result;
      } catch (e, s) {
        _pendingRequests.remove(task.id)?.completeError(e, s);
        rethrow;
      }
    }

    final Stopwatch sw = Stopwatch()..start();
    if (task.action == FluentDbAction.clearDatabase) {
      try {
        _observe('forget', () => FluentTableStatsTracker().forget(db: task.dbName));
        final bool cleared = await _clearDatabase(task);
        _pendingRequests.remove(task.id)?.complete(cleared);
        return cleared;
      } catch (e, s) {
        _pendingRequests.remove(task.id)?.completeError(e, s); // the caller must never wait forever
        rethrow;
      }
    }

    final String? countKey = task.isBatched ? null : _countKeys.remove(task.id); // taken first: never left behind
    final FluentProvider provider;
    try {
      provider = FluentDbInternals.providerForTable(tableName, dbName: task.dbName);
    } catch (e) {
      _failTaskOrBatch(task, e);
      rethrow;
    }

    final List<FluentTouchedTable> touched = [];
    final dynamic result;
    try {
      if (countKey != null) {
        final ({Object? value, bool cached}) counted = await _cachedCount(countKey, task, () => FluentEngine.collectingTouched(touched, () => provider.internalExecute(task)));
        if (counted.cached) {
          // Served without SQL: not a run of the query (its cost model keeps the real cost).
          _pendingRequests.remove(task.id)?.complete(counted.value);
          return counted.value;
        }
        result = counted.value;
      } else {
        result = await FluentEngine.collectingTouched(touched, () => provider.internalExecute(task));
      }
    } catch (e, s) {
      if (task.isBatched) return _runSeparately(task, provider, e);
      // Logged once with its hint by the provider call (FluentProvider.internalExecute).
      FluentLog.debug('Task failed: ${e.runtimeType}', tag: 'FluentEngine:main_track', context: {'table': tableName, 'action': task.action.name});
      _failTaskOrBatch(task, e, s);
      rethrow;
    }

    // The work is committed: what follows (events, stats, hints) never runs the calls again, and every caller is
    // completed even when it fails.
    try {
      sw.stop();
      final int elapsedMs = sw.elapsedMilliseconds;

      _observe('onFinish', () => FluentAnalyzer().onFinish(task, provider, elapsedMs, result));
      if (elapsedMs >= FluentAnalyzer.slowReadMs) {
        FluentLog.debug('"${task.action.name}" on "$tableName" took $elapsedMs ms', tag: 'FluentEngine:main_track', context: {'batched': task.isBatched, 'depth': task.maxDepth});
      }

      if (task.isBatched) {
        _completeMerged(task, provider, result, elapsedMs);
        // Related tables changed by the whole batch: the tag only when every call shares it.
        final Set<Object?> tags = {for (final FluentTask part in task.mergedTasks!) part.tag};
        publishTouched(task, provider, touched, keepTag: tags.length == 1);
      } else {
        if (task.isStreamOp) publishChange(task, provider, result);
        publishTouched(task, provider, touched);
        if (task.action == FluentDbAction.clearTable) {
          _observe('forget', () => FluentTableStatsTracker().forget(db: task.dbName, table: tableName));
          _observe('record', () => FluentTableStatsTracker().record(task, elapsedMs));
        } else if (task.action == FluentDbAction.wipeAll) {
          _observe('forget', () => FluentTableStatsTracker().forget());
        } else {
          _observe('record', () => FluentTableStatsTracker().record(task, elapsedMs, rows: _rowsOf(result)));
        }
        _pendingRequests.remove(task.id)?.complete(result);
      }
    } catch (e, s) {
      FluentLog.report(
        FluentEngineException(
          'The bookkeeping after "${task.action.name}" on "$tableName" failed; the write itself is done.',
          hint: 'The data was written. This is a bug of fluent_sqflite or of a change listener; please report it with the cause.',
          cause: e,
          stackTrace: s,
        ),
        tag: 'FluentEngine:main_track',
      );
      if (task.isBatched) {
        for (final FluentTask part in task.mergedTasks!) {
          final Completer<dynamic>? c = _pendingRequests.remove(part.id);
          if (c != null && !c.isCompleted) c.completeError(FluentEngineException('The result of this call could not be handed back, but its write is done.', hint: 'Read the rows again to get their current state.', cause: e), s);
        }
      } else {
        final Completer<dynamic>? c = _pendingRequests.remove(task.id);
        if (c != null && !c.isCompleted) c.complete(result);
      }
    }
    return result;
  }

  /// Completes every call of a merged [batch] with its own share of [result] and publishes its own event.
  void _completeMerged(FluentTask batch, FluentProvider provider, Object? result, int elapsedMs) {
    final List<FluentTask> parts = batch.mergedTasks!;
    final bool lookups = batch.action == FluentDbAction.findById;
    final int total = lookups ? parts.length : math.max(1, batch.data is List ? (batch.data as List).length : 1);
    int offset = 0;
    for (int k = 0; k < parts.length; k++) {
      final FluentTask part = parts[k];
      final Object? partResult;
      if (batch.action == FluentDbAction.findById) {
        partResult = (result! as List)[k];
      } else {
        final int count = part.data is List ? (part.data as List).length : (part.data == null ? 0 : 1);
        partResult = (result! as List).sublist(offset, offset + count);
        offset += count;
      }
      if (part.isStreamOp) publishChange(part, provider, partResult);
      // The time is shared by item count (the tracker divides a write's time by its items again), so every row costs
      // the same whatever the size of its call; a lookup batch has one item per call.
      final int items = lookups ? 1 : (part.data is List ? (part.data as List).length : (part.data == null ? 0 : 1));
      _observe('record', () => FluentTableStatsTracker().record(part, (elapsedMs * items / total).round()));
      _pendingRequests.remove(part.id)?.complete(partResult);
    }
  }

  /// The number of rows a read returned (a list or a page), `null` for other results.
  static int? _rowsOf(Object? result) => switch (result) {
    final List<Object?> rows => rows.length,
    final FluentPage<FluentStorable> page => page.items.length,
    _ => null,
  };

  /// A merged [batch] failed: runs its calls one by one, so only the call that causes the error fails.
  Future<void> _runSeparately(FluentTask batch, FluentProvider provider, Object error) async {
    _splitBatches++;
    FluentLog.debug('Merged batch failed; running its calls one by one', tag: 'FluentEngine:batching', context: {'table': batch.table, 'calls': batch.mergedTasks!.length, 'error': error.runtimeType.toString()});
    for (final FluentTask part in batch.mergedTasks!) {
      final Stopwatch sw = Stopwatch()..start();
      try {
        final List<FluentTouchedTable> touched = [];
        final Object? result = await FluentEngine.collectingTouched(touched, () => provider.internalExecute(part));
        if (part.isStreamOp) publishChange(part, provider, result);
        publishTouched(part, provider, touched);
        _observe('record', () => FluentTableStatsTracker().record(part, sw.elapsedMilliseconds, rows: _rowsOf(result)));
        _pendingRequests.remove(part.id)?.complete(result);
      } catch (e, s) {
        _observe('recordFailure', () => FluentTableStatsTracker().recordFailure(part));
        _pendingRequests.remove(part.id)?.completeError(e, s);
      }
    }
  }

  /// Completes the caller(s) of [task] with [error].
  void _failTaskOrBatch(FluentTask task, Object error, [StackTrace? stackTrace]) {
    for (final FluentTask part in task.isBatched ? task.mergedTasks! : [task]) {
      _observe('recordFailure', () => FluentTableStatsTracker().recordFailure(part));
      _pendingRequests.remove(part.id)?.completeError(error, stackTrace);
    }
  }

  /// Empties every user table of the task's database in one transaction (rolled back on error).
  ///
  /// The tables come from `sqlite_master`, without SQLite's own and the `__fluent_*` tables. The rows are deleted
  /// directly, not through the providers (no soft delete, no per-row events). The sync bookkeeping
  /// (`__fluent_sync_state`, `__fluent_fetch_state`) is emptied too, so synced tables are pulled in full again.
  ///
  /// Returns `true` when the database was emptied, `false` when its connection is missing or closed.
  Future<bool> _clearDatabase(FluentTask task) async {
    final Database? db = _databases[task.dbName];

    if (db != null && db.isOpen) {
      try {
        await _clearTables(db, task.dbName);
      } on DatabaseException catch (e, s) {
        throw _clearError(task.dbName, e, s);
      }
      return true;
    }
    return false;
  }

  Future<void> _clearTables(Database db, String dbName) => db.transaction((txn) => _emptyTables(txn, dbName));

  /// Empties every user table and the sync bookkeeping through [txn] (see [_clearDatabase]).
  Future<void> _emptyTables(DatabaseExecutor txn, String dbName) => FluentProviderInternals.resettingRows(txn, dbName, () => _emptyEach(txn, dbName));

  /// The body of [_emptyTables].
  Future<void> _emptyEach(DatabaseExecutor txn, String dbName) async {
      {
        // `_` is a wildcard in LIKE: escape it, or user tables like "myfluent_items" would be skipped. Android's own
        // table (the locale of the file) belongs to the platform, not to the app's data.
        final List<Map<String, dynamic>> tables = await txn.rawQuery(
          r"SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite\_%' ESCAPE '\' AND name NOT LIKE '\_\_fluent\_%' ESCAPE '\' "
          "AND name <> 'android_metadata'",
        );

        // Tables are emptied in passes: a parent whose children still exist under an ON DELETE RESTRICT rule waits
        // for the next pass (a failed statement leaves the transaction usable).
        List<String> left = [for (final Map<String, dynamic> t in tables) t['name']! as String];
        Object? lastError;
        // The first error of each table that failed once: a restricting foreign key is the expected reason to wait for
        // another pass; any other error (I/O, lock) is reported when a later pass emptied the table anyway.
        final Map<String, DatabaseException> firstErrors = {};
        final Set<String> retried = {};
        while (left.isNotEmpty) {
          final List<String> failed = [];
          for (final String table in left) {
            try {
              await txn.delete(table.quotedIdentifier);
              if (firstErrors.containsKey(table)) retried.add(table);
            } on DatabaseException catch (e) {
              failed.add(table);
              lastError = e;
              if (!e.toString().contains('constraint failed')) firstErrors.putIfAbsent(table, () => e);
            }
          }
          if (failed.length == left.length) throw lastError!; // no progress: a real error
          left = failed;
        }
        for (final String table in retried) {
          FluentLog.issue(
            FluentIssueKind.clearRetried,
            'FluentDb.clear could not delete the rows of "$table" at first and emptied it on a retry: ${FluentLog.redact('${firstErrors[table]}')}',
            hint: 'The result is complete, but SQLite failed once (a failing or full disk, another connection holding the lock). '
                'If it repeats, check the storage and other connections to "$dbName".',
            database: dbName,
            table: table,
            subject: 'clear',
            tag: 'FluentDb:clear',
            error: firstErrors[table],
          );
        }
        // An emptied synced table is pulled in full again, and watchRemote fetches again.
        for (final String bookkeeping in const ['__fluent_sync_state', '__fluent_fetch_state', '__fluent_tombstones', '__fluent_outbox', '__fluent_live', '__fluent_files']) {
          if ((await txn.rawQuery("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?", [bookkeeping])).isNotEmpty) {
            await txn.delete(bookkeeping.quotedIdentifier);
          }
        }
        // The rows with an empty key stay: they mark the tables that keep server versions.
        if ((await txn.rawQuery("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = '__fluent_sync_base'")).isNotEmpty) {
          await txn.rawDelete("DELETE FROM __fluent_sync_base WHERE row_key <> ''");
        }
      }
  }

  /// The typed error of a database that could not be emptied: a constraint (rows still referenced, a trigger that
  /// refuses the delete) or another SQL error, with the original as cause.
  FluentException _clearError(String dbName, DatabaseException e, StackTrace stackTrace) {
    final String text = e.toString();
    final bool foreignKey = text.contains('FOREIGN KEY constraint failed');
    final bool constraint = foreignKey || text.contains('constraint failed');
    final String message = 'Database "$dbName" could not be cleared: ${FluentLog.redact(e.toString())}';
    const String hint = 'A foreign key that restricts the delete, or a trigger on one of the tables, refused it. Remove the '
        'referencing rows first, change the rule to ON DELETE CASCADE, or delete those rows yourself.';
    const String ioHint = 'SQLite could not finish the delete (a full or failing disk, another connection holding the lock, a read-only file). '
        'Nothing was cleared: call FluentDb.clear again once the cause is gone.';
    // Logged here: the caller receives the error, and no provider call logs it on this path.
    return FluentLog.raise(
      constraint
          ? FluentConstraintException(message, code: foreignKey ? FluentErrorCode.foreignKeyViolation : FluentErrorCode.checkViolation, hint: hint, cause: e, stackTrace: stackTrace)
          : FluentQueryException(message, hint: RegExp(r'disk I/O|disk is full|database is locked|readonly database|SQLITE_(IOERR|FULL|BUSY|READONLY)').hasMatch(text) ? ioHint : hint, cause: e, stackTrace: stackTrace),
      tag: 'FluentDb:clear',
    );
  }

  /// The scheduling weight of [task] (lower runs earlier among the reads that may run): the static cost of its action
  /// and options, plus its measured average duration on its table (per action, so a slow `findAll` does not make
  /// `findById` of the same table look heavy), plus a little per relation loaded.
  int _calculateFinalWeight(FluentTask task) {
    final double averageMs = FluentTableStatsTracker().averageMs(task) ?? 0;
    final int relations = task.isWriteOp || task.maxDepth < 1 ? 0 : (_dbRelationsCount[task.dbName]?[task.table] ?? 0);
    return (task.staticWeight + (averageMs * 2).clamp(0, 1000) + relations * 10).round().clamp(1, 2000);
  }

  /// Fails the queued (not started) calls of [dbs] (every database when `null`) with [message]; returns how many.
  int _cancelQueued(Set<String>? dbs, String message) {
    int cancelled = 0;
    for (final MapEntry<String, _FluentDbQueue> entry in _queues.entries) {
      if (dbs != null && !dbs.contains(entry.key)) continue;
      for (final FluentTask task in entry.value) {
        _countKeys.remove(task.id);
        _callerZones.remove(task.id);
        _nestedCalls.remove(task.id);
        _raisedPriority.remove(task.id);
        _collapsedCallers.remove(task.id);
        final Completer<dynamic>? completer = _pendingRequests.remove(task.id);
        if (completer != null && !completer.isCompleted) {
          completer.completeError(FluentEngine._cancelled(message));
          cancelled++;
        }
      }
      entry.value.clear();
    }
    _checkIdle();
    List.of(_dbIdle.keys).forEach(_checkDbIdle);
    return cancelled;
  }

  /// Rejects what is still pending, stops the timers and resets the state (after [shutdown]).
  Future<void> _performCleanup() async {
    FluentLog.debug('Engine cleanup', tag: 'FluentEngine:lifecycle');
    _observerFailureReported = false;
    await _closeReaders();
    await Future.wait(List.of(_readerCloses));

    _activeReadsPerDb.clear();
    _activeWritesPerDb.clear();
    FluentAnalyzer().reset();

    _pausedSpaces.clear();
    _pausedDbs.clear();

    for (final Completer<void> completer in _spacePauseCompleters.values) {
      if (!completer.isCompleted) completer.completeError(FluentEngine._cancelled('Engine shutdown aborted the global pause.'));
    }
    _spacePauseCompleters.clear();

    for (final completer in _dbPauseCompleters.values) {
      if (!completer.isCompleted) {
        completer.completeError(FluentEngine._cancelled('Engine shutdown aborted a database pause.'));
      }
    }
    _dbPauseCompleters.clear();

    _databases.clear();
    _dbRelationsCount.clear();

    for (final Timer timer in _dbPauseTimers.values) {
      timer.cancel();
    }
    _dbPauseTimers.clear();
    for (final Timer timer in _spacePauseTimers.values) {
      timer.cancel();
    }
    _spacePauseTimers.clear();

    _activeCollapses.clear();
    _configs.clear();
    if (_idle != null && !_idle!.isCompleted) _idle!.complete();
    _idle = null;
    for (final Completer<void> waiter in _dbIdle.values) {
      if (!waiter.isCompleted) waiter.complete();
    }
    _dbIdle.clear();
    _closedDbs.clear();
    _backgroundDbs.clear();
    _heldSince.clear();
    _nestedCalls.clear();
    _wroteSinceIdle.clear();
    _usedSinceIdle.clear();
    _backgroundTimer?.cancel();
    _backgroundTimer = null;

    // Calls that never started fail. Running ones (only when the engine was shut down from inside a task) keep their
    // completers and finish on their own.
    _cancelQueued(null, 'The database engine was closed before this call ran.');
    _queues.clear();
    _writeEpochs.clear();
    _countCache.clear();
    _countKeys.clear();
    _seenDataVersions.clear();
    _callerZones.clear();
    _raisedPriority.clear();
    _collapsedCallers.clear();
    _collapseHeads.clear();

    FluentLog.debug('Cleanup sequence completed', tag: 'FluentEngine:lifecycle');
  }
}
