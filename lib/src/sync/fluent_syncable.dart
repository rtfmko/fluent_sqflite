// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show internal;
import 'package:sqflite/sqflite.dart' show DatabaseExecutor;

import '../core/core.dart';
import '../core/fluent_sqflite_internal.dart';
import '../exceptions/exceptions.dart';
import '../interfaces/interfaces.dart';
import '../models/models.dart';
import '../utils/utils.dart';
import 'engine/fluent_sync_engine.dart';
import 'engine/fluent_sync_types.dart' show FluentStateRoute;

/// The sync state of one provider, shared by its status watchers.
class _SyncHub {
  FluentSyncState state = FluentSyncState.idle;
  DateTime? lastSyncedAt;
  Object? lastError;

  /// The sync that runs asks the server for rows now.
  bool refreshing = false;

  /// The last call to the server got no answer.
  bool offline = false;

  /// Rows (key texts) whose file the server could not take at the last try: they go after the others, so one it always
  /// fails on never holds the rest.
  final Set<String> lateFiles = {};

  /// Ends when the live data given so far is stored.
  Future<void> live = Future<void>.value();
  final StreamController<void> changes = StreamController<void>.broadcast(sync: true);

  void set(FluentSyncState next, {Object? error, bool synced = false, bool refreshing = false}) {
    state = next;
    this.refreshing = refreshing;
    lastError = error;
    if (synced) lastSyncedAt = FluentClock.now();
    changes.add(null);
  }
}

