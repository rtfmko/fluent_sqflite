// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

// Public types of the sync engine (auto sync, background workers): what to sync and how to reach the server, and what
// the engine reports back.

import 'dart:async';
import 'dart:io' show HttpDate, Socket;

import '../../accounts/fluent_account.dart';
import '../../core/core.dart';
import '../../core/fluent_sqflite_internal.dart';
import '../../exceptions/exceptions.dart';
import '../../interfaces/interfaces.dart';
import '../../models/models.dart';
import '../../utils/utils.dart';
import '../fluent_syncable.dart';

/// When a route sends what waits: at the first of [maxItems] entries waiting, nothing new for [quiet], or the oldest
/// waiting [maxWait]. `syncNow()` and the app going to the background send at once.
class FluentWindow {
  /// A window; the defaults send 50 at once, 10 s after the last change, at most 30 s after the first.
  const FluentWindow({this.maxItems = 50, this.quiet = const Duration(seconds: 10), this.maxWait = const Duration(seconds: 30)});

  /// Sends every change at once.
  static const FluentWindow immediate = FluentWindow(maxItems: 1, quiet: Duration.zero, maxWait: Duration.zero);

  /// Entries that make the route send without waiting.
  final int maxItems;

  /// Time without a new change after which the route sends.
  final Duration quiet;

  /// The longest time the oldest waiting change waits.
  final Duration maxWait;
}

/// What a send callback answers for one entry.
class FluentSendResult {
  /// The server took the entry.
  const FluentSendResult.sent() : kind = FluentSendOutcome.sent, after = null, reason = null;

  /// The server could not take it now: tried again [after] (else by the backoff).
  const FluentSendResult.retryLater({this.after}) : kind = FluentSendOutcome.retryLater, reason = null;

  /// The server refused it for good ([reason]): the entry is `dead` (see `FluentAutoSync.retry` / `discard`).
  const FluentSendResult.rejected([this.reason]) : kind = FluentSendOutcome.rejected, after = null;

  /// The result of an HTTP [statusCode] of your own client (dio, http), as [FluentSend.http] decides it: 2xx sent;
  /// 408, 429 and 5xx tried again ([retryAfter] = the `Retry-After` header; on 429 / 503 it holds the whole route);
  /// other 4xx rejected (the entry is `dead`); 1xx / 3xx tried again. 401 / 403 throw a [FluentSyncException] with the
  /// status: the route pauses until the user signs in again (`syncNow()`), and the entry never becomes `dead`.
  factory FluentSendResult.fromStatus(int statusCode, {Duration? retryAfter}) {
    if (statusCode >= 200 && statusCode < 300) return const FluentSendResult.sent();
    if (retryAfter != null && (statusCode == 429 || statusCode == 503)) return FluentThrottledResult(after: retryAfter);
    if (statusCode == 408 || statusCode == 429 || statusCode >= 500) return FluentSendResult.retryLater(after: retryAfter);
    if (statusCode == 401 || statusCode == 403) {
      throw FluentSyncException(
        'HTTP $statusCode',
        statusCode: statusCode,
        hint: 'The server refused the credentials: the route pauses until the user signs in again and syncNow() is called.',
      );
    }
    if (statusCode >= 400) return FluentSendResult.rejected('HTTP $statusCode');
    return FluentSendResult.retryLater(after: retryAfter);
  }

  /// The outcome.
  final FluentSendOutcome kind;

  /// The wait before the next try of a [FluentSendResult.retryLater].
  final Duration? after;

  /// Why the server refused the entry.
  final String? reason;
}

/// A `retryLater` the server's rate limit asked for (429 / 503 with `Retry-After`, [FluentSend.http]): about the route,
/// not about one entry (internal).
class FluentThrottledResult extends FluentSendResult {
  /// The server asked to wait [after].
  const FluentThrottledResult({super.after}) : super.retryLater();
}

/// Outcome of sending one entry.
enum FluentSendOutcome {
  /// The server took it.
  sent,

  /// Try again later.
  retryLater,

  /// Refused for good.
  rejected,
}

