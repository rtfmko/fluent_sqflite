// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../fluent_db.dart';

// Owns the end of an account: deletion, retirement with unsent changes and the split of its files.

extension _FluentDbAccountRemoval on FluentDb {
  /// `deleteDatabases()` without a dbKey: every account goes (open, closed, retired and the drain copies of fresh
  /// sign-ins), its secrets too, then the registry itself once nothing is left to finish.
  Future<void> _deleteAllAccounts() => _accountOp(() async {
    if (_accountGroups.isEmpty) return;
    await _loadKnownAccounts();
    final List<FluentAccount> all = await _registry.list();
    if (_activeAccount != null) {
      await _registry.deactivate();
      _setActive(null);
    }
    // Drain copies first: they share their user's secrets, which go with the user's record.
    for (final FluentAccount a in [...all.where((a) => FluentAccountIds.isDrainKey(a.id)), ...all.where((a) => !FluentAccountIds.isDrainKey(a.id))]) {
      await _deleteAccountNow(a.id);
    }
    if (!await _registry.deleteIfEmpty()) FluentLog.debug('The account registry is kept: it still has deletions to finish.', tag: _FluentDbAccounts._tag);
    _knownLoaded = false;
  });

  /// Deletes [accountId]'s databases now (unsent changes dropped): every connection closes first, the files are written
  /// into the registry before any is removed (a crash in the middle is finished at the next start), then the files go,
  /// each with its `-wal` / `-shm` / `-journal`. A background worker holding the claim to sync one of its files keeps
  /// them until the next start (it may be sending from them now). Runs inside an account operation.
  Future<void> _deleteAccountNow(String accountId) async {
    final bool held = await _heldByWorker(accountId);
    await FluentDbInternals.closeAccount(accountId);
    _retiredAccounts.remove(accountId);
    // A move it takes part in ends: as the source its data is gone, as the target there is nowhere to move to (the
    // source, complete, takes calls again).
    final List<String> sources = [for (final MapEntry<String, String> m in _pendingMoves.entries) if (m.key == accountId || m.value == accountId) m.key];
    if (sources.isNotEmpty) {
      await _registry.endMove(accountId);
      for (final String source in sources) {
        _pendingMoves.remove(source);
        _movingAccounts.remove(source);
      }
    }
    final List<String> files = await _accountFiles(accountId);
    _FluentDbAccountStatus._forgetClosedCounts(files);
    await _registry.markDeleting(accountId, files);
    _knownAccounts.remove(accountId);
    _signalAccounts(removed: accountId); // a watch pinned to it ends
    await _afterAccountDeleted(accountId);
    if (held) {
      FluentLog.info('${FluentAccountIds.label(accountId)} is deleted at the next start: a background worker syncs its data now.', tag: _FluentDbAccounts._tag);
      return;
    }
    final List<String> left = await FluentAccountRegistry.deleteFiles(files);
    if (left.isEmpty) {
      await _registry.remove(accountId);
      FluentLog.info('${FluentAccountIds.label(accountId)} signed out; its data is deleted.', tag: _FluentDbAccounts._tag);
    } else {
      FluentLog.issue(
        FluentIssueKind.closeFailed,
        '${FluentAccountIds.label(accountId)} signed out, but ${left.length} of its files could not be deleted yet.',
        tag: _FluentDbAccounts._tag,
        hint: 'Another process may hold them (a background worker); the deletion is finished on a later start.',
      );
    }
  }

  /// Runs [FluentLifecycleHooks.accountDeleted] for [accountId] (its secrets go); failures are reported. Without a
  /// hook (the secrets store is not open yet) or with a failed one, the removal is noted in the registry and done when
  /// the store opens ([_runPendingRemovals]).
  Future<void> _afterAccountDeleted(String accountId) async {
    if (FluentAccountIds.isDrainKey(accountId)) return; // an earlier sign-in: the secrets are its user's, still in use
    await _registry.addPendingRemoval(accountId);
    await _removeSecretsOf(accountId);
  }

  /// Runs the hooks for [accountId]; forgets the noted removal once every one succeeded.
  Future<void> _removeSecretsOf(String accountId) async {
    bool done = FluentLifecycleHooks.accountDeleted.isNotEmpty;
    for (final Future<void> Function(String accountId) hook in List.of(FluentLifecycleHooks.accountDeleted)) {
      try {
        await hook(accountId);
      } catch (e, st) {
        done = false;
        FluentLog.report(e, stackTrace: st, tag: _FluentDbAccounts._tag);
      }
    }
    if (done) await _registry.dropPendingRemoval(accountId);
  }

