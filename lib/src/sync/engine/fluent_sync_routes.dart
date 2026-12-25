// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of 'fluent_sync_types.dart';

// Owns the declaration of sync: the setup, run retention, the state and event routes and drain reports.

/// What to sync, declared once. Use a top-level function that returns it: the app (`FluentDb.autoSync`) and a
/// background worker (`FluentDb.runSync`) call the same function, since a worker isolate has none of the app's objects.
///
/// ```dart
/// FluentSyncSetup syncSetup() => FluentSyncSetup(
///   groups: [FluentGroup(dbKey: appDb, providerList: [ProjectProvider(), OrderProvider()])],
///   routes: [
///     FluentRoute.state<Project>(onPush: api.pushProjects, onPull: api.pullProjects),
///     FluentRoute.event<Order>('status',
///         when: (old, now) => now != null && old?.status != now.status,
///         send: FluentSend.one((e) async => (await api.setStatus(e.model!, key: e.key)) ? const FluentSendResult.sent() : const FluentSendResult.retryLater())),
///   ],
///   reachability: FluentReachability.check(api.ping),
/// );
/// ```
class FluentSyncSetup {
  /// A setup; see the fields for the defaults.
  FluentSyncSetup({
    required this.groups,
    required this.routes,
    this.accountRoutes,
    this.onDrained,
    this.config,
    this.reachability,
    this.ready,
    this.pullEvery,
    this.pullMinInterval = const Duration(minutes: 1),
    this.leaseRenewEvery = const Duration(minutes: 2),
    this.leaseFor = const Duration(minutes: 5),
    this.keepSent = const Duration(days: 7),
    this.keepDead = const Duration(days: 30),
    this.keepRuns = FluentRunRetention.untilSeen,
    this.offlineRetry = const Duration(seconds: 5),
    this.stableFor = const Duration(seconds: 2),
    this.onError,
    this.onSyncStarted,
    this.onSyncFinished,
    this.logEntries = false,
    this.keepAttempts = 0,
    this.maxConcurrency = 4,
  });

  /// The databases to open (`FluentDb.init`); every route's model must have a provider in them.
  final List<FluentGroup> groups;

  /// What to send and fetch, in this order (parents before children: the server checks its references). Routes of the
  /// shared zone: models of an account group (`FluentGroup.account`) belong in [accountRoutes].
  final List<FluentRoute> routes;

  /// The routes of one account, for every account whose database is open (signed in, or used with `account:`): the
  /// models of account groups, each sent and fetched in that account's own database. Called when the account's
  /// database opens (`account.meta` tells roles apart); `null` or an empty list: that account is not synced. Route
  /// names are unique within one account's list. Accounts join and leave sync by themselves when their databases open
  /// and close; the active account's routes run first.
  ///
  /// ```dart
  /// accountRoutes: (account) => switch (account.meta['role']) {
  ///   'admin' => [ordersRoute, cartRoute, analyticsRoute],
  ///   'guest' => [analyticsRoute],
  ///   _ => [ordersRoute, cartRoute],
  /// },
  /// ```
  final List<FluentRoute>? Function(FluentAccount account)? accountRoutes;

  /// An account signed out with unsent changes (`FluentDb.signOut()`) has sent them all ([FluentDrainReport.expired]
  /// `false`), or its drain ran out (`FluentAccountsConfig.drainFor`, `true`): its data is deleted right after this
  /// returns (kept after `FluentAccountData.sendAndKeep`, [FluentDrainReport.kept]), e.g. to revoke the old token on the server. Called in the app only. An exception thrown here is reported
  /// and ignored.
  ///
  /// ```dart
  /// onDrained: (account, report) async => api.revokeToken(await tokenOf(account.id)),
  /// ```
  final FutureOr<void> Function(FluentAccount account, FluentDrainReport report)? onDrained;

  /// Global settings for `FluentDb.init`; a worker turns maintenance and the tuner off on top of them.
  final FluentConfig? config;

  /// How to know the server can be reached; `null`: sync on the triggers and treat network errors as offline.
  final FluentReachability? reachability;

  /// Whether sending may start (e.g. signed in); local writes are kept while it says `false`.
  final FutureOr<bool> Function()? ready;

  /// Pull every this long while the app is in the foreground; `null`: on start, resume, back online and `syncNow()`.
  final Duration? pullEvery;