/// How an event route sends its entries: one call per entry ([FluentSend.one]) or batches ([FluentSend.batch]).
///
/// A callback that throws counts as "try again later" for every entry of the call: network errors, HTTP 5xx / 408 /
/// 429 back off (the rest of the queue goes on; three in a row stop the route for the run); 401 / 403 (`FluentSyncException.statusCode`) pause the route until `syncNow()`; other 4xx make the
/// entries `dead`.
class FluentSend<T> {
  /// One call per entry, in order: the next entry of a row waits for the answer to the previous one.
  FluentSend.one(Future<FluentSendResult> Function(FluentOutboxEntry<T> entry) send) : _one = send, _batch = null, max = 1;

  /// Up to [max] entries per call; the callback answers one result per entry, in the order given.
  ///
  /// A call that fails as a whole (it throws) names no entry: its entries are tried again one per call, and only an
  /// entry that fails alone counts towards `maxAttempts` / becomes `dead` (one bad entry never takes its batch with it).
  FluentSend.batch(Future<List<FluentSendResult>> Function(List<FluentOutboxEntry<T>> entries) send, {this.max = 50}) : _one = null, _batch = send;

  /// One call per entry for a server that answers "200" (or the object back): the entry is sent when [send] completes;
  /// a thrown error is handled like for [FluentSend.one] (for HTTP errors throw a [FluentSyncException] with the status code).
  ///
  /// ```dart
  /// send: FluentSend.ok((e) => api.post('/orders/${e.model!.id}/status', e.model!.toJson(), idempotencyKey: e.key)),
  /// ```
  FluentSend.ok(Future<void> Function(FluentOutboxEntry<T> entry) send)
    : _one = ((FluentOutboxEntry<T> e) async {
        await send(e);
        return const FluentSendResult.sent();
      }),
      _batch = null,
      max = 1;

  /// One call per entry that answers with an HTTP status: one of [success] sends the entry; a `Retry-After` header on
  /// 429 / 503 sets the next try; any other status is an error of its class (5xx / 408 / 429 later, 401 / 403 pause
  /// the route, other 4xx refuse the entry). No HTTP package is needed: return the status (and headers) of yours.
  ///
  /// ```dart
  /// send: FluentSend.http((e) async {
  ///   final r = await client.post(uri, body: jsonEncode(e.model), headers: {'Idempotency-Key': e.key});
  ///   return FluentHttpResponse(r.statusCode, headers: r.headers);
  /// }, success: {200, 201, 202}),
  /// ```
  FluentSend.http(Future<FluentHttpResponse> Function(FluentOutboxEntry<T> entry) send, {Set<int> success = FluentHttpResponse.defaultSuccess})
    : _one = ((FluentOutboxEntry<T> e) async => (await send(e)).toResult(success)),
      _batch = null,
      max = 1;

  /// Up to [max] entries per call for a server that answers "200" for the whole batch: all are sent when [send]
  /// completes; a thrown error tries them all again later.
  FluentSend.okBatch(Future<void> Function(List<FluentOutboxEntry<T>> entries) send, {this.max = 50})
    : _one = null,
      _batch = ((List<FluentOutboxEntry<T>> b) async {
        await send(b);
        return [for (final FluentOutboxEntry<T> _ in b) const FluentSendResult.sent()];
      });

  final Future<FluentSendResult> Function(FluentOutboxEntry<T> entry)? _one;
  final Future<List<FluentSendResult>> Function(List<FluentOutboxEntry<T>> entries)? _batch;

  /// Entries per call.
  final int max;

  /// Sends [entries] (at most [max]) and returns one result per entry (by the library).
  Future<List<FluentSendResult>> call(List<FluentOutboxEntry<T>> entries) async {
    final Future<List<FluentSendResult>> Function(List<FluentOutboxEntry<T>>)? batch = _batch;
    if (batch != null) return batch(entries);
    return [await _one!(entries.single)];
  }
}

/// The status (and headers) of an HTTP answer, for [FluentSend.http] and state routes.
class FluentHttpResponse {
  /// An answer.
  const FluentHttpResponse(this.statusCode, {this.headers = const {}});

  /// The codes [FluentSend.http] counts as success by default.
  static const Set<int> defaultSuccess = {200, 201, 202, 204};

