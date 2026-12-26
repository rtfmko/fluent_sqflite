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
extension _FluentDbAccountStatus on FluentSpace {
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
          case 'pending' || 'early' when event:
            pending += n;
          case 'sending' when event:
            sending += n;
          case 'failed' when event:
            failed += n;
          case 'sent':
            sent += n;
          case 'dead' when event: // refused rows of a state route are counted from their tables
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
            final String path = await FluentLifecycleHooks.databasePath(g.directory, db);
            final ({int pending, int rejected, List<Map<String, Object?>> outbox}) closed = await _countFile(path, db, g);
            pending += closed.pending;
            dead += closed.rejected;
            addOutbox(closed.outbox);
          });
          continue;
        }
        // Before the reads below, which would count themselves; the library's own bookkeeping is not the app's work.
        queued += math.max(0, FluentEngine().tasksOf(db) - FluentEngine().libraryTasksOf(db));
        for (final FluentProvider p in providers) {
          if (p is FluentSyncable) {
            final FluentPendingWindow w = await p.pendingWindow();
            pending += w.count + w.blocked;
            dead += w.rejected;
          }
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
      lastPullAt: FluentSyncEngine.lastPullOf(accountId, space: this),
    );
  }

  static const String _outboxCounts = "SELECT kind = 'event' AS ev, status, COUNT(*) AS n, MAX(sent_at) AS last FROM __fluent_outbox GROUP BY ev, status";

  /// What the closed database file [path] of [group] still holds: waiting rows and deletions of its synced tables and
  /// its outbox counts. Nothing for a file that does not exist; only reads.
  ///
  /// A file nobody wrote since the last count is not opened again: the counts are kept by path and the synced tables
  /// of [group] ([_closedCountsKey]), valid while the file's signature ([_fileSignature]) is the same. The signature is
  /// taken before the read and compared after it: a write of another connection (a background worker) during the read
  /// leaves nothing cached, so a stale count is never kept under the new signature. Neither is the count of a file that
  /// was just written ([_settled]).
  Future<({int pending, int rejected, List<Map<String, Object?>> outbox})> _countFile(String path, String dbName, FluentGroup group) async {
    if (!File(path).existsSync()) return (pending: 0, rejected: 0, outbox: const <Map<String, Object?>>[]);
    final String key = _closedCountsKey(path, group);
    final String before = _fileSignature(path);
    final ({String signature, ({int pending, int rejected, List<Map<String, Object?>> outbox}) counts})? cached = _closedCounts[key];
    if (cached != null && cached.signature == before) return cached.counts;
    await FluentLifecycleHooks.refuseDamagedFile(path, dbName);
    Future<({int pending, int rejected, List<Map<String, Object?>> outbox})> read(bool readOnly) async {
      final Database db = await _openOwnConnection(path, readOnly: readOnly);
      try {
        final Map<Object?, String> tables = {for (final r in await db.rawQuery("SELECT name, sql FROM sqlite_master WHERE type = 'table'")) r['name']: r['sql'] as String? ?? ''};
        int pending = 0, rejected = 0;
        for (final FluentProvider p in group.providerList) {
          if (p is! FluentSyncable || !tables.containsKey(p.tableName)) continue;
          final Map<String, Object?> n = (await db.rawQuery(p.unsentCountSql(tables[p.tableName]!))).first;
          pending += n['pending'] as int? ?? 0;
          rejected += n['rejected'] as int? ?? 0;
          if (tables.containsKey('__fluent_tombstones')) {
            pending += Sqflite.firstIntValue(await db.rawQuery('SELECT COUNT(*) FROM __fluent_tombstones WHERE tbl = ?', [p.tableName]))!;
          }
        }
        return (pending: pending, rejected: rejected, outbox: tables.containsKey('__fluent_outbox') ? await db.rawQuery(_outboxCounts) : const <Map<String, Object?>>[]);
      } finally {
        await db.close();
      }
    }

    ({int pending, int rejected, List<Map<String, Object?>> outbox}) counts;
    try {
      counts = await read(true);
    } on DatabaseException {
      counts = await read(false); // a WAL file without its -shm does not open read-only everywhere (iOS)
    }
    // Kept only when nothing changed the file during the read. A writable connection that checkpointed the WAL on
    // close changes it too: then the next count reads once more and keeps that (the file is stable by then).
    if (_fileSignature(path) == before && _settled(path)) {
      _closedCounts[key] = (signature: before, counts: counts);
    } else {
      _closedCounts.remove(key);
    }
    return counts;
  }

  /// [FluentDbInternals.hasUnsentFiles].
  Future<bool> _hasUnsentFiles(List<FluentGroup> groups) async {
    Future<bool> unsent(FluentGroup group, String dbName) async {
      final String path = await FluentLifecycleHooks.databasePath(group.directory, dbName);
      final ({int pending, int rejected, List<Map<String, Object?>> outbox}) counts = await _countFile(path, dbName, group);
      return counts.pending > 0 || counts.outbox.any((r) => r['ev'] == 1 && const {'pending', 'sending', 'failed'}.contains(r['status']));
    }

    List<String>? accounts;
    for (final FluentGroup given in groups) {
      if (given.inMemory) continue;
      final FluentGroup group = name.isEmpty ? given : given.inSpace(name);
      if (group is! FluentAccountGroup) {
        if (await unsent(group, group.dbKey.dbName)) return true;
        continue;
      }
      if (accounts == null) {
        if (!File(await _registry.path()).existsSync()) {
          accounts = const []; // nobody ever signed in: the registry is not made here
        } else {
          final Set<String> silent = (await _registry.keptIds()).signedOut;
          accounts = [for (final FluentAccount a in await _registry.list()) if (a.state != FluentAccountState.deleting && !silent.contains(a.id)) a.id];
        }
      }
      for (final String id in accounts) {
        if (await unsent(group, group.dbNameOf(id))) return true;
      }
    }
    return false;
  }

  /// The key of [path]'s counts in [_closedCounts]: the path and the synced tables of [group] (another model set counts
  /// other tables of the same file).
  static String _closedCountsKey(String path, FluentGroup group) =>
      '$path|${[for (final FluentProvider p in group.providerList) if (p is FluentSyncable) p.tableName].join(',')}';

  /// Size and modification time of a database file and its `-wal`: they change with every write. An empty `-wal`
  /// counts as none: the read-only connection of the count creates one (it holds no data), and a checkpoint that
  /// empties it changes the main file instead.
  static String _fileSignature(String path) {
    String of(String p) {
      final File f = File(p);
      if (!f.existsSync()) return '-';
      final int length = f.lengthSync();
      return length == 0 && p != path ? '-' : '$length@${f.lastModifiedSync().microsecondsSinceEpoch}';
    }

    return '${of(path)}|${of('$path-wal')}';
  }

  /// Whether the files at [path] were last written over 2 s ago. File times can be coarse (Android), so a write right
  /// after another one can leave size and time as they were; after 2 s it cannot. Compared with the clock that stamps the
  /// files, not with `FluentClock`.
  static bool _settled(String path) {
    final DateTime limit = DateTime.now().subtract(const Duration(seconds: 2));
    bool old(File f) => !f.existsSync() || f.lastModifiedSync().isBefore(limit);
    final File wal = File('$path-wal');
    return old(File(path)) && (!wal.existsSync() || wal.lengthSync() == 0 || old(wal));
  }

  /// Counts of closed account files by [_closedCountsKey], valid while [_fileSignature] is the same. Forgotten on
  /// `close` / reset ([_forgetClosedCounts]) and for files that are deleted or renamed.
  static final Map<String, ({String signature, ({int pending, int rejected, List<Map<String, Object?>> outbox}) counts})> _closedCounts = {};

  /// Forgets the kept counts of the files in [paths] (all when `null`).
  static void _forgetClosedCounts([Iterable<String>? paths]) {
    if (paths == null) {
      _closedCounts.clear();
      return;
    }
    final Set<String> gone = paths.toSet();
    _closedCounts.removeWhere((key, _) => gone.contains(key.substring(0, key.lastIndexOf('|'))));
  }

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
