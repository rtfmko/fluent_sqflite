// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

import 'package:flutter/foundation.dart';

import '../interfaces/fluent_storable.dart';
import '../utils/utils.dart';
import 'db/fluent_key.dart';

/// What `syncWithServer` did.
class FluentSyncResult<T> {
  /// Creates a result.
  const FluentSyncResult({
    required this.strategy,
    required this.isSuccess,
    this.pushed = 0,
    this.pulled = 0,
    this.conflicts = 0,
    this.remoteDeleted = 0,
    this.rejected = 0,
    this.files = 0,
    this.errorMessage,
    this.error,
    this.isCancelled = false,
  });

  /// The strategy that ran.
  final FluentSyncStrategy strategy;

  /// Whether every step succeeded.
  final bool isSuccess;

  /// Whether the sync was stopped through its `FluentCancelToken` ([isSuccess] is false, [error] a
  /// `FluentCancelledException` with code `syncCancelled`). What was stored before the cancel stays.
  final bool isCancelled;

  /// Local changes the server accepted (rows + deletions; refused rows are counted in [rejected]).
  final int pushed;

  /// Server rows written locally.
  final int pulled;

  /// Server rows that met a local change not sent yet (kept local, or merged by `FluentConflictPolicy.merge`), and pushed changes
  /// the server did not apply because they were made from an old version (`FluentPushResult.accepted(conflicts:)`).
  final int conflicts;

  /// Rows deleted locally (soft or permanently, see `remoteDeletes`) because the server reported them deleted.
  final int remoteDeleted;

  /// Pushed rows the server refused (`FluentPushResult.accepted(rejected:)`): they stay on the device with the
  /// reason (`rejectedChanges`) and are not sent again until they change or `retryRejected` is called.
  final int rejected;

  /// Files of rows sent with `onUpload` in this sync.
  final int files;

  /// Why it failed, if [isSuccess] is false.
  final String? errorMessage;

  /// The original error, if any.
  final Object? error;

  /// Number of items handled (pushed + pulled).
  int get itemsProcessed => pushed + pulled;

  @override
  String toString() => 'FluentSyncResult(${strategy.name}, ${isSuccess ? 'ok' : isCancelled ? 'cancelled' : 'failed: $errorMessage'}, pushed: $pushed, pulled: $pulled, conflicts: $conflicts, remoteDeleted: $remoteDeleted${rejected == 0 ? '' : ', rejected: $rejected'}${files == 0 ? '' : ', files: $files'})';
}

/// What a `FluentSyncable` table is doing (see [FluentSyncStatus.state]).
enum FluentSyncState {
  /// No sync is running; the last one succeeded (or none ran yet).
  idle,

  /// `syncWithServer` is running (including its retries).
  syncing,

  /// The last sync failed ([FluentSyncStatus.lastError]); the changes wait for the next one.
  failed,
}

/// The sync state of a table, for a "synced / 3 changes waiting / offline" indicator (`watchSyncStatus`).
@immutable
class FluentSyncStatus {
  /// Creates a status (by the library).
  const FluentSyncStatus({required this.state, required this.pending, this.rejected = 0, this.lastSyncedAt, this.lastError, this.refreshing = false, this.refreshedAt, this.offline = false});

  /// Running, idle or failed.
  final FluentSyncState state;

  /// Local changes waiting to be sent (changed and trashed rows, deletions).
  final int pending;

  /// Rows the server refused and that did not change since (not in [pending]): see `rejectedChanges`.
  final int rejected;

  /// When the last sync succeeded (this run), else the time of the last successful pull; `null` if never.
  final DateTime? lastSyncedAt;

  /// The error of the last sync when [state] is [FluentSyncState.failed].
  final Object? lastError;

  /// Whether rows are being loaded from the server now (a sync that only sends does not count).
  final bool refreshing;

  /// When the rows were last loaded from the server completely, by the clock of the device; kept over restarts, `null` if
  /// never (or since the table was emptied).
  final DateTime? refreshedAt;

  /// Whether the server cannot be reached: what `FluentDb.autoSync` found last, else whether the last sync of this table
  /// got no answer. `false` also before the first call.
  final bool offline;