  /// The HTTP status.
  final int statusCode;

  /// The headers (only `Retry-After` is read, case-insensitive).
  final Map<String, String> headers;

  /// The wait the server asked for in `Retry-After` (seconds or an HTTP date), or `null`.
  Duration? get retryAfter {
    String? value;
    for (final MapEntry<String, String> h in headers.entries) {
      if (h.key.toLowerCase() == 'retry-after') value = h.value.trim();
    }
    if (value == null) return null;
    final int? seconds = int.tryParse(value);
    if (seconds != null) return Duration(seconds: seconds < 0 ? 0 : seconds);
    try {
      final Duration d = HttpDate.parse(value).difference(FluentClock.now());
      return d.isNegative ? Duration.zero : d;
    } catch (_) {
      return null;
    }
  }

  /// Throws a [FluentSyncException] with the status unless it is one of [success] (in a state route's `onPush`:
  /// `response.ensureSuccess(); return const FluentPushResult.accepted();`).
  void ensureSuccess([Set<int> success = defaultSuccess]) {
    if (!success.contains(statusCode)) {
      throw FluentSyncException('HTTP $statusCode', statusCode: statusCode, hint: 'The server answered $statusCode; the error class of the status decides what happens next.');
    }
  }

  /// The result of one entry (by the library).
  FluentSendResult toResult(Set<int> success) {
    if (success.contains(statusCode)) return const FluentSendResult.sent();
    final Duration? wait = retryAfter;
    if (wait != null && (statusCode == 429 || statusCode == 503)) return FluentThrottledResult(after: wait);
    ensureSuccess(success);
    return const FluentSendResult.sent(); // not reached
  }
}

/// How the engine learns whether the server can be reached. Without a plugin Dart cannot hear the system's network
/// changes, so the engine asks only when something waits, and only in the foreground.
abstract class FluentReachability {
  const FluentReachability._();

  /// Reachable when a TCP connection to [host]:[port] opens within [timeout] (DNS + TCP; nothing is sent).
  const factory FluentReachability.host(String host, {int port, Duration timeout}) = _HostReachability;

  /// The app decides (its own `/health` call, auth included); an exception counts as unreachable.
  const factory FluentReachability.check(Future<bool> Function() check) = _CheckReachability;

  /// The app tells (e.g. its own connectivity plugin); the last value counts, `true` before the first.
  factory FluentReachability.stream(Stream<bool> online) = _StreamReachability;

  /// Whether the server can be reached now (by the library).
  Future<bool> probe();
}

class _HostReachability extends FluentReachability {
  const _HostReachability(this.host, {this.port = 443, this.timeout = const Duration(seconds: 5)}) : super._();

  final String host;
  final int port;
  final Duration timeout;

  @override
  Future<bool> probe() async {
    try {
      final Socket s = await Socket.connect(host, port, timeout: timeout);
      s.destroy();
      return true;
    } catch (_) {
      return false;
    }
  }
}

class _CheckReachability extends FluentReachability {
  const _CheckReachability(this.check) : super._();

  final Future<bool> Function() check;

  @override
  Future<bool> probe() async {
    try {
      return await check();
    } catch (_) {
      return false;
    }
  }
}

class _StreamReachability extends FluentReachability {
  _StreamReachability(this.online) : super._();

  final Stream<bool> online;
  bool _last = true;
  StreamSubscription<bool>? _sub; // ignore: cancel_subscriptions (lives as long as the setup)
  final StreamController<bool> _changes = StreamController<bool>.broadcast(sync: true);

  /// Values as they come (the engine syncs when it turns `true`).
  Stream<bool> get changes {
    _sub ??= online.listen((bool v) {
      _last = v;
      _changes.add(v);
    }, onError: (Object _) {});
    return _changes.stream;
  }

  @override
  Future<bool> probe() async {
    changes; // listening from the first probe on
    return _last;
  }
}

