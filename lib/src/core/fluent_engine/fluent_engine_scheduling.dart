// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../fluent_sqflite_internal.dart';

// Owns scheduling: the pause watchdogs, dispatching, queuing and picking the next task (barriers, background databases, read order).

extension _FluentEngineScheduling on FluentEngine {
  /// Starts the watchdog of a paused queue ([dbName], or all databases of [space]): after `FluentConfig.pauseWatchdog` the queue
  /// is resumed with a warning, so a forgotten `resumeQueue` never blocks the app; `null` keeps it paused.
  void _startPauseWatchdog({String? dbName, String space = ''}) {
    final Duration? timeout = (dbName != null ? configFor(dbName) : configOf(space)).pauseWatchdog;
    if (timeout == null) return;

    final Timer timer = Timer(timeout, () {
      FluentLog.issue(
        FluentIssueKind.queueResumed,
        'The queue of ${dbName ?? (space.isEmpty ? 'all databases' : 'the space "$space"')} was paused longer than ${timeout.inSeconds} s and was resumed automatically',
        tag: 'FluentEngine:watchdog',
        hint: 'Call FluentDb.resumeQueue() when the paused work is done (in a finally block), or raise FluentConfig(pauseWatchdog: ...).',
      );
      resumeQueue(dbName: dbName, space: space);
    });

    if (dbName != null) {
      _dbPauseTimers[dbName]?.cancel();
      _dbPauseTimers[dbName] = timer;
    } else {
      _spacePauseTimers[space]?.cancel();
      _spacePauseTimers[space] = timer;
    }
  }

  /// Cancels the pause watchdog of [dbName] (or the one of the whole [space]).
  void _cancelPauseWatchdog({String? dbName, String space = ''}) {
    if (dbName != null) {
      _dbPauseTimers.remove(dbName)?.cancel();
    } else {
      _spacePauseTimers.remove(space)?.cancel();
    }
  }

  /// Called after every finished task (and every call queued while paused): completes the pause of each paused
  /// database (and the global pause) that has no running task left, or only one that waits for the pause (see
  /// [_heldByPause]), so its [pauseQueue] caller continues.
  void _checkPauseState() {
    if (_pausedDbs.isEmpty && _pausedSpaces.isEmpty) return;
    if (_dbPauseCompleters.isEmpty && _spacePauseCompleters.isEmpty) return; // nobody waits for a drain
    final Set<String> held = _heldByPause();
    for (final String db in _pausedDbs.toList()) {
      if (((_activeReadsPerDb[db] ?? 0) == 0 && (_activeWritesPerDb[db] ?? 0) == 0) || held.contains(db)) {
        if (_dbPauseCompleters[db]?.isCompleted == false) {
          _dbPauseCompleters[db]!.complete();
          FluentLog.debug('Queue for "$db" drained. Caller unblocked.', tag: 'FluentEngine:pause');
        }
        _dbPauseCompleters.remove(db);
      }
    }

    for (final String space in List.of(_spacePauseCompleters.keys)) {
      if (!_allDrained(held, space)) continue;
      final Completer<void> waiter = _spacePauseCompleters.remove(space)!;
      if (waiter.isCompleted) continue;
      waiter.complete();
      FluentLog.debug('Global engine drained. Caller unblocked.', tag: 'FluentEngine:pause');
    }
  }

  /// Whether no database of [space] runs a task, except the databases in [held] (see [_heldByPause]).
  bool _allDrained(Set<String> held, String space) {
    for (final String db in {..._activeReadsPerDb.keys, ..._activeWritesPerDb.keys}) {
      if (held.contains(db) || fluentSpaceOf(db) != space) continue;
      if ((_activeReadsPerDb[db] ?? 0) > 0 || (_activeWritesPerDb[db] ?? 0) > 0) return false;
    }
    return true;
  }

