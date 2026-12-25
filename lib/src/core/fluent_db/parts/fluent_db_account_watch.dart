// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../fluent_db.dart';

/// What a watch of an account group table reacts to: the active account changed or an account database opened (both
/// with no field set), an account database is about to close ([closing], its name), an account was deleted
/// ([removed], its id).
typedef _AccountSignal = ({String? closing, String? removed});

/// Watches of account group tables ([FluentDb.watch] and the other streams of a call by type): which account's
/// database they read, and when they move to another one.
///
/// Responsibilities:
/// * the signals of the account lifecycle ([_signalAccounts]): sent by `_setActive`, the run-time open and close of an
///   account database, `close`, `init` and the deletion of an account;
/// * [_accountStream]: one stream that runs the watch in the right account's database and starts it again there when
///   the account (or its database) changes.
extension _FluentDbAccountWatch on FluentSpace {
  /// Tells the account watches to look again (see [_AccountSignal]). Synchronous: a watch of a closing database stops
  /// before the close goes on, so it never reads a database that is gone.
  void _signalAccounts({String? closing, String? removed}) {
    if (_accountSignals.hasListener) _accountSignals.add((closing: closing, removed: removed));
    _statusChanged(); // the states of the accounts follow the same events
  }

  /// A stream of a table of the account group [group], made by [open] for one account (its call with `account:`).
  ///
  /// * Following (no [pinned]): runs in the active account's database. On a switch the old account's stream stops at
  ///   once and the new account's starts, which emits its result first (an empty one too), so the last value is never
  ///   the old user's. When the active account signs out (nobody active) it emits [empty] once (an empty list, `null`;
  ///   nothing when [empty] is `null`) and then stays open and silent until someone signs in.
  /// * Pinned to [pinned]: runs in that account's database while another one is active (opened when the stream starts,
  ///   like every call with `account:`). Silent while its database is closed (signed out), goes on with a fresh result
  ///   when it opens again; ends with an `accountRemoved` error when the account is deleted.
  ///
  /// Errors of the inner stream are forwarded; the stream never ends on its own except after `accountRemoved`.
  Stream<R> _accountStream<R>(FluentAccountGroup group, String? pinned, Stream<R> Function(String accountId) open, {R Function()? empty}) {
    late final StreamController<R> controller;
    StreamSubscription<_AccountSignal>? signals;
    StreamSubscription<R>? inner;
    String? innerDb; // the database [inner] reads
    bool onAccount = false; // following: an account was active since the last [empty] (the screen may show its rows)

    // Counted as a watch of [innerDb] while [inner] runs: the pool never closes a watched account.
    void forget() {
      final String? db = innerDb;
      inner = null;
      innerDb = null;
      if (db != null) _countWatch(db, -1);
    }

    void stopInner() {
      final StreamSubscription<R>? old = inner;
      forget();
      old?.cancel().ignore();
    }

    void start(String accountId) {
      late final StreamSubscription<R> sub;
      innerDb = group.dbNameOf(accountId);
      _countWatch(innerDb!, 1);
      // The zone tells the provider's stream that it already follows its account (it does not do so again).
      sub = runZoned(
        () => open(accountId).listen(
          controller.add,
          onError: controller.addError,
          onDone: () {
            // An inner stream that ended (a lookup error): the next signal may start it again.
            if (identical(inner, sub)) forget();
          },
        ),
        zoneValues: {FluentDbInternals.followedKey: true},
      );
      inner = sub;
    }

    void onSignal(_AccountSignal signal) {
      if (controller.isClosed) return;
      if (pinned != null && signal.removed == pinned) {
        stopInner();
        signals?.cancel().ignore();
        controller.addError(
          FluentLog.raise(
            FluentConfigException(
              '${FluentAccountIds.label(pinned)} was deleted, so a watch pinned to it ended.',
              code: FluentErrorCode.accountRemoved,
              hint: 'Cancel the watches of an account before you sign it out with its data deleted (or remove it), or listen without account: to follow the active account.',
            ),
            tag: 'FluentDb:watch',
          ),
          StackTrace.current,
        );
        controller.close().ignore();
        return;
      }
      final String? accountId = pinned ?? _activeAccount;
      final String? db = accountId == null ? null : group.dbNameOf(accountId);
      if (inner != null && innerDb == db && db != signal.closing) return;
      stopInner();
      if (pinned == null && accountId == null && onAccount) {
        // Signed out: the old user's rows must not stay on screen.
        onAccount = false;
        if (empty != null) controller.add(empty());
        return;
      }
      if (pinned == null && accountId != null) onAccount = true;
      // Only an open database: a closed one stays closed (silent) until something opens it.
      if (db != null && db != signal.closing && _groupedRegistry.containsKey(db)) start(accountId!);
    }

    controller = StreamController<R>(
      onListen: () {
        signals = _accountSignals.stream.listen(onSignal);
        final String? accountId = pinned ?? _activeAccount;
        // The first run opens a closed database, like every call (and fails like them: an unknown account).
        if (accountId != null) {
          onAccount = true;
          start(accountId);
        }
      },
      onCancel: () {
        stopInner();
        return signals?.cancel();
      },
    );
    return controller.stream;
  }
}