  /// Whether a sync is running.
  bool get isSyncing => state == FluentSyncState.syncing;

  /// Whether local changes wait to be sent.
  bool get hasPending => pending > 0;

  @override
  bool operator ==(Object other) =>
      other is FluentSyncStatus && other.state == state && other.pending == pending && other.rejected == rejected && other.lastSyncedAt == lastSyncedAt && other.lastError == lastError && other.refreshing == refreshing && other.refreshedAt == refreshedAt && other.offline == offline;

  @override
  int get hashCode => Object.hash(state, pending, rejected, lastSyncedAt, lastError, refreshing, refreshedAt, offline);

  @override
  String toString() => 'FluentSyncStatus(${state.name}, pending: $pending${rejected == 0 ? '' : ', rejected: $rejected'}${refreshing ? ', refreshing' : ''}${offline ? ', offline' : ''}${refreshedAt == null ? '' : ', refreshed: $refreshedAt'}${lastSyncedAt == null ? '' : ', last: $lastSyncedAt'}${lastError == null ? '' : ', error: $lastError'})';
}

/// The local changes `syncWithServer` sends in one `onPush` call.
class FluentSyncBatch<T> {
  /// Creates a batch (by the library).
  @internal
  FluentSyncBatch({required this.changed, required this.deleted, required this.deletedKeys, required this.versions, required this.tombstones, this.rowSince = const [], this.tombstoneSince = const [], this.rowKeys = const {}, this.deletedIdempotencyKeys = const [], this.rowEarlierKeys = const {}, this.deletedVersions = const [], this.deletedEarlierKeys = const [], this.account, this.fileRows = const [], this.last});

  /// The id of the account whose database these changes are from, e.g. to push them with that account's token; `null`
  /// when it is no account database.
  final String? account;

  /// New or changed rows (live).
  final List<T> changed;

  /// Rows moved to the trash (models with soft delete).
  final List<T> deleted;

  /// Server keys (`FluentTableConfig.serverKey`, else the primary key) of rows deleted permanently: plain values, or
  /// `FluentKey`s when the key has several columns.
  final List<Object> deletedKeys;

  /// Pushed rows and the version that was read (library bookkeeping).
  @internal
  final List<(Object id, int version)> versions;

  /// Tombstone keys as stored (library bookkeeping).
  @internal
  final List<String> tombstones;

  /// Since when each row of [versions] waits to be sent, epoch ms (0: unknown; library bookkeeping).
  @internal
  final List<int> rowSince;

  /// When each deletion of [tombstones] was made, epoch ms (library bookkeeping).
  @internal
  final List<int> tombstoneSince;

  /// Idempotency keys of the rows, by row key text (library bookkeeping; see [idempotencyKey]).
  @internal
  final Map<String, String> rowKeys;

  /// Rows with files the server may lack, and the names of those files; left out of the batch unless it was read for one
  /// row (library bookkeeping).
  @internal
  final List<(Object id, Set<String> files)> fileRows;

  /// The key of the last row looked at, also when it was left out (library bookkeeping).
  @internal
  final Object? last;

  /// The idempotency key of each deletion of [deletedKeys] (same order): the same for every try of that deletion.
  final List<String> deletedIdempotencyKeys;

  /// The server's version (`FluentTableConfig.serverVersion`) each row of [deletedKeys] had when it was deleted (same order);
  /// `null` when it is not known or the table has no such column. The models of [changed] and [deleted] carry theirs.
  final List<Object?> deletedVersions;

  /// The same as [earlierKeys] for each deletion of [deletedKeys] (same order).
  final List<List<String>> deletedEarlierKeys;

  /// The [earlierKeys] of the rows, by row key text (library bookkeeping).
  @internal
  final Map<String, List<String>> rowEarlierKeys;

