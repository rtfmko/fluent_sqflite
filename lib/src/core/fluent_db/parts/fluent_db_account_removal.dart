// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../fluent_db.dart';

// Owns the end of an account: deletion, retirement with unsent changes and the split of its files.

extension _FluentDbAccountRemoval on FluentSpace {
  /// `deleteDatabases()` without a dbKey: every account goes (open, closed, retired and the drain copies of fresh
  /// sign-ins), its secrets too, then the registry itself once nothing is left to finish.
  Future<void> _deleteAllAccounts() => _accountOp(() async {
    if (_accountGroups.isEmpty) return;
    await _loadKnownAccounts();
    final List<FluentAccount> all = await _registry.list();
    for (final FluentAccount a in all) {
      await _registry.markDeleting(a.id, await _filesToDelete(a.id)); // all of them first: a crash finishes every one
    }
    // Drain copies first: they share their user's secrets, which go with the user's record.
    for (final FluentAccount a in [...all.where((a) => FluentAccountIds.isDrainKey(a.id)), ...all.where((a) => !FluentAccountIds.isDrainKey(a.id))]) {
      await _deleteAccountNow(a.id);
    }
    if (!await _registry.deleteIfEmpty()) FluentLog.debug('The account registry is kept: it still has deletions to finish.', tag: _FluentDbAccounts._tag);
    // Known: there is no account. A call into a deleted one must not make its file again.
    _knownAccounts.clear();
    _knownLoaded = true;
  });

  /// The files a deletion of [accountId] removes: those of the declared groups, and those next to them that carry its hash
  /// (of an account group an app update no longer declares).
  Future<List<String>> _filesToDelete(String accountId) async {
    final List<String> files = await _accountFiles(accountId);
    final String end = '_${FluentAccountIds.short(accountId)}.db';
    final Set<String> folders = {dirname(await FluentLifecycleHooks.databasePath(null, _nameOf('x'))), ...files.map(dirname)};
    return {
      ...files,
      for (final String folder in folders)
        for (final String file in _mainFilesIn(Directory(folder)))
          if (file.endsWith(end)) join(folder, file),
    }.toList();
  }

  /// Deletes [accountId]'s databases now (unsent changes dropped). First one registry write marks it with its files, and
  /// ends its active state and its moves: when that fails nothing changed, after it a crash is finished at the next start.
  /// Then every connection closes and the files go, each with its `-wal` / `-shm` / `-journal`. A background worker holding the claim to sync one of its files keeps
  /// them until the next start (it may be sending from them now). Runs inside an account operation.
  /// [secrets]: `false` when the caller already removed the secrets it shares with its user.
  Future<void> _deleteAccountNow(String accountId, {bool secrets = true}) async {
    final List<String> files = await _filesToDelete(accountId);
    await _registry.markDeleting(accountId, files);
    if (_activeAccount == accountId) _setActive(null);
    // Until the files are gone: a call with `account:` that waits for the close would make them again.
    _deletingAccounts.add(accountId);
    try {
      await _closeAndDelete(accountId, files, secrets: secrets);
    } finally {
      _deletingAccounts.remove(accountId);
    }
  }