/// Two-way synchronization of a provider's table with a server.
///
/// Change tracking is automatic: every local write (save, update, delete, restore) marks the row as changed, so
/// [syncWithServer] always knows what to send — including edits made while a previous push was in flight. Rows
/// received from the server are stored as synced (they are not sent back), and never overwrite a local change that
/// was not sent yet (unless the conflict policy says so). Permanent deletes of rows the server knows are remembered
/// (tombstones) and sent too. Rows are matched with the server by `FluentTableConfig.serverKey` (else the key).
///
/// ```dart
/// class TodoProvider extends FluentProvider<Todo> with FluentSyncable<Todo> { ... }
///
/// final FluentSyncResult<Todo> result = await todos.syncWithServer(
///   onPush: (batch) async {
///     await api.send(changed: batch.changed, trashed: batch.deleted, deleted: batch.deletedKeys);
///     return const FluentPushResult.accepted();
///   },
///   onPull: (request) async {
///     final page = await api.changesSince(request.since, cursor: request.cursor);
///     return FluentPullResult(items: page.items, deletedKeys: page.deletedIds, hasMore: page.hasMore, cursor: page.next);
///   },
/// );
/// ```
mixin FluentSyncable<T extends FluentStorable> on FluentProvider<T> {
  /// Column counting local changes of a row (kept by the library).
  String get syncVersionColumn => 'sync_version';

  /// Column holding the last version sent to the server (kept by the library).
  String get syncedVersionColumn => 'synced_version';

  /// Column holding when the oldest change not sent yet was made (epoch ms; 0 while nothing waits or the change is
  /// older than the column; negative: minus the time the server refused the row; kept by the library).
  String get syncChangedAtColumn => 'sync_changed_at';

  /// Column holding a random number each local change of the row sets anew (kept by the library; `null` for a row that
  /// never changed here): part of the idempotency key, so that a change never has the key of another one, also after an
  /// older copy of the file was put back. Override it when the model has a column of that name (else the start fails).
  String get syncMarkColumn => 'sync_mark';

  /// Syncs running per provider: a second call while one runs waits for it (and shares it when it does the same).
  static final Map<Object, (String, Future<Object?>)> _running = {};

  /// The fetch and stream state of each provider instance; weak, so providers of closed groups are released.
  static final Expando<_SyncHub> _hubs = Expando('fluentSyncHub');

  _SyncHub get _hub => _hubs[this] ??= _SyncHub();

  /// Zone value: the providers whose sync callbacks (`onPush`, `onPull`, the merge) are running in this zone.
  static final Object _callbackKey = Object();

  /// Whether the caller is one of these callbacks of this provider.
  bool get _insideCallback => (Zone.current[_callbackKey] as Set<Object>?)?.contains(this) ?? false;

  /// Runs a sync callback of this provider in a zone that marks it, so a `syncWithServer` call from inside it is
  /// refused instead of waiting for the sync that waits for the callback. What it reads and writes stays on the device.
  Future<R> _inCallback<R>(Future<R> Function() callback) {
    final Set<Object> inside = {...?(Zone.current[_callbackKey] as Set<Object>?), this};
    return FluentOnlineGate.locally(() => runZoned(callback, zoneValues: {_callbackKey: inside}));
  }

  /// Synchronizes with the server.
  ///
  /// * [strategy]: [FluentSyncStrategy.push], [FluentSyncStrategy.pull], or [FluentSyncStrategy.full] (default:
  ///   push, then pull). `onPush` is required for push / full, `onPull` for pull / full; a missing one fails the sync.
  /// * [onPush]: sends a [FluentSyncBatch] (changed rows, trashed rows, server keys of deleted rows) and answers with
  ///   a [FluentPushResult]: `accepted` (optionally with the server's version of the rows and the refused primary
  ///   keys) or `failed`. Changes go in calls of at most [batchSize] items, in key order (`null`: all at once). The
  ///   server's version of a row is never inserted (a row deleted during the push stays deleted); a row edited
  ///   during the push takes only its server key columns and stays pending.
  /// * [onUpload]: sends one file of a row ([FluentFiles.keepFile]) and returns the server's name of it (a URL, an id),
  ///   which takes the file's place in the field; then the row itself goes to [onPush]. Rows without files go first, then
  ///   each row right after its files. A file that is missing on the device or that the server refuses (HTTP 4xx, e.g.
  ///   413 for one too big) refuses its row ([rejectedChanges]). Without [onUpload] such rows wait and
  ///   the sync reports it as an error; everything else is still sent and fetched.
  /// * [onPull]: returns what changed on the server since `request.since` (`null` the first time) as a
  ///   [FluentPullResult]; with `hasMore` it is called again with `request.cursor` for the next page. Only a pull
  ///   that reached its last page moves the `since` of the next one.
  /// * [where]: limits the rows that are pushed (deletions are always sent).
  /// * [conflicts]: a server row (or deletion) whose local row has a change not sent yet —
  ///   [FluentConflictPolicy.keepLocal] (default), [FluentConflictPolicy.keepServer], or [FluentConflictPolicy.merge]
  ///   (the merged model is saved and sent with the next push, unless the row was edited again while the callback
  ///   ran: then that edit wins).
  /// * [remoteDeletes]: what to do with rows the server deleted: [FluentRemoteDeleteBehavior.auto] (default: soft
  ///   delete when the model has it, else delete), `soft`, `hard`, or `keep`.
  /// * [relationSync]: how relation lists of server rows replace local ones ([FluentRelationSyncMode]).
  /// * [retries]: how often a failed sync (an error or `FluentPushResult.failed`) is tried again, after [retryDelay]
  ///   doubled each time with ±50 % random jitter; HTTP 4xx errors (`FluentSyncException.statusCode`) other than
  ///   408 / 429 are not retried.
  /// * [cancel]: stops the sync when [FluentCancelToken.cancel] is called — also while it waits for a running sync,
  ///   for an answer of [onPush] / [onPull] (which is then ignored) or for a retry. Batches pushed and pages pulled
  ///   before stay stored; an unfinished pull does not move its `since`. The result has `isCancelled: true`.
  ///
  /// Calls on one provider never overlap: a call made while a sync runs waits for it; when that sync has the same
  /// [strategy] and [where], the call returns its result instead of syncing again. A call from inside this provider's
  /// own [onPush] / [onPull] / merge callback would wait for itself: it returns a failed result at once
  /// (`FluentSyncException`, code `syncFailed`); start the next sync after the running one returned.
  ///
  /// A row deleted locally whose deletion was not pushed yet is never brought back by a pull: it counts as a conflict
  /// (`keepLocal` / `merge` skip the server row, `keepServer` stores it and drops the pending deletion).
  ///
  /// Never throws: failures are reported in the result (`isSuccess`, `errorMessage`, `error`), in [watchSyncStatus],
  /// and logged once per sync (`FluentIssueKind.syncFailed`). Nothing local is lost; what was not sent waits for the
  /// next sync. To sync when the device is back online, call it from your connectivity listener.
  ///
  /// **Example:**
  /// ```dart
  /// final FluentSyncResult<Todo> result = await todos.syncWithServer(
  ///   strategy: FluentSyncStrategy.push,
  ///   where: FluentFilter.eq('list_id', 7),
  ///   onPush: (batch) async {
  ///     final saved = await api.send(batch.changed);
  ///     return FluentPushResult.accepted(updated: saved); // the server's ids / times, stored as synced
  ///   },
  ///   retries: 3,
  /// );
  /// if (!result.isSuccess) showError(result.errorMessage);
  /// ```
  /// [account] runs the call in that account's database (see [FluentDb.signIn]); ignored for shared tables.
  Future<FluentSyncResult<T>> syncWithServer({
    FluentSyncStrategy strategy = FluentSyncStrategy.full,
    Future<FluentPushResult<T>> Function(FluentSyncBatch<T> batch)? onPush,
    Future<FluentPullResult<T>> Function(FluentPullRequest request)? onPull,
    Future<String> Function(FluentUpload upload)? onUpload,
    FluentFilter? where,
    int? batchSize = 500,
    FluentConflictPolicy<T> conflicts = const FluentConflictPolicy.keepLocal(),
    FluentRemoteDeleteBehavior remoteDeletes = FluentRemoteDeleteBehavior.auto,
    FluentRelationSyncMode? relationSync,
    int retries = 0,
    Duration retryDelay = const Duration(seconds: 1),
    FluentCancelToken? cancel,
    String? account,
  }) async {
    if (account != null) return FluentDbInternals.providerInAccount(this, account).then((other) => ((other ?? this) as FluentSyncable<T>).syncWithServer(strategy: strategy, onPush: onPush, onPull: onPull, onUpload: onUpload, where: where, batchSize: batchSize, conflicts: conflicts, remoteDeletes: remoteDeletes, relationSync: relationSync, retries: retries, retryDelay: retryDelay, cancel: cancel));
    return _start(strategy: strategy, onPush: onPush, onPull: onPull, onUpload: onUpload, where: where, batchSize: batchSize, conflicts: conflicts, remoteDeletes: remoteDeletes, relationSync: relationSync, retries: retries, retryDelay: retryDelay, cancel: cancel);
  }

  /// [syncWithServer], also for the sync engine: with [stop] (see [FluentSyncableInternals.syncForEngine]) the caller
  /// holds the claim to sync already; without it the call is the app's own, and a background worker that syncs this
  /// database gives way first ([FluentManualClaim]).
  Future<FluentSyncResult<T>> _start({
    required FluentSyncStrategy strategy,
    required Future<FluentPushResult<T>> Function(FluentSyncBatch<T> batch)? onPush,
    required Future<FluentPullResult<T>> Function(FluentPullRequest request)? onPull,
    required FluentFilter? where,
    required int? batchSize,
    required FluentConflictPolicy<T> conflicts,
    required FluentRemoteDeleteBehavior remoteDeletes,
    required FluentRelationSyncMode? relationSync,
    int retries = 0,
    Duration retryDelay = Duration.zero,
    FluentCancelToken? cancel,
    Future<bool> Function()? stop,
    Future<bool> Function(DatabaseExecutor ex)? stillHeld,
    bool deferDeletes = false,
    bool shareFull = false,
    Future<String> Function(FluentUpload upload)? onUpload,
  }) async {
    if (cancel?.isCancelled ?? false) return _cancelledResult(strategy);
    if (_insideCallback) {
      // Waiting would never end: this sync is waiting for the callback that is calling.
      final FluentSyncException error = FluentSyncException(
        'syncWithServer of "$tableName" was called from inside its own onPush / onPull / merge callback',
        hint: 'Call syncWithServer after the running sync has finished (e.g. after its Future completes), not from its callbacks.',
      );
      FluentLog.issue(FluentIssueKind.syncFailed, error.message, table: tableName, tag: 'sync:$tableName', hint: error.hint!, error: error);
      return FluentSyncResult(strategy: strategy, isSuccess: false, errorMessage: error.message, error: error);
    }
    // One sync per provider at a time: a call waits for the running one (and again for any that started meanwhile);
    // a run of the same strategy and rows answers it too.
    final String what = '${strategy.name}|${fluentFilterKey(where)}';
    for (;;) {
      final (String, Future<Object?>)? running = _running[this];
      if (running == null) break;
      final Object? result;
      try {
        result = await _unlessCancelled(running.$2, cancel);
      } on _SyncCancelled {
        return _cancelledResult(strategy);
      } catch (_) {
        continue; // the run reported its own failure; check again
      }
      // A run cancelled by another caller's token does not answer this call.
      if (running.$1 == what && !(result is FluentSyncResult && result.isCancelled)) return result! as FluentSyncResult<T>;
      // A push and pull that worked loaded the rows too ([shareFull]: a load of the sync engine).
      if (shareFull && result is FluentSyncResult<T> && result.isSuccess && result.strategy == FluentSyncStrategy.full) return result;
    }
    FluentManualClaim? claim; // the app's own call (no [stop])
    Future<FluentSyncResult<T>> attempts() async {
      final bool configured = (strategy == FluentSyncStrategy.pull || onPush != null) && (strategy == FluentSyncStrategy.push || onPull != null);
      for (int attempt = 0;; attempt++) {
        final FluentSyncResult<T> result = await _sync(strategy, onPush, onPull, where, batchSize, conflicts, remoteDeletes, relationSync, cancel, stop, stillHeld ?? claim?.stillHeld, deferDeletes, onUpload);
        if (result.isSuccess || result.isCancelled) return result;
        if (!configured || attempt >= retries || !fluentRetryCanHelp(result.error)) {
          if (FluentLifecycleHooks.workerMode && fluentIsBusy(result.error)) {
            FluentLog.debug('Sync of "$tableName" stopped: the app holds the database file', tag: 'sync:$tableName'); // the worker gives way
            return result;
          }
          // One log per failed sync (not per attempt).
          FluentLog.issue(
            FluentIssueKind.syncFailed,
            'Sync of "$tableName" failed: ${result.errorMessage}',
            table: tableName,
            tag: 'sync:$tableName',
            hint: configured ? 'Nothing local was lost; the remaining changes are sent with the next sync.' : 'Pass the callback the strategy needs.',
            error: result.error,
          );
          return result;
        }
        final Duration wait = fluentRetryDelay(retryDelay, attempt);
        FluentLog.debug('Sync of "$tableName" failed (${result.errorMessage}), retry in ${wait.inMilliseconds} ms (${attempt + 1} of $retries)', tag: 'sync:$tableName');
        try {
          await _unlessCancelled(Future<void>.delayed(wait), cancel);
        } on _SyncCancelled {
          return _cancelledResult(strategy);
        }
        if (claim?.isLost ?? false) {
          await claim!.release();
          claim = await FluentManualClaim.take(this, cancel: cancel);
        }
      }
    }

    _hub.set(FluentSyncState.syncing, refreshing: strategy == FluentSyncStrategy.pull);
    // Registered before its first await (no other call can start in between); waiters resume after the clean-up.
    late final Future<FluentSyncResult<T>> run;
    run = () async {
      try {
        if (stop == null) claim = await FluentManualClaim.take(this, cancel: cancel);
        final FluentSyncResult<T> result = await attempts();
        final bool calm = result.isSuccess || result.isCancelled;
        if (!calm) {
          _hub.offline = fluentGotNoAnswer(result.error);
        } else if (result.isSuccess && (strategy != FluentSyncStrategy.push || result.pushed + result.rejected > 0)) {
          _hub.offline = false;
        }
        _hub.set(calm ? FluentSyncState.idle : FluentSyncState.failed, error: calm ? null : (result.error ?? result.errorMessage), synced: result.isSuccess);
        return result;
      } finally {
        await claim?.release();
        if (identical(_running[this]?.$2, run)) _running.remove(this);
      }
    }();
    _running[this] = (what, run);
    return run;
  }

  /// Loads the rows of this table from the server now, however young they are: a pull with the settings of the table's
  /// `FluentRoute.state` in `FluentDb.autoSync`. A load that runs already is shared, so calls from several screens are one
  /// request. Local changes are not sent by it (`FluentAutoSync.syncNow` does both).
  ///
  /// Never throws, like [syncWithServer]: look at `isSuccess` of the result. Without auto sync, or without a route with
  /// `onPull` for this table, it fails (`syncFailed`) with a hint.
  ///
  /// ```dart
  /// RefreshIndicator(onRefresh: () => todos.refresh(), child: TodoList());
  /// ```
  /// [account] runs the call in that account's database (see [FluentDb.signIn]); ignored for shared tables.
  Future<FluentSyncResult<T>> refresh({String? account}) async {
    if (account != null) return FluentDbInternals.providerInAccount(this, account).then((other) => ((other ?? this) as FluentSyncable<T>).refresh());
    final Future<FluentSyncResult<Object?>>? load = FluentDbInternals.syncOf(FluentDbInternals.spaceOfDb(dbName))?.refresh(this);
    if (load != null) return (await load) as FluentSyncResult<T>;
    final FluentSyncException error = FluentSyncException(
      'refresh of "$tableName": no running auto sync loads this table',
      hint: 'Start FluentDb.autoSync with FluentRoute.state<$modelType>(onPull: ...), or call syncWithServer(strategy: FluentSyncStrategy.pull, onPull: ...).',
    );
    FluentLog.issue(FluentIssueKind.ignoredCall, error.message, table: tableName, tag: 'sync:$tableName', hint: error.hint!, error: error);
    return FluentSyncResult(strategy: FluentSyncStrategy.pull, isSuccess: false, errorMessage: error.message, error: error);
  }

  /// Stores data the server sent by itself (a websocket message, a push notification) by the rules of a pull, and open
  /// `watch` streams show it. The app owns the connection; the library only takes what came: [items] are new or changed
  /// rows, [deletedKeys] server keys of deleted ones.
  ///
  /// * A row with a local change not sent yet is handled as [conflicts] says, a deletion as [remoteDeletes] says; `null`:
  ///   like the table's `FluentRoute.state` in `FluentDb.autoSync`, else like the defaults of [syncWithServer].
  /// * [serverTime]: when the change happened on the server. With it, late data is dropped: older than the last complete pull,
  ///   or than live data of the same row (also when the app was restarted in between). Repeated data changes nothing.
  ///   Without it, data counts in the order it arrives.
  /// * It waits for a running sync of the table, whose answer may be older, and calls are stored in call order.
  /// * The next pull asks for the same changes as without it: a lost message is no lost change.
  ///
  /// Never throws, like [syncWithServer]: look at `isSuccess`.
  ///
  /// ```dart
  /// socket.stream.listen((text) {
  ///   final Map<String, dynamic> m = jsonDecode(text);
  ///   todos.applyLive(items: [Todo.fromJson(m['row'])], serverTime: DateTime.parse(m['at']), account: userId);
  /// });
  /// ```
  /// [account] runs the call in that account's database (see [FluentDb.signIn]); ignored for shared tables. Pass the account
  /// the connection was opened for: a message may arrive after another user signed in.
  Future<FluentSyncResult<T>> applyLive({
    List<T> items = const [],
    List<Object> deletedKeys = const [],
    DateTime? serverTime,
    FluentConflictPolicy<T>? conflicts,
    FluentRemoteDeleteBehavior? remoteDeletes,
    String? account,
  }) async {
    FluentSyncResult<T> failed(Object e) => liveNotStored<T>(e, tableName);

    if (account != null) {
      try {
        FluentDbInternals.checkKnownAccount(account, FluentDbInternals.spaceOfDb(dbName)); // never makes the data of a user who left again
        final FluentProvider<T>? other = await FluentDbInternals.providerInAccount(this, account);
        if (other != null) return await (other as FluentSyncable<T>).applyLive(items: items, deletedKeys: deletedKeys, serverTime: serverTime, conflicts: conflicts, remoteDeletes: remoteDeletes);
      } catch (e) {
        return failed(e);
      }
    }
    if (_insideCallback || FluentEngine().isInsideTask) {
      return failed(FluentSyncException('applyLive of "$tableName" was called inside ${_insideCallback ? 'a sync callback of the table' : 'a transaction'}', hint: 'It waits for the running sync, which would wait for it. Call it outside, or return the rows from onPull.'));
    }
    if (items.isEmpty && deletedKeys.isEmpty) return FluentSyncResult(strategy: FluentSyncStrategy.pull, isSuccess: true);
    final Completer<FluentSyncResult<T>> done = Completer<FluentSyncResult<T>>();
    final Future<void> before = _hub.live;
    _hub.live = done.future.then((_) {}); // call order
    try {
      await before;
      done.complete(await _applyLive(items, deletedKeys, serverTime, conflicts, remoteDeletes));
    } catch (e) {
      done.complete(failed(e));
    }
    return done.future;
  }

  Future<FluentSyncResult<T>> _applyLive(List<T> items, List<Object> deletedKeys, DateTime? serverTime, FluentConflictPolicy<T>? conflicts, FluentRemoteDeleteBehavior? remoteDeletes) => _exclusive('live', (_) async {
    final FluentStateRoute<T>? route = FluentSyncEngine.liveRouteOf(this) as FluentStateRoute<T>?; // throws for a signed-out account
    final FluentConflictPolicy<T> policy = conflicts ?? route?.conflicts ?? FluentConflictPolicy<T>.keepLocal();
    if (policy.mergesFields) await keepServerRows();
    final ({List<T> items, List<Object> deletedKeys}) fresh = serverTime == null ? (items: items, deletedKeys: deletedKeys) : await freshLive(items, deletedKeys, serverTime);
    final int late = items.length + deletedKeys.length - fresh.items.length - fresh.deletedKeys.length;
    if (late > 0) FluentLog.debug('$late live change(s) of "$tableName" were not stored: the device has newer data', tag: 'sync:$tableName');
    if (fresh.items.isEmpty && fresh.deletedKeys.isEmpty) return FluentSyncResult(strategy: FluentSyncStrategy.pull, isSuccess: true);
    final FluentPullStats stats = await FluentBusyWait.storing(
      () => _applyPage(
        FluentPullResult<T>(items: fresh.items, deletedKeys: fresh.deletedKeys),
        policy,
        remoteDeletes ?? route?.remoteDeletes ?? FluentRemoteDeleteBehavior.auto,
        route?.relationSync,
        liveAt: serverTime,
        deletes: FluentLifecycleHooks.workerMode ? FluentPullDeletes.defer : FluentPullDeletes.apply,
      ),
    );
    FluentSyncEngine.countLive(this, stats);
    if (stats.conflicts > 0) _hub.changes.add(null); // a merge may have changed what waits
    return FluentSyncResult(strategy: FluentSyncStrategy.pull, isSuccess: true, pulled: stats.pulled, conflicts: stats.conflicts, remoteDeleted: stats.remoteDeleted);
  });

  /// Runs [body] while no sync of this provider runs and none starts, with the claim to sync its database.
  Future<R> _exclusive<R>(String what, Future<R> Function(FluentManualClaim? claim) body) async {
    for ((String, Future<Object?>)? running = _running[this]; running != null; running = _running[this]) {
      try {
        await running.$2;
      } catch (_) {
        // reported by that sync
      }
    }
    final Completer<void> over = Completer<void>();
    final (String, Future<Object?>) mine = (what, over.future);
    _running[this] = mine;
    FluentManualClaim? claim;
    try {
      claim = await FluentManualClaim.take(this);
      return await body(claim);
    } finally {
      await claim?.release();
      if (identical(_running[this], mine)) _running.remove(this);
      over.complete();
    }
  }

  /// The sync state of this table now, and again whenever it changes: a sync starts, ends or fails, or a local write
  /// changes the number of changes waiting to be sent. It is all a screen needs to know: whether rows are loaded now
  /// ([FluentSyncStatus.refreshing]), when they were ([FluentSyncStatus.refreshedAt]), whether the network is missing
  /// ([FluentSyncStatus.offline]) and how many changes wait ([FluentSyncStatus.pending]). Equal states are not repeated; changes within [coalesce] are
  /// read once. A failed read of the count is delivered as a stream error.
  ///
  /// ```dart
  /// StreamBuilder<FluentSyncStatus>(
  ///   stream: todos.watchSyncStatus(),
  ///   builder: (context, s) => s.data?.hasPending ?? false ? Text('${s.data!.pending} changes not sent') : const Text('Synced'),
  /// );
  /// ```
  /// [account] pins the stream to that account's database (see [FluentDb.watch]: silent while it is closed, an
  /// `accountRemoved` error when it is deleted); ignored for shared tables.
  Stream<FluentSyncStatus> watchSyncStatus({Duration coalesce = const Duration(milliseconds: 16), String? account}) {
    final Stream<FluentSyncStatus>? elsewhere = otherAccountStream(account, (p) => (p as FluentSyncable<T>).watchSyncStatus(coalesce: coalesce));
    if (elsewhere != null) return elsewhere;
    late final StreamController<FluentSyncStatus> controller;
    final List<StreamSubscription<Object?>> subscriptions = [];
    FluentSyncStatus? last;
    Timer? frame;
    bool running = false;
    bool dirty = false;

    Future<void> refresh() async {
      if (running) {
        dirty = true;
        return;
      }
      running = true;
      try {
        do {
          dirty = false;
          final FluentPendingWindow w = await pendingWindow();
          final int pending = w.count + w.blocked;
          final FluentPullState pulled = await pullState(); // also after a load by a background worker, or a clearTable
          if (controller.isClosed) return;
          final _SyncHub hub = _hub;
          final FluentSyncStatus status = FluentSyncStatus(
            state: hub.state,
            pending: pending,
            rejected: w.rejected,
            lastSyncedAt: hub.lastSyncedAt ?? pulled.since,
            lastError: hub.lastError,
            refreshing: hub.refreshing,
            refreshedAt: pulled.loadedAt,
            offline: FluentSyncEngine.offlineFor(this) ?? hub.offline,
          );
          if (status != last) {
            last = status;
            controller.add(status);
          }
        } while (dirty);
      } catch (e, s) {
        if (!controller.isClosed) controller.addError(e, s);
      } finally {
        running = false;
      }
      // A change that arrived while the failed query ran: the error ended the loop, the change still counts.
      if (dirty && !controller.isClosed) unawaited(refresh());
    }

    void schedule() => frame ??= Timer(coalesce, () {
      frame = null;
      refresh();
    });

    controller = StreamController<FluentSyncStatus>(
      onListen: () async {
        subscriptions
          ..add(_hub.changes.stream.listen((_) => schedule()))
          ..add(FluentSyncEngine.connectionChanges.listen((_) => schedule()))
          ..add(FluentEngine().changeStream.where((e) => e.dbName == dbName && e.table == tableName).listen((_) => schedule()));
        await refresh();
      },
      onCancel: () async {
        frame?.cancel();
        for (final StreamSubscription<Object?> s in subscriptions) {
          await s.cancel();
        }
      },
    );
    return controller.stream;
  }

  /// Number of local changes waiting to be sent (changed and trashed rows, deletions), within [where] (which limits
  /// the rows; deletions are always counted), e.g. `await todos.pendingChanges()`.
  /// [account] runs the call in that account's database (see [FluentDb.signIn]); ignored for shared tables.
  Future<int> pendingChanges({FluentFilter? where, String? account}) {
    if (account != null) return FluentDbInternals.providerInAccount(this, account).then((other) => ((other ?? this) as FluentSyncable<T>).pendingChanges(where: where));
    return pendingSyncCount(where: where);
  }

  /// The rows the server refused (`FluentPushResult.accepted(rejected: / reasons:)`) and that did not change since, with
  /// the reason. Nothing is rolled back: the row keeps its local values and the app decides. An edit of the row sends it
  /// again by itself; [retryRejected] sends it unchanged; [dropRejected] gives the change up.
  ///
  /// [watchSyncStatus] tells when their number changes ([FluentSyncStatus.rejected]).
  /// [account] runs the call in that account's database (see [FluentDb.signIn]); ignored for shared tables.
  Future<List<FluentRejectedChange<T>>> rejectedChanges({String? account}) {
    if (account != null) return FluentDbInternals.providerInAccount(this, account).then((other) => ((other ?? this) as FluentSyncable<T>).rejectedChanges());
    return refusedChanges();
  }

  /// Sends refused rows again with the next sync, as they are: the ones with these primary [keys], or all of them.
  /// Returns how many.
  /// [account] runs the call in that account's database (see [FluentDb.signIn]); ignored for shared tables.
  Future<int> retryRejected({List<Object>? keys, String? account}) async {
    if (account != null) return FluentDbInternals.providerInAccount(this, account).then((other) => ((other ?? this) as FluentSyncable<T>).retryRejected(keys: keys));
    final int n = await sendRefusedAgain(keys);
    if (n > 0) _hub.changes.add(null);
    return n;
  }

  /// Gives up the refused change of the row with the primary [key]. [server], the server's row when the app has it, is
  /// stored in its place; without it the row keeps its values, counts as synced, and the next pull that brings it
  /// overwrites it. A row the server never had is deleted, with its owned children. Returns whether such a row was found.
  /// [account] runs the call in that account's database (see [FluentDb.signIn]); ignored for shared tables.
  Future<bool> dropRejected(Object key, {T? server, String? account}) async {
    if (account != null) return FluentDbInternals.providerInAccount(this, account).then((other) => ((other ?? this) as FluentSyncable<T>).dropRejected(key, server: server));
    final bool found = await forgetRefused(key, keepNew: server != null);
    if (!found) return false;
    if (server != null) await applyPull(FluentPullResult<T>(), remote: [server]);
    _hub.changes.add(null);
    return true;
  }

  Future<FluentSyncResult<T>> _sync(
    FluentSyncStrategy strategy,
    Future<FluentPushResult<T>> Function(FluentSyncBatch<T> batch)? onPush,
    Future<FluentPullResult<T>> Function(FluentPullRequest request)? onPull,
    FluentFilter? where,
    int? batchSize,
    FluentConflictPolicy<T> conflicts,
    FluentRemoteDeleteBehavior remoteDeletes,
    FluentRelationSyncMode? relationSync,
    FluentCancelToken? cancel,
    Future<bool> Function()? stop,
    Future<bool> Function(DatabaseExecutor ex)? stillHeld,
    bool deferDeletes,
    Future<String> Function(FluentUpload upload)? onUpload,
  ) async {
    void stopIfCancelled() {
      if (cancel?.isCancelled ?? false) throw const _SyncCancelled();
    }

    // The engine's stop rule (budget, hand-over) before every call but the first, which the engine checked itself.
    bool called = false;
    Future<void> beforeCall() async {
      if (called && stop != null && await stop()) throw const _SyncCancelled();
      called = true;
      stopIfCancelled();
    }

    // Another executor took the database while a call ran: its answer is not stored, and the sync ends.
    bool lost = false;
    final Future<bool> Function(DatabaseExecutor ex)? held = stillHeld == null ? null : (ex) async => !(lost = !await stillHeld(ex));

    final bool push = strategy != FluentSyncStrategy.pull;
    final bool pull = strategy != FluentSyncStrategy.push;
    int pushed = 0;
    int files = 0;
    final List<Object> rejected = [];
    // The error reaches the app typed: an error of the callbacks (or none) is wrapped, kept as the cause.
    FluentSyncResult<T> failed(String message, {Object? error, bool misconfigured = false, FluentPullStats pulled = (pulled: 0, conflicts: 0, remoteDeleted: 0)}) => FluentSyncResult(
      strategy: strategy,
      isSuccess: false,
      pushed: pushed,
      pulled: pulled.pulled,
      conflicts: pulled.conflicts,
      remoteDeleted: pulled.remoteDeleted,
      rejected: rejected.length,
      files: files,
      errorMessage: message,
      error: error is FluentException
          ? error
          : FluentSyncException(
              'Sync of "$tableName" failed: ${FluentLog.redact(message)}',
              hint: misconfigured
                  ? 'Pass the callbacks the strategy needs: onPush for push / full, onPull for pull / full.'
                  : 'Nothing local was lost; what was not sent or fetched is synced by the next syncWithServer call. The cause is the error of onPush / onPull.',
              cause: error,
            ),
    );

    if (push && onPush == null) return failed('onPush is missing (needed by ${strategy.name})', misconfigured: true);
    if (pull && onPull == null) return failed('onPull is missing (needed by ${strategy.name})', misconfigured: true);

    FluentSyncResult<T> takenOver() => stop != null ? throw const _SyncCancelled() : failed('a background sync took this database over before the answer came; the answer was not stored');

    // One call of onPush and what follows from its answer. [end]: the sync ends with this result.
    // Changes the server did not apply because it has another version of the row: the policy decided about them, and what is
    // left of them is sent again after the rest.
    final Map<String, Object> conflictRows = {}; // by key text
    final Set<String> conflictTombstones = {};
    FluentPullStats stats = (pulled: 0, conflicts: 0, remoteDeleted: 0);
    void count(FluentPullStats more) => stats = (pulled: stats.pulled + more.pulled, conflicts: stats.conflicts + more.conflicts, remoteDeleted: stats.remoteDeleted + more.remoteDeleted);

    // The error of an answer "too large" (HTTP 413): the server applied nothing of the call.
    Object? tooLarge;
    Future<({FluentSyncResult<T>? end, int marked, int refused})> pushOnce(FluentSyncBatch<T> batch) async {
      await beforeCall();
      // From now on the server may have these rows (also when the answer fails, is cancelled or the row is edited
      // meanwhile): deleting one later must tell the server.
      await markSent(batch);
      // A cancel stops waiting: the batch stays pending (the server may have it already; it is sent again).
      final FluentPushResult<T> answer;
      try {
        answer = await _unlessCancelled(_inCallback(() => FluentNetworkGate.pass(() => onPush!(batch))), cancel);
        stopIfCancelled(); // cancelled while the answer was on its way: it is ignored (the batch is sent again)
      } on _SyncCancelled {
        await recordPushFailed(batch, null);
        rethrow;
      } catch (e) {
        if (fluentIsTooLarge(e)) {
          tooLarge = e;
          return (end: null, marked: 0, refused: 0);
        }
        await recordPushFailed(batch, FluentLog.redact('$e'));
        rethrow;
      }
      if (!answer.isAccepted && fluentIsTooLarge(answer.error)) {
        tooLarge = answer.error;
        return (end: null, marked: 0, refused: 0);
      }
      if (!answer.isAccepted) {
        await recordPushFailed(batch, FluentLog.redact(answer.error == null ? 'the server did not accept the changes' : '${answer.error}'));
        return (end: failed('the server did not accept the changes (FluentPushResult.failed${answer.error == null ? '' : ': ${FluentLog.redact('${answer.error}')}'})', error: answer.error), marked: 0, refused: 0);
      }
      // Only keys of this batch count: an unknown key refuses nothing that was sent.
      final Set<String> inBatch = {for (final (Object id, int _) in batch.versions) _syncKeyText(id)};
      final Set<String> seen = {};
      final List<Object> refused = [for (final Object id in [...answer.rejected, ...answer.reasons.keys]) if (inBatch.contains(_syncKeyText(id)) && seen.add(_syncKeyText(id))) id];
      final int asked = {for (final Object id in [...answer.rejected, ...answer.reasons.keys]) _syncKeyText(id)}.length;
      if (refused.length < asked) {
        FluentLog.debug('${asked - refused.length} rejected key(s) of "$tableName" were not in the pushed batch; ignored', tag: 'sync:$tableName');
      }
      rejected.addAll(refused);
      final bool conflicted = answer.conflicts.isNotEmpty || answer.deletedConflicts.isNotEmpty;
      final ({Set<String> rows, Set<String> tombstones, List<T> items, List<Object> deletedKeys})? conflict = conflicted ? conflictsOf(batch, answer, seen) : null;
      final FluentSyncBatch<T> taken = conflict == null ? batch : batch.part(conflict.rows, conflict.tombstones, within: false);
      final int marked = taken.isEmpty ? 0 : await FluentBusyWait.storing(() => markPushed(taken, rejected: refused, reasons: answer.reasons, updated: answer.updated));
      // The server's version of the rows (its ids, times): stored as synced unless edited meanwhile (then only
      // its server key is kept); rows deleted meanwhile are not brought back.
      if (answer.updated.isNotEmpty) await FluentBusyWait.storing(() => applyPull(FluentPullResult<T>(), remote: answer.updated, byKey: true, relationSync: relationSync, stillHeld: held, based: (merged: false, conflict: false)));
      pushed += taken.length - refused.length;
      if (conflict == null || lost || (conflict.rows.isEmpty && conflict.tombstones.isEmpty)) return (end: lost ? takenOver() : null, marked: marked, refused: refused.length);
      final FluentSyncBatch<T> open = batch.part(conflict.rows, conflict.tombstones, within: true);
      await FluentBusyWait.storing(() => markConflicted(open));
      final FluentPullStats applied = await FluentBusyWait.storing(
        () => _applyPage(
          FluentPullResult<T>(items: conflict.items, deletedKeys: conflict.deletedKeys),
          conflicts,
          remoteDeletes,
          relationSync,
          deletes: deferDeletes ? FluentPullDeletes.defer : FluentPullDeletes.apply,
          stillHeld: held,
          conflict: true,
        ),
      );
      if (lost) return (end: takenOver(), marked: marked, refused: refused.length);
      count((pulled: applied.pulled, conflicts: open.length, remoteDeleted: applied.remoteDeleted));
      for (final (Object id, int _) in open.versions) {
        conflictRows[_syncKeyText(id)] = id;
      }
      conflictTombstones.addAll(open.tombstones);
      return (end: null, marked: marked, refused: refused.length + open.length);
    }

    // One batch, in smaller parts when the server finds it too large: halves, in the same order and with the same keys, down to
    // the single row, which is refused like any other. [fits]: the most changes it took in one call after that.
    int? fits;
    Future<({FluentSyncResult<T>? end, int marked, int refused})> pushBatch(FluentSyncBatch<T> batch, {bool isPart = false}) async {
      tooLarge = null;
      final ({FluentSyncResult<T>? end, int marked, int refused}) done = await pushOnce(batch);
      final Object? error = tooLarge;
      if (error == null) {
        if (isPart) fits = math.max(fits ?? 1, batch.length);
        return done;
      }
      await markUnsent(batch);
      final int size = batch.length;
      final String why = FluentLog.redact(error is FluentException ? error.message : '$error');
      if (size == 1) {
        final Object? id = batch.versions.firstOrNull?.$1;
        if (id == null) return (end: failed('the server finds the deletion of one row too large: $why', error: error), marked: 0, refused: 0);
        await markSent(batch); // the record of the refusal is the one of a try
        await FluentBusyWait.storing(() => markPushed(batch, rejected: [id], reasons: {id: why}));
        rejected.add(id);
        return (end: null, marked: 0, refused: 1);
      }
      FluentLog.debug('The server finds $size change(s) of "$tableName" too large for one call; they go in smaller parts', tag: 'sync:$tableName');
      final int half = (size + 1) ~/ 2, rows = math.min(half, batch.versions.length);
      final Set<String> firstRows = {for (final (Object id, int _) in batch.versions.take(rows)) FluentSyncBatch.keyText(id)};
      final Set<String> firstDeletions = batch.tombstones.take(half - rows).toSet();
      int marked = 0, refused = 0;
      for (final bool first in const [true, false]) {
        FluentSyncBatch<T> part = batch.part(firstRows, firstDeletions, within: first);
        if (refused > 0 && part.versions.isNotEmpty) {
          // Rows below a row that was just refused (in this table) wait with it.
          final FluentSyncBatch<T> now = await pendingSyncBatch(where: keysFilter([for (final (Object id, int _) in part.versions) id]), withFiles: true);
          part = part.part({for (final (Object id, int _) in now.versions) FluentSyncBatch.keyText(id)}, part.tombstones.toSet(), within: true);
        }
        if (part.isEmpty) continue;
        final ({FluentSyncResult<T>? end, int marked, int refused}) r = await pushBatch(part, isPart: true);
        marked += r.marked;
        refused += r.refused;
        if (r.end != null) return (end: r.end, marked: marked, refused: refused);
      }
      return (end: null, marked: marked, refused: refused);
    }

    Object? laterError; // a file the server could not take now, changes that stay in conflict; the rest of the sync goes on
    try {
      if (conflicts.mergesFields) await keepServerRows(); // before the first answer: an edit from now on needs it
      if (push) {
        // Rows sent in this sync and edited again meanwhile wait for the next sync (no endless round trips).
        final Set<String> sent = {};
        final List<Object> withFiles = []; // rows whose files go first: after all the others, one by one
        Object? after; // the last key of the batch before: the next batch goes on from there (linear, not quadratic)
        for (int round = 0; round < 10000; round++) {
          stopIfCancelled();
          final FluentSyncBatch<T> batch = await pendingSyncBatch(where: where, limit: batchSize == null ? null : math.min(batchSize, fits ?? batchSize), skip: rejected, skipTombstones: conflictTombstones, after: after);
          if (batch.isEmpty && batch.fileRows.isEmpty) break;
          after = batch.last ?? after;
          withFiles.addAll([for (final (Object id, Set<String> _) in batch.fileRows) id]);
          if (batch.isEmpty) continue;
          final List<String> keys = [for (final (Object id, int _) in batch.versions) _syncKeyText(id)];
          if (keys.isNotEmpty && batch.deletedKeys.isEmpty && keys.every(sent.contains)) break;
          sent.addAll(keys);
          final ({FluentSyncResult<T>? end, int marked, int refused}) done = await pushBatch(batch);
          if (done.end != null) return done.end!;
          // Without a batch size everything was sent at once; when nothing was marked (every row edited meanwhile),
          // nothing refused and no deletion sent, another round would send the same rows: they go with the next sync.
          if (batchSize == null || (done.marked == 0 && done.refused == 0 && batch.tombstones.isEmpty)) break;
        }
        if (withFiles.isNotEmpty && onUpload == null) {
          laterError = FluentSyncException(
            '${withFiles.length} row(s) of "$tableName" hold files (keepFile), but nothing sends files, so the rows wait',
            hint: "Pass onUpload next to onPush: onUpload: (f) async => (await api.upload(f.file, key: f.key)).url. What it returns takes the place of the file in the row.",
          );
        }
        if (onUpload != null) {
          bool late(Object id) => _hub.lateFiles.contains(_syncKeyText(id));
          int inARow = 0;
          for (final Object id in [...withFiles.where((id) => !late(id)), ...withFiles.where(late)]) {
            stopIfCancelled();
            String? missing; // the file the row is refused for
            String? why;
            Object? later;
            final Set<String> open = await resolveFiles(id);
            for (final String name in open) {
              await beforeCall();
              try {
                if (await _unlessCancelled(uploadFile(name, id, onUpload, (call) => _inCallback(() => FluentNetworkGate.pass(call))), cancel)) files++;
              } on _SyncCancelled {
                rethrow;
              } catch (e) {
                if (fluentAskAgainLater(e)) rethrow; // no answer, no access, too many calls: the others would hear the same
                if (fluentRefusesFile(e)) {
                  missing = name;
                  why = FluentLog.redact(e is FluentException ? e.message : '$e');
                } else {
                  later = e;
                }
                break;
              }
            }
            if (later != null) {
              laterError ??= later;
              _hub.lateFiles.add(_syncKeyText(id));
              if (++inARow >= 3) throw later; // the server fails, not the files
              continue;
            }
            inARow = 0;
            _hub.lateFiles.remove(_syncKeyText(id));
            // Edited while its files went: another file in it now goes with the next sync.
            if (missing == null && open.isNotEmpty && (await resolveFiles(id)).isNotEmpty) continue;
            final FluentSyncBatch<T> row = await pendingSyncBatch(where: where, only: id, withFiles: missing != null);
            if (row.versions.isEmpty) continue; // deleted or sent meanwhile
            if (missing != null) {
              if (!row.fileRows.any((r) => r.$2.contains(missing))) continue; // the file was taken out meanwhile
              await markSent(row); // the record of the refusal is the one of a try
              await FluentBusyWait.storing(() => markPushed(row, rejected: [id], reasons: {id: why!}));
              rejected.add(id);
              continue;
            }
            final FluentSyncResult<T>? end = (await pushBatch(row)).end;
            if (end != null) return end;
          }
        }
        for (int round = 0; round < _conflictRounds && (conflictRows.isNotEmpty || conflictTombstones.isNotEmpty); round++) {
          final List<Object> ids = conflictRows.values.toList();
          final int deletions = conflictTombstones.length;
          conflictRows.clear();
          conflictTombstones.clear();
          final int step = math.min(batchSize ?? ids.length + 1, keysPerChunk(500));
          for (int i = 0; i < ids.length; i += step) {
            stopIfCancelled();
            final FluentFilter these = keysFilter(ids.sublist(i, math.min(i + step, ids.length)));
            // A deletion that met a conflict in this round again waits for the next one.
            final FluentSyncBatch<T> again = await pendingSyncBatch(where: where == null ? these : where.and(these), limit: batchSize, skipTombstones: conflictTombstones);
            if (again.isEmpty) continue;
            final FluentSyncResult<T>? end = (await pushBatch(again)).end;
            if (end != null) return end;
          }
          for (int sent = 0; sent < deletions;) {
            stopIfCancelled();
            final FluentSyncBatch<T> again = await pendingSyncBatch(where: const FluentFilter('0 = 1'), limit: batchSize, skipTombstones: conflictTombstones);
            if (again.isEmpty) break;
            sent += again.length;
            final FluentSyncResult<T>? end = (await pushBatch(again)).end;
            if (end != null) return end;
          }
        }
        if (!conflicts.serverWins && (conflictRows.isNotEmpty || conflictTombstones.isNotEmpty)) {
          laterError ??= FluentSyncException(
            '${conflictRows.length + conflictTombstones.length} change(s) of "$tableName" met a conflict again after $_conflictRounds more tries; they wait for the next sync',
            hint: hasServerVersion
                ? 'The rows of FluentPushResult.accepted(conflicts:) must carry the current version of the server, and a change with that version must be accepted.'
                : 'Name the column with the version of the server in FluentTableConfig(serverVersion:), so that the change sent again carries the new one.',
          );
        }
        if (rejected.isNotEmpty) FluentLog.debug('${rejected.length} row(s) of "$tableName" were refused by the server; they stay as they are until they change (rejectedChanges)', tag: 'sync:$tableName');
      }
      if (pull) {
        if (!_hub.refreshing) _hub.set(FluentSyncState.syncing, refreshing: true);
        // A pull that broke off goes on from its last stored page, with the time of its first one.
        final FluentPullState state = await pullState();
        DateTime? since = state.since;
        // The server said "start over": the rows are loaded from the first page, and what it did not send goes with the last
        // one. Such a load may have begun in an earlier sync; from its first page on every row counts as not received again.
        bool full = since == null && await fullLoadOpen();
        bool restarted = false;
        if (full && state.cursor == null) await FluentBusyWait.storing(() => beginFullLoad(stillHeld: held));
        if (lost) return takenOver();
        // Taken before asking: rows changed on the server while the pull runs come again next time.
        DateTime started = state.cursor == null ? FluentClock.now() : state.started ?? FluentClock.now();
        Object? cursor = state.cursor;
        bool resumed = cursor != null;
        DateTime? serverTime; // of the first page
        for (int page = resumed ? state.page : 0; page < 10000; page++) {
          await beforeCall();
          FluentPullResult<T> answer;
          Future<FluentPullResult<T>> ask() => _unlessCancelled(_inCallback(() => FluentNetworkGate.pass(() => onPull!(FluentPullRequest(since: since, cursor: cursor, page: page, account: account)))), cancel);
          try {
            answer = await ask();
          } catch (e) {
            // A server error (5xx) is most likely about the server, not the cursor: it is kept, but not forever.
            final bool young = FluentClock.now().difference(started).abs() < _keepCursorFor;
            if (!resumed || e is _SyncCancelled || fluentAskAgainLater(e, serverErrors: young)) rethrow;
            // The server does not take the old cursor (any more): from the first page. The cursor stays stored until a
            // page of the new pull is.
            FluentLog.debug('The pull of "$tableName" could not go on from its last page and starts over: ${FluentLog.redact('$e')}', tag: 'sync:$tableName');
            page = 0;
            cursor = null;
            started = FluentClock.now();
            if (full) await FluentBusyWait.storing(() => beginFullLoad(stillHeld: held));
            if (lost) return takenOver();
            await beforeCall();
            answer = await ask();
          }
          resumed = false;
          stopIfCancelled(); // cancelled while the answer was on its way: it is ignored
          if (answer.isStartOver) {
            // Once per sync, and only while there is something to start over from: else it would never end.
            if (restarted || (since == null && cursor == null)) {
              throw FluentSyncException(
                'The server answered "start over" (FluentPullResult.startOver) to a pull of "$tableName" that already started over',
                hint: 'Without since and cursor the server has to send all rows. Answer startOver only to a since or a cursor it no longer accepts.',
              );
            }
            FluentLog.debug('The server asks to load "$tableName" from the start', tag: 'sync:$tableName');
            restarted = full = true;
            await FluentBusyWait.storing(() => beginFullLoad(stillHeld: held));
            if (lost) return takenOver();
            since = null;
            cursor = null;
            started = FluentClock.now();
            page = -1;
            continue;
          }
          if (page == 0 && answer.serverTime == null) _hintServerTime();
          if (page == 0) started = answer.serverTime ?? started;
          if (page == 0) serverTime = answer.serverTime;
          final String? next = answer.hasMore ? _cursorText(answer.cursor) : null;
          final FluentPullStats applied = await FluentBusyWait.storing(
            () => _applyPage(
              answer,
              conflicts,
              remoteDeletes,
              relationSync,
              rememberAs: answer.hasMore ? null : started,
              serverTime: answer.hasMore ? null : serverTime,
              rememberCursor: next == null ? null : (cursor: next, page: page + 1, started: started),
              endsFullLoad: full && !answer.hasMore,
              deletes: deferDeletes ? FluentPullDeletes.defer : FluentPullDeletes.apply,
              stillHeld: held,
            ),
          );
          if (lost) return takenOver();
          count(applied);
          if (!answer.hasMore) break;
          cursor = answer.cursor;
        }
      }
    } on _SyncCancelled {
      FluentLog.debug('Sync of "$tableName" cancelled (pushed: $pushed, pulled: ${stats.pulled})', tag: 'sync:$tableName');
      return _cancelledResult(strategy, pushed: pushed, pulled: stats.pulled, conflicts: stats.conflicts, remoteDeleted: stats.remoteDeleted, rejected: rejected.length, files: files);
    } catch (e) {
      return failed(FluentLog.redact('$e'), error: e);
    }
    if (laterError != null) return failed(FluentLog.redact('$laterError'), error: laterError, pulled: stats);
    return FluentSyncResult(
      strategy: strategy,
      isSuccess: true,
      pushed: pushed,
      pulled: stats.pulled,
      conflicts: stats.conflicts,
      remoteDeleted: stats.remoteDeleted,
      rejected: rejected.length,
      files: files,
    );
  }

  /// How often a sync sends changes again that met a conflict.
  static const int _conflictRounds = 3;

  /// How long after the first page of a pull a server error (5xx) leaves its kept cursor alone; later the pull starts over
  /// (a server that fails on that cursor every time would stop the pulls for good).
  static const Duration _keepCursorFor = Duration(days: 1);

  /// [cursor] as the text kept for the next run, or `null` when it cannot be kept: no cursor (pages by number: another
  /// day a number may mean other rows), or a value JSON does not give back as it was.
  static String? _cursorText(Object? cursor) {
    bool plain(Object? v) => switch (v) {
      null || bool() || String() || int() => true,
      double() => v.isFinite,
      List<Object?>() => v.every(plain),
      Map<Object?, Object?>() => v.keys.every((k) => k is String) && v.values.every(plain),
      _ => false,
    };
    return cursor != null && plain(cursor) ? jsonEncode(cursor) : null;
  }

  /// The result of a sync stopped by its [FluentCancelToken], with what it did before.
  FluentSyncResult<T> _cancelledResult(FluentSyncStrategy strategy, {int pushed = 0, int pulled = 0, int conflicts = 0, int remoteDeleted = 0, int rejected = 0, int files = 0}) {
    final FluentCancelledException error = FluentCancelledException(
      'syncWithServer of "$tableName" was cancelled',
      code: FluentErrorCode.syncCancelled,
      hint: 'Nothing stored was lost; the rest is sent and fetched with the next sync.',
    );
    return FluentSyncResult(
      strategy: strategy,
      isSuccess: false,
      isCancelled: true,
      pushed: pushed,
      pulled: pulled,
      conflicts: conflicts,
      remoteDeleted: remoteDeleted,
      rejected: rejected,
      files: files,
      errorMessage: error.message,
      error: error,
    );
  }

  /// [future], or a [_SyncCancelled] as soon as [cancel] is cancelled (the late result of [future] is ignored).
  static Future<R> _unlessCancelled<R>(Future<R> future, FluentCancelToken? cancel) {
    if (cancel == null) return future;
    if (cancel.isCancelled) {
      future.ignore();
      return Future<R>.error(const _SyncCancelled());
    }
    final Completer<R> done = Completer<R>();
    future.then((R v) {
      if (!done.isCompleted) done.complete(v);
    }, onError: (Object e, StackTrace s) {
      if (!done.isCompleted) done.completeError(e, s);
    });
    cancel.whenCancelled.then((_) {
      if (!done.isCompleted) done.completeError(const _SyncCancelled());
    });
    return done.future;
  }

  /// Text form of a row key for comparing batches.
  static String _syncKeyText(Object id) => id is FluentKey ? '${id.values}' : '$id';

  /// A pull answered without `serverTime`: the next `since` comes from the device clock, which may run ahead of the
  /// server and skip changes.
  void _hintServerTime() {
    FluentLog.issue(
      FluentIssueKind.pullClock,
      'Pulls of "$tableName" return no serverTime, so the next "since" is the time of this device.',
      details: 'A device clock ahead of the server makes the next pull skip the changes made in between.',
      table: tableName,
      database: dbName,
      tag: 'sync:$tableName',
      hint: "Return the server's time with the answer.",
      code: 'return FluentPullResult(items: items, serverTime: DateTime.parse(response.headers[\'date\']!));',
    );
  }

  /// Applies one page of a pull with the conflict policy. [conflict]: what the server answered to changes made from an old version.
  Future<FluentPullStats> _applyPage(
    FluentPullResult<T> answer,
    FluentConflictPolicy<T> conflicts,
    FluentRemoteDeleteBehavior remoteDeletes,
    FluentRelationSyncMode? relationSync, {
    DateTime? rememberAs,
    ({String cursor, int page, DateTime started})? rememberCursor,
    DateTime? serverTime,
    DateTime? liveAt,
    bool endsFullLoad = false,
    bool conflict = false,
    FluentPullDeletes deletes = FluentPullDeletes.apply,
    Future<bool> Function(DatabaseExecutor ex)? stillHeld,
  }) async {
    // Fields are merged where the rows are stored: no callback of the app runs in between.
    final Map<int, ({T model, Object id, int version})> local =
        conflicts.serverWins || conflicts.mergesFields || answer.items.isEmpty ? <int, ({T model, Object id, int version})>{} : await unpushedCounterparts(answer.items);
    // A merge is written only if its local row still has the version it was made from (see applyPull).
    final List<({T model, Object id, int version})> resolved = [];
    final Future<T> Function(T local, T remote)? merge = conflicts.merge;
    if (merge != null) {
      for (final MapEntry<int, ({T model, Object id, int version})> e in local.entries) {
        resolved.add((model: await _inCallback(() => merge(e.value.model, answer.items[e.key])), id: e.value.id, version: e.value.version));
      }
    }
    final FluentPullStats applied = await applyPull(
      answer,
      remote: [for (int i = 0; i < answer.items.length; i++) if (!local.containsKey(i)) answer.items[i]],
      resolved: resolved,
      serverWins: conflicts.serverWins,
      remoteDeletes: remoteDeletes,
      relationSync: relationSync,
      rememberAs: rememberAs,
      rememberCursor: rememberCursor,
      deletes: deletes,
      stillHeld: stillHeld,
      serverHas: [for (final ({T model, Object id, int version}) l in local.values) l.id],
      mergeFields: conflicts.mergesFields ? (serverWins: conflicts.serverWinsFields) : null,
      serverTime: serverTime,
      liveAt: liveAt,
      endsFullLoad: endsFullLoad,
      based: (merged: merge != null, conflict: conflict),
    );
    if (local.isNotEmpty && merge == null) {
      FluentLog.debug('${local.length} server row(s) of "$tableName" kept their local version (changes not sent yet)', tag: 'sync:$tableName');
    }
    return (pulled: applied.pulled, conflicts: applied.conflicts + local.length, remoteDeleted: applied.remoteDeleted);
  }
}