  /// The idempotency keys of earlier changes of [model] (one of [changed] / [deleted]) the server may have applied without this
  /// device knowing the version they made: their answer was lost, or it had no `updated` row. Empty without
  /// `FluentTableConfig.serverVersion`.
  ///
  /// Send them with the version. When the last change the server applied to the row (its deletion too) has one of these keys,
  /// nobody else changed the row since: that is no conflict, whatever the version says.
  List<String> earlierKeys(T model) {
    final Object? id = model is FluentStorable ? model.primaryKeyValue : null;
    return id == null ? const [] : rowEarlierKeys[keyText(id)] ?? const [];
  }

  /// The part of this batch with ([within]) or without the [rows] (key texts) and [tombstoneKeys] (by the library).
  @internal
  FluentSyncBatch<T> part(Set<String> rows, Set<String> tombstoneKeys, {required bool within}) {
    bool row(Object id) => rows.contains(keyText(id)) == within;
    bool model(T m) => row((m as FluentStorable).primaryKeyValue as Object);
    final List<int> v = [for (int i = 0; i < versions.length; i++) if (row(versions[i].$1)) i];
    final List<int> t = [for (int i = 0; i < tombstones.length; i++) if (tombstoneKeys.contains(tombstones[i]) == within) i];
    return FluentSyncBatch<T>(
      changed: changed.where(model).toList(),
      deleted: deleted.where(model).toList(),
      deletedKeys: [for (final int i in t) deletedKeys[i]],
      versions: [for (final int i in v) versions[i]],
      tombstones: [for (final int i in t) tombstones[i]],
      rowSince: [for (final int i in v) rowSince[i]],
      tombstoneSince: [for (final int i in t) tombstoneSince[i]],
      rowKeys: rowKeys,
      deletedIdempotencyKeys: [for (final int i in t) deletedIdempotencyKeys[i]],
      rowEarlierKeys: rowEarlierKeys,
      deletedVersions: [for (final int i in t) deletedVersions[i]],
      deletedEarlierKeys: [for (final int i in t) deletedEarlierKeys[i]],
      account: account,
      last: last,
    );
  }

  /// The idempotency key of the change of [model] (one of [changed] / [deleted]): the same for every try of this change,
  /// in every isolate, and a new one for the next change of the row. Send it so the server can drop a repeat (a push
  /// whose answer was lost is sent again: delivery is at least once).
  String? idempotencyKey(T model) {
    final Object? id = model is FluentStorable ? model.primaryKeyValue : null;
    return id == null ? null : rowKeys[keyText(id)];
  }

  /// The text form of a row key [id] used by [rowKeys] (by the library).
  static String keyText(Object id) => id is FluentKey ? '${id.values}' : '$id';

  /// Whether there is nothing to send.
  bool get isEmpty => changed.isEmpty && deleted.isEmpty && deletedKeys.isEmpty;

  /// Number of changes in the batch.
  int get length => changed.length + deleted.length + deletedKeys.length;
}

/// What `onPush` of `syncWithServer` answers.
///
/// ```dart
/// onPush: (batch) async {
///   final res = await api.send(batch);
///   return res.ok ? FluentPushResult.accepted(updated: res.saved, rejected: res.refusedIds) : FluentPushResult.failed(res.error);
/// },
/// ```
class FluentPushResult<T> {
  /// The server stored the batch.
  ///
  /// * [updated]: the server's version of pushed rows (same primary key as sent), e.g. with the id or time the server
  ///   gave them; stored as synced. It never inserts a row (one deleted during the push stays deleted); a row edited
  ///   during the push, or in the trash, only takes its server key columns (`FluentTableConfig.serverKey`), and an
  ///   edited row stays pending.
  /// * [rejected]: primary keys of pushed rows the server refused. They keep their local values and are not sent again
  ///   until they change, or until `retryRejected`; the app decides (`rejectedChanges`, `dropRejected`). New rows
  ///   that belong to a refused new row wait with it. Deletions by key are always taken as sent.
  /// * [reasons]: why, by primary key; a key named here only is refused too.
  ///
  /// A server that compares versions (`FluentTableConfig.serverVersion`) also names the changes it did not apply because they were
  /// made from an old version of the row; one that does not leaves both out, and the last change to arrive wins:
  ///
  /// * [conflicts]: its current rows, with their version, for these changes and deletions (matched by the server key).
  /// * [deletedConflicts]: server keys of changed rows that are deleted there.
  ///
  /// The `conflicts` policy of the sync decides like for a pull, and what is left of the local changes is sent again in the
  /// same sync, based on the new version (a row deleted there: as a new one, its version is `null`). A change that meets a
  /// conflict three times in one sync waits for the next one, and this sync fails.
  const FluentPushResult.accepted({this.updated = const [], this.rejected = const [], this.reasons = const {}, this.conflicts = const [], this.deletedConflicts = const []}) : isAccepted = true, error = null;

