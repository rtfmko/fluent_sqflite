// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../fluent_sqflite_internal.dart';

// Owns running one task (in a transaction or from the queue) and finishing it.

extension _FluentEngineExecution on FluentEngine {
  /// Runs a queued [task] directly in the open transaction of [scope], in the zone of its [caller] (trash scope, ...),
  /// and completes its caller.
  Future<void> _runInTransaction(FluentTask task, FluentTransactionScope scope, Zone caller) async {
    final Stopwatch sw = Stopwatch()..start();
    final _RunningTask mark = _RunningTask(task.dbName, caller[FluentEngine._runningTaskKey] as _RunningTask?);
    try {
      final FluentProvider provider = FluentDbInternals.providerForTable(task.table, dbName: task.dbName);
      final Object? result = await _taskZone(caller, mark, null).run(() => scope.run(() => provider.internalExecute(task)));
      _observe('record', () => FluentTableStatsTracker().record(task, sw.elapsedMilliseconds, rows: _FluentEngineMaintenance._rowsOf(result)));
      _pendingRequests.remove(task.id)?.complete(result);
    } catch (e, s) {
      _failTaskOrBatch(task, e, s);
    } finally {
      mark.running = false;
    }
  }

  void _observe(String name, void Function() hook) {
    try {
      FluentEngine.observerProbe?.call(name);
      hook();
    } catch (e, s) {
      if (_observerFailureReported) return;
      _observerFailureReported = true;
      FluentLog.report(e, stackTrace: s, tag: 'FluentEngine:observer');
    }
  }

  /// A copy of [base] for one task: marked as running ([mark]), with the task's read connection ([read], or none),
  /// and without the deferred logging or touched-table collector of the code that called it. Of the caller's open
  /// transactions only the one of the task's own database is removed: a transaction on another database the task was
  /// called from stays visible, so a write to it joins it instead of queueing behind it (which would wait forever).
  static Zone _taskZone(Zone base, _RunningTask mark, FluentReadScope? read) => base.fork(
    zoneValues: {
      FluentEngine._runningTaskKey: mark,
      FluentReadScope._zoneKey: read,
      FluentTransactionScope._zoneKey: FluentTransactionScope._withoutDb(base, mark.dbName),
      FluentLog.deferKey: null,
      FluentEngine._touchedKey: null,
    },
  );

  /// Releases the slot of a finished task (unless the engine was reset meanwhile) and schedules the next ones.
  void _finalizeTaskCompletion(String dbName, bool wasWrite, int generation) {
    if (generation != _generation) return;
    if (wasWrite) {
      _activeWritesPerDb[dbName] = math.max(0, (_activeWritesPerDb[dbName] ?? 1) - 1);
    } else {
      _activeReadsPerDb[dbName] = math.max(0, (_activeReadsPerDb[dbName] ?? 1) - 1);
    }
    _checkPauseState();
    _processNext();
    _checkIdle();
    _checkDbIdle(dbName);
    _observe('flushStats', _maybeFlushStats);
    if (wasWrite) {
      _observe('tunerWrite', () => FluentTuner().onWrite(dbName));
      _wroteSinceIdle.add(dbName);
    }
    if (_isIdle(dbName)) {
      _observe('tunerIdle', () => FluentTuner().onIdle(dbName));
      final bool wrote = _wroteSinceIdle.remove(dbName);
      final bool used = _usedSinceIdle.remove(dbName);
      final void Function(String dbName, bool wrote, bool used)? idle = onDatabaseIdle;
      if (idle != null) _observe('databaseIdle', () => idle(dbName, wrote, used));
    }
  }

  /// Completes [_idle] when nothing is queued or running.
  void _checkIdle() {
    if (_idle != null && _queuedCount == 0 && _globalActiveReads == 0 && _globalActiveWrites == 0) {
      _idle!.complete();
      _idle = null;
    }
  }

  /// Waits until every queued and running task has finished, at most [timeout] (no limit when `null`); returns
  /// whether it did.
  Future<bool> _waitIdle(Duration? timeout) async {
    if (_queuedCount == 0 && _globalActiveReads == 0 && _globalActiveWrites == 0) return true;
    _idle ??= Completer<void>();
    if (timeout == null) {
      await _idle!.future;
      return true;
    }
    try {
      await _idle!.future.timeout(timeout);
      return true;
    } on TimeoutException {
      return false;
    }
  }
}
