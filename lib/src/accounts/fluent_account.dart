// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

import 'fluent_account_ids.dart';

/// Where an account is in its life, as `FluentDb.accounts()` reports it.
enum FluentAccountState {
  /// The signed-in account that calls without `account:` use. At most one account is active.
  active,

  /// Known and its database is open in this app run, but another account (or none) is active.
  open,

  /// Known, its database is closed; it opens again when used or synced.
  closed,

  /// Signed out with unsent changes: its database only sends them (push only) until they are drained or the drain
  /// deadline passes, then it is deleted (or closed, with `FluentAccountData.sendAndKeep`). Signing in with the same id takes it back.
  retired,

  /// Its files are being deleted. A crash in the middle is finished at the next start.
  deleting,
}

/// An account the library knows: one signed-in user with its own database files.
///
/// Read with `FluentDb.accounts()`. The [id] is the app's own user id (compared exactly, case-sensitive); the library
/// never writes it to logs, issues or file names (they show [FluentAccount.toString]'s short hash instead).
final class FluentAccount {
  /// Creates an account record (the library builds them from its registry).
  const FluentAccount({
    required this.id,
    required this.state,
    required this.createdAt,
    required this.lastUsed,
    this.meta = const {},
    this.retiredAt,
  });

  /// The app's user id this account belongs to.
  final String id;

  /// Where the account is in its life.
  final FluentAccountState state;

  /// The app's own data about the account (given to `signIn(id, meta: ...)`), e.g. a role. JSON values only.
  final Map<String, Object?> meta;

  /// When the account was first signed in.
  final DateTime createdAt;

  /// When the account was last made active or used.
  final DateTime lastUsed;

  /// When the account was signed out with unsent changes ([FluentAccountState.retired]); `null` otherwise.
  final DateTime? retiredAt;

  /// The same account in another [state].
  FluentAccount withState(FluentAccountState state) =>
      FluentAccount(id: id, state: state, createdAt: createdAt, lastUsed: lastUsed, meta: meta, retiredAt: retiredAt);

  /// Shows the short hash of the id, never the id itself (the text may end up in logs or crash reports).
  @override
  String toString() => 'FluentAccount(${FluentAccountIds.label(id)}, ${state.name})';
}