  /// The server did not take the batch (nothing is marked as sent); the sync fails with [error] and is retried when
  /// `retries` allow it (not when [error] is a `FluentSyncException` with an HTTP 4xx status other than 408 / 429).
  ///
  /// A `FluentSyncException` with `statusCode: 413` says that the push is too large and nothing of it was applied: it is sent again
  /// in smaller parts, and a single row that is still too large is refused like one of [rejected].
  const FluentPushResult.failed([this.error]) : isAccepted = false, updated = const [], rejected = const [], reasons = const {}, conflicts = const [], deletedConflicts = const [];

  /// Whether the server stored the batch.
  final bool isAccepted;

  /// The server's version of pushed rows (see [FluentPushResult.accepted]).
  final List<T> updated;

  /// Primary keys of pushed rows the server refused.
  final List<Object> rejected;

  /// Why the server refused a row, by primary key.
  final Map<Object, String> reasons;

  /// The server's current rows for changes made from an older version, not applied (see [FluentPushResult.accepted]).
  final List<T> conflicts;

  /// Server keys of changed rows that are deleted on the server (see [FluentPushResult.accepted]).
  final List<Object> deletedConflicts;

  /// Why the push failed, for [FluentSyncResult.error].
  final Object? error;
}

/// A local change the server refused (`FluentSyncable.rejectedChanges`).
class FluentRejectedChange<T> {
  /// A refused change (by the library).
  const FluentRejectedChange({required this.model, required this.reason, required this.rejectedAt, required this.isNew});

  /// The row as it is on the device.
  final T model;

  /// What the server said ([FluentPushResult.reasons]), else 'rejected by the server'.
  final String reason;

  /// When the refusal came.
  final DateTime rejectedAt;

  /// The server never had this row: the change is its creation.
  final bool isNew;

  @override
  String toString() => 'FluentRejectedChange($reason, $rejectedAt${isNew ? ', new' : ''})';
}

/// What `onPull` of `syncWithServer` is asked for.
@immutable
class FluentPullRequest {
  /// Creates a request (by the library).
  @internal
  const FluentPullRequest({this.since, this.cursor, this.page = 0, this.account});

  /// The time of the last successful pull (`serverTime` of its first page, else the device time when it started);
  /// `null` the first time: send everything.
  final DateTime? since;

  /// The `cursor` of the previous page when it said `hasMore`; `null` for the first page.
  final Object? cursor;

  /// The number of this page in the pull, from 0.
  final int page;

  /// The id of the account whose database asks, e.g. to pull with that account's token; `null` when it is no account
  /// database. Not part of [toString].
  final String? account;

  @override
  String toString() => 'FluentPullRequest(since: $since, page: $page${cursor == null ? '' : ', cursor: $cursor'})';
}

/// What the server sent for `syncWithServer` (`onPull`).
class FluentPullResult<T> {
  /// Creates a pull result.
  const FluentPullResult({this.items = const [], this.deletedKeys = const [], this.serverTime, this.hasMore = false, this.cursor}) : isStartOver = false;