/// The sync engine's way into a sync.
@internal
extension FluentSyncableInternals<T extends FluentStorable> on FluentSyncable<T> {
  /// `syncWithServer` for a state route: [stop] is asked before every call to the server but the first one; `true`
  /// ends the sync there with a cancelled result (what was pushed and pulled so far is stored). [cancel] also drops
  /// the call in flight. [stillHeld] is asked in every transaction that stores rows of an answer: `false` (another executor
  /// syncs the database now) drops them and ends the sync. [deferDeletes] (a worker): the server's deletions are kept for the app.
  Future<FluentSyncResult<T>> syncForEngine({
    required FluentSyncStrategy strategy,
    required Future<FluentPushResult<T>> Function(FluentSyncBatch<T> batch)? onPush,
    required Future<FluentPullResult<T>> Function(FluentPullRequest request)? onPull,
    required FluentFilter? where,
    required int? batchSize,
    required FluentConflictPolicy<T> conflicts,
    required FluentRemoteDeleteBehavior remoteDeletes,
    required FluentRelationSyncMode? relationSync,
    required Future<bool> Function()? stop,
    Future<bool> Function(DatabaseExecutor ex)? stillHeld,
    FluentCancelToken? cancel,
    bool deferDeletes = false,
    Future<String> Function(FluentUpload upload)? onUpload,
  }) => _start(onUpload: onUpload, strategy: strategy, onPush: onPush, onPull: onPull, where: where, batchSize: batchSize, conflicts: conflicts, remoteDeletes: remoteDeletes, relationSync: relationSync, cancel: cancel, stop: stop, stillHeld: stillHeld, deferDeletes: deferDeletes);