  /// Opens the closed database file at [path] through a connection of its own (not the pool's, not the engine's):
  /// for the reads and the claim of files that are not open ([_fileHeldByWorker], [_claimFileFor], the closed-file
  /// counts of the account status) and for `planMigrations`. It waits for a file a background worker holds like the
  /// app's connections ([FluentBusyWait]): the open and each later call within [busyTimeout] when [ownTimeout] is
  /// `false` (`null`: no limit), else like the app's account connections ([_ownBusyTimeout]); stopped when database [busyKey]
  /// (default: the file name) closes. The file keeps its journal mode. [fullCheck] is `fullFileCheck` (default: of the
  /// first account group that sets it, else the global one).
  Future<Database> _openOwnConnection(String path, {bool readOnly = false, String? busyKey, bool ownTimeout = true, Duration? busyTimeout, bool? fullCheck}) {
    final String file = path.split(RegExp(r'[\\/]')).last;
    return FluentLifecycleHooks.openConnection(
      path,
      readOnly: readOnly,
      fullCheck: fullCheck ?? _accountGroups.values.map((g) => g.config.fullFileCheck).nonNulls.firstOrNull ?? FluentEngine().config.fullFileCheck,
      busyKey: busyKey ?? (file.endsWith('.db') ? file.substring(0, file.length - 3) : file),
      busyTimeout: ownTimeout ? _ownBusyTimeout : busyTimeout,
    );
  }

  /// The `busyTimeout` of the first account group that sets one, else `null` (no limit): what [_openOwnConnection]
  /// waits for a lock.
  Duration? get _ownBusyTimeout => _accountGroups.values.map((g) => g.config.busyTimeout).nonNulls.firstOrNull;

  /// Whether a background worker holds a live claim to sync the closed database file at [path] (the executor lease of
  /// `__fluent_sync_owner`, read through a connection of its own): a deletion left by a crash must not remove it under
  /// that worker. A missing file or one without the table is free; one that cannot be read counts as held (tried again
  /// at the next start).
  Future<bool> _fileHeldByWorker(String path) async {
    if (!File(path).existsSync()) return false;
    Database? raw;
    try {
      raw = await _openOwnConnection(path);
      if ((await raw.rawQuery("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = '__fluent_sync_owner'")).isEmpty) return false;
      final List<Map<String, Object?>> r = await raw.rawQuery('SELECT kind, alive_until FROM __fluent_sync_owner WHERE id = 1');
      return r.isNotEmpty && r.first['kind'] == 'worker' && ((r.first['alive_until'] as int?) ?? 0) > FluentClock.millis;
    } catch (e) {
      if (TableHelper.isCorrupt(e)) return false; // no worker syncs a damaged file; "held" would keep it forever
      FluentLog.debug('A file marked for deletion could not be checked: $e', tag: _FluentDbAccounts._tag);
      return true;
    } finally {
      await raw?.close();
    }
  }

  /// Whether a background worker holds a live claim to sync one of [accountId]'s open databases (the executor lease of
  /// `__fluent_sync_owner`): its files must not be deleted under it.
  Future<bool> _heldByWorker(String accountId) async {
    for (final FluentAccountGroup g in _accountGroups.values) {
      final List<FluentProvider>? providers = _groupedRegistry[g.dbNameOf(accountId)]?.all;
      if (providers == null || providers.isEmpty) continue;
      try {
        final bool held = await providers.first.bookkeeping((ex) async {
          if ((await ex.rawQuery("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = '__fluent_sync_owner'")).isEmpty) return false;
          final List<Map<String, Object?>> r = await ex.rawQuery('SELECT kind, alive_until FROM __fluent_sync_owner WHERE id = 1');
          return r.isNotEmpty && r.first['kind'] == 'worker' && ((r.first['alive_until'] as int?) ?? 0) > FluentClock.millis;
        }, write: false);
        if (held) return true;
      } catch (e, st) {
        FluentLog.report(e, stackTrace: st, tag: _FluentDbAccounts._tag);
      }
    }
    return false;
  }