/// The values the engine reads from a [FluentReachability.stream] (by the library).
Stream<bool>? fluentReachabilityChanges(FluentReachability? r) => r is _StreamReachability ? r.changes : null;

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
  /// returns, e.g. to revoke the old token on the server. Called in the app only. An exception thrown here is reported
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
  final Duration leaseFor;

  /// How long sent entries stay listed.
  final Duration keepSent;

  /// How long refused (`dead`) and discarded entries stay listed.
  final Duration keepDead;

  /// How long reports of runs stay.
  final FluentRunRetention keepRuns;

  /// First wait before probing again while offline (doubles up to 5 min).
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
  const FluentDrainReport({this.sent = 0, this.dead = 0, this.left = 0, this.expired = false});

  /// Changes sent since the sign-out, by the app and by background workers.
  final int sent;

  /// Entries the server refused for good: they are deleted with the account.
  final int dead;

  /// Changes still waiting when the drain ran out ([expired]); 0 when drained.
  final int left;

  /// The drain ran out (`FluentAccountsConfig.drainFor`) before everything was sent.
  final bool expired;

  @override
  String toString() => 'FluentDrainReport(sent: $sent, dead: $dead, left: $left${expired ? ', expired' : ''})';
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
  FluentProvider<FluentStorable> resolveProvider() => FluentDb.providerOf<T>(dbKey: dbKey);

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
    final FluentProvider<T> p = FluentDb.providerOf<T>(dbKey: dbKey);
    return p is FluentSyncable<T> ? p : null;
  }

  /// Runs `syncWithServer` with this route's settings (by the library). With [deferDeletes] (a worker), the server's
  /// deletions are handed to it instead of being applied.
  Future<FluentSyncResult<T>> run(FluentSyncStrategy strategy, {Future<void> Function(List<Object> keys)? deferDeletes}) {
    final Future<FluentPullResult<T>> Function(FluentPullRequest request)? pull = onPull;
    return syncable!.syncWithServer(
      strategy: strategy,
      onPush: onPush,
      onPull: pull == null || deferDeletes == null
          ? pull
          : (FluentPullRequest q) async {
              final FluentPullResult<T> a = await pull(q);
              if (a.deletedKeys.isEmpty) return a;
              await deferDeletes(a.deletedKeys);
              return FluentPullResult<T>(items: a.items, serverTime: a.serverTime, hasMore: a.hasMore, cursor: a.cursor);
            },
      where: where,
      batchSize: batchSize,
      conflicts: conflicts,
      remoteDeletes: deferDeletes == null ? remoteDeletes : FluentRemoteDeleteBehavior.keep,
      relationSync: relationSync,
    );
  }

  /// Applies deletions a worker received ([keys]: server keys) as [remoteDeletes] says (by the library).
  Future<void> applyDeletes(List<Object> keys) => syncable!.applyPull(FluentPullResult<T>(deletedKeys: keys), remote: const [], remoteDeletes: remoteDeletes);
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
  FluentProvider<FluentStorable> resolveProvider() => FluentDb.providerOf<T>(dbKey: dbKey);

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

/// A failed call of a sync ([FluentSyncSetup.onError]).
class FluentSyncError {
  /// An error (by the library).
  const FluentSyncError({required this.route, required this.table, required this.runner, required this.error, this.stackTrace, this.entries = const [], this.account});

  /// The route.
  final String route;

  /// Its table.
  final String table;

  /// The id of the account whose database failed to sync; `null` when it is no account database.
  final String? account;

  /// App or worker.
  final FluentSyncRunner runner;

  /// The original error (an exception of the send callback, a [FluentSyncException] for a refusal or a failed sync).
  final Object error;

  /// Where it was thrown, when known.
  final StackTrace? stackTrace;

  /// The entries of the call (event routes; empty for state routes).
  final List<FluentOutboxEntry<Object?>> entries;

  @override
  String toString() => 'FluentSyncError($route, ${runner.name}, ${entries.length} entr${entries.length == 1 ? 'y' : 'ies'}: $error)';
}

/// What a running sync does now ([FluentAutoSync.progress]): for a progress bar ("37 of 120 sent") or a queue screen.
class FluentSyncProgress {
  /// A progress (by the library).
  const FluentSyncProgress({this.running = false, this.route, this.inFlight = 0, this.total = 0, this.sent = 0, this.failed = 0, this.dead = 0});

  /// A run is going on.
  final bool running;

  /// The route(s) working now.
  final String? route;

