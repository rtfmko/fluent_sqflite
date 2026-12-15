// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../fluent_db.dart';

/// Accounts at run time: which account is active, sign-in / switch / sign-out, the start account, and which account
/// database a call by type runs in.
///
/// Responsibilities:
/// * the active account of this app run ([FluentDb._activeAccount]) and its stream; the stored one lives in the
///   registry (`fluent_system.db`) so the next start finds it;
/// * the ids this run knows ([FluentDb._knownAccounts], loaded from the registry), so a call with `account:` is checked
///   without a file read;
/// * account operations run one at a time, in call order ([_accountOp]);
/// * foreground / background of the open account databases in the engine ([_applyAccountPriority]): the active
///   account's databases are foreground, other accounts' background;
/// * the sign-out drain ([_retire], [_drainCheck]): an account signed out with unsent changes is retired, stays open
///   for the sync engine to send them, and is deleted once drained or after [FluentAccountsConfig.drainFor];
///   deletions a crash or a background worker interrupted are finished at the next start ([_finishPendingDeletes]).
extension _FluentDbAccounts on FluentDb {
  static const String _tag = 'FluentAccounts';

  /// The registry setting that carries [FluentAccountsConfig.drainFor] to a background worker.
  static const String _drainForKey = 'drainFor';

  FluentAccountRegistry get _registry => FluentAccountRegistry.instance;