  /// The databases whose running transaction waits for the pause: it made a call that is queued on a paused database,
  /// or waits for the transaction of such a database (the wait-for graph of [FluentTransactionScope.waitingFor]).
  /// Their transaction cannot end before [resumeQueue], so a pause never waits for them.
  Set<String> _heldByPause() {
    final Set<String> held = {};
    for (final MapEntry<String, _FluentDbQueue> entry in _queues.entries) {
      if (!isQueuePaused(entry.key)) continue;
      for (final FluentTask t in entry.value) {
        // The caller of the queued task, and the callers of identical reads answered by it (collapsed onto it).
        for (final Zone caller in [?_callerZones[t.id], ...?_collapsedCallers[t.id]]) {
          for (final FluentTransactionScope s in FluentTransactionScope._scopesOf(caller).values) {
            if (!s.closed && s.dbName != entry.key) held.add(s.dbName);
          }
        }
      }
    }
    if (held.isEmpty) return held;
    for (bool grew = true; grew;) {
      grew = false;
      for (final _FluentWait w in FluentTransactionScope._waits) {
        if (!held.contains(w.target) || !w.blocked) continue;
        for (final FluentTransactionScope s in w.held) {
          if (!s.closed && held.add(s.dbName)) grew = true;
        }
      }
    }
    return held;
  }

  /// Whether a write that got its id before [id] still waits in the queue of [dbName].
  bool _writeQueuedBefore(String dbName, int id) => _queues[dbName]?.hasWriteBefore(id) ?? false;

  Future<dynamic> _dispatch(FluentTask task) async {
    if (!_accepting) {
      throw FluentLog.raise(
        FluentCancelledException(
          'The database engine is closed: "${task.action.name}" on "${task.table}" was not run.',
          hint: 'The call came after FluentDb.close(). Call FluentDb.init(...) again before using the database.',
        ),
        tag: 'FluentEngine:dispatch',
      );
    }
    if (_closedDbs.contains(task.dbName)) {
      throw FluentLog.raise(
        FluentConfigException(
          'Database "${task.dbName}" is closed: "${task.action.name}" on "${task.table}" was not run.',
          code: FluentErrorCode.databaseNotOpen,
          hint: 'The database was closed while the app runs. Open it again before using it; nothing of this call was written.',
        ),
        tag: 'FluentEngine:dispatch',
      );
    }
    final bool canCollapse =
        (task.policy.cancelIfDuplicate ?? true) &&
        (task.action == FluentDbAction.find || task.action == FluentDbAction.findById || task.action == FluentDbAction.findMaps || task.action == FluentDbAction.count);
    if (!task.isWriteOp) _observe('onDispatch', () => FluentAnalyzer().onDispatch(task, _writeEpochs[task.dbName] ?? 0));
    if (!canCollapse) return _executeTaskInPipeline(task);

    // A committed-only read never shares a run with a read the transaction watchdog may let into a transaction.
    final String key = '${task.fingerprint}${task.committedOnly ? '#committed' : ''}#${_writeEpochs[task.dbName] ?? 0}';
    final bool cachable = task.action == FluentDbAction.count &&
        !task.committedOnly &&
        !FluentEngine.dependsOnTime(task.helper?.where) &&
        (FluentTableStatsTracker().averageMs(task) ?? 0) >= FluentEngine._cachedCountMs;
    final Future<dynamic>? inFlight = _activeCollapses[key];
    if (inFlight != null) {
      _collapsedReads++;
      if (FluentLog.isOn(FluentLogLevel.debug)) FluentLog.debug('Answered by an identical read in flight', tag: 'FluentEngine:dispatch', context: {'table': task.table});
      // Still queued: it now runs for this caller too, so it gets the higher priority of both.
      final FluentTask? head = _collapseHeads[key];
      final int priority = task.policy.effectivePriority;
      if (head != null && _callerZones.containsKey(head.id)) {
        if (priority > _priorityOf(head)) {
          final String filed = _readClass(head);
          _raisedPriority[head.id] = priority;
          _queues[head.dbName]?.reclassify(head, filed);
        }
        (_collapsedCallers[head.id] ??= []).add(Zone.current);
        // A caller inside a running task may wait for it: a held background database starts it at once.
        if (_calledFromTask(Zone.current)) _nestedCalls[head.id] = head.dbName;
      }
      final Object? shared = await inFlight;
      if (shared is! List) return shared;
      // Every caller gets its own list; rows of findMaps are copied too (models are shared by design, see above).
      return task.action == FluentDbAction.findMaps ? <Map<String, dynamic>>[for (final Object? row in shared) Map<String, dynamic>.of((row! as Map).cast<String, dynamic>())] : shared.toList();
    }
    // Queued at once like every call (call order); the cache is looked at when the task runs ([_cachedCount]).
    final Future<dynamic> execution = _executeTaskInPipeline(task, collapseKey: key, countKey: cachable ? key : null);
    _activeCollapses[key] = execution;
    try {
      return await execution;
    } finally {
      _activeCollapses.remove(key)?.ignore(); // already awaited above
      _collapseHeads.remove(key);
    }
  }

