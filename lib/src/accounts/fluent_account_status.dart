// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

import 'fluent_account.dart';
import 'fluent_account_ids.dart';

/// The work of one account now: its calls, its changes not on the server yet, and its last sync.
///
/// Read with `FluentDb.accountStatus(id)`, or follow every account with `FluentDb.accountStatusChanges`. The counts
/// are of the account's open databases: a closed account is not opened for its status, so its counts are 0 (the library
/// closes an idle account only when nothing waits to be sent; one closed with `signOut(data: FluentAccountData.keep)`
/// keeps its unsent changes for its next sign-in).
///
/// ```dart
/// final s = await FluentDb.accountStatus('u7');
/// if (s.isBusy) showBadge('${s.unsent} to send, ${s.queued} queued');
/// ```
final class FluentAccountStatus {
  /// A status (made by the library).
  const FluentAccountStatus({
    required this.accountId,
    required this.state,
    this.queued = 0,
    this.pending = 0,
    this.sending = 0,
    this.failed = 0,
    this.sent = 0,
    this.dead = 0,
    this.lastSentAt,
    this.lastPullAt,
  });

  /// The app's user id of the account.
  final String accountId;

  /// Where the account is in its life ([FluentAccountState.retired]: signed out, still sending its changes).
  final FluentAccountState state;

  /// Calls into the account's databases queued or running now (reads and writes).
  final int queued;

  /// Changes waiting to be sent: rows of state routes changed since their last push, and event entries.
  final int pending;

  /// Event entries being sent now.
  final int sending;

  /// Event entries whose last try failed; they are tried again later.
  final int failed;

  /// Entries the server took that are still listed (`FluentSyncSetup.keepSent`).
  final int sent;

  /// Entries the server refused for good; they wait for `retry` or `discard`.
  final int dead;

  /// When the server last took a change of this account (of the listed entries); `null` when none is listed.
  final DateTime? lastSentAt;

  /// The last pull of the account's routes in this app run; `null` before the first or without auto sync.
  final DateTime? lastPullAt;

  /// Changes not on the server yet: [pending] + [sending] + [failed].
  int get unsent => pending + sending + failed;

  /// Whether the account has work: a call queued or running, or a change not on the server yet.
  bool get isBusy => queued > 0 || unsent > 0;

  /// Whether the account is signed out and still sends its changes ([FluentAccountState.retired]).
  bool get isDraining => state == FluentAccountState.retired;

  /// The later of [lastSentAt] and [lastPullAt].
  DateTime? get lastSyncAt => lastSentAt == null || (lastPullAt != null && lastPullAt!.isAfter(lastSentAt!)) ? lastPullAt : lastSentAt;

  @override
  bool operator ==(Object other) =>
      other is FluentAccountStatus &&
      other.accountId == accountId &&
      other.state == state &&
      other.queued == queued &&
      other.pending == pending &&
      other.sending == sending &&
      other.failed == failed &&
      other.sent == sent &&
      other.dead == dead &&
      other.lastSentAt == lastSentAt &&
      other.lastPullAt == lastPullAt;

  @override
  int get hashCode => Object.hash(accountId, state, queued, pending, sending, failed, sent, dead, lastSentAt, lastPullAt);

  /// Shows the short hash of the id, never the id itself (the text may end up in logs or crash reports).
  @override
  String toString() =>
      'FluentAccountStatus(${FluentAccountIds.label(accountId)}, ${state.name}, queued: $queued, pending: $pending, sending: $sending, failed: $failed, sent: $sent, dead: $dead)';
}
