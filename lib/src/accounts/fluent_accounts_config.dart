// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

/// Settings of the accounts (`FluentDb.init(..., accounts: FluentAccountsConfig(...))`). Every field is optional.
///
/// ```dart
/// await FluentDb.init(groups, accounts: const FluentAccountsConfig(startAccount: FluentStartAccount.none));
/// ```
final class FluentAccountsConfig {
  /// Creates the account settings.
  const FluentAccountsConfig({
    this.startAccount = FluentStartAccount.last,
    this.drainFor = const Duration(days: 7),
    this.maxOpen = 4,
    this.closeIdleAfter = const Duration(minutes: 5),
  });

  /// A [maxOpen] above this is used, with a `costlySetting` warning (more open databases cost memory and file handles,
  /// see the accounts guide).
  static const int maxOpenLimit = 16;

  /// A [closeIdleAfter] longer than this is used, with a `costlySetting` warning.
  static const Duration closeIdleLimit = Duration(minutes: 10);

  /// How many accounts may be open at once, the active one included (at least 1). Opening one more closes the account
  /// used longest ago that is idle; when every open account is busy, it opens anyway (an `accountsOverLimit` warning)
  /// and the next one to become idle closes. Above [maxOpenLimit] the connection budget of 32 grows with it.
  final int maxOpen;

  /// How long an open account that is not active stays open while idle: nothing queued or running, no unsent changes,
  /// no watch on it. `null` or zero closes it as soon as it is idle. The active account and the shared databases never
  /// close on their own; a closed account opens again on its next call (fast: its schema check is skipped when nothing
  /// changed).
  final Duration? closeIdleAfter;

  /// Which account is active after `init`: the one active when the app last ran (default), none, or a fixed id.
  final FluentStartAccount startAccount;

  /// How long an account signed out with unsent changes (`signOut()`, retired) keeps trying to send them. Then its data
  /// is deleted with the changes still waiting (an `unsentChangesDiscarded` warning with their count), or, with
  /// [FluentAccountData.sendAndKeep], stays on the device with them. `null` keeps
  /// trying until they are sent. Counted with the library's clock from the sign-out; a clock set back never deletes
  /// early.
  final Duration? drainFor;

  @override
  String toString() => 'FluentAccountsConfig(startAccount: $startAccount, drainFor: $drainFor, maxOpen: $maxOpen, closeIdleAfter: $closeIdleAfter)';
}

/// Which account `FluentDb.init` makes active ([FluentAccountsConfig.startAccount]). The other known accounts stay
/// closed until they are used or synced.
sealed class FluentStartAccount {
  const FluentStartAccount._();

  /// The account that was active when the app last ran (none on a fresh install, or after it signed out).
  static const FluentStartAccount last = _FluentStartLast();

  /// Nobody: the app calls `FluentDb.signIn` / `switchTo` itself. The stored active account is kept for a later start.
  static const FluentStartAccount none = _FluentStartNone();

  /// The account [accountId], signed in at start (made when it is new), e.g. a kiosk or a single-user app.
  const factory FluentStartAccount.id(String accountId) = FluentStartAccountId;
}

final class _FluentStartLast extends FluentStartAccount {
  const _FluentStartLast() : super._();

  @override
  String toString() => 'FluentStartAccount.last';
}

final class _FluentStartNone extends FluentStartAccount {
  const _FluentStartNone() : super._();

  @override
  String toString() => 'FluentStartAccount.none';
}

/// [FluentStartAccount.id]: a fixed account signed in at start.
final class FluentStartAccountId extends FluentStartAccount {
  /// Signs [accountId] in at start.
  const FluentStartAccountId(this.accountId) : super._();

  /// The account signed in at start.
  final String accountId;

  /// Never shows the id (it may be personal data).
  @override
  String toString() => 'FluentStartAccount.id(...)';
}

/// What `FluentDb.signOut` does with the data of the account that leaves.
enum FluentAccountData {
  /// Unsent changes are sent first (the account is retired until they are drained, at most
  /// [FluentAccountsConfig.drainFor]), then its data is deleted; without unsent changes it is deleted at once. The
  /// default.
  delete,

  /// Unsent changes are sent first, like with [delete], but nothing is deleted: once they are sent, or
  /// [FluentAccountsConfig.drainFor] has passed, the account closes and its data stays for the next sign-in. Changes
  /// still waiting then are sent after that sign-in.
  sendAndKeep,

  /// Only closes the account: its data stays for the next sign-in, and nothing of it is sent before that, neither by
  /// the app's auto sync nor by a background worker. Your own `syncWithServer(account: ...)` still syncs it.
  keep,

  /// Deletes its data at once; unsent changes are dropped.
  deleteNow,
}