  static FluentChangeEvent<dynamic> _event(FluentProvider provider, FluentDbAction action, List<dynamic> items, {Object? tag, Object? origin}) {
    final FluentChangeEvent<dynamic> event = FluentChangeEvent<dynamic>(modelType: provider.modelType, table: provider.tableName, dbName: provider.dbName, kind: action.changeKind, items: items, tag: tag);
    if (origin != null) FluentEngine._origins[event] = origin;
    return event;
  }

  /// Gives [task] an id and its scheduling weight, remembers the caller's zone (and the task as the head of
  /// [collapseKey]), queues it and completes with its result.
  Future<dynamic> _executeTaskInPipeline(FluentTask task, {String? collapseKey, String? countKey}) {
    final int id = _nextId;
    task = task.copyWith(id: id);
    if (countKey != null) _countKeys[id] = countKey;
    _callerZones[id] = Zone.current;
    if (Zone.current[FluentEngine.libraryCall] == null) _usedSinceIdle.add(task.dbName);
    if (_calledFromTask(Zone.current)) _nestedCalls[id] = task.dbName;
    if (collapseKey != null) _collapseHeads[collapseKey] = task;

    // Calculate weight for priority ordering in the queue
    final int weight = _calculateFinalWeight(task);
    task.executionWeight = weight;

    final Completer<dynamic> completer = Completer<dynamic>();
    _pendingRequests[id] = completer;

    if (FluentLog.isOn(FluentLogLevel.debug)) FluentLog.debug('Queued ${task.action.name} on "${task.table}"', tag: 'FluentEngine:pipeline', context: {'taskId': id, 'weight': weight});

    _enqueue(task);

    return completer.future;
  }

  /// Appends [task] to the queue (arrival order is the order of the operations) and schedules.
  void _enqueue(FluentTask task) {
    task.enqueuedAt = _nowMs;
    if (task.committedOnly) _watchCommittedRead(task, Stopwatch()..start());
    final _FluentDbQueue queue = _queues.putIfAbsent(task.dbName, () => _FluentDbQueue(_readClass, FluentEngine._lookupShape))..add(task);
    if (task.isWriteOp) {
      _writeEpochs[task.dbName] = (_writeEpochs[task.dbName] ?? 0) + 1;
      _countCache.clear();
    }
    _observe('onEnqueue', () => FluentAnalyzer().onEnqueue(task, queue.length));
    // A running transaction may now wait for the pause (its call is queued on a paused database): its pauseQueue
    // caller stops waiting. Only a call made inside a transaction can do that: no scan of the queue for the others.
    if (isQueuePaused(task.dbName) && FluentTransactionScope._scopesOf(_callerZones[task.id] ?? Zone.current).isNotEmpty) _checkPauseState();
    _processNext();
  }