  /// Calls waiting for the server now (never more than the routes' `concurrency`); an answered call leaves at once,
  /// its entries count as [sent] / [failed] once the outcome is stored.
  final int inFlight;

  /// Changes waiting when the run started.
  final int total;

  /// Sent in this run.
  final int sent;

  /// Tries that failed in this run (tried again later).
  final int failed;

  /// Refused in this run.
  final int dead;

  /// Not handled yet in this run.
  int get remaining => total - sent - failed - dead < 0 ? 0 : total - sent - failed - dead;

  @override
  String toString() => 'FluentSyncProgress(${running ? 'running' : 'idle'}${route == null ? '' : ' $route'}: $sent of $total sent, $failed failed, $dead refused, $inFlight in flight)';
}

/// One try of an event entry (`FluentAutoSync.attempts`, with `FluentSyncSetup.keepAttempts`).
class FluentSyncAttempt {
  /// A try (by the library).
  const FluentSyncAttempt({required this.at, required this.outcome, this.error, required this.runner});

  /// When.
  final DateTime at;

  /// `sent`, `retryLater`, `rejected`, `failed` (an error) or `paused` (401 / 403).
  final String outcome;

  /// The error or refusal reason (redacted).
  final String? error;

  /// App or worker.
  final FluentSyncRunner runner;

  @override
  String toString() => 'FluentSyncAttempt($at $outcome${error == null ? '' : ': $error'})';
}

/// State of an outbox entry.
enum FluentOutboxStatus {
  /// Waiting to be sent (also after a cancelled or interrupted try).
  pending,

  /// Taken by a sync that is sending it now.
  sending,

  /// The server took it.
  sent,

  /// The last try failed; tried again at `nextAttemptAt`.
  failed,

  /// Refused for good, or out of attempts: waits for `retry` or `discard`.
  dead,

  /// Dropped by `discard`.
  discarded,
}

/// What an entry records.
enum FluentOutboxKind {
  /// The latest state of a row (state routes).
  row,

  /// A permanent deletion of a row the server knows (state routes).
  delete,

  /// One change of an event route.
  event,
}

/// The database an entry read from the outbox lives in (ids are per database): the sync engine finds its book by it,
/// also when two databases of one user drain at once (an earlier sign-in's and the current one).
final Expando<String> fluentOutboxEntryDb = Expando<String>('fluentOutboxEntryDb');

/// One row, deletion or event the engine sent or will send, with everything it knows about it.
class FluentOutboxEntry<T> {
  /// An entry (by the library).
  const FluentOutboxEntry({
    required this.id,
    required this.key,
    required this.route,
    required this.table,
    required this.kind,
    required this.rowKey,
    required this.status,
    required this.attempts,
    required this.createdAt,
    this.change,
    this.model,
    this.lastAttemptAt,
    this.nextAttemptAt,
    this.sentAt,
    this.waited,
    this.lastError,
    this.account,
  });

  /// An entry from its stored record (by the library).
  factory FluentOutboxEntry.fromRecord(Map<String, Object?> r, FluentProvider<FluentStorable> provider) {
    DateTime? at(String c) => r[c] == null || r[c] == 0 ? null : DateTime.fromMillisecondsSinceEpoch(r[c]! as int);
    final String kind = r['kind']! as String;
    final FluentOutboxEntry<T> entry = FluentOutboxEntry<T>(
      id: r['id']! as int,
      key: (r['entry_key'] as String?) ?? '${r['tbl']}:${r['row_key']}:${r['version'] ?? r['created_at']}',
      route: r['route']! as String,
      table: r['tbl']! as String,
      kind: FluentOutboxKind.values.byName(kind),
      rowKey: provider.rowKeyOf(r['row_key']! as String),
      status: FluentOutboxStatus.values.byName(r['status']! as String),
      attempts: r['attempts'] as int? ?? 0,
      createdAt: at('created_at'),
      change: r['op'] as String?,
      model: provider.modelOfPayload(r['payload'] as String?) as T?,
      lastAttemptAt: at('last_attempt_at'),
      nextAttemptAt: at('next_attempt_at'),
      sentAt: at('sent_at'),
      waited: r['waited_ms'] == null ? null : Duration(milliseconds: r['waited_ms']! as int),
      lastError: r['last_error'] as String?,
      account: provider.account,
    );
    fluentOutboxEntryDb[entry] = provider.dbName;
    return entry;
  }

