// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../fluent_db.dart';

// Owns `moveAccount` and finishing a move after a restart.

extension _FluentDbAccountMove on FluentSpace {
  /// [FluentDb.moveAccount]: checks both accounts, then [_runMove]. A move of [from] that did not finish must go on
  /// into the same target.
  Future<FluentMoveReport> _moveAccount(String from, String to, FluentMoveConflicts? conflicts) => _accountOp(() async {
    FluentAccountIds.check(from);
    FluentAccountIds.check(to);
    if (from == to) {
      throw FluentLog.raise(FluentArgumentException('accounts', 'from and to are the same account.', hint: 'Move into another account: FluentDb.moveAccount(from: guestId, to: userId).'), tag: _FluentDbAccounts._tag);
    }
    _requireAccountGroups();
    for (final Type type in conflicts?.types ?? const <Type>[]) {
      if (FluentDbInternals.accountGroupOf(space: this, modelType: type) == null) {
        throw FluentLog.raise(
          FluentArgumentException('onConflict', 'a rule is given for $type, which is not a model of an account group.', hint: 'List rules only for models of FluentGroup.account groups; shared models do not move.'),
          tag: _FluentDbAccounts._tag,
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
        tag: _FluentDbAccounts._tag,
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
          tag: _FluentDbAccounts._tag,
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
        tag: _FluentDbAccounts._tag,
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
      // A worker that listed the accounts before must not take the source while it moves, and send what the target sends.
      if (await _stopWorkerOn(from)) {
        throw FluentLog.raise(
          FluentConfigException(
            '${FluentAccountIds.label(from)} is being synced by a background worker now.',
            code: FluentErrorCode.accountBusy,
            hint: 'Try again when the worker run ended (a few seconds to minutes).',
          ),
          tag: _FluentDbAccounts._tag,
        );
      }
      // The source leaves sync first (a running run ends): nothing of it is sent while it moves.
      for (final String db in sourceDbs) {
        await _runDbHooks(_hooks.beforeCloseDatabase, db);
      }
      for (final FluentAccountGroup g in groups) {
        // Files first: a row in the target never names one that is not there.
        await providers(to, g).first.takeFilesOf(providers(from, g).first);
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
          await _runDbHooks(_hooks.afterOpenDatabase, db); // syncs again
        }
      } else {
        // Part of it is in the target: the source must not change before the rest follows.
        await FluentDbInternals.closeAccount(space: this, from);
        FluentLog.info('${FluentAccountIds.label(from)} is partly moved into ${FluentAccountIds.label(to)}; the next moveAccount call of these accounts or the next start finishes it.', tag: _FluentDbAccounts._tag);
      }
      rethrow;
    }
    // Ends the stored move in the write that marks the source for deletion. When it fails, the source stays blocked like
    // after a failure above: its rows are in the target.
    await _deleteAccountNow(from);
    FluentLog.info('${FluentAccountIds.label(from)} moved into ${FluentAccountIds.label(to)}: $report.', tag: _FluentDbAccounts._tag);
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
          tag: _FluentDbAccounts._tag,
          hint: 'Call FluentDb.moveAccount(from: ..., to: ..., onConflict: ...) with the same accounts and rules again; calls into the moved account fail with accountBusy until then.',
        );
        continue;
      }
      try {
        await _runMove(m.source, m.target, null);
        FluentLog.info('${FluentAccountIds.label(m.source)}: an interrupted move was finished.', tag: _FluentDbAccounts._tag);
      } catch (e, st) {
        FluentLog.report(e, stackTrace: st, tag: _FluentDbAccounts._tag); // stays blocked; the next start tries again
      }
    }
  }

  /// Runs the database hooks [hooks] for [dbName]; a failing hook is reported.
  Future<void> _runDbHooks(List<Future<void> Function(String dbName)> hooks, String dbName) async {
    for (final Future<void> Function(String dbName) hook in List.of(hooks)) {
      try {
        await hook(dbName);
      } catch (e, st) {
        FluentLog.report(e, stackTrace: st, tag: _FluentDbAccounts._tag);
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
}