  /// Runs [body] after every account operation made before it (its error goes to its caller only).
  Future<R> _accountOp<R>(Future<R> Function() body) {
    final Future<R> result = _accountTail.then((_) => body());
    _accountTail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  /// The account groups, or the `invalidConfiguration` / `notInitialized` error of [_accountGroup] when none is
  /// declared.
  List<FluentAccountGroup> _requireAccountGroups() {
    if (_isInitialized && _accountGroups.isNotEmpty) return List.of(_accountGroups.values);
    _accountGroup(null); // throws: not initialized, or no account group
    return const [];
  }

  /// Loads the known ids from the registry once per init.
  Future<void> _loadKnownAccounts() async {
    if (_knownLoaded) return;
    final List<FluentAccount> all = await _registry.list();
    // Drain keys (earlier sign-ins still sending) are no accounts of the app: only retired, never known.
    _knownAccounts
      ..clear()
      ..addAll([for (final FluentAccount a in all) if (a.state != FluentAccountState.deleting && !FluentAccountIds.isDrainKey(a.id)) a.id]);
    _retiredAccounts
      ..clear()
      ..addAll({
        for (final FluentAccount a in all)
          if (a.state == FluentAccountState.retired) a.id: (a.retiredAt ?? FluentClock.now()).millisecondsSinceEpoch,
      });
    // Unfinished moves: their sources stay blocked (calls fail with accountBusy) until the move is finished.
    final List<({String source, String target, bool rules})> moves = await _registry.pendingMoves();
    _pendingMoves
      ..clear()
      ..addAll({for (final ({String source, String target, bool rules}) m in moves) m.source: m.target});
    _movingAccounts
      ..clear()
      ..addAll(_pendingMoves.keys);
    _knownLoaded = true;
  }

  /// Whether one of [accountId]'s databases is open.
  bool _accountIsOpen(String accountId) => _accountGroups.values.any((g) => _groupedRegistry.containsKey(g.dbNameOf(accountId)));

  /// Opens every database of [accountId] (one per account group); an open one costs nothing.
  Future<void> _openAccountDbs(String accountId) async {
    for (final FluentAccountGroup g in _requireAccountGroups()) {
      await FluentDbInternals.openAccount(accountId, group: g.name);
    }
    _applyAccountPriority();
  }

  /// Makes [accountId] the active account: stored in the registry, foreground in the engine, published on
  /// `accountChanges` when it changed.
  Future<void> _makeActive(String accountId) async {
    final FluentAccount? record = await _registry.activate(accountId);
    if (record == null || record.state != FluentAccountState.active) throw _unknownAccount(accountId, deleting: record != null);
    // Signing in again takes a retired database back: its drain ends, the changes go on as the active account's.
    _retiredAccounts.remove(accountId);
    _setActive(accountId);
  }

  void _setActive(String? accountId) {
    final String? previous = _activeAccount;
    final bool changed = previous != accountId;
    _activeAccount = accountId;
    if (changed && previous != null) _lastUsed[previous] = FluentClock.millis; // its idle time starts now
    _applyAccountPriority();
    if (changed) {
      FluentLog.info(accountId == null ? 'No account is active.' : '${FluentAccountIds.label(accountId)} is active.', tag: _tag);
      _accountChanges.add(accountId);
      _signalAccounts();
    }
  }

  /// Marks the open account databases in the engine: the active account's are foreground, the others background.
  void _applyAccountPriority() {
    for (final String name in _accountDbs) {
      final String? owner = FluentOutboxCore.accountsByDb[name];
      FluentEngine().setBackground(name, background: owner != null && owner != _activeAccount);
    }
    _applyReaders();
    _applyCacheSizes();
    _scheduleIdleCheck();
  }

  /// The hook of databases opened at run time: an account database that is not the active account's starts in the
  /// background (the flag clears when a database closes).
  Future<void> _onDatabaseOpened(String dbName) async {
    final String? owner = FluentOutboxCore.accountsByDb[dbName];
    if (owner == null) return;
    FluentEngine().setBackground(dbName, background: owner != _activeAccount);
    _lastUsed[owner] = FluentClock.millis;
    _applyCacheSizes();
    _scheduleIdleCheck(); // over the open limit: an idle account closes now
  }

  /// Registers [_onDatabaseOpened] once (again when a test cleared the hooks).
  void _addPriorityHook() {
    if (!FluentLifecycleHooks.afterOpenDatabase.contains(FluentDb._priorityHook)) FluentLifecycleHooks.afterOpenDatabase.add(FluentDb._priorityHook);
  }

  /// [FluentDb.signIn].
  Future<void> _signIn(String accountId, Map<String, Object?>? meta, {bool fresh = false}) => _accountOp(() async {
    FluentAccountIds.check(accountId);
    if (FluentAccountIds.isDrainKey(accountId)) throw _unknownAccount(accountId);
    _requireAccountGroups();
    _addPriorityHook();
    await _loadKnownAccounts();
    if (_movingAccounts.contains(accountId)) throw _busyMoving(accountId);
    final ({FluentAccount account, bool created}) added = await _registry.add(accountId, meta: meta);
    if (added.account.state == FluentAccountState.deleting) throw _unknownAccount(accountId, deleting: true);
    // Secrets of an earlier account of this id that are still to be removed go now, before this one writes its own.
    if (added.created && FluentLifecycleHooks.accountDeleted.isNotEmpty && (await _registry.pendingRemovals()).contains(accountId)) {
      await _removeSecretsOf(accountId);
      await _registry.dropPendingRemoval(accountId);
    }
    // A clean start while the last sign-out still sends: that database drains on under a key of its own.
    if (fresh && added.account.state == FluentAccountState.retired) await _splitRetired(accountId);
    _knownAccounts.add(accountId);
    try {
      await _openAccountDbs(accountId);
    } catch (_) {
      // A new account that could not be made (disk full, a failing migration) leaves nothing behind; the account
      // active before stays active.
      if (added.created) await _dropNewAccount(accountId);
      rethrow;
    }
    await _makeActive(accountId);
  });

  /// Removes what a failed first sign-in of [accountId] made: its open databases, files and record.
  Future<void> _dropNewAccount(String accountId) async {
    try {
      await FluentDbInternals.closeAccount(accountId);
      final List<String> left = await FluentAccountRegistry.deleteFiles(await _accountFiles(accountId));
      if (left.isEmpty) await _registry.remove(accountId);
      _knownAccounts.remove(accountId);
      _signalAccounts(removed: accountId);
    } catch (e, st) {
      FluentLog.report(e, stackTrace: st, tag: _tag);
    }
  }

  /// The database files of [accountId] (one per account group kept in a file).
  Future<List<String>> _accountFiles(String accountId) async {
    final String base = await getDatabasesPath();
    return [
      for (final FluentAccountGroup g in _accountGroups.values)
        if (!g.inMemory) join(g.directory ?? base, '${g.dbNameOf(accountId)}.db'),
    ];
  }

  /// [FluentDb.switchTo].
  Future<void> _switchTo(String accountId) => _accountOp(() async {
    FluentAccountIds.check(accountId);
    if (FluentAccountIds.isDrainKey(accountId)) throw _unknownAccount(accountId);
    _requireAccountGroups();
    _addPriorityHook();
    await _loadKnownAccounts();
    if (_movingAccounts.contains(accountId)) throw _busyMoving(accountId);
    if (!_knownAccounts.contains(accountId)) {
      final FluentAccount? record = await _registry.get(accountId);
      if (record == null || record.state == FluentAccountState.deleting) throw _unknownAccount(accountId, deleting: record != null);
      _knownAccounts.add(accountId);
    }
    await _openAccountDbs(accountId);
    if (_retiredAccounts.containsKey(accountId)) {
      await _makeActive(accountId); // takes the retired database back: stored before it counts as active
      return;
    }
    // A known account that is not retired: active now; storing it for the next start (one write of the registry,
    // the slowest part of a switch on a phone) runs behind. The registry runs its writes in call order, so a later
    // account operation never overtakes it; a crash before it lands only makes the next start open the account active
    // before.
    _setActive(accountId);
    unawaited(_registry.activate(accountId).then<void>(
      (FluentAccount? record) {
        if (record == null || record.state != FluentAccountState.active) {
          FluentLog.debug('${FluentAccountIds.label(accountId)}: the active account was not stored (it was removed meanwhile).', tag: _tag);
        }
      },
      onError: (Object e, StackTrace st) => FluentLog.report(e, stackTrace: st, tag: _tag),
    ));
  });

  /// [FluentDb.signOut].
  Future<void> _signOut(String? account, FluentAccountData data) => _accountOp(() async {
    if (account != null) FluentAccountIds.check(account);
    _requireAccountGroups();
    final String? accountId = account ?? _activeAccount;
    if (accountId == null) {
      FluentLog.issue(FluentIssueKind.ignoredCall, 'signOut: nobody is signed in.', tag: _tag, hint: 'Pass account: to sign out an account that is not active.');
      return;
    }
    await _loadKnownAccounts();
    if (!_knownAccounts.contains(accountId)) throw _unknownAccount(accountId);
    // A source of an unfinished move: only removeAccount (its data dropped) ends it.
    if (_movingAccounts.contains(accountId) && data != FluentAccountData.deleteNow) throw _busyMoving(accountId);
    if (data == FluentAccountData.delete) {
      if (await _retire(accountId)) return;
      data = FluentAccountData.deleteNow; // nothing to send: deleted at once
    }
    if (data == FluentAccountData.deleteNow) {
      if (_activeAccount == accountId) {
        await _registry.deactivate();
        _setActive(null);
      }
      await _deleteAccountNow(accountId);
      // The user's data goes entirely: earlier sign-ins that still send (fresh sign-ins) go with it.
      for (final String key in await _registry.drainKeysOf(accountId)) {
        if (_retiredAccounts.containsKey(key)) await _deleteAccountNow(key);
      }
      return;
    }
    await FluentDbInternals.closeAccount(accountId);
    if (_activeAccount == accountId) {
      await _registry.deactivate();
      _setActive(null);
    }
    await _registry.markClosed(accountId);
    _retiredAccounts.remove(accountId); // a retired account kept: its drain ends, the changes stay for its next sign-in
    FluentLog.info('${FluentAccountIds.label(accountId)} signed out; its data is kept.', tag: _tag);
  });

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
    if (!await _registry.deleteIfEmpty()) FluentLog.debug('The account registry is kept: it still has deletions to finish.', tag: _tag);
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
    await _registry.markDeleting(accountId, files);
    _knownAccounts.remove(accountId);
    _signalAccounts(removed: accountId); // a watch pinned to it ends
    await _afterAccountDeleted(accountId);
    if (held) {
      FluentLog.info('${FluentAccountIds.label(accountId)} is deleted at the next start: a background worker syncs its data now.', tag: _tag);
      return;
    }
    final List<String> left = await FluentAccountRegistry.deleteFiles(files);
    if (left.isEmpty) {
      await _registry.remove(accountId);
      FluentLog.info('${FluentAccountIds.label(accountId)} signed out; its data is deleted.', tag: _tag);
    } else {
      FluentLog.issue(
        FluentIssueKind.closeFailed,
        '${FluentAccountIds.label(accountId)} signed out, but ${left.length} of its files could not be deleted yet.',
        tag: _tag,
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
        FluentLog.report(e, stackTrace: st, tag: _tag);
      }
    }
    if (done) await _registry.dropPendingRemoval(accountId);
  }