  /// Stored id (order of creation).
  final int id;

  /// Idempotency key: the same for every try of this entry, in every isolate; send it so the server can drop repeats
  /// (delivery is at least once).
  final String key;

  /// The route.
  final String route;

  /// The table.
  final String table;

  /// The id of the account whose database holds the entry, e.g. to send it with that account's token; `null` when it
  /// is no account database.
  final String? account;

  /// Row, deletion or event.
  final FluentOutboxKind kind;

  /// The row's key (a plain value or a `FluentKey`).
  final Object rowKey;

  /// State.
  final FluentOutboxStatus status;

  /// Tries so far.
  final int attempts;

  /// When the change was made (`null`: before the engine recorded it).
  final DateTime? createdAt;

  /// `insert`, `update` or `delete` (event entries).
  final String? change;

  /// The row as it was when the change was made (event entries; the row before a deletion).
  final T? model;

  /// The last try.
  final DateTime? lastAttemptAt;

  /// The next try (failed entries).
  final DateTime? nextAttemptAt;

  /// When the server took it.
  final DateTime? sentAt;

  /// How long it waited from the change until the server took it.
  final Duration? waited;

  /// The error of the last try (redacted).
  final String? lastError;

  @override
  String toString() => 'FluentOutboxEntry($route #$id ${status.name}, attempts: $attempts${lastError == null ? '' : ', error: $lastError'})';
}

/// Counts and times of one route.
class FluentRouteStats {
  /// Stats (by the library).
  const FluentRouteStats({
    required this.route,
    this.account,
    this.total = 0,
    this.pending = 0,
    this.sending = 0,
    this.sent = 0,
    this.failed = 0,
    this.dead = 0,
    this.attempts = 0,
    this.lastSentAt,
    this.nextAttemptAt,
    this.averageWait,
    this.longestWait,
    this.waitingRows = 0,
    this.lastPullAt,
    this.needsAttention = false,
  });

  /// The route.
  final String route;

  /// The account whose copy of the route this is ([FluentSyncSetup.accountRoutes]); `null` for a shared route.
  final String? account;

  /// Entries listed (sent ones until `keepSent`).
  final int total;

  /// Waiting entries.
  final int pending;

  /// Entries being sent.
  final int sending;

  /// Sent entries still listed.
  final int sent;

  /// Entries whose last try failed.
  final int failed;

  /// Refused entries.
  final int dead;

  /// Tries of the listed entries.
  final int attempts;

  /// The last entry the server took.
  final DateTime? lastSentAt;

  /// The next scheduled try.
  final DateTime? nextAttemptAt;

  /// Average wait of the listed sent entries.
  final Duration? averageWait;

  /// Longest wait of the listed sent entries.
  final Duration? longestWait;

  /// State routes: rows with a change not sent yet (also before their first try).
  final int waitingRows;

  /// State routes: the last pull.
  final DateTime? lastPullAt;

  /// The server refused access (401 / 403): the route waits for `syncNow()`.
  final bool needsAttention;
}

/// Counts and times of every route ([FluentAutoSync.stats]).
class FluentSyncStats {
  /// Stats (by the library).
  const FluentSyncStats({required this.routes, this.lastRunAt, this.nextRunAt});

  /// Per route, in setup order.
  final List<FluentRouteStats> routes;

  /// The last run of this app (null before the first).
  final DateTime? lastRunAt;

  /// The next planned run (null: on the next trigger).
  final DateTime? nextRunAt;

  /// Waiting work over all routes.
  int get pending => routes.fold(0, (s, r) => s + r.pending + r.failed + r.waitingRows);

  /// Sent entries still listed, over all routes.
  int get sent => routes.fold(0, (s, r) => s + r.sent);

  /// Refused entries over all routes.
  int get dead => routes.fold(0, (s, r) => s + r.dead);
}

/// Who ran a sync.
enum FluentSyncRunner {
  /// The app (auto sync or `syncNow`).
  app,

