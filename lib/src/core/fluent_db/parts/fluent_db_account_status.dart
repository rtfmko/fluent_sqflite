// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../fluent_db.dart';

/// The status of every account ([FluentDb.accountStatus], [FluentDb.accountStatusChanges]).
///
/// Responsibilities:
/// * counting one account's work ([_countStatus]): calls queued or running in its open databases (engine), changes not
///   on the server yet and listed entries (its outboxes and synced tables), its last pull (the app's auto sync);
/// * the stream: made only while someone listens. It counts again after a write ended on an account database (the
///   engine's idle hook: once the database is idle, not after every write of a burst), after every account signal
///   (switch, open, close, sign-out, deletion), after a database closed and after every auto sync run. Only the
///   accounts a write touched are counted again; a closed account costs no statement. It emits the whole map when a
///   status changed.
extension _FluentDbAccountStatus on FluentDb {
  static const String _tag = 'FluentAccounts:status';

  /// [FluentDb.accountStatus].
  Future<FluentAccountStatus> _accountStatus(String accountId) async {
    FluentAccountIds.check(accountId);
    _requireAccountGroups();
    if (!_knownLoaded) await _accountOp(_loadKnownAccounts);
    if (!_knownAccounts.contains(accountId)) throw _unknownAccount(accountId);
    return _countStatus(accountId);
  }

  /// Where [accountId] is in its life, from this run's memory (no registry read).
  FluentAccountState _stateOf(String accountId) {
    if (accountId == _activeAccount) return FluentAccountState.active;
    if (_retiredAccounts.containsKey(accountId)) return FluentAccountState.retired;
    return _accountIsOpen(accountId) ? FluentAccountState.open : FluentAccountState.closed;
  }

  /// Counts the work of [accountId]: its open databases (one read of its outbox and one per synced table each), its
  /// closed files (read through a connection of their own, the pool is not touched) and, for the changes it still
  /// has to send, the databases a `signIn(fresh: true)` set aside.
  Future<FluentAccountStatus> _countStatus(String accountId) async {
    final FluentAccountState state = _stateOf(accountId);
    int queued = 0, pending = 0, sending = 0, failed = 0, sent = 0, dead = 0, lastSent = 0;
    void addOutbox(List<Map<String, Object?>> rows) {
      for (final Map<String, Object?> r in rows) {
        final int n = r['n']! as int;
        final bool event = r['ev'] == 1;
        // Waiting state rows are counted from their tables (pendingWindow), like the sync engine's stats do.
        switch (r['status']) {
          case 'pending' when event:
            pending += n;
          case 'sending' when event:
            sending += n;
          case 'failed' when event:
            failed += n;
          case 'sent':
            sent += n;
          case 'dead':
            dead += n;
        }
        final int? last = r['last'] as int?;
        if (last != null && last > lastSent) lastSent = last;
      }
    }

    final List<String> keys = [accountId, ..._retiredAccounts.keys.where((k) => FluentAccountIds.isDrainKey(k) && FluentAccountIds.publicId(k) == accountId)];
    for (final String key in keys) {
      for (final FluentAccountGroup g in _accountGroups.values) {
        final String db = g.dbNameOf(key);
        final List<FluentProvider>? providers = _groupedRegistry[db]?.all;
        if (providers == null || providers.isEmpty || _closingDbs.contains(db)) {
          if (g.inMemory) continue;
          FluentDbInternals.countedThroughFile++;
          // As an account operation: a deletion must not run into this open file.
          await _accountOp(() async {
            final String path = join(g.directory ?? await getDatabasesPath(), '$db.db');
            final ({int pending, List<Map<String, Object?>> outbox}) closed = await _countFile(path, db, g);
            pending += closed.pending;
            addOutbox(closed.outbox);
          });
          continue;
        }
        // Before the reads below, which would count themselves; the library's own bookkeeping is not the app's work.
        queued += math.max(0, FluentEngine().tasksOf(db) - FluentEngine().libraryTasksOf(db));
        for (final FluentProvider p in providers) {
          if (p is FluentSyncable) pending += (await p.pendingWindow()).count;
        }
        addOutbox(await providers.first.bookkeeping((ex) async {
          if ((await ex.rawQuery("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = '__fluent_outbox'")).isEmpty) return const [];
          return ex.rawQuery(_outboxCounts);
        }, write: false));
      }
    }
    return FluentAccountStatus(
      accountId: accountId,
      state: state,
      queued: queued,
      pending: pending,
      sending: sending,
      failed: failed,
      sent: sent,
      dead: dead,
      lastSentAt: lastSent == 0 ? null : DateTime.fromMillisecondsSinceEpoch(lastSent),
      lastPullAt: FluentSyncEngine.lastPullOf(accountId),
    );
  }

  static const String _outboxCounts = "SELECT kind = 'event' AS ev, status, COUNT(*) AS n, MAX(sent_at) AS last FROM __fluent_outbox GROUP BY ev, status";