  /// A resume pulls only when the last pull is at least this old.
  final Duration pullMinInterval;

  /// How often the app renews its claim to sync (only while auto sync runs in the foreground).
  final Duration leaseRenewEvery;

  /// How long a claim holds without renewal (a killed app's claim simply runs out); at least 2 × [leaseRenewEvery].
  /// A `syncWithServer` call of the app and a sign-out hold theirs for the library's own times (5 and 10 min).
  final Duration leaseFor;

  /// How long sent entries stay listed.
  final Duration keepSent;

  /// How long refused (`dead`) and discarded entries stay listed.
  final Duration keepDead;

  /// How long reports of runs stay.
  final FluentRunRetention keepRuns;

  /// First wait before probing again while offline (doubles up to 2 min).
  final Duration offlineRetry;

  /// How long "online" must hold before a sync starts (against flapping networks).
  final Duration stableFor;

  /// Every failed call, with the original error and stack (never redacted: for Crashlytics / Sentry): a send that
  /// threw, an entry the server refused, a failed state sync. Also in a background worker. An exception thrown here is
  /// reported and ignored.
  ///
  /// ```dart
  /// onError: (e) => FirebaseCrashlytics.instance.recordError(e.error, e.stackTrace, reason: 'sync ${e.route}'),
  /// ```
  final void Function(FluentSyncError error)? onError;

  /// A run starts sending / fetching (runs with nothing to do are not announced), in the app or a worker.
  final void Function(FluentSyncRunner runner, int waiting)? onSyncStarted;

  /// A run that was announced by [onSyncStarted] ended: what it did ([FluentSyncRunReport.waiting], `sent`,
  /// `failed`, `dead`, `pulled`, `duration`, `runner`). E.g. a silent notification from a worker.
  final void Function(FluentSyncRunReport report)? onSyncFinished;

  /// Logs every entry's outcome (sent, retry, refused, error) at debug level, with the route, table and key.
  final bool logEntries;

  /// Keeps the last this many tries of each event entry (time, outcome, error) for `FluentAutoSync.attempts`; 0 (the
  /// default) keeps none (every entry still has its last error and the count).
  final int keepAttempts;

  /// Calls in flight at once over all event routes next to each other in [routes] (each route also has its own
  /// `concurrency`, default 1).
  final int maxConcurrency;
}

/// How long the reports of sync runs ([FluentSyncRunReport]) stay.
class FluentRunRetention {
  const FluentRunRetention._(this.duration);

  /// Read by one app start (`backgroundRuns()`), deleted at the next one.
  static const FluentRunRetention untilSeen = FluentRunRetention._(null);

  /// Kept for [duration] (and at most 100 reports).
  const factory FluentRunRetention.duration(Duration duration) = FluentRunRetention._;

  /// The time a report stays, `null` for [untilSeen].
  final Duration? duration;
}

/// One thing to sync: a table mirrored with the server ([FluentRoute.state]) or changes sent as events
/// ([FluentRoute.event]).
sealed class FluentRoute {
  FluentRoute._(this.name, this.window, this.dbKey, {this.afterSignOut = FluentAfterSignOut.send});

  /// Mirrors the table of [T] with the server: what changed locally is pushed ([onPush], the latest state of each row),
  /// what changed on the server is pulled ([onPull]) — `syncWithServer` on the triggers of the engine.
  static FluentRoute state<T extends FluentStorable>({
    Future<FluentPushResult<T>> Function(FluentSyncBatch<T> batch)? onPush,
    Future<FluentPullResult<T>> Function(FluentPullRequest request)? onPull,
    String? name,
    FluentFilter? where,
    int? batchSize = 500,
    FluentConflictPolicy<T> conflicts = const FluentConflictPolicy.keepLocal(),
    FluentRemoteDeleteBehavior remoteDeletes = FluentRemoteDeleteBehavior.auto,
    FluentRelationSyncMode? relationSync,
    FluentWindow window = const FluentWindow(maxItems: 500, quiet: Duration(seconds: 2)),
    FluentDbKey? dbKey,
    FluentAfterSignOut afterSignOut = FluentAfterSignOut.send,
  }) => FluentStateRoute<T>._(
    name ?? 'state:${T.toString()}',
    window,
    dbKey,
    afterSignOut: afterSignOut,
    onPush: onPush,
    onPull: onPull,
    where: where,
    batchSize: batchSize,
    conflicts: conflicts,
    remoteDeletes: remoteDeletes,
    relationSync: relationSync,
  );

