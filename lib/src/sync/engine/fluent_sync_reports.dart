// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of 'fluent_sync_types.dart';

// Owns what the engine reports back: errors, progress, outbox entries, stats and run reports.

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
      // A record of a state route keeps the keys of its earlier pushes there.
      key: (kind == 'event' ? r['entry_key'] as String? : null) ?? '${r['tbl']}:${r['row_key']}:${r['version'] ?? r['created_at']}',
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
    this.waitingForParent = 0,
    this.lastPullAt,
    this.loads = 0,
    this.conflicts = 0,
    this.live = 0,
    this.files = 0,
    this.needsAttention = false,
    this.waitingForUnmetered = 0,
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

  /// Refused entries; state routes: rows the server refused and that did not change since.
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

  /// Waiting rows / entries that cannot go yet: the server does not have their parent row (it waits itself, or was
  /// refused). Part of [waitingRows] / [pending].
  final int waitingForParent;

  /// State routes: the last complete pull (kept over restarts).
  final DateTime? lastPullAt;

  /// State routes: complete pulls since auto sync started (runs, `refresh`, old rows on a screen, online-only reads).
  final int loads;

  /// State routes: server rows and deletions that met a local change not sent yet, since auto sync started.
  final int conflicts;

  /// State routes: rows and deletions stored by `applyLive` since auto sync started.
  final int live;

  /// Files of rows (`keepFile`) the server took since auto sync started.
  final int files;

  /// The server refused access (401 / 403): the route waits for `syncNow()`.
  final bool needsAttention;

  /// Waiting rows / entries held until the network costs nothing (`sendUnmeteredOnly`); 0 while it does. Part of
  /// [waitingRows] / [pending] and [failed].
  final int waitingForUnmetered;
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

  /// Refused entries and rows over all routes.
  int get dead => routes.fold(0, (s, r) => s + r.dead);

  /// Waiting rows / entries whose parent row the server does not have, over all routes (part of [pending]).
  int get waitingForParent => routes.fold(0, (s, r) => s + r.waitingForParent);

  /// Waiting rows / entries held until the network costs nothing, over all routes (part of [pending]).
  int get waitingForUnmetered => routes.fold(0, (s, r) => s + r.waitingForUnmetered);

  /// Server rows and deletions that met a local change not sent yet, over all routes, since auto sync started.
  int get conflicts => routes.fold(0, (s, r) => s + r.conflicts);

  /// Files of rows (`keepFile`) the server took, over all routes, since auto sync started.
  int get files => routes.fold(0, (s, r) => s + r.files);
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
    this.waitingForUnmetered = 0,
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

  /// Whether a later try may do what this run did not: no answer from the server, a 5xx / 408 / 429, a callback or the
  /// database that threw, or (no error) a worker that left a database to the app before all of it was synced. `false` when the run had no error, or only errors a retry repeats (401 / 403: the user must
  /// sign in; other 4xx and refused entries: the data must change). A background task returns `false` (retry) only
  /// then; a periodic one only with errors. Reports read back from the run history say `false`.
  final bool retryLater;

  /// Changes left because the network costs money (`sendUnmeteredOnly`) when the run ended. Reports read back from
  /// the run history say 0.
  final int waitingForUnmetered;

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
    this.waitingForParent = 0,
    this.waitingForUnmetered = 0,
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

  /// Entries and rows refused for good: they wait for a correction, `retry` or `discard` (not in [pending]).
  final int dead;

  /// Changes that cannot go yet: the server does not have their parent row (part of [pending]).
  final int waitingForParent;

  /// Changes held until the network costs nothing (`sendUnmeteredOnly`), as of the last run (part of [pending]).
  final int waitingForUnmetered;

  @override
  String toString() => 'FluentAutoSyncStatus(online: $online, running: $running, pending: $pending${needsAttention.isEmpty ? '' : ', needsAttention: $needsAttention'}${lastError == null ? '' : ', error: $lastError'})';
}