  /// What the closed database file [path] of [group] still holds: waiting rows and deletions of its synced tables and
  /// its outbox counts. Nothing for a file that does not exist; only reads.
  Future<({int pending, List<Map<String, Object?>> outbox})> _countFile(String path, String dbName, FluentAccountGroup group) async {
    if (!File(path).existsSync()) return (pending: 0, outbox: const <Map<String, Object?>>[]);
    // A file nobody wrote since the last count (same size and modification time of the file and its -wal) is not
    // opened again.
    final String signature = _fileSignature(path);
    final ({String signature, ({int pending, List<Map<String, Object?>> outbox}) counts})? cached = _closedCounts[path];
    if (cached != null && cached.signature == signature) return cached.counts;
    await FluentLifecycleHooks.refuseDamagedFile(path, dbName);
    Future<({int pending, List<Map<String, Object?>> outbox})> read(bool readOnly) async {
      final Database db = await databaseFactory.openDatabase(path, options: OpenDatabaseOptions(readOnly: readOnly, singleInstance: false));
      try {
        final Set<Object?> tables = {for (final r in await db.rawQuery("SELECT name FROM sqlite_master WHERE type = 'table'")) r['name']};
        int pending = 0;
        for (final FluentProvider p in group.providerList) {
          if (p is! FluentSyncable || !tables.contains(p.tableName)) continue;
          final FluentSyncable sync = p;
          pending += Sqflite.firstIntValue(await db.rawQuery(
            'SELECT COUNT(*) FROM ${p.tableName.quotedIdentifier} WHERE ${sync.syncVersionColumn.quotedIdentifier} > ${sync.syncedVersionColumn.quotedIdentifier}',
          ))!;
          if (tables.contains('__fluent_tombstones')) {
            pending += Sqflite.firstIntValue(await db.rawQuery('SELECT COUNT(*) FROM __fluent_tombstones WHERE tbl = ?', [p.tableName]))!;
          }
        }
        return (pending: pending, outbox: tables.contains('__fluent_outbox') ? await db.rawQuery(_outboxCounts) : const <Map<String, Object?>>[]);
      } finally {
        await db.close();
      }
    }

    try {
      final counts = await read(true);
      _closedCounts[path] = (signature: _fileSignature(path), counts: counts); // after the read: closing a WAL file may checkpoint it
      return counts;
    } on DatabaseException {
      final counts = await read(false); // a WAL file without its -shm does not open read-only everywhere (iOS)
      _closedCounts[path] = (signature: _fileSignature(path), counts: counts);
      return counts;
    }
  }

  /// Size and modification time of a database file and its `-wal`: they change with every write.
  static String _fileSignature(String path) {
    String of(String p) {
      final File f = File(p);
      return f.existsSync() ? '${f.lengthSync()}@${f.lastModifiedSync().microsecondsSinceEpoch}' : '-';
    }

    return '${of(path)}|${of('$path-wal')}';
  }

  /// Counts of closed account files by path, valid while [_fileSignature] is the same (forgotten on `close`).
  static final Map<String, ({String signature, ({int pending, List<Map<String, Object?>> outbox}) counts})> _closedCounts = {};

  /// [FluentDb.accountStatusChanges]: the last map first (counted for the first listener), then every change.
  Stream<Map<String, FluentAccountStatus>> _accountStatusStream() => Stream<Map<String, FluentAccountStatus>>.multi((m) {
    final StreamSubscription<Map<String, FluentAccountStatus>> sub = _statusOut.stream.listen(m.add);
    _statusListeners++;
    final Map<String, FluentAccountStatus>? now = _statusMap;
    if (now != null) {
      m.add(now); // a count running now emits its result after it, when something changed
    } else {
      _statusChanged(); // the first listener: the first count is always emitted
    }
    m.onCancel = () {
      if (--_statusListeners == 0) {
        _statusMap = null; // stale without listeners: the next first listener counts again
        _statusDirty.clear();
        _statusAllDirty = false;
      }
      return sub.cancel();
    };
  });

  /// Something of [accountId] (every account when `null`) may have changed: counts it again when someone listens.
  void _statusChanged([String? accountId]) {
    if (_statusListeners == 0) return;
    if (accountId == null) {
      _statusAllDirty = true;
    } else {
      _statusDirty.add(accountId);
    }
    if (_statusRunning) return; // the running count picks it up
    _statusRunning = true;
    unawaited(_statusLoop());
  }

  /// Counts the dirty accounts until none is left, one count at a time, and emits the map when it changed.
  Future<void> _statusLoop() async {
    try {
      while ((_statusAllDirty || _statusDirty.isNotEmpty) && _statusListeners > 0) {
        final bool all = _statusAllDirty || _statusMap == null;
        final Set<String> some = Set.of(_statusDirty);
        _statusAllDirty = false;
        _statusDirty.clear();
        final Map<String, FluentAccountStatus> old = _statusMap ?? const {};
        final Map<String, FluentAccountStatus> next = {};
        if (_isInitialized) {
          for (final String id in List.of(_knownAccounts)) {
            final FluentAccountStatus? before = old[id];
            // A closed account that stayed closed is not read again (its files only change when it opens).
            final bool unchanged = before?.state == FluentAccountState.closed && _stateOf(id) == FluentAccountState.closed;
            if (before != null && !some.contains(id) && (!all || unchanged)) {
              next[id] = before;
              continue;
            }
            try {
              next[id] = await _countStatus(id);
            } catch (e) {
              // Closed or deleted while it was counted: the signal of that change counts it again.
              FluentLog.debug('Account status not counted: $e', tag: _tag, context: {'account': FluentAccountIds.label(id)});
              next[id] = before ?? FluentAccountStatus(accountId: id, state: _stateOf(id));
            }
          }
          next.removeWhere((id, _) => !_knownAccounts.contains(id)); // deleted while counting
        }
        if (_statusListeners == 0) return;
        if (_statusMap == null || !_sameStatus(_statusMap!, next)) {
          _statusMap = Map.unmodifiable(next);
          _statusOut.add(_statusMap!);
        }
      }
    } finally {
      _statusRunning = false;
    }
  }

  static bool _sameStatus(Map<String, FluentAccountStatus> a, Map<String, FluentAccountStatus> b) =>
      a.length == b.length && a.entries.every((e) => b[e.key] == e.value);
}