  /// Sends changes of rows of [T] as events: every committed local change for which [when] (old → now; `null` for an
  /// insert / a deletion) is true becomes an entry of this route, written in the same transaction as the change, with
  /// the row as it was then. Entries of one row go in order; [after] holds them while the named routes still have
  /// something waiting for the same row. [coalesce]: a new entry replaces the waiting ones of its row (only the latest
  /// matters, e.g. a position). After [maxAttempts] failed tries an entry is `dead`. [concurrency]: calls of this route
  /// in flight at once (default 1: one after the other); entries of one row always go one after the other.
  static FluentRoute event<T extends FluentStorable>(
    String name, {
    required bool Function(T? old, T? now) when,
    required FluentSend<T> send,
    List<String> after = const [],
    FluentWindow window = const FluentWindow(),
    int maxAttempts = 10,
    bool coalesce = false,
    int concurrency = 1,
    FluentDbKey? dbKey,
    FluentAfterSignOut afterSignOut = FluentAfterSignOut.send,
  }) => FluentEventRoute<T>._(name, window, dbKey, afterSignOut: afterSignOut, when: when, send: send, after: after, maxAttempts: maxAttempts, coalesce: coalesce, concurrency: concurrency);

  /// The route's name (entries, stats and reports use it); unique in a setup.
  final String name;

  /// When it sends.
  final FluentWindow window;

  /// The database of the model's provider when several have one.
  final FluentDbKey? dbKey;

  /// What happens to this route's unsent changes when its account signs out with `FluentDb.signOut()` (an account
  /// route, [FluentSyncSetup.accountRoutes]): sent first ([FluentAfterSignOut.send], the default) or dropped.
  final FluentAfterSignOut afterSignOut;

  /// The space whose sync runs the route (set by the library before it resolves the provider).
  FluentSpace? space;

  /// The provider of the route's model (by the library).
  FluentProvider<FluentStorable> resolveProvider();

  /// The route's model type (by the library).
  Type get modelType;

  /// The same route on the database [dbKey]: one account's copy of an account route (by the library).
  FluentRoute bindTo(FluentDbKey dbKey);
}

/// What a route does with the unsent changes of an account that signs out ([FluentRoute.afterSignOut]).
enum FluentAfterSignOut {
  /// They are sent first, push only, before the account's data is deleted (the account is retired meanwhile).
  send,

  /// They are dropped at the sign-out (e.g. analytics that no longer matter).
  drop,
}

/// What the drain of a signed-out account did ([FluentSyncSetup.onDrained]).
class FluentDrainReport {
  /// A report (by the library).
  const FluentDrainReport({this.sent = 0, this.dead = 0, this.left = 0, this.expired = false, this.kept = false});

  /// Changes sent since the sign-out, by the app and by background workers.
  final int sent;

  /// Entries the server refused for good: they are deleted with the account (or stay with it, [kept]).
  final int dead;

  /// Changes still waiting when the drain ran out ([expired]); 0 when drained.
  final int left;

  /// The drain ran out (`FluentAccountsConfig.drainFor`) before everything was sent.
  final bool expired;

  /// The account's data stays on the device for its next sign-in (`FluentAccountData.sendAndKeep`), with the changes
  /// still waiting; `false`: it is deleted.
  final bool kept;

  @override
  String toString() => 'FluentDrainReport(sent: $sent, dead: $dead, left: $left${expired ? ', expired' : ''}${kept ? ', kept' : ''})';
}

/// A [FluentRoute.state] (by the library).
final class FluentStateRoute<T extends FluentStorable> extends FluentRoute {
  FluentStateRoute._(super.name, super.window, super.dbKey, {super.afterSignOut, this.onPush, this.onPull, this.where, this.batchSize, required this.conflicts, required this.remoteDeletes, this.relationSync}) : super._();

  /// See [FluentRoute.state].
  final Future<FluentPushResult<T>> Function(FluentSyncBatch<T> batch)? onPush;

  /// See [FluentRoute.state].
  final Future<FluentPullResult<T>> Function(FluentPullRequest request)? onPull;

  /// See [FluentRoute.state].
  final FluentFilter? where;

  /// See [FluentRoute.state].
  final int? batchSize;