  /// The changes of [accountId] not sent yet: pending rows of its syncable tables and waiting / failed / sending event
  /// entries, over its open databases.
  Future<int> _unsentOf(String accountId) async {
    int n = 0;
    for (final FluentAccountGroup g in _accountGroups.values) {
      final List<FluentProvider>? providers = _groupedRegistry[g.dbNameOf(accountId)]?.all;
      if (providers == null || providers.isEmpty) continue;
      for (final FluentProvider p in providers) {
        if (p is FluentSyncable) n += (await p.pendingWindow()).count;
      }
      n += await providers.first.bookkeeping((ex) async {
        if ((await ex.rawQuery("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = '__fluent_outbox'")).isEmpty) return 0;
        return Sqflite.firstIntValue(await ex.rawQuery("SELECT COUNT(*) FROM __fluent_outbox WHERE kind = 'event' AND status IN ('pending', 'failed', 'sending')")) ?? 0;
      }, write: false);
    }
    return n;
  }

  /// `signOut(data: delete)`: lets the sync engine drop what its routes do not send after a sign-out
  /// ([FluentLifecycleHooks.beforeRetire]), then counts the unsent changes. None: `false` (the caller deletes now).
  /// Some: the account is retired (stored with the time), stops being active, and stays open so the sync engine sends
  /// them (push only); `true`.
  Future<bool> _retire(String accountId) async {
    await _openAccountDbs(accountId);
    for (final Future<void> Function(String accountId) hook in List.of(FluentLifecycleHooks.beforeRetire)) {
      try {
        await hook(accountId);
      } catch (e, st) {
        FluentLog.report(e, stackTrace: st, tag: _FluentDbAccounts._tag);
      }
    }
    final int unsent = await _unsentOf(accountId);
    if (unsent == 0) return false;
    await _registry.retire(accountId);
    _retiredAccounts[accountId] = FluentClock.millis;
    if (_activeAccount == accountId) _setActive(null);
    _applyAccountPriority();
    for (final void Function() hook in List.of(FluentLifecycleHooks.afterRetire)) {
      hook();
    }
    FluentLog.info('${FluentAccountIds.label(accountId)} signed out; $unsent unsent change(s) are sent first, then its data is deleted.', tag: _FluentDbAccounts._tag);
    return true;
  }

  /// After a sync run of the retired [accountId] (the sync engine), and at start: [drained] (nothing left to send)
  /// deletes it; else, once [FluentAccountsConfig.drainFor] has passed since the sign-out, it is deleted with the
  /// changes still waiting (an `unsentChangesDiscarded` warning with their count). Nothing for an account that is not
  /// retired (signed in again meanwhile). Returns whether it was deleted. Runs inside an account operation.
  Future<bool> _drainCheck(String accountId, {required bool drained}) async {
    final int? since = _retiredAccounts[accountId];
    if (since == null) return false;
    final Duration? limit = _drainFor;
    final bool expired = !drained && limit != null && FluentClock.millis >= since + limit.inMilliseconds;
    if (!drained && !expired) return false;
    // Also when drained: an account the app gives no route (or a synced table without one) still holds changes.
    int left = 0;
    try {
      left = await _unsentOf(accountId);
    } catch (e, st) {
      FluentLog.report(e, stackTrace: st, tag: _FluentDbAccounts._tag); // a file that does not open: deleted all the same
    }
    await _deleteAccountNow(accountId);
    if (expired) {
      FluentLog.issue(
        FluentIssueKind.unsentChangesDiscarded,
        '${FluentAccountIds.label(accountId)} could not send $left change(s) within ${limit.inDays > 0 ? '${limit.inDays} day(s)' : '$limit'} after its sign-out; they were deleted with its data.',
        tag: _FluentDbAccounts._tag,
        hint: 'Keep the server reachable for signed-out users, or raise FluentAccountsConfig(drainFor: ...) (null keeps trying).',
        context: {'dropped': left},
      );
    } else if (left > 0) {
      FluentLog.issue(
        FluentIssueKind.unsentChangesDiscarded,
        '${FluentAccountIds.label(accountId)} has $left change(s) that no route sends; they were deleted with its data.',
        tag: _FluentDbAccounts._tag,
        hint: 'Give the account a route in FluentSyncSetup.accountRoutes while it drains, or sign out with FluentAccountData.keep.',
        context: {'dropped': left},
      );
    } else {
      FluentLog.info('${FluentAccountIds.label(accountId)} sent its last changes; its data is deleted.', tag: _FluentDbAccounts._tag);
    }
    return true;
  }