  /// The removals noted while no hook could run ([_afterAccountDeleted]). Nothing without a hook or a registry file.
  Future<void> _runPendingRemovals() async {
    if (FluentLifecycleHooks.accountDeleted.isEmpty || !await _registry.exists()) return;
    for (final String id in await _registry.pendingRemovals()) {
      await _removeSecretsOf(id);
    }
  }

  /// Whether a background worker holds a live claim to sync the closed database file at [path] (the executor lease of
  /// `__fluent_sync_owner`, read through a connection of its own): a deletion left by a crash must not remove it under
  /// that worker. A missing file or one without the table is free; one that cannot be read counts as held (tried again
  /// at the next start).
  Future<bool> _fileHeldByWorker(String path) async {
    if (!File(path).existsSync()) return false;
    Database? raw;
    try {
      raw = await databaseFactory.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
      if ((await raw.rawQuery("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = '__fluent_sync_owner'")).isEmpty) return false;
      final List<Map<String, Object?>> r = await raw.rawQuery('SELECT kind, alive_until FROM __fluent_sync_owner WHERE id = 1');
      return r.isNotEmpty && r.first['kind'] == 'worker' && ((r.first['alive_until'] as int?) ?? 0) > FluentClock.millis;
    } catch (e) {
      FluentLog.debug('A file marked for deletion could not be checked: $e', tag: _tag);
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
        FluentLog.report(e, stackTrace: st, tag: _tag);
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
        FluentLog.report(e, stackTrace: st, tag: _tag);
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
    FluentLog.info('${FluentAccountIds.label(accountId)} signed out; $unsent unsent change(s) are sent first, then its data is deleted.', tag: _tag);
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
      FluentLog.report(e, stackTrace: st, tag: _tag); // a file that does not open: deleted all the same
    }
    await _deleteAccountNow(accountId);
    if (expired) {
      FluentLog.issue(
        FluentIssueKind.unsentChangesDiscarded,
        '${FluentAccountIds.label(accountId)} could not send $left change(s) within ${limit.inDays > 0 ? '${limit.inDays} day(s)' : '$limit'} after its sign-out; they were deleted with its data.',
        tag: _tag,
        hint: 'Keep the server reachable for signed-out users, or raise FluentAccountsConfig(drainFor: ...) (null keeps trying).',
        context: {'dropped': left},
      );
    } else if (left > 0) {
      FluentLog.issue(
        FluentIssueKind.unsentChangesDiscarded,
        '${FluentAccountIds.label(accountId)} has $left change(s) that no route sends; they were deleted with its data.',
        tag: _tag,
        hint: 'Give the account a route in FluentSyncSetup.accountRoutes while it drains, or sign out with FluentAccountData.keep.',
        context: {'dropped': left},
      );
    } else {
      FluentLog.info('${FluentAccountIds.label(accountId)} sent its last changes; its data is deleted.', tag: _tag);
    }
    return true;
  }