  /// Whether the caller is a sync callback of this provider (waiting for a sync of it would never end).
  bool get insideCallback => _insideCallback;

  /// A pull for a state route outside a run of the engine; shares a running sync that pulls.
  Future<FluentSyncResult<T>> loadForEngine({
    required Future<FluentPullResult<T>> Function(FluentPullRequest request)? onPull,
    required FluentFilter? where,
    required FluentConflictPolicy<T> conflicts,
    required FluentRemoteDeleteBehavior remoteDeletes,
    required FluentRelationSyncMode? relationSync,
    FluentCancelToken? cancel,
  }) => _start(strategy: FluentSyncStrategy.pull, onPush: null, onPull: onPull, where: where, batchSize: null, conflicts: conflicts, remoteDeletes: remoteDeletes, relationSync: relationSync, cancel: cancel, shareFull: true);

  /// A write of an online-only table: [body] runs once to see what it changes and is rolled back, the changes go to
  /// [onPush] in one call, and only when the server took all of them [body] runs for good, its rows stored as synced. No
  /// lock on the database is held while the server is asked. Changes that waited from before (the table was offline first)
  /// are sent first. Throws the error of the call, a [FluentSyncException] for a refusal.
  ///
  /// Syncs of this table wait meanwhile, so its rows are the same in both runs of [body].
  Future<R> writeOnline<R>(
    Future<R> Function() body, {
    required Future<FluentPushResult<T>> Function(FluentSyncBatch<T> batch) onPush,
    required FluentFilter? where,
    required int? batchSize,
    required FluentConflictPolicy<T> conflicts,
    required FluentRelationSyncMode? relationSync,
    Future<String> Function(FluentUpload upload)? onUpload,
  }) async {
    try {
      return await _exclusive('write', (claim) async {
        FluentPendingWindow before = await pendingWindow();
        if (before.count > 0) {
          final FluentSyncResult<T> earlier = await _sync(FluentSyncStrategy.push, onPush, null, where, batchSize, conflicts, FluentRemoteDeleteBehavior.auto, relationSync, null, null, claim?.stillHeld, false, onUpload);
          if (!earlier.isSuccess) throw earlier.error!;
          before = await pendingWindow();
        }
        Future<X> inTransaction<X>(Future<X> Function() action) => FluentDbInternals.spaceOfDb(dbName).transaction(action, dbKey: FluentDbKey(dbName));

        // The changes of [body] as they go out: files the server has by its names. Read inside its transaction.
        Future<FluentSyncBatch<T>> changes() async {
          final FluentSyncBatch<T> batch = await pendingSyncBatch(where: where, withFiles: true);
          if (batch.fileRows.isEmpty) return batch;
          for (final (Object id, Set<String> _) in batch.fileRows) {
            await resolveFiles(id);
          }
          return pendingSyncBatch(where: where, withFiles: true);
        }

        FluentSyncBatch<T>? sent;
        Future<void> dryRun() async {
          try {
            await inTransaction<void>(() async {
            await body();
            if ((await pendingWindow()).blocked > before.blocked) {
              throw FluentSyncException(
                'A row of the online-only table "$tableName" was not saved: its parent row is not on the server yet',
                hint: 'Send the parent first (FluentAutoSync.syncNow), then save the row again.',
              );
            }
            sent = await changes();
            throw const _DryRun();
          });
          } on _DryRun {
            // rolled back on purpose
          }
        }

        await dryRun();
        final List<(Object id, Set<String> files)> open = sent!.fileRows;
        if (open.isNotEmpty) {
          // The files first, then the same changes once more with the names the server gave them.
          if (onUpload == null) {
            throw FluentSyncException('A row of the online-only table "$tableName" holds a file, but its route has no onUpload', hint: 'Pass onUpload to FluentRoute.state next to onPush. Nothing was saved.');
          }
          for (final (Object id, Set<String> names) in open) {
            for (final String name in names) {
              await uploadFile(name, id, onUpload, (call) => _inCallback(() => FluentNetworkGate.pass(call)));
            }
          }
          await dryRun();
        }
        final FluentSyncBatch<T> batch = sent!;
        if (batch.isEmpty) return await body(); // nothing the server has to know
        final FluentPushResult<T> answer = await _inCallback(() => FluentNetworkGate.pass(() => onPush(batch)));
        final Set<String> keys = {for (final (Object id, int _) in batch.versions) FluentSyncable._syncKeyText(id)};
        final List<String> refused = [
          for (final Object id in {...answer.rejected, ...answer.reasons.keys})
            if (keys.contains(FluentSyncable._syncKeyText(id))) answer.reasons[id] ?? 'refused',
        ];
        final ({Set<String> rows, Set<String> tombstones, List<T> items, List<Object> deletedKeys}) conflict = conflictsOf(batch, answer, const {});
        refused.addAll(List.filled(conflict.rows.length + conflict.tombstones.length, 'the row changed on the server meanwhile'));
        if (!answer.isAccepted || refused.isNotEmpty) {
          final String why = !answer.isAccepted ? (answer.error == null ? '' : ': ${FluentLog.redact('${answer.error}')}') : ' (${refused.length} of ${batch.length} row(s)): ${FluentLog.redact(refused.toSet().join('; '))}';
          throw FluentSyncException(
            'The server refused a write of the online-only table "$tableName"$why',
            hint: 'Nothing was saved on the device. Show the reason, let the user correct the values, and save again.',
            cause: answer.error,
          );
        }
        final R result = await inTransaction<R>(() async {
          final R result = await body();
          final FluentSyncBatch<T> now = await changes();
          final Set<String> tombstones = batch.tombstones.toSet();
          final FluentSyncBatch<T> known = FluentSyncBatch<T>(
            changed: [for (final T m in now.changed) if (keys.contains(FluentSyncable._syncKeyText(m.primaryKeyValue as Object))) m],
            deleted: [for (final T m in now.deleted) if (keys.contains(FluentSyncable._syncKeyText(m.primaryKeyValue as Object))) m],
            deletedKeys: const [],
            versions: [for (final (Object id, int version) in now.versions) if (keys.contains(FluentSyncable._syncKeyText(id))) (id, version)],
            tombstones: [for (final String key in now.tombstones) if (tombstones.contains(key)) key],
            rowKeys: batch.rowKeys, // the ones the server heard
          );
          if (known.versions.length < batch.versions.length || known.tombstones.length < tombstones.length) {
            throw FluentSyncException(
              'Rows of the online-only table "$tableName" changed on the device while the server took the write',
              hint: 'The server has the change; the rows are loaded from it again.',
            );
          }
          await markPushed(known, updated: answer.updated);
          if (answer.updated.isNotEmpty) await applyPull(FluentPullResult<T>(), remote: answer.updated, byKey: true, relationSync: relationSync, stillHeld: claim?.stillHeld, based: (merged: false, conflict: false));
          return result;
        });
        _hub.offline = false;
        return result;
      });
    } finally {
      _hub.changes.add(null);
    }
  }
}

/// The result of live data that could not be stored because of [e], reported (by the library).
@internal
FluentSyncResult<T> liveNotStored<T extends FluentStorable>(Object e, String what) {
  const String hint = 'Nothing of it was stored; the next pull brings the changes.';
  final FluentException error = e is FluentException ? e : FluentSyncException('Live data of "$what" could not be stored: ${FluentLog.redact('$e')}', hint: hint, cause: e);
  FluentLog.issue(FluentIssueKind.syncFailed, error.message, table: what, tag: 'sync:$what', hint: error.hint ?? hint, error: e);
  return FluentSyncResult(strategy: FluentSyncStrategy.pull, isSuccess: false, errorMessage: error.message, error: error);
}

/// Rolls the first run of an online-only write back ([FluentSyncableInternals.writeOnline]).
class _DryRun implements Exception {
  const _DryRun();
}

/// Thrown inside a sync when its [FluentCancelToken] is cancelled; turned into a cancelled result.
class _SyncCancelled implements Exception {
  const _SyncCancelled();
}