  /// Deletes the files of accounts marked for deletion ([FluentAccountRegistry.markDeleting]) and forgets them; files
  /// that cannot be deleted yet (held by another process) stay for a later start.
  Future<void> _finishPendingDeletes() async {
    for (final FluentPendingDelete pending in await _registry.pendingDeletes()) {
      if (_accountIsOpen(pending.account.id)) continue;
      bool held = false;
      for (final String path in pending.files) {
        if (path.endsWith('.db') && await _fileHeldByWorker(path)) held = true;
      }
      if (held) {
        FluentLog.info('${FluentAccountIds.label(pending.account.id)} is deleted at a later start: a background worker syncs its data now.', tag: _FluentDbAccounts._tag);
        continue;
      }
      _FluentDbAccountStatus._forgetClosedCounts(pending.files);
      await _afterAccountDeleted(pending.account.id); // also when the hook missed the first try (no secrets then)
      final List<String> left = await FluentAccountRegistry.deleteFiles(pending.files);
      if (left.isEmpty) {
        await _registry.remove(pending.account.id);
        FluentLog.info('${FluentAccountIds.label(pending.account.id)}: an interrupted deletion was finished.', tag: _FluentDbAccounts._tag);
      }
    }
  }

  /// `signIn(id, fresh: true)` while [accountId] is retired: its database is set aside under a drain key
  /// ([FluentAccountIds.drainKey]) that drains and is deleted on its own (the same `drainFor`, from the same sign-out),
  /// and [accountId] starts empty. Steps: the split is stored in the registry first ([FluentAccountRegistry.beginSplit]),
  /// the database closes, its files are renamed to the key's names and claimed for the key, then one registry write
  /// makes the key retired and [accountId] a new closed account. A failure before that write moves the files back
  /// (accountBusy); a crash is finished at the next start ([_finishSplits]). A background worker syncing it now: the
  /// files stay, accountBusy. Runs inside an account operation.
  Future<void> _splitRetired(String accountId) async {
    if (await _heldByWorker(accountId)) {
      throw FluentLog.raise(
        FluentConfigException(
          '${FluentAccountIds.label(accountId)} is sending the changes of its last sign-out from a background worker now, so it cannot start clean yet.',
          code: FluentErrorCode.accountBusy,
          hint: 'Try again when the worker run ended (a few seconds to minutes), or sign in without fresh: to take that database back.',
        ),
        tag: _FluentDbAccounts._tag,
      );
    }
    int generation = 1 + (await _registry.drainKeysOf(accountId)).map(FluentAccountIds.generationOf).fold(0, (a, b) => a > b ? a : b);
    // Files without a record at a key's names (left by a failed deletion) would mix with the ones moved there: the
    // next free key is taken.
    String key = FluentAccountIds.drainKey(accountId, generation);
    while (await _anyFileOf(key)) {
      key = FluentAccountIds.drainKey(accountId, ++generation);
    }
    final int retiredAt = _retiredAccounts[accountId] ?? FluentClock.millis;
    if (!await _registry.beginSplit(accountId, key)) return; // not retired any more: an ordinary sign-in
    await FluentDbInternals.closeAccount(accountId); // the sync engine leaves its databases first
    _retiredAccounts.remove(accountId);
    final List<({String from, String to})> files = await _splitFiles(accountId, key);
    _FluentDbAccountStatus._forgetClosedCounts([for (final f in files) ...[f.from, f.to]]);
    final List<({String from, String to})> touched = [];
    try {
      for (final ({String from, String to}) f in files) {
        touched.add(f);
        _FluentDbAccounts._renameDb(f.from, f.to);
      }
      for (final ({String from, String to}) f in files) {
        await _claimFileFor(f.to, key);
      }
    } catch (e, st) {
      // Back as it was: the files under the account's names, still draining. If that fails too, the next start
      // finishes the split instead.
      try {
        for (final ({String from, String to}) f in touched.reversed) {
          if (File(f.to).existsSync()) await _claimFileFor(f.to, accountId);
          _FluentDbAccounts._renameDb(f.to, f.from);
        }
        await _registry.dropSplit(key);
        _retiredAccounts[accountId] = retiredAt;
        await _openAccountDbs(accountId);
      } catch (e2, st2) {
        FluentLog.report(e2, stackTrace: st2, tag: _FluentDbAccounts._tag);
      }
      throw FluentLog.raise(
        FluentConfigException(
          '${FluentAccountIds.label(accountId)} could not set aside the changes of its last sign-out: ${FluentLog.redactError(e)}',
          code: FluentErrorCode.accountBusy,
          hint: 'Another process probably holds its files. Try again later, or sign in without fresh: to take that database back.',
          cause: e,
          stackTrace: st,
        ),
        tag: _FluentDbAccounts._tag,
      );
    }
    await _registry.finishSplit(accountId, key);
    _retiredAccounts[key] = retiredAt;
    try {
      await _openAccountDbs(key); // drains on: the sync engine joins it
    } catch (e, st) {
      FluentLog.report(e, stackTrace: st, tag: _FluentDbAccounts._tag); // the next start opens it again
    }
    FluentLog.info('${FluentAccountIds.label(accountId)} starts clean; the unsent changes of its last sign-out are still sent from ${FluentAccountIds.label(key)}.', tag: _FluentDbAccounts._tag);
  }