  /// After `restart`: opens the databases of the active account and of the retired ones that still send; every other
  /// account stays closed until it is used.
  Future<void> _reopenAccounts() async {
    for (final String id in {?_activeAccount, ..._retiredAccounts.keys}) {
      try {
        await _openAccountDbs(id);
      } catch (e, st) {
        FluentLog.report(e, stackTrace: st, tag: _tag);
      }
    }
    _applyAccountPriority();
  }

  /// At start: finishes the splits ([_splitRetired]) and deletions a crash or a background worker left (files marked in
  /// the registry), deletes the
  /// retired accounts whose drain ran out, and opens the other retired ones so the sync engine can drain them.
  Future<void> _resumeAccounts() async {
    await _finishSplits();
    await _finishPendingDeletes();
    for (final String id in List.of(_retiredAccounts.keys)) {
      try {
        if (await _drainCheck(id, drained: false)) continue;
        await _openAccountDbs(id);
      } catch (e, st) {
        FluentLog.report(e, stackTrace: st, tag: _tag);
      }
    }
    await _finishMoves();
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
        FluentLog.info('${FluentAccountIds.label(pending.account.id)} is deleted at a later start: a background worker syncs its data now.', tag: _tag);
        continue;
      }
      await _afterAccountDeleted(pending.account.id); // also when the hook missed the first try (no secrets then)
      final List<String> left = await FluentAccountRegistry.deleteFiles(pending.files);
      if (left.isEmpty) {
        await _registry.remove(pending.account.id);
        FluentLog.info('${FluentAccountIds.label(pending.account.id)}: an interrupted deletion was finished.', tag: _tag);
      }
    }
  }

  /// The side files SQLite keeps next to a database file.
  static const List<String> _sideFiles = ['-wal', '-shm', '-journal'];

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
        tag: _tag,
      );
    }
    final int generation = 1 + (await _registry.drainKeysOf(accountId)).map(FluentAccountIds.generationOf).fold(0, (a, b) => a > b ? a : b);
    final String key = FluentAccountIds.drainKey(accountId, generation);
    final int retiredAt = _retiredAccounts[accountId] ?? FluentClock.millis;
    if (!await _registry.beginSplit(accountId, key)) return; // not retired any more: an ordinary sign-in
    await FluentDbInternals.closeAccount(accountId); // the sync engine leaves its databases first
    _retiredAccounts.remove(accountId);
    final List<({String from, String to})> files = await _splitFiles(accountId, key);
    final List<({String from, String to})> touched = [];
    try {
      for (final ({String from, String to}) f in files) {
        touched.add(f);
        _renameDb(f.from, f.to);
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
          _renameDb(f.to, f.from);
        }
        await _registry.dropSplit(key);
        _retiredAccounts[accountId] = retiredAt;
        await _openAccountDbs(accountId);
      } catch (e2, st2) {
        FluentLog.report(e2, stackTrace: st2, tag: _tag);
      }
      throw FluentLog.raise(
        FluentConfigException(
          '${FluentAccountIds.label(accountId)} could not set aside the changes of its last sign-out: ${FluentLog.redactError(e)}',
          code: FluentErrorCode.accountBusy,
          hint: 'Another process probably holds its files. Try again later, or sign in without fresh: to take that database back.',
          cause: e,
          stackTrace: st,
        ),
        tag: _tag,
      );
    }
    await _registry.finishSplit(accountId, key);
    _retiredAccounts[key] = retiredAt;
    try {
      await _openAccountDbs(key); // drains on: the sync engine joins it
    } catch (e, st) {
      FluentLog.report(e, stackTrace: st, tag: _tag); // the next start opens it again
    }
    FluentLog.info('${FluentAccountIds.label(accountId)} starts clean; the unsent changes of its last sign-out are still sent from ${FluentAccountIds.label(key)}.', tag: _tag);
  }

  /// The database files of [accountId] paired with those of [key], per account group kept in a file.
  Future<List<({String from, String to})>> _splitFiles(String accountId, String key) async {
    final List<String> from = await _accountFiles(accountId);
    final List<String> to = await _accountFiles(key);
    return [for (int i = 0; i < from.length; i++) (from: from[i], to: to[i])];
  }

  /// Renames the database file [from] to [to] with its side files: the side files first, the main file last, so a main
  /// file at [to] means the database has moved (what [_finishSplits] relies on). A missing file is skipped.
  static void _renameDb(String from, String to) {
    for (final String side in [..._sideFiles, '']) {
      final File f = File('$from$side');
      if (f.existsSync()) f.renameSync('$to$side');
    }
  }

  /// Stores [accountId] as the owner of the closed database file at [path] (`__fluent_account`, see
  /// `_claimAccountFile`), so it opens for that account. A file without the table is left as it is.
  Future<void> _claimFileFor(String path, String accountId) async {
    final Database raw = await databaseFactory.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
    try {
      if ((await raw.rawQuery("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = '__fluent_account'")).isEmpty) return;
      await raw.rawUpdate('UPDATE "__fluent_account" SET "id" = ?', [accountId]);
    } finally {
      await raw.close();
    }
  }

  /// At start: finishes the splits a crash interrupted ([_splitRetired]): files not moved yet move (unless a background
  /// worker syncs them now: later), every moved file is claimed for its key, then the key drains on as a retired
  /// account and the user's id is a new account. A main file already at the key's name wins: a file at the user's name
  /// next to it is the new account's.
  Future<void> _finishSplits() async {
    for (final String key in await _registry.pendingSplits()) {
      final String accountId = FluentAccountIds.publicId(key);
      try {
        final List<({String from, String to})> files = await _splitFiles(accountId, key);
        bool held = false;
        for (final ({String from, String to}) f in files) {
          if (!File(f.to).existsSync() && await _fileHeldByWorker(f.from)) held = true;
        }
        if (held) {
          FluentLog.info('${FluentAccountIds.label(accountId)}: setting aside its last sign-out is finished at a later start: a background worker syncs it now.', tag: _tag);
          continue;
        }
        for (final ({String from, String to}) f in files) {
          if (!File(f.to).existsSync()) _renameDb(f.from, f.to);
          if (File(f.to).existsSync()) await _claimFileFor(f.to, key);
        }
        await _registry.finishSplit(accountId, key);
        final FluentAccount? drain = await _registry.get(key);
        final FluentAccount? user = await _registry.get(accountId);
        if (user?.state != FluentAccountState.retired) _retiredAccounts.remove(accountId);
        _retiredAccounts[key] = (drain?.retiredAt ?? FluentClock.now()).millisecondsSinceEpoch;
        FluentLog.info('${FluentAccountIds.label(accountId)}: an interrupted clean sign-in was finished.', tag: _tag);
      } catch (e, st) {
        FluentLog.report(e, stackTrace: st, tag: _tag);
      }
    }
  }

  /// [FluentDb.moveAccount]: checks both accounts, then [_runMove]. A move of [from] that did not finish must go on
  /// into the same target.
  Future<FluentMoveReport> _moveAccount(String from, String to, FluentMoveConflicts? conflicts) => _accountOp(() async {
    FluentAccountIds.check(from);
    FluentAccountIds.check(to);
    if (from == to) {
      throw FluentLog.raise(FluentArgumentException('accounts', 'from and to are the same account.', hint: 'Move into another account: FluentDb.moveAccount(from: guestId, to: userId).'), tag: _tag);
    }
    _requireAccountGroups();
    for (final Type type in conflicts?.types ?? const <Type>[]) {
      if (FluentDbInternals.accountGroupOf(modelType: type) == null) {
        throw FluentLog.raise(
          FluentArgumentException('onConflict', 'a rule is given for $type, which is not a model of an account group.', hint: 'List rules only for models of FluentGroup.account groups; shared models do not move.'),
          tag: _tag,
        );
      }
    }
    _addPriorityHook();
    await _loadKnownAccounts();
    final String? pendingTo = _pendingMoves[from];
    if ((pendingTo != null && pendingTo != to) || _pendingMoves.containsKey(to)) {
      final String busy = pendingTo != null && pendingTo != to ? from : to;
      throw FluentLog.raise(
        FluentConfigException(
          '${FluentAccountIds.label(busy)} is partly moved into another account; that move has to finish first.',
          code: FluentErrorCode.accountBusy,
          hint: 'Call moveAccount again with the accounts of the unfinished move (and its onConflict rules), or drop the moved account: await FluentDb.removeAccount(id).',
        ),
        tag: _tag,
      );
    }
    for (final String id in [from, to]) {
      if (!_knownAccounts.contains(id)) throw _unknownAccount(id);
      if (_retiredAccounts.containsKey(id)) {
        throw FluentLog.raise(
          FluentConfigException(
            '${FluentAccountIds.label(id)} is signed out and still sending its changes, so its data cannot be moved.',
            code: FluentErrorCode.accountBusy,
            hint: 'Sign it in again to take it back first (await FluentDb.signIn(id)), or drop its changes: await FluentDb.removeAccount(id).',
          ),
          tag: _tag,
        );
      }
    }
    return _runMove(from, to, conflicts);
  });

  /// Moves [from] into [to]: opens both, checks every account group first ([FluentAccountMove.checkGroup]: a row that
  /// cannot be settled fails the move before anything is written), stores the move in the registry, takes [from] out of
  /// sync and out of reach of calls, moves every account group ([FluentAccountMove.moveGroup], one transaction of [to]
  /// each; a group already moved is skipped by its marker), then deletes [from]. A failure before any group was
  /// written lets [from] sync and take calls again, as it was; after that, [from] stays blocked (accountBusy) and closed
  /// until a `moveAccount` call of the same accounts or the next start finishes the move. Runs inside an account
  /// operation.
  Future<FluentMoveReport> _runMove(String from, String to, FluentMoveConflicts? conflicts) async {
    final List<FluentAccountGroup> groups = _requireAccountGroups();
    final bool resuming = _pendingMoves[from] == to;
    final FluentAccount? source = await _registry.get(from);
    if (source == null) throw _unknownAccount(from);
    await _openAccountDbs(to);
    await _openAccountDbs(from);
    if (await _heldByWorker(from)) {
      throw FluentLog.raise(
        FluentConfigException(
          '${FluentAccountIds.label(from)} is being synced by a background worker now.',
          code: FluentErrorCode.accountBusy,
          hint: 'Try again when the worker run ended (a few seconds to minutes).',
        ),
        tag: _tag,
      );
    }
    // The source (its id and creation time, hashed): a re-created account of the same id is another source.
    final String marker = 'moved:${FluentAccountIds.hash('$from\u0000${source.createdAt.millisecondsSinceEpoch}')}';
    List<FluentProvider> providers(String accountId, FluentAccountGroup g) => _groupedRegistry[g.dbNameOf(accountId)]!.all;
    // Everything is checked before the first write: a row no rule can settle fails here, nothing changes.
    for (final FluentAccountGroup g in groups) {
      await FluentAccountMove.checkGroup(from: providers(from, g), to: providers(to, g), marker: marker);
    }
    final List<String> sourceDbs = [for (final FluentAccountGroup g in groups) g.dbNameOf(from)];
    await _registry.beginMove(from, to, rules: conflicts != null && conflicts.types.isNotEmpty);
    _pendingMoves[from] = to;
    _movingAccounts.add(from);
    FluentMoveReport report = const FluentMoveReport();
    int written = 0;
    try {
      // The source leaves sync first (a running run ends): nothing of it is sent while it moves.
      for (final String db in sourceDbs) {
        await _runDbHooks(FluentLifecycleHooks.beforeCloseDatabase, db);
      }
      for (final FluentAccountGroup g in groups) {
        report += await FluentAccountMove.moveGroup(from: providers(from, g), to: providers(to, g), marker: marker, conflicts: conflicts);
        written++;
      }
    } catch (_) {
      if (written == 0 && !resuming) {
        // Nothing was written: the source is as it was and takes calls again.
        _pendingMoves.remove(from);
        _movingAccounts.remove(from);
        await _registry.endMove(from);
        for (final String db in sourceDbs) {
          await _runDbHooks(FluentLifecycleHooks.afterOpenDatabase, db); // syncs again
        }
      } else {
        // Part of it is in the target: the source must not change before the rest follows.
        await FluentDbInternals.closeAccount(from);
        FluentLog.info('${FluentAccountIds.label(from)} is partly moved into ${FluentAccountIds.label(to)}; the next moveAccount call of these accounts or the next start finishes it.', tag: _tag);
      }
      rethrow;
    }
    try {
      if (_activeAccount == from) {
        await _registry.deactivate();
        _setActive(null);
      }
      await _deleteAccountNow(from); // ends the stored move
    } finally {
      _pendingMoves.remove(from);
      _movingAccounts.remove(from);
    }
    FluentLog.info('${FluentAccountIds.label(from)} moved into ${FluentAccountIds.label(to)}: $report.', tag: _tag);
    return report;
  }

  /// At start: finishes the moves that did not finish ([_runMove]). One made with `onConflict` rules waits for the
  /// app's next `moveAccount` call (only the app can give the rules again); its source stays blocked until then.
  Future<void> _finishMoves() async {
    for (final ({String source, String target, bool rules}) m in await _registry.pendingMoves()) {
      if (m.rules) {
        FluentLog.issue(
          FluentIssueKind.moveUnfinished,
          '${FluentAccountIds.label(m.source)} is partly moved into another account and waits for its onConflict rules.',
          tag: _tag,
          hint: 'Call FluentDb.moveAccount(from: ..., to: ..., onConflict: ...) with the same accounts and rules again; calls into the moved account fail with accountBusy until then.',
        );
        continue;
      }
      try {
        await _runMove(m.source, m.target, null);
        FluentLog.info('${FluentAccountIds.label(m.source)}: an interrupted move was finished.', tag: _tag);
      } catch (e, st) {
        FluentLog.report(e, stackTrace: st, tag: _tag); // stays blocked; the next start tries again
      }
    }
  }

  /// Runs the database hooks [hooks] for [dbName]; a failing hook is reported.
  Future<void> _runDbHooks(List<Future<void> Function(String dbName)> hooks, String dbName) async {
    for (final Future<void> Function(String dbName) hook in List.of(hooks)) {
      try {
        await hook(dbName);
      } catch (e, st) {
        FluentLog.report(e, stackTrace: st, tag: _tag);
      }
    }
  }

  FluentConfigException _busyMoving(String accountId) => FluentLog.raise(
    FluentConfigException(
      '${FluentAccountIds.label(accountId)} is being moved into another account (FluentDb.moveAccount).',
      code: FluentErrorCode.accountBusy,
      hint: 'Wait for moveAccount to finish; its data is then in the target account. A move that was interrupted is finished by the next moveAccount call of the same accounts, or at the next start.',
    ),
    tag: 'FluentDb:resolve',
  );

  /// [FluentDb.accounts].
  Future<List<FluentAccount>> _accounts() async {
    final List<FluentAccount> all = await _registry.list(isOpen: _accountIsOpen);
    // The registry stores who was active last; this run's active account is the one in memory.
    return [
      for (final FluentAccount a in all)
        if (FluentAccountIds.isDrainKey(a.id))
          ...const <FluentAccount>[] // an earlier sign-in still sending: no account of the app
        else if (a.state == FluentAccountState.active && a.id != _activeAccount)
          a.withState(_accountIsOpen(a.id) ? FluentAccountState.open : FluentAccountState.closed)
        else
          a,
    ];
  }

  /// After `init`: loads the known accounts and makes the start account active ([FluentAccountsConfig.startAccount]).
  /// Nothing happens without account groups and in a background worker.
  Future<void> _startAccounts(FluentAccountsConfig config) async {
    _drainFor = config.drainFor;
    _configurePool(config);
    if (_accountGroups.isEmpty) return;
    if (FluentLifecycleHooks.workerMode) {
      // A worker is started without the app's settings: it uses the drainFor the app stored.
      final String? stored = await _registry.exists() ? await _registry.setting(_drainForKey) : null;
      if (stored != null) _drainFor = stored == 'none' ? null : Duration(microseconds: int.parse(stored));
      return;
    }
    _addPriorityHook();
    _knownLoaded = false;
    await _accountOp(_loadKnownAccounts);
    await _registry.setSetting(_drainForKey, config.drainFor == null ? 'none' : '${config.drainFor!.inMicroseconds}');
    await _accountOp(_runPendingRemovals);
    await _accountOp(_resumeAccounts);
    switch (config.startAccount) {
      case FluentStartAccountId(:final String accountId):
        await _signIn(accountId, null);
      case FluentStartAccount.none:
        return;
      default: // last
        final String? last = await _registry.activeId();
        if (last == null || _activeAccount == last || _movingAccounts.contains(last)) {
          _applyAccountPriority();
          return;
        }
        await _switchTo(last);
    }
  }

  /// The database name of [group] for a call by type: [account], else the active account. Fails with
  /// `noActiveAccount` (nobody signed in) and `unknownAccount`.
  String _accountDbName(FluentAccountGroup group, String? account, String target) {
    final String? accountId = account ?? _transactionAccount() ?? _activeAccount;
    if (accountId == null) {
      throw FluentLog.raise(
        FluentConfigException(
          '"$target" belongs to the account group "${group.name}", and no account is signed in.',
          code: FluentErrorCode.noActiveAccount,
          hint: "Sign in first (await FluentDb.signIn(userId)), or pass account: 'id' to run in a known account.",
        ),
        tag: 'FluentDb:resolve',
      );
    }
    if (account != null) {
      FluentAccountIds.check(account, tag: 'FluentDb:resolve');
      if (_knownLoaded && !_knownAccounts.contains(account)) throw _unknownAccount(account);
    }
    if (_movingAccounts.contains(accountId)) throw _busyMoving(accountId);
    return group.dbNameOf(accountId);
  }

  /// The account whose closed database a call by type must open first, with its group; `null` when the call can run
  /// now (shared table, [dbKey] given, already open, or an error the resolution reports itself).
  ({String accountId, FluentAccountGroup group})? _accountToOpen({Type? modelType, Type? providerType, String? tableName, FluentDbKey? dbKey, String? account}) {
    if (dbKey != null || _accountGroups.isEmpty) return null;
    final FluentAccountGroup? group = FluentDbInternals.accountGroupOf(modelType: modelType, providerType: providerType, tableName: tableName);
    if (group == null) return null;
    final String? accountId = account ?? _transactionAccount() ?? _activeAccount;
    if (accountId == null || accountId.trim().isEmpty) return null;
    if (account != null && _knownLoaded && !_knownAccounts.contains(account)) return null;
    if (_movingAccounts.contains(accountId)) return null; // the resolution fails with accountBusy; nothing to open
    final String name = group.dbNameOf(accountId);
    if (_groupedRegistry.containsKey(name) && !_closingDbs.contains(name)) return null;
    return (accountId: accountId, group: group);
  }

  /// The account of the transaction the caller runs in, when it is a transaction of an account database: calls by
  /// type inside it stay in that account, even when another account becomes active meanwhile.
  String? _transactionAccount() {
    final FluentTransactionScope? scope = FluentTransactionScope.current;
    return scope == null ? null : FluentOutboxCore.accountsByDb[scope.dbName];
  }

  FluentConfigException _unknownAccount(String accountId, {bool deleting = false}) => FluentLog.raise(
    FluentConfigException(
      deleting ? '${FluentAccountIds.label(accountId)} is being deleted.' : '${FluentAccountIds.label(accountId)} is not known (never signed in, or removed).',
      code: deleting ? FluentErrorCode.accountBusy : FluentErrorCode.unknownAccount,
      hint: deleting ? 'Wait until its deletion finished, then sign in again for a new, empty account.' : 'Sign it in first: await FluentDb.signIn(id). FluentDb.accounts() lists the known accounts.',
    ),
    tag: _tag,
  );
}