  /// The part of [_deleteAccountNow] after the account is marked for deletion.
  Future<void> _closeAndDelete(String accountId, List<String> files, {required bool secrets}) async {
    final bool held = await _stopWorkerOn(accountId);
    await FluentDbInternals.closeAccount(space: this, accountId);
    if (_waitingSplits.remove(accountId) != null) await _dropEmptySplits(accountId);
    _retiredAccounts.remove(accountId);
    _signedOutKept.remove(accountId);
    // A move it takes part in ends: as the source its data is gone, as the target there is nowhere to move to (the
    // source, complete, takes calls again).
    final List<String> sources = [for (final MapEntry<String, String> m in _pendingMoves.entries) if (m.key == accountId || m.value == accountId) m.key];
    for (final String source in sources) {
      _pendingMoves.remove(source);
      _movingAccounts.remove(source);
    }
    _FluentDbAccountStatus._forgetClosedCounts(files);
    _knownAccounts.remove(accountId);
    _signalAccounts(removed: accountId); // a watch pinned to it ends
    if (secrets) await _afterAccountDeleted(accountId);
    if (held) {
      FluentLog.info('${FluentAccountIds.label(accountId)} is deleted at the next start: a background worker syncs its data now, or its file is busy.', tag: _FluentDbAccounts._tag);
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
  ///
  /// The user's account and its earlier sign-ins that still send share the secrets: they go with the last of them.
  Future<void> _afterAccountDeleted(String accountId) async {
    final String user = FluentAccountIds.publicId(accountId);
    if (accountId != user && await _registry.get(user) != null) return; // signed in again, or its own deletion does it
    if (await _registry.stillSends(user)) return;
    await _registry.addPendingRemoval(user);
    await _removeSecretsOf(user);
  }

  /// Runs the hooks for [accountId]; forgets the noted removal once every one succeeded, and returns whether they did.
  Future<bool> _removeSecretsOf(String accountId) async {
    bool done = _hooks.accountDeleted.isNotEmpty;
    for (final Future<void> Function(String accountId) hook in List.of(_hooks.accountDeleted)) {
      try {
        await hook(accountId);
      } catch (e, st) {
        done = false;
        FluentLog.report(e, stackTrace: st, tag: _FluentDbAccounts._tag);
      }
    }
    if (done) await _registry.dropPendingRemoval(accountId);
    return done;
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
      fullCheck: fullCheck ?? _accountGroups.values.map((g) => g.config.fullFileCheck).nonNulls.firstOrNull ?? config.fullFileCheck,
      busyKey: busyKey ?? _nameOf(file.endsWith('.db') ? file.substring(0, file.length - 3) : file),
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
      return await FluentManualClaim.workerHolds(raw);
    } catch (e) {
      if (TableHelper.isCorrupt(e)) return false; // no worker syncs a damaged file; "held" would keep it forever
      FluentLog.debug('A file marked for deletion could not be checked: $e', tag: _FluentDbAccounts._tag);
      return true;
    } finally {
      await raw?.close();
    }
  }

  /// The account [accountId] signs out and nothing more of it may be sent: a background worker that syncs one of its
  /// databases ends the call it started and stops with them, and a run that has not come to them yet leaves them out
  /// ([FluentManualClaim.keepWorkersOff]). Returns whether a worker holds one now: its files must not be deleted under
  /// it. A file that cannot be asked (busy longer than `busyTimeout`) is no reason to keep the user signed in: it is
  /// reported and counts as held, so its files go at the next start; a damaged one is free (no worker syncs it).
  Future<bool> _stopWorkerOn(String accountId) async {
    bool held = false;
    for (final FluentAccountGroup g in _accountGroups.values) {
      if (g.inMemory) continue;
      final List<FluentProvider>? providers = _groupedRegistry[g.dbNameOf(accountId)]?.all;
      Database? raw;
      try {
        if (providers != null && providers.isNotEmpty) {
          held = await providers.first.bookkeeping(FluentManualClaim.keepWorkersOff, write: true) || held;
          continue;
        }
        final String path = await FluentLifecycleHooks.databasePath(g.directory, g.dbNameOf(accountId));
        if (!File(path).existsSync()) continue;
        raw = await _openOwnConnection(path);
        held = await raw.transaction(FluentManualClaim.keepWorkersOff) || held;
      } catch (e, st) {
        if (TableHelper.isCorrupt(e)) continue;
        held = true;
        FluentLog.report(e, stackTrace: st, tag: _FluentDbAccounts._tag);
      } finally {
        await raw?.close();
      }
    }
    return held;
  }

  /// Whether a background worker holds a live claim to sync one of [accountId]'s open databases (the executor lease of
  /// `__fluent_sync_owner`): its files must not be moved under it. One that cannot be asked counts as held.
  Future<bool> _heldByWorker(String accountId) async {
    for (final FluentAccountGroup g in _accountGroups.values) {
      final List<FluentProvider>? providers = _groupedRegistry[g.dbNameOf(accountId)]?.all;
      if (providers == null || providers.isEmpty) continue;
      try {
        final bool held = await providers.first.bookkeeping(FluentManualClaim.workerHolds, write: false);
        if (held) return true;
      } catch (e, st) {
        FluentLog.report(e, stackTrace: st, tag: _FluentDbAccounts._tag);
        if (!TableHelper.isCorrupt(e)) return true;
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
        if (p is FluentSyncable) {
          final FluentPendingWindow w = await p.pendingWindow();
          n += w.count + w.blocked;
        }
      }
      n += await providers.first.bookkeeping((ex) async {
        if ((await ex.rawQuery("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = '__fluent_outbox'")).isEmpty) return 0;
        return Sqflite.firstIntValue(await ex.rawQuery("SELECT COUNT(*) FROM __fluent_outbox WHERE kind = 'event' AND status IN ('pending', 'failed', 'sending', 'early')")) ?? 0;
      }, write: false);
    }
    return n;
  }

  /// `signOut(data: delete)`: lets the sync engine drop what its routes do not send after a sign-out
  /// ([FluentLifecycleHooks.beforeRetire]), then counts the unsent changes. None: `false` (the caller deletes now).
  /// Some: the account is retired (stored with the time), stops being active, and stays open so the sync engine sends
  /// them (push only); `true`. [keep] (`data: sendAndKeep`): its data stays when the drain ends ([_drainCheck]).
  Future<bool> _retire(String accountId, {bool keep = false}) async {
    await _openAccountDbs(accountId);
    for (final Future<void> Function(String accountId) hook in List.of(_hooks.beforeRetire)) {
      try {
        await hook(accountId);
      } catch (e, st) {
        FluentLog.report(e, stackTrace: st, tag: _FluentDbAccounts._tag);
      }
    }
    final int unsent = await _unsentOf(accountId);
    if (unsent == 0) return false;
    await _registry.retire(accountId, keep: keep);
    _retiredAccounts[accountId] = FluentClock.millis;
    _retirements[accountId] = (_retirements[accountId] ?? 0) + 1;
    keep ? _keptRetired.add(accountId) : _keptRetired.remove(accountId);
    _signedOutKept.remove(accountId); // it sends again, until the drain ends
    if (_activeAccount == accountId) _setActive(null);
    _applyAccountPriority();
    for (final void Function() hook in List.of(_hooks.afterRetire)) {
      hook();
    }
    FluentLog.info('${FluentAccountIds.label(accountId)} signed out; $unsent unsent change(s) are sent first, then its data is ${keep ? 'kept for the next sign-in' : 'deleted'}.', tag: _FluentDbAccounts._tag);
    return true;
  }

  /// After a sync run of the retired [accountId] (the sync engine), and at start: [drained] (nothing left to send)
  /// deletes it; else, once [FluentAccountsConfig.drainFor] has passed since the sign-out, it is deleted with the
  /// changes still waiting (an `unsentChangesDiscarded` warning with their count). Nothing for an account that is not
  /// retired (signed in again meanwhile). One whose data stays (`sendAndKeep`) is closed instead, the changes still waiting
  /// with it. Returns whether the drain ended. Runs inside an account operation. [retirement]: the sign-out the caller
  /// looked at ([FluentDbInternals.retirementOf]); after a later one it is not over yet.
  Future<bool> _drainCheck(String accountId, {required bool drained, int? retirement}) async {
    final int? since = _retiredAccounts[accountId];
    if (since == null || (retirement != null && retirement != (_retirements[accountId] ?? 0))) return false;
    if (_waitingSplits[accountId] ?? false) return false; // its files are not at its names
    final Duration? limit = _drainFor;
    final bool expired = !drained && limit != null && FluentClock.millis >= since + limit.inMilliseconds;
    if (!drained && !expired) return false;
    // Also when drained: an account the app gives no route (or a synced table without one) still holds changes.
    int? left;
    try {
      await _openAccountDbs(accountId); // at a start it is still closed, and a closed one counts as empty
      left = await _unsentOf(accountId);
    } catch (e, st) {
      FluentLog.report(e, stackTrace: st, tag: _FluentDbAccounts._tag); // a file that does not open: deleted all the same
    }
    if (_keptRetired.contains(accountId)) {
      await _closeSignedOut(accountId);
      FluentLog.info(
        left == 0
            ? '${FluentAccountIds.label(accountId)} sent its last changes; its data is kept.'
            : '${FluentAccountIds.label(accountId)} stopped sending with ${left ?? 'an unknown number of'} change(s) waiting; they are kept with its data and sent after its next sign-in.',
        tag: _FluentDbAccounts._tag,
      );
      return true;
    }
    await _deleteAccountNow(accountId);
    if (expired) {
      FluentLog.issue(
        FluentIssueKind.unsentChangesDiscarded,
        '${FluentAccountIds.label(accountId)} could not send ${left == null ? 'its changes (its file could not be read, so their number is not known)' : '$left change(s)'} within ${limit.inDays > 0 ? '${limit.inDays} day(s)' : '$limit'} after its sign-out; they were deleted with its data.',
        tag: _FluentDbAccounts._tag,
        hint: 'Keep the server reachable for signed-out users, or raise FluentAccountsConfig(drainFor: ...) (null keeps trying).',
        context: {'dropped': left ?? 'unknown'},
      );
    } else if (left != null && left > 0) {
      FluentLog.issue(
        FluentIssueKind.unsentChangesDiscarded,
        '${FluentAccountIds.label(accountId)} has $left change(s) that no route sends; they were deleted with its data.',
        tag: _FluentDbAccounts._tag,
        hint: 'Give the account a route in FluentSyncSetup.accountRoutes while it drains, or sign out with FluentAccountData.sendAndKeep.',
        context: {'dropped': left},
      );
    } else {
      FluentLog.info('${FluentAccountIds.label(accountId)} sent its last changes; its data is deleted.', tag: _FluentDbAccounts._tag);
    }
    return true;
  }

  /// Deletes the files of accounts marked for deletion ([FluentAccountRegistry.markDeleting]) and forgets them; files
  /// that cannot be deleted yet (held by another process) stay for a later start, or the next sign-in of that account
  /// ([only]).
  Future<void> _finishPendingDeletes({String? only}) async {
    for (final FluentPendingDelete pending in await _registry.pendingDeletes()) {
      if ((only != null && pending.account.id != only) || _accountIsOpen(pending.account.id)) continue;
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
  ///
  /// A split of this account that waits already is finished instead: a second one would take the next user's files.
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
    if (_waitingSplits.containsKey(accountId)) {
      await _finishSplits(only: accountId);
      if (!_waitingSplits.containsKey(accountId)) return;
      throw _splitBusy(accountId);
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
    await _whileFilesMove(accountId, () => _moveToKey(accountId, key, retiredAt));
    try {
      await _openAccountDbs(key); // drains on: the sync engine joins it
    } catch (e, st) {
      FluentLog.report(e, stackTrace: st, tag: _FluentDbAccounts._tag); // the next start opens it again
    }
    FluentLog.info('${FluentAccountIds.label(accountId)} starts clean; the unsent changes of its last sign-out are still sent from ${FluentAccountIds.label(key)}.', tag: _FluentDbAccounts._tag);
  }

  FluentConfigException _splitBusy(String accountId, {Object? cause, StackTrace? stackTrace}) => FluentLog.raise(
    FluentConfigException(
      '${FluentAccountIds.label(accountId)} could not set aside or take back the changes of its last sign-out${cause == null ? '.' : ': ${FluentLog.redactError(cause)}'}',
      code: FluentErrorCode.accountBusy,
      hint: 'Another process probably holds its files. Try again later, or sign in without fresh: to take that database back.',
      cause: cause,
      stackTrace: stackTrace,
    ),
    tag: _FluentDbAccounts._tag,
  );

  /// Runs [body], which closes and renames the files of [accountId]; calls that would open them wait until it ended.
  Future<R> _whileFilesMove<R>(String accountId, Future<R> Function() body) async {
    final Completer<void> done = _movingFiles[accountId] = Completer<void>();
    try {
      return await body();
    } finally {
      _movingFiles.remove(accountId);
      done.complete();
    }
  }

  /// The files of the retired [accountId] go to [key] ([_splitRetired], after the split is stored).
  Future<void> _moveToKey(String accountId, String key, int retiredAt) async {
    await FluentDbInternals.closeAccount(space: this, accountId); // the sync engine leaves its databases first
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
        // It sends on: opened again once the names are free.
        unawaited(_accountOp(() => _reopenRetired(accountId)));
      } catch (e2, st2) {
        _waitingSplits[accountId] = await _filesAway(accountId, key);
        FluentLog.report(e2, stackTrace: st2, tag: _FluentDbAccounts._tag);
      }
      throw _splitBusy(accountId, cause: e, stackTrace: st);
    }
    await _registry.finishSplit(accountId, key);
    _retiredAccounts[key] = retiredAt; // deleted once drained, also after sendAndKeep: nobody can sign in to it
  }

  /// Opens the databases of [accountId] when it is still retired, so its changes are sent; a failure waits for the next start.
  Future<void> _reopenRetired(String accountId) async {
    if (!_retiredAccounts.containsKey(accountId)) return;
    try {
      await _openAccountDbs(accountId);
    } catch (e, st) {
      FluentLog.report(e, stackTrace: st, tag: _FluentDbAccounts._tag);
    }
  }

  /// The drain keys of the splits of [accountId] that did not finish.
  Future<List<String>> _splitsOf(String accountId) async => [
    for (final String key in await _registry.pendingSplits())
      if (FluentAccountIds.publicId(key) == accountId) key,
  ];

  /// Whether a file of [accountId] is only at the names of [key].
  Future<bool> _filesAway(String accountId, String key) async =>
      (await _splitFiles(accountId, key)).any((f) => File(f.to).existsSync() && !File(f.from).existsSync());

  /// Forgets the splits of [accountId] that moved no file: its data goes under its own name, and nothing waits for them.
  Future<void> _dropEmptySplits(String accountId) async {
    for (final String key in await _splitsOf(accountId)) {
      if (!await _anyFileOf(key)) await _registry.dropSplit(key);
    }
  }

  /// The user of [accountId] signs in without `fresh:` while a split of the last sign-out waits ([_waitingSplits]): the
  /// database is the user's again. Files that moved come back (claimed first: a crash in between is finished as a
  /// split at the next start), and the split is forgotten, so no later start takes them. A file whose name is in use again
  /// stays with the key and is sent from there.
  Future<void> _takeBackSplits(String accountId) async {
    try {
      await _whileFilesMove(accountId, () async {
        for (final String key in await _splitsOf(accountId)) {
          final List<({String from, String to})> files = await _splitFiles(accountId, key);
          _FluentDbAccountStatus._forgetClosedCounts([for (final f in files) ...[f.from, f.to]]);
          bool stays = false;
          for (final ({String from, String to}) f in files) {
            if (!File(f.to).existsSync()) continue;
            if (File(f.from).existsSync()) {
              stays = true;
              continue;
            }
            _FluentDbAccounts._finishRename(f.from, f.to);
            await _claimFileFor(f.to, accountId);
            _FluentDbAccounts._renameDb(f.to, f.from);
          }
          if (stays) {
            await _endSplit(accountId, key, files);
          } else {
            await _registry.dropSplit(key);
          }
        }
      });
    } catch (e, st) {
      throw _splitBusy(accountId, cause: e, stackTrace: st);
    }
    _waitingSplits.remove(accountId);
  }

  /// The files at the names of [key] are its own: claimed for it, and it drains as a retired account. [accountId], when
  /// still retired, is a new account from now on.
  Future<void> _endSplit(String accountId, String key, List<({String from, String to})> files) async {
    for (final ({String from, String to}) f in files) {
      if (File(f.to).existsSync()) await _claimFileFor(f.to, key);
    }
    await _registry.finishSplit(accountId, key);
    final FluentAccount? drain = await _registry.get(key);
    final FluentAccount? user = await _registry.get(accountId);
    if (user?.state != FluentAccountState.retired) _retiredAccounts.remove(accountId);
    _retiredAccounts[key] = (drain?.retiredAt ?? FluentClock.now()).millisecondsSinceEpoch;
  }

  /// Whether a database file of [accountId], or a side file of one, exists.
  Future<bool> _anyFileOf(String accountId) async => (await _accountFiles(accountId)).any(
    (path) => ['', ..._FluentDbAccounts._sideFiles].any((part) => File('$path$part').existsSync()) || Directory('$path${FluentFileFolder.suffix}').existsSync(),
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

  /// Finishes the splits a crash or a failure interrupted ([_splitRetired]), at start and (for the account [only]) when it
  /// signs in with `fresh:` again: half-moved files are brought together ([_FluentDbAccounts._finishRename]), files not
  /// moved yet move (unless a background worker syncs them now: later, [_waitingSplits]), every moved file is claimed for
  /// its key, then the key drains on as a retired account and the user's id is a new account. A main file already at
  /// the key's name wins: a file at the user's name next to it is the new account's.
  ///
  /// Files move only while the account is still retired. Else its user signed in since (or removed it), and the files at
  /// its names are not those of the sign-out any more: a split that had moved none is forgotten.
  Future<void> _finishSplits({String? only}) async {
    if (only == null) _waitingSplits.clear();
    for (final String key in await _registry.pendingSplits()) {
      final String accountId = FluentAccountIds.publicId(key);
      if (only != null && accountId != only) continue;
      try {
        final bool done = await _whileFilesMove(accountId, () => _finishSplit(accountId, key));
        if (done) {
          _waitingSplits.remove(accountId);
        } else {
          _waitingSplits[accountId] = await _filesAway(accountId, key);
        }
        if (done && only != null) await _reopenRetired(key);
      } catch (e, st) {
        _waitingSplits[accountId] = await _filesAway(accountId, key);
        FluentLog.report(e, stackTrace: st, tag: _FluentDbAccounts._tag);
      }
      if (only != null && _waitingSplits[only] == false) unawaited(_accountOp(() => _reopenRetired(only)));
    }
  }

  /// One split of [_finishSplits]; `false` when a background worker holds a file that has to move.
  Future<bool> _finishSplit(String accountId, String key) async {
    final List<({String from, String to})> files = await _splitFiles(accountId, key);
    final FluentAccount? user = await _registry.get(accountId);
    final bool moves = user?.state == FluentAccountState.retired;
    if (!moves && user != null && !await _anyFileOf(key)) {
      await _registry.dropSplit(key);
      return true;
    }
    if (_accountIsOpen(accountId) && moves) await FluentDbInternals.closeAccount(space: this, accountId);
    _FluentDbAccountStatus._forgetClosedCounts([for (final f in files) ...[f.from, f.to]]);
    for (final ({String from, String to}) f in files) {
      if (moves || !File(f.from).existsSync()) _FluentDbAccounts._finishRename(f.from, f.to); // before the worker check opens a file
    }
    if (moves) {
      for (final ({String from, String to}) f in files) {
        if (!File(f.to).existsSync() && await _fileHeldByWorker(f.from)) {
          FluentLog.info('${FluentAccountIds.label(accountId)}: setting aside its last sign-out is finished later: a background worker syncs it now.', tag: _FluentDbAccounts._tag);
          return false;
        }
      }
      for (final ({String from, String to}) f in files) {
        if (!File(f.to).existsSync()) _FluentDbAccounts._renameDb(f.from, f.to);
      }
    }
    await _endSplit(accountId, key, files);
    FluentLog.info('${FluentAccountIds.label(accountId)}: an interrupted clean sign-in was finished.', tag: _FluentDbAccounts._tag);
    return true;
  }
}