  /// The server cannot say what changed since [FluentPullRequest.since] (or go on from the cursor): it forgot which rows it
  /// deleted, or its database was put back from a copy. Optional: a server that never needs it never answers it.
  ///
  /// The table is loaded from the start in the same sync (`since` and `cursor` are `null`). The rows on the device stay
  /// visible meanwhile; with the last page the ones the server did not send are removed as `remoteDeletes` says. Rows with a
  /// change not sent yet, refused ones and rows changed during the load stay. A load that breaks off goes on with the next
  /// sync, and nothing is removed before its last page is stored.
  ///
  /// The answers must hold every row the device may keep. Never answer it to a request without `since` and `cursor`: the sync
  /// fails then.
  ///
  /// ```dart
  /// onPull: (request) async {
  ///   final res = await api.changes(since: request.since, cursor: request.cursor);
  ///   if (res.statusCode == 410) return const FluentPullResult.startOver();
  /// ```
  const FluentPullResult.startOver() : items = const [], deletedKeys = const [], serverTime = null, hasMore = false, cursor = null, isStartOver = true;

  /// Whether the server asks to load everything again ([FluentPullResult.startOver]).
  final bool isStartOver;

  /// Rows that are new or changed on the server.
  final List<T> items;

  /// Server keys (`FluentTableConfig.serverKey`, else the primary key) of rows deleted on the server: plain values,
  /// or `FluentKey`s when the key has several columns.
  final List<Object> deletedKeys;

  /// The server's time of this answer; the `since` of the next pull (the device time when the pull started when
  /// `null`). With pages, the time of the first page counts.
  final DateTime? serverTime;

  /// Whether more pages follow: `onPull` is called again with [cursor] (each page is stored when it arrives).
  final bool hasMore;

  /// Where the next page starts (any value your API understands), passed back in [FluentPullRequest.cursor].
  final Object? cursor;
}

/// What a pull does with a server row whose local row has a change not sent yet, and a push with one the server answers as a
/// conflict (`FluentPushResult.accepted(conflicts:)`).
class FluentConflictPolicy<T> {
  /// The local change wins: the server row (or deletion) is skipped and the change is sent with the next push
  /// (default).
  const FluentConflictPolicy.keepLocal() : serverWins = false, merge = null, mergesFields = false, serverWinsFields = false;

  /// The server row wins: it overwrites the local change, which is dropped (also for rows the server deleted).
  const FluentConflictPolicy.keepServer() : serverWins = true, merge = null, mergesFields = false, serverWinsFields = false;

  /// [merge] combines both versions; the result is saved as a local change and sent with the next push. When the
  /// local row changes again while [merge] runs, that newer edit wins and the merge is dropped. Deletions from the
  /// server are handled like [FluentConflictPolicy.keepLocal].
  ///
  /// ```dart
  /// conflicts: FluentConflictPolicy.merge((local, remote) async => remote.copyWith(title: local.title)),
  /// ```
  const FluentConflictPolicy.merge(Future<T> Function(T local, T remote) this.merge) : serverWins = false, mergesFields = false, serverWinsFields = false;

  /// Both sides keep what they changed: a field only the server changed is taken from the server, a field only the device
  /// changed stays and is sent with the next push. A field both changed keeps the local value, or with [serverWins] the
  /// server's. When nothing of the local change is left, the row counts as sent. Deletions are handled like
  /// [FluentConflictPolicy.keepLocal].
  ///
  /// The library keeps the last server version of each changed row until the change is sent, from the first sync with this
  /// policy on (also for changes made before the sync starts, after a restart). A row changed earlier, or one the server has
  /// under the same key as a new local row, is kept whole like with [FluentConflictPolicy.keepLocal].
  ///
  /// A field is a column: a list or map stored as JSON in one column is one field. `onPush` still gets whole rows.
  ///
  /// ```dart
  /// FluentRoute.state<Order>(onPush: push, onPull: pull, conflicts: const FluentConflictPolicy.mergeFields());
  /// ```
  const FluentConflictPolicy.mergeFields({bool serverWins = false}) : serverWins = false, merge = null, mergesFields = true, serverWinsFields = serverWins;

  /// Whether server rows overwrite local changes ([FluentConflictPolicy.keepServer]).
  final bool serverWins;

  /// Whether rows are merged field by field ([FluentConflictPolicy.mergeFields]).
  final bool mergesFields;

  /// Whether the server's value is taken for a field both sides changed ([FluentConflictPolicy.mergeFields]).
  final bool serverWinsFields;

  /// The merge of [FluentConflictPolicy.merge].
  final Future<T> Function(T local, T remote)? merge;
}