  /// See [FluentRoute.state].
  final FluentConflictPolicy<T> conflicts;

  /// See [FluentRoute.state].
  final FluentRemoteDeleteBehavior remoteDeletes;

  /// See [FluentRoute.state].
  final FluentRelationSyncMode? relationSync;

  @override
  FluentProvider<FluentStorable> resolveProvider() => FluentDb.providerOf<T>(dbKey: dbKey, space: space);

  @override
  Type get modelType => T;

  @override
  FluentStateRoute<T> bindTo(FluentDbKey dbKey) => FluentStateRoute<T>._(
    name,
    window,
    dbKey,
    afterSignOut: afterSignOut,
    onPush: onPush,
    onPull: onPull,
    where: where,
    batchSize: batchSize,
    conflicts: conflicts,
    remoteDeletes: remoteDeletes,
    relationSync: relationSync,
  );

  /// Whether the route pushes ([onPush] given; by the library).
  bool get pushes => onPush != null;

  /// Whether the route pulls ([onPull] given; by the library).
  bool get pulls => onPull != null;

  /// The provider as a syncable one, or `null` when [T] has no [FluentSyncable] provider (by the library).
  FluentSyncable<T>? get syncable {
    final FluentProvider<T> p = FluentDb.providerOf<T>(dbKey: dbKey, space: space);
    return p is FluentSyncable<T> ? p : null;
  }

  /// Runs `syncWithServer` with this route's settings (by the library). With [deferDeletes] (a worker), the server's
  /// deletions are kept for the app instead of being applied. [stop], [stillHeld] and [cancel]: see
  /// [FluentSyncableInternals.syncForEngine].
  Future<FluentSyncResult<T>> run(FluentSyncStrategy strategy, {bool deferDeletes = false, Future<bool> Function()? stop, Future<bool> Function(DatabaseExecutor ex)? stillHeld, FluentCancelToken? cancel}) => syncable!.syncForEngine(
    strategy: strategy,
    onPush: onPush,
    onPull: onPull,
    where: where,
    batchSize: batchSize,
    conflicts: conflicts,
    remoteDeletes: remoteDeletes,
    relationSync: relationSync,
    deferDeletes: deferDeletes,
    stop: stop,
    stillHeld: stillHeld,
    cancel: cancel,
  );

  /// Applies the deletions a worker kept ([keys]: server keys) that still stand, as [remoteDeletes] says, and takes them
  /// off the list in the same transaction (by the library).
  Future<void> applyDeletes(List<Object> keys) =>
      syncable!.applyPull(FluentPullResult<T>(deletedKeys: keys), remote: const [], remoteDeletes: remoteDeletes, deletes: FluentPullDeletes.deferred);
}

/// A [FluentRoute.event] (by the library).
final class FluentEventRoute<T extends FluentStorable> extends FluentRoute {
  FluentEventRoute._(super.name, super.window, super.dbKey, {super.afterSignOut, required this.when, required this.send, required this.after, required this.maxAttempts, required this.coalesce, this.concurrency = 1})
    : super._();

  /// See [FluentRoute.event].
  final int concurrency;

  /// See [FluentRoute.event].
  final bool Function(T? old, T? now) when;

  /// See [FluentRoute.event].
  final FluentSend<T> send;

  /// See [FluentRoute.event].
  final List<String> after;

  /// See [FluentRoute.event].
  final int maxAttempts;

  /// See [FluentRoute.event].
  final bool coalesce;

  @override
  FluentProvider<FluentStorable> resolveProvider() => FluentDb.providerOf<T>(dbKey: dbKey, space: space);

  @override
  Type get modelType => T;

  @override
  FluentEventRoute<T> bindTo(FluentDbKey dbKey) =>
      FluentEventRoute<T>._(name, window, dbKey, afterSignOut: afterSignOut, when: when, send: send, after: after, maxAttempts: maxAttempts, coalesce: coalesce, concurrency: concurrency);

  /// Calls [when] with untyped models (by the library).
  bool test(Object? old, Object? now) => when(old as T?, now as T?);

  /// Sends the stored entry [records] with this route's callback (by the library).
  Future<List<FluentSendResult>> sendRecords(List<Map<String, Object?>> records, FluentProvider<FluentStorable> provider) =>
      send([for (final Map<String, Object?> r in records) FluentOutboxEntry<T>.fromRecord(r, provider)]);
}