  /// Whether a database file of [accountId], or a side file of one, exists.
  Future<bool> _anyFileOf(String accountId) async => (await _accountFiles(accountId)).any(
    (path) => ['', ..._FluentDbAccounts._sideFiles].any((part) => File('$path$part').existsSync()),
  );

  /// The database files of [accountId] paired with those of [key], per account group kept in a file.
  Future<List<({String from, String to})>> _splitFiles(String accountId, String key) async {
    final List<String> from = await _accountFiles(accountId);
    final List<String> to = await _accountFiles(key);
    return [for (int i = 0; i < from.length; i++) (from: from[i], to: to[i])];
  }

  /// Stores [accountId] as the owner of the closed database file at [path] (`__fluent_account`, see
  /// `_claimAccountFile`), so it opens for that account. A file without the table is left as it is.
  Future<void> _claimFileFor(String path, String accountId) async {
    final Database raw = await _openOwnConnection(path);
    try {
      if ((await raw.rawQuery("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = '__fluent_account'")).isEmpty) return;
      // A worker that holds the write lock: the connection waits for it like the app's own writes (FluentBusyWait).
      await raw.rawUpdate('UPDATE "__fluent_account" SET "id" = ?', [accountId]);
    } finally {
      await raw.close();
    }
  }

  /// At start: finishes the splits a crash interrupted ([_splitRetired]): half-moved files are brought together
  /// ([_FluentDbAccounts._finishRename]), files not moved yet move (unless a background
  /// worker syncs them now: later), every moved file is claimed for its key, then the key drains on as a retired
  /// account and the user's id is a new account. A main file already at the key's name wins: a file at the user's name
  /// next to it is the new account's.
  Future<void> _finishSplits() async {
    for (final String key in await _registry.pendingSplits()) {
      final String accountId = FluentAccountIds.publicId(key);
      try {
        final List<({String from, String to})> files = await _splitFiles(accountId, key);
        _FluentDbAccountStatus._forgetClosedCounts([for (final f in files) ...[f.from, f.to]]);
        for (final ({String from, String to}) f in files) {
          _FluentDbAccounts._finishRename(f.from, f.to); // before the worker check opens a file
        }
        bool held = false;
        for (final ({String from, String to}) f in files) {
          if (!File(f.to).existsSync() && await _fileHeldByWorker(f.from)) held = true;
        }
        if (held) {
          FluentLog.info('${FluentAccountIds.label(accountId)}: setting aside its last sign-out is finished at a later start: a background worker syncs it now.', tag: _FluentDbAccounts._tag);
          continue;
        }
        for (final ({String from, String to}) f in files) {
          if (!File(f.to).existsSync()) _FluentDbAccounts._renameDb(f.from, f.to);
          if (File(f.to).existsSync()) await _claimFileFor(f.to, key);
        }
        await _registry.finishSplit(accountId, key);
        final FluentAccount? drain = await _registry.get(key);
        final FluentAccount? user = await _registry.get(accountId);
        if (user?.state != FluentAccountState.retired) _retiredAccounts.remove(accountId);
        _retiredAccounts[key] = (drain?.retiredAt ?? FluentClock.now()).millisecondsSinceEpoch;
        FluentLog.info('${FluentAccountIds.label(accountId)}: an interrupted clean sign-in was finished.', tag: _FluentDbAccounts._tag);
      } catch (e, st) {
        FluentLog.report(e, stackTrace: st, tag: _FluentDbAccounts._tag);
      }
    }
  }
}