  /// Starts every task that may run now. Per database:
  ///
  /// * **Writes are barriers.** A write starts only after every earlier task of its database finished, runs alone,
  ///   and no later task starts before it ended. So operations on the same data never change order, and a waiting
  ///   write cannot be starved by a stream of reads.
  /// * **Reads before the next write** may run together, one per connection (several only with a read pool), and
  ///   start in [_readOrder]: aged priority, then weight lowered by their waiting time, then arrival.
  /// * Adjacent saves of one table are merged, and queued `findById` calls of one table are answered by one
  ///   `IN (...)` query.
  void _processNext() {
    // Re-entered while the tasks of a pass start (an observer hook or a synchronous log sink called the database):
    // the tasks taken by that pass are not counted as running yet, so a pass now could start reads before a taken
    // write. The running pass schedules again once all of its tasks are counted.
    if (_starting) {
      _scheduleAgain = true;
      return;
    }

    final List<FluentTask> toStart = [];
    // Background databases (accounts that are not the active one) are held while a foreground database is busy: they
    // share _backgroundSlots, and start after the foreground databases of this pass (see _backgroundDbs).
    final bool limitBackground = _backgroundDbs.isNotEmpty && _foregroundBusy();
    int backgroundRunning = limitBackground ? _backgroundRunning() : 0;
    int? wakeInMs;
    final int now = _nowMs;
    for (final bool background in const [false, true]) {
      if (background && _backgroundDbs.isEmpty) break;
      for (final MapEntry<String, _FluentDbQueue> entry in _queues.entries) {
        final String db = entry.key;
        if (_backgroundDbs.contains(db) != background) continue;
        final _FluentDbQueue tasks = entry.value;
        if (tasks.isEmpty) {
          if (background) _heldSince.remove(db); // its held calls ended without starting
          continue;
        }
        if ((_activeWritesPerDb[db] ?? 0) > 0 || isQueuePaused(db)) continue;

        int activeReads = _activeReadsPerDb[db] ?? 0;
        if (tasks.headIsWrite && activeReads > 0) continue; // the write waits for the running reads

        // How many tasks this database may start now (null: no limit).
        int? limit;
        if (background) {
          if (limitBackground && now - tasks.first.enqueuedAt < FluentEngine.backgroundAgingMs && !_hasNestedCall(db)) {
            limit = FluentEngine._backgroundSlots - backgroundRunning;
            if (limit <= 0) {
              debugBackgroundHolds++;
              _heldSince.putIfAbsent(db, () => now);
              final int rest = FluentEngine.backgroundAgingMs - (now - tasks.first.enqueuedAt);
              if (wakeInMs == null || rest < wakeInMs) wakeInMs = rest;
              continue;
            }
          }
          final int? since = _heldSince.remove(db);
          if (since != null) _passHeldMs[db] = now - since;
        }

        if (tasks.headIsWrite) {
          final List<FluentTask> parts = _adjacentSaves(tasks.leadingWrites);
          if (parts.length > 1) {
            tasks.removeLeadingWrites(parts.length);
            toStart.add(_mergedSave(parts));
          } else {
            final List<FluentTask> group = _writeGroup(tasks.leadingWrites);
            tasks.removeLeadingWrites(group.length);
            toStart.add(group.length == 1 ? group.single : _groupedWrites(group));
          }
          if (background) backgroundRunning++;
          continue;
        }

        // One read per connection: several only with a read pool (one connection runs its statements in turn).
        // Checked before the queue is looked at: many waiting reads with full slots cost nothing per finished task.
        final int maxReads = math.max(1, readConnectionCount(db));
        int started = 0;
        // The best reads before the next write, by _readOrder; a lookup takes its whole group (one IN query). The queue
        // is indexed (_FluentDbQueue): no pass scans every waiting read.
        while (activeReads < maxReads && (limit == null || started < limit)) {
          final FluentTask? read = tasks.bestHeadRead(_readOrder);
          if (read == null) break;
          final List<FluentTask> group = read.action == FluentDbAction.findById ? [read, for (final FluentTask t in tasks.lookupGroupOf(read)) if (!identical(t, read)) t] : [read];
          group.forEach(tasks.remove);
          if (group.length > 1) _batchedLookups += group.length;
          toStart.add(group.length == 1 ? read : read.copyWith(mergedTasks: group));
          activeReads++;
          started++;
        }
        if (background) backgroundRunning += started;
      }
    }
    if (wakeInMs != null) _wakeBackgroundIn(wakeInMs);

    if (toStart.isEmpty) return;
    _starting = true;
    try {
      toStart.forEach(_dispatchToMain);
    } finally {
      _starting = false;
      _passHeldMs.clear();
    }
    if (_scheduleAgain) {
      _scheduleAgain = false;
      _processNext();
    }
  }

