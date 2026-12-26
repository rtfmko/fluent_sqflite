// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../fluent_db.dart';

/// Accounts at run time: which account is active, sign-in / switch / sign-out, the start account, and which account
/// database a call by type runs in.
///
/// Responsibilities:
/// * the active account of this app run ([FluentSpace._activeAccount]) and its stream; the stored one lives in the
///   registry (`fluent_system.db`) so the next start finds it;
/// * the ids this run knows ([FluentSpace._knownAccounts], loaded from the registry), so a call with `account:` is checked
///   without a file read;
/// * account operations run one at a time, in call order ([_accountOp]);
/// * foreground / background of the open account databases in the engine ([_applyAccountPriority]): the active
///   account's databases are foreground, other accounts' background;
/// * the sign-out drain ([_retire], [_drainCheck]): an account signed out with unsent changes is retired, stays open
///   for the sync engine to send them, and is deleted once drained or after [FluentAccountsConfig.drainFor];
///   deletions a crash or a background worker interrupted are finished at the next start ([_finishPendingDeletes]).
extension _FluentDbAccounts on FluentSpace {
  static const String _tag = 'FluentAccounts';

  /// The registry setting that carries [FluentAccountsConfig.drainFor] to a background worker.
  static const String _drainForKey = 'drainFor';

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
    final ({Set<String> draining, Set<String> signedOut}) kept = await _registry.keptIds();
    _keptRetired
      ..clear()
      ..addAll(kept.draining);
    _signedOutKept
      ..clear()
      ..addAll(kept.signedOut);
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
      await FluentDbInternals.openAccount(space: this, accountId, group: g.name);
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
    _syncAgain(accountId);
  }

  /// [accountId] is active: when its last sign-out kept its data unsent, it syncs again from now on.
  void _syncAgain(String accountId) {
    if (!_signedOutKept.remove(accountId)) return;
    for (final void Function() hook in List.of(_hooks.afterRetire)) {
      hook();
    }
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
    if (!_hooks.afterOpenDatabase.contains(_priorityHook)) _hooks.afterOpenDatabase.add(_priorityHook);
  }

  /// [FluentDb.signIn].
  Future<void> _signIn(String accountId, Map<String, Object?>? meta, {bool fresh = false}) => _accountOp(() async {
    FluentAccountIds.check(accountId);
    if (FluentAccountIds.isDrainKey(accountId)) throw _unknownAccount(accountId);
    _requireAccountGroups();
    _addPriorityHook();
    await _loadKnownAccounts();
    if (_movingAccounts.contains(accountId)) throw _busyMoving(accountId);
    ({FluentAccount account, bool created}) added = await _registry.add(accountId, meta: meta);
    if (added.account.state == FluentAccountState.deleting) {
      // Its deletion had to wait (a background worker, a held file): done now when the files are free.
      await _finishPendingDeletes(only: accountId);
      added = await _registry.add(accountId, meta: meta);
      if (added.account.state == FluentAccountState.deleting) throw _unknownAccount(accountId, deleting: true);
    }
    // Secrets of an earlier account of this id that are still to be removed go now, before this one writes its own.
    if (added.created && _hooks.accountDeleted.isNotEmpty && (await _registry.pendingRemovals()).contains(accountId) && !await _removeSecretsOf(accountId)) {
      await _registry.remove(accountId);
      throw FluentLog.raise(
        FluentConfigException(
          'The secrets of the earlier ${FluentAccountIds.label(accountId)} could not be removed yet, so it cannot sign in again: it would read them.',
          code: FluentErrorCode.accountBusy,
          hint: 'Try again later; the log says why the secrets store refused (usually a key store that is not reachable now).',
        ),
        tag: _tag,
      );
    }
    // A clean start while the last sign-out still sends: that database drains on under a key of its own.
    if (fresh && added.account.state == FluentAccountState.retired) await _splitRetired(accountId);
    if (_waitingSplits.containsKey(accountId)) await _takeBackSplits(accountId);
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
    _deletingAccounts.add(accountId);
    try {
      await FluentDbInternals.closeAccount(space: this, accountId);
      final List<String> left = await FluentAccountRegistry.deleteFiles(await _accountFiles(accountId));
      if (left.isEmpty) await _registry.remove(accountId);
      _knownAccounts.remove(accountId);
      _signalAccounts(removed: accountId);
    } catch (e, st) {
      FluentLog.report(e, stackTrace: st, tag: _tag);
    } finally {
      _deletingAccounts.remove(accountId);
    }
  }

  /// The database files of [accountId] (one per account group kept in a file).
  Future<List<String>> _accountFiles(String accountId) async => [
    for (final FluentAccountGroup g in _accountGroups.values)
      if (!g.inMemory) await FluentLifecycleHooks.databasePath(g.directory, g.dbNameOf(accountId)),
  ];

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
    if (_waitingSplits.containsKey(accountId)) await _takeBackSplits(accountId);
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
    _syncAgain(accountId);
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
    final bool everything = data == FluentAccountData.deleteNow; // asked for by the app, not only nothing left to send
    if (data == FluentAccountData.delete) {
      if (await _retire(accountId)) return;
      data = FluentAccountData.deleteNow; // nothing to send: deleted at once
    }
    if (data == FluentAccountData.sendAndKeep && await _retire(accountId, keep: true)) return; // else nothing to send: closed at once
    if (data == FluentAccountData.deleteNow) {
      // Earlier sign-ins (fresh sign-ins) still send their changes, unless the user's data goes entirely: they go with it,
      // also one that is only being set aside. All are marked first: a crash finishes every one.
      final List<String> keys = everything ? await _registry.drainKeysOf(accountId) : const [];
      if (keys.isNotEmpty) await _registry.markDeleting(accountId, await _filesToDelete(accountId));
      for (final String key in keys) {
        await _registry.markDeleting(key, await _filesToDelete(key));
      }
      await _deleteAccountNow(accountId);
      for (final String key in keys) {
        await _deleteAccountNow(key, secrets: false); // gone with those of the user
      }
      return;
    }
    await _closeSignedOut(accountId);
    FluentLog.info('${FluentAccountIds.label(accountId)} signed out; its data is kept.', tag: _tag);
  });

  /// Ends the sign-out of [accountId] with its data kept: a worker stops, its databases close, and nothing of it is sent
  /// until it is active again. A retired account's drain ends with it.
  Future<void> _closeSignedOut(String accountId) async {
    await _stopWorkerOn(accountId);
    await _registry.markClosed(accountId, signedOut: true); // first: when it fails, the account stays as it was
    _signedOutKept.add(accountId); // before it closes: a call that opens it again must not make it sync
    await FluentDbInternals.closeAccount(space: this, accountId);
    if (_activeAccount == accountId) _setActive(null);
    _retiredAccounts.remove(accountId);
    _statusChanged();
  }

  /// The removals noted while no hook could run ([_afterAccountDeleted]). Nothing without a hook or a registry file.
  Future<void> _runPendingRemovals() async {
    if (_hooks.accountDeleted.isEmpty || !await _registry.exists()) return;
    for (final String id in await _registry.pendingRemovals()) {
      await _removeSecretsOf(id);
    }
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
  /// retired accounts whose drain ran out (closes them when their data stays), and opens the other retired ones so the sync engine can drain them.
  Future<void> _resumeAccounts() async {
    await _finishSplits();
    await _finishPendingDeletes();
    for (final String id in List.of(_retiredAccounts.keys)) {
      if (_waitingSplits[id] ?? false) continue; // its files are not at its names: the next sign-in or start settles it
      try {
        if (await _drainCheck(id, drained: false)) continue;
        await _openAccountDbs(id);
      } catch (e, st) {
        FluentLog.report(e, stackTrace: st, tag: _tag);
      }
    }
    await _finishMoves();
  }

  /// The side files SQLite keeps next to a database file.
  static const List<String> _sideFiles = ['-wal', '-shm', '-journal'];

  /// Renames the closed database file [from] to [to] with its side files. The main file goes first, so a crash in the
  /// middle leaves nothing at [from] that could be opened without its `-wal` (a background worker opens every account
  /// file it finds); [_finishRename] moves the rest at the next start. A missing file is skipped.
  ///
  /// No file may be at the names of [to] ([_splitRetired] picks a key whose names are free): a `-wal` found there
  /// later is known to be part of this database, never a stale one. When a rename fails, the files already moved go
  /// back, side files first.
  static void _renameDb(String from, String to) {
    final List<String> moved = [];
    try {
      for (final String part in ['', ..._sideFiles]) {
        final File f = File('$from$part');
        if (!f.existsSync()) continue;
        f.renameSync('$to$part');
        moved.add(part);
      }
      FluentFileFolder.move(from, to); // last: a failure leaves it whole at one place
    } catch (_) {
      for (final String part in moved.reversed) {
        try {
          File('$to$part').renameSync('$from$part');
        } on FileSystemException {
          // Left where it is: the caller's own way back, or the next start ([_finishRename]), moves it.
        }
      }
      rethrow;
    }
  }

  /// Brings the files of a rename a crash interrupted ([_renameDb] from [from] to [to]) together again, before
  /// anything opens them: SQLite would open the main file without its `-wal` and the commits in it would be lost.
  ///
  /// * The main file is at [to] only: its remaining side files follow it.
  /// * The main file is still at [from] only (versions before 2.0.0-dev.8.2 moved the side files first): the side
  ///   files at [to] go back to it, and the rename starts again.
  /// * A main file at both names: the one at [from] is a new account's, with its own side files; nothing moves.
  ///
  /// A side file with content at both names (something opened the main file on its own meanwhile): the one next to the
  /// main file is the one in use and stays, the other cannot be applied any more and is removed, reported as an error.
  static void _finishRename(String from, String to) {
    final bool atFrom = File(from).existsSync();
    if (atFrom == File(to).existsSync()) return;
    final String home = atFrom ? from : to;
    final String away = atFrom ? to : from;
    for (final String side in _sideFiles) {
      final File left = File('$away$side');
      if (!left.existsSync()) continue;
      final File used = File('$home$side');
      if (used.existsSync() && used.lengthSync() > 0) {
        if (side != '-shm' && left.lengthSync() > 0) {
          FluentLog.report(
            FluentEngineException(
              'An account file was opened between a crash and this start, so the changes in its set-aside "$side" file could not be kept.',
              hint: 'The database itself is intact; only the last changes before the crash may be missing.',
            ),
            tag: _tag,
          );
        }
        left.deleteSync();
      } else {
        left.renameSync('$home$side');
      }
    }
    FluentFileFolder.move(away, home);
  }

  /// [FluentDb.accounts].
  Future<List<FluentAccount>> _accounts() async {
    // Before init nothing is created: a list at the previous place (`previousName`) could not move to it any more.
    if (!_isInitialized && !await _registry.exists()) return const [];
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
    _accountsConfig = config;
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
    final FluentAccountGroup? group = FluentDbInternals.accountGroupOf(space: this, modelType: modelType, providerType: providerType, tableName: tableName);
    if (group == null) return null;
    final String? accountId = account ?? _transactionAccount() ?? _activeAccount;
    if (accountId == null || accountId.trim().isEmpty) return null;
    if (account != null && _knownLoaded && !_knownAccounts.contains(account)) return null;
    if (_movingAccounts.contains(accountId)) return null; // the resolution fails with accountBusy; nothing to open
    final String name = group.dbNameOf(accountId);
    if (_takesCalls(name)) return null;
    return (accountId: accountId, group: group);
  }

  /// The account of the transaction the caller runs in, when it is a transaction of an account database: calls by
  /// type inside it stay in that account, even when another account becomes active meanwhile.
  String? _transactionAccount() {
    final FluentTransactionScope? scope = FluentTransactionScope.current;
    return scope == null || !identical(FluentSpace._ofDb(scope.dbName), this) ? null : FluentOutboxCore.accountsByDb[scope.dbName];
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