  /// A background worker (`FluentDb.runSync`).
  worker,
}

/// Why a run did nothing.
enum FluentSyncSkip {
  /// The app holds the claim to sync (a worker found it in the foreground).
  appActive,

  /// The server could not be reached.
  offline,

  /// `ready` said no.
  notReady,

  /// The time budget ended before anything could be sent.
  budget,

  /// A worker found a file the app has not migrated to the current models yet (or never ran auto sync on): a worker
  /// never changes the schema, the app does on its next start.
  schemaOutdated,
}

/// What one sync run did.
class FluentSyncRunReport {
  /// A report (by the library).
  const FluentSyncRunReport({
    required this.runner,
    required this.startedAt,
    required this.endedAt,
    this.sent = 0,
    this.failed = 0,
    this.dead = 0,
    this.pulled = 0,
    this.skipped,
    this.errors = const [],
    this.routes = const {},
    this.waiting = 0,
    this.retryLater = false,
  });

  /// App or worker.
  final FluentSyncRunner runner;

  /// Start.
  final DateTime startedAt;

  /// End.
  final DateTime endedAt;

  /// Rows / entries the server took.
  final int sent;

  /// Tries that failed (tried again later).
  final int failed;

  /// Entries refused for good.
  final int dead;

  /// Rows received.
  final int pulled;

  /// Why nothing was done, or `null`.
  final FluentSyncSkip? skipped;

  /// Errors of the run (redacted).
  final List<String> errors;

  /// Sent rows / entries per route.
  final Map<String, int> routes;

  /// Changes waiting when the run started (rows, deletions, entries).
  final int waiting;

  /// Whether a later try may fix an error of this run: no answer from the server, a 5xx / 408 / 429, a callback or the
  /// database that threw. `false` when the run had no error, or only errors a retry repeats (401 / 403: the user must
  /// sign in; other 4xx and refused entries: the data must change). A background task returns `false` (retry) only
  /// then. Reports read back from the run history say `false`.
  final bool retryLater;

  /// How long the run took.
  Duration get duration => endedAt.difference(startedAt);

  /// Whether the run did anything worth a report (otherwise nothing is stored).
  bool get isEmpty => sent == 0 && failed == 0 && dead == 0 && pulled == 0 && errors.isEmpty;

  @override
  String toString() => 'FluentSyncRunReport(${runner.name}: sent $sent, failed $failed, dead $dead, pulled $pulled${skipped == null ? '' : ', skipped: ${skipped!.name}'}${errors.isEmpty ? '' : ', errors: $errors'})';
}

/// The state of auto sync ([FluentAutoSync.status]).
class FluentAutoSyncStatus {
  /// A status (by the library).
  const FluentAutoSyncStatus({
    this.online,
    this.running = false,
    this.pending = 0,
    this.needsAttention = const {},
    this.lastError,
    this.lastRun,
    this.nextRunAt,
    this.backgroundRuns = const [],
    this.waiting = 0,
    this.failed = 0,
    this.dead = 0,
  });

  /// Whether the server could be reached at the last check (`null`: not checked yet).
  final bool? online;

  /// A run is going on.
  final bool running;

  /// Waiting work over all routes.
  final int pending;

  /// Routes the server refused access to (401 / 403): they wait for `syncNow()`.
  final Set<String> needsAttention;

  /// The last error (redacted).
  final String? lastError;

  /// The last run of this app.
  final FluentSyncRunReport? lastRun;

  /// The next planned run.
  final DateTime? nextRunAt;

  /// Runs of background workers not seen yet (published once, at start).
  final List<FluentSyncRunReport> backgroundRuns;

  /// Changes waiting for their first try or their next one (part of [pending]).
  final int waiting;

  /// Entries whose last try failed: tried again later (part of [pending]).
  final int failed;

  /// Entries refused for good: they wait for `retry` / `discard` (not in [pending]).
  final int dead;

  @override
  String toString() => 'FluentAutoSyncStatus(online: $online, running: $running, pending: $pending${needsAttention.isEmpty ? '' : ', needsAttention: $needsAttention'}${lastError == null ? '' : ', error: $lastError'})';
}