  /// Whether a foreground database (not in [_backgroundDbs]) has calls queued (and not paused) or running.
  bool _foregroundBusy() {
    for (final MapEntry<String, _FluentDbQueue> e in _queues.entries) {
      if (e.value.isNotEmpty && !_backgroundDbs.contains(e.key) && !_pausedDbs.contains(e.key)) return true;
    }
    for (final MapEntry<String, int> e in _activeReadsPerDb.entries) {
      if (e.value > 0 && !_backgroundDbs.contains(e.key)) return true;
    }
    for (final MapEntry<String, int> e in _activeWritesPerDb.entries) {
      if (e.value > 0 && !_backgroundDbs.contains(e.key)) return true;
    }
    return false;
  }

  /// The tasks running now on background databases.
  int _backgroundRunning() {
    int running = 0;
    for (final String db in _backgroundDbs) {
      running += (_activeReadsPerDb[db] ?? 0) + (_activeWritesPerDb[db] ?? 0);
    }
    return running;
  }

  /// Whether a call made from inside a running task or transaction waits in [db]'s queue ([_nestedCalls]).
  bool _hasNestedCall(String db) {
    if (_nestedCalls.isEmpty) return false;
    _nestedCalls.removeWhere((int id, _) => !_pendingRequests.containsKey(id)); // ended without starting (cancelled)
    return _nestedCalls.containsValue(db);
  }

  /// Whether code in [zone] runs inside a running engine task or an open transaction.
  static bool _calledFromTask(Zone zone) => (zone[FluentEngine._runningTaskKey] as _RunningTask?)?._running != null || FluentTransactionScope._scopesOf(zone).isNotEmpty;

  /// Runs a scheduler pass in [ms] (or earlier, when one is due sooner): the oldest call of a held background database
  /// then reaches [backgroundAgingMs].
  void _wakeBackgroundIn(int ms) {
    final int at = _nowMs + ms;
    if (_backgroundTimer != null && _backgroundWakeAt <= at) return;
    _backgroundTimer?.cancel();
    _backgroundWakeAt = at;
    _backgroundTimer = Timer(Duration(milliseconds: math.max(1, ms)), () {
      _backgroundTimer = null;
      _processNext();
    });
  }

  /// The priority of [task]: its policy's, or the higher one of an identical read that collapsed onto it.
  int _priorityOf(FluentTask task) => _raisedPriority[task.id] ?? task.policy.effectivePriority;

  /// [_priorityOf] raised by one point per second of waiting ([_priorityAgingMs]): a background read (-10) that
  /// waits behind a steady stream of urgent reads (+10) runs after about 20 s, it never starves.
  int _agedPriority(FluentTask task) => _priorityOf(task) + (_nowMs - task.enqueuedAt) ~/ FluentEngine._priorityAgingMs;

  /// The weight of [task] lowered by the time it has waited ([_readAgingPerSecond]).
  int _agedWeight(FluentTask task) => task.executionWeight - (_nowMs - task.enqueuedAt) * FluentEngine._readAgingPerSecond ~/ 1000;
}
