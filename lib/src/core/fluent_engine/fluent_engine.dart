// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../fluent_sqflite_internal.dart';

/// A table changed by a task besides its own (a related table, a cascade): provider, kind of change, known items.
@internal
typedef FluentTouchedTable = (FluentProvider provider, FluentDbAction action, List<Object?> items);

/// The task scheduler behind every provider call (a singleton, set up by `FluentDb.init`).
///
/// * **Queues per database, in call order.** A write is a barrier: it starts after every earlier task of its database,
///   runs alone, and nothing later overtakes it. Only the reads between two writes are reordered (aged priority, then
///   aged weight, then arrival), one per connection (more with a read pool).
/// * **Foreground first:** databases marked as background ([setBackground]: accounts that are not the active one)
///   start their tasks after the foreground ones and, while a foreground database has work, at most one at a time
///   together; aging ([backgroundAgingMs]) keeps them going. Order inside each database never changes.
/// * **Merging never changes the order of operations:** identical reads in flight are collapsed (fingerprint + write
///   epoch), adjacent saves of one table become one call, queued `findById` calls become one `IN (...)` query; a merged
///   batch that fails runs again call by call.
/// * **No timeouts:** a started task is never abandoned; [shutdown] fails only calls that did not start.
/// * **Telemetry:** task costs go to [FluentTableStatsTracker] (written to `__fluent_stats`), usage hints to
///   [FluentAnalyzer], and idle / write signals to [FluentTuner].
/// * **Change events:** every finished write publishes on [changeStream], also for tables it touched ([touch]).
class FluentEngine {
  /// The singleton instance of the [FluentEngine].
  static final FluentEngine _instance = FluentEngine._internal();

  /// Accesses the global [FluentEngine] instance.
  factory FluentEngine() => _instance;

  /// Private constructor for the singleton pattern.
  FluentEngine._internal();

  /// The completer of every queued or running call, by task id (one per call of a merged batch).
  final Map<int, Completer<dynamic>> _pendingRequests = {};

  /// The settings of each database (`FluentGroup.config`), by database name.
  final Map<String, FluentDbConfig> _configs = {};

  /// Waiting tasks per database, in call order (the scheduler only looks at the head of each queue).
  final Map<String, _FluentDbQueue> _queues = {};

  /// Number of writes queued per database so far: reads may share a result only within one epoch, so a read called
  /// after a write never gets the result of a read that ran before it.
  final Map<String, int> _writeEpochs = {};

  /// Results of finished expensive `count` calls by collapse key (fingerprint + write epoch), until the next write of
  /// any database is queued ([_enqueue] empties it): a count read again before anything changed costs one
  /// `PRAGMA data_version` instead of a scan. Only counts that cost at least [_cachedCountMs] on average, cannot depend
  /// on the time (no expiry condition with SQLite's `now`) and finished while no write ran on their database (a read the
  /// transaction watchdog let into a transaction saw uncommitted data) are kept. Commits of other connections (another
  /// isolate or process on the same file) change `data_version`: such an entry is dropped, never served stale.
  final Map<String, ({int count, int dataVersion})> _countCache = {};

  /// The average cost from which a count is cached (cheaper ones cost about what the `data_version` check costs).
  static const int _cachedCountMs = 2;

  /// Whether a filter's result can change while time passes without a write: SQLite's clock (`'now'` in
  /// `julianday` / `datetime` / `strftime` ..., `CURRENT_TIMESTAMP` / `_DATE` / `_TIME`), `random()`, or a deferred
  /// condition (`related` writes the related table's expiry when it runs).
  @internal
  static bool dependsOnTime(String? where) {
    if (where == null || where.isEmpty) return false;
    if (where.contains('\u0001')) return true;
    final String w = where.toLowerCase();
    return w.contains("'now'") || w.contains('current_') || w.contains('random(');
  }

  /// `PRAGMA data_version` of [dbName]'s main connection (changes when another connection commits), `null` when it
  /// cannot be read.
  Future<int?> _dataVersion(String dbName) async {
    final Database? db = _databases[dbName];
    if (db == null || !db.isOpen) return null;
    try {
      final int? version = Sqflite.firstIntValue(await db.rawQuery('PRAGMA data_version'));
      if (version != null) noteDataVersion(dbName, version);
      return version;
    } catch (_) {
      return null;
    }
  }

  /// The last `PRAGMA data_version` of each database's main connection this engine read.
  final Map<String, int> _seenDataVersions = {};

  /// Records `PRAGMA data_version` [version] of [dbName]'s main connection (read at the start, by the count cache, by
  /// the sync engine). A change since the last look means another connection (a worker isolate) committed: its rows
  /// may be in the trash or carry an expiry although this isolate never wrote such rows, so the tables check again
  /// (`markRawWrite`).
  @internal
  void noteDataVersion(String dbName, int version) {
    final int? before = _seenDataVersions[dbName];
    _seenDataVersions[dbName] = version;
    if (before == null || before == version) return;
    for (final FluentProvider p in FluentDbInternals.providersOf(dbName)) {
      p.markRawWrite();
    }
  }

  /// Counts answered by [_countCache].
  int _cachedCounts = 0;

  /// The cache key of each queued count that may be answered from [_countCache], by task id.
  final Map<int, String> _countKeys = {};

  /// Runs the count [task] (cache key [key]) when its turn came: the cached value when nothing changed since (same
  /// write epoch, same `data_version`: no other connection committed), else the count, which is then kept. `null` result
  /// means run it normally; the returned record says whether the value came from the cache.
  Future<({Object? value, bool cached})> _cachedCount(String key, FluentTask task, Future<Object?> Function() run) async {
    final int? version = await _dataVersion(task.dbName);
    final ({int count, int dataVersion})? hit = _countCache[key];
    if (version != null && hit != null && hit.dataVersion == version && key.endsWith('#${_writeEpochs[task.dbName] ?? 0}')) {
      _cachedCounts++;
      return (value: hit.count, cached: true);
    }
    final Object? result = await run();
    // Still the same epoch (no write queued since) and no write running (never a transaction's uncommitted view).
    if (version != null && result is int && key.endsWith('#${_writeEpochs[task.dbName] ?? 0}') && (_activeWritesPerDb[task.dbName] ?? 0) == 0) {
      if (_countCache.length >= 256) _countCache.clear();
      _countCache[key] = (count: result, dataVersion: version);
    }
    return (value: result, cached: false);
  }

  int get _queuedCount => _queues.values.fold(0, (sum, q) => sum + q.length);

  /// Whether new tasks are accepted (false between [shutdown] and the next [initMultiple]).
  bool _accepting = true;

  /// Databases closed on their own at run time ([detachDatabase]), while closing and after: their calls fail with
  /// `databaseNotOpen` until [attachDatabase] opens them again. Emptied by [initMultiple] and [shutdown].
  final Set<String> _closedDbs = {};

  /// Databases of accounts that are not the active one ([setBackground]). While a foreground database (the active
  /// account, the shared zone, any database not marked) has work queued or running, background databases together
  /// start at most [_backgroundSlots] task at a time, and only after the foreground databases of the same pass took
  /// theirs. A held database starts anyway when its oldest waiting call has waited [backgroundAgingMs] (aging: it never
  /// starves) or when a call made from inside a running task or transaction waits in it (that task may wait for it).
  /// Holding only delays the start of a database's next task: the order inside each database never changes. Emptied by
  /// [initMultiple] and [shutdown]; a database leaves it when it is closed ([detachDatabase]).
  final Set<String> _backgroundDbs = {};

  /// How many tasks background databases may run together while a foreground database is busy.
  static const int _backgroundSlots = 1;

  /// Waiting time (ms) after which the oldest call of a held background database starts anyway (see [_backgroundDbs]).
  @visibleForTesting
  static int backgroundAgingMs = 2000;

  /// Queued calls made from inside a running task or transaction, by task id -> database: a held background database
  /// with such a call starts at once (the calling task may wait for it). Removed when the call starts; entries of calls
  /// that ended otherwise are dropped when looked at ([_hasNestedCall]).
  final Map<int, String> _nestedCalls = {};

  /// Since when (monotonic ms) each background database is held ([_processNext]); the held time is left out of the
  /// queue-wait hint of its calls ([FluentAnalyzer.onStart]): that wait is by design.
  final Map<String, int> _heldSince = {};

  /// The time each database released in the running scheduler pass was held (read by [_dispatchToMain]).
  final Map<String, int> _passHeldMs = {};

  /// Wakes the scheduler when the oldest call of a held background database reaches [backgroundAgingMs] (nothing else
  /// may start a pass meanwhile, for example during one long foreground transaction).
  Timer? _backgroundTimer;

  /// When [_backgroundTimer] fires (monotonic ms).
  int _backgroundWakeAt = 0;

  /// How often a scheduler pass held a background database (tests).
  @visibleForTesting
  int debugBackgroundHolds = 0;

  /// Callers of [detachDatabase] waiting until a database has nothing queued or running (see [_checkDbIdle]).
  final Map<String, Completer<void>> _dbIdle = {};

  /// Incremented by [shutdown]: tasks of an older generation finishing later do not touch the new counters.
  int _generation = 0;

  /// Completed when the engine has nothing queued or running (see [_waitIdle]).
  Completer<void>? _idle;

  /// Zone key of the list collecting the tables a running task changes besides its own (see [touch]).
  static final Object _touchedKey = Object();

  /// Records that the running task changed [provider]'s table ([action], with [items] when known). The engine
  /// publishes one change event per touched table after the task — after the commit inside a transaction —
  /// so watchers of related tables (children, link targets, cascades) see the change too.
  @internal
  static void touch(FluentProvider provider, FluentDbAction action, [List<Object?> items = const []]) {
    (Zone.current[_touchedKey] as List<FluentTouchedTable>?)?.add((provider, action, items));
  }

  /// Runs [body] collecting the tables it touches into [into].
  @internal
  static Future<R> collectingTouched<R>(List<FluentTouchedTable> into, Future<R> Function() body) => runZoned(body, zoneValues: {_touchedKey: into});

  /// Zone key of [FluentTask.origin]: calls made in a zone with it mark their change events (see [originOf]).
  @internal
  static const Symbol originKey = #fluentChangeOrigin;

  /// The origin of the change events that have one. Beside the event, not in it: users never see it.
  static final Expando<Object> _origins = Expando<Object>();

  /// Who inside the library caused [event] ([FluentTask.origin]), or `null`.
  @internal
  static Object? originOf(FluentChangeEvent<dynamic> event) => _origins[event];

  /// Zone key marking code that runs inside an engine task (also transaction bodies); its value is the task's
  /// [_RunningTask], which ends with the task (timers and listeners created inside keep the zone, not the mark).
  static final Object _runningTaskKey = Object();

  /// Whether the current code runs inside a running engine task or an open transaction.
  bool get _insideTask => isInsideTask;

  /// Whether the current code runs inside a running engine task or an open transaction (lifecycle calls refuse to wait for it).
  @internal
  bool get isInsideTask => ((Zone.current[_runningTaskKey] as _RunningTask?)?.running ?? false) || FluentTransactionScope.current != null;

  /// Whether the current code runs inside a running task of [dbName] (or one started from it) without that
  /// database's open transaction: a queued write of [dbName] would start only after that task, which waits for it.
  @internal
  bool holdsDatabase(String dbName) => (Zone.current[_runningTaskKey] as _RunningTask?)?.holds(dbName) ?? false;

  /// The zone each queued task was called from, by task id: the task runs in a copy of it without the library's own
  /// scopes (see [_taskZone]), never in the zone of whatever code happened to start it.
  final Map<int, Zone> _callerZones = {};

  /// Priorities raised by collapsed reads (task id -> priority), see [dispatch].
  final Map<int, int> _raisedPriority = {};

  /// The zones of calls answered by a queued read (collapsed onto it, by task id): they wait for that read as if they
  /// were queued themselves (a pause holding the read holds their transactions, see [_heldByPause]).
  final Map<int, List<Zone>> _collapsedCallers = {};

  /// The queued task answering each collapse key (to raise its priority).
  final Map<String, FluentTask> _collapseHeads = {};

  /// The result of each read in flight, by collapse key (fingerprint + write epoch): an identical read called meanwhile
  /// awaits it instead of running again (see [dispatch]).
  final Map<String, Future<dynamic>> _activeCollapses = {};

  /// The last task id handed out.
  int _idCounter = 0;

  /// Running reads per database (at most one per connection, see [readConnectionCount]).
  final Map<String, int> _activeReadsPerDb = {};

  /// Running writes per database (0 or 1: a write runs alone).
  final Map<String, int> _activeWritesPerDb = {};

  /// The spaces ([fluentSpaceOf]; `''`: the app) paused as a whole: nothing of theirs starts until [resumeQueue] is
  /// called for the space without a database. Without other spaces that is every database.
  final Set<String> _pausedSpaces = {};

  /// Completed when the [pauseQueue] of a whole space has drained its running tasks (its caller awaits it).
  final Map<String, Completer<void>> _spacePauseCompleters = {};

  /// Databases whose queue is paused: their tasks stay queued until [resumeQueue].
  final Set<String> _pausedDbs = {};

  /// Per database: completed when its [pauseQueue] has drained the running tasks (its caller awaits it).
  final Map<String, Completer<void>> _dbPauseCompleters = {};

  /// Timer of the next stats write (see [_maybeFlushStats]).
  Timer? _saveTimer;

  /// The stats flush that is running, if any (see [_flushStats]).
  Future<void>? _flushing;
  int _lastStatsFlush = -1 << 31;

  /// Shortest gap between two writes of the measured query costs (they are written only when changed, when the
  /// database is idle, and always on close). Tests shorten it.
  @visibleForTesting
  static Duration statsFlushInterval = const Duration(minutes: 5);

  /// Awaited by a stats write after it took the changes of a database and before it writes them (tests hold a flush
  /// open with it, to change the stats meanwhile).
  @visibleForTesting
  static Future<void> Function(String db)? statsWriteGate;

  /// Databases whose measured query costs are written to their own `__fluent_stats` table (not in-memory or read-only).
  final Set<String> _persistStats = {};

  /// How fast a waiting read gains on cheaper reads queued after it: its weight drops by this many points per second
  /// of waiting, so heavy reads never wait forever behind a stream of light ones.
  static const int _readAgingPerSecond = 200;

  /// Waiting time (ms) that raises the priority of a queued read by one point (see [_agedPriority]).
  static const int _priorityAgingMs = 1000;

  /// Increments and returns the next unique operation ID.
  int get _nextId => ++_idCounter;

  /// Monotonic clock for queue waiting times and aging.
  final Stopwatch _clock = Stopwatch()..start();

  /// Replaces the monotonic clock (milliseconds) of queue waiting times and aging (tests).
  @visibleForTesting
  static int Function()? clock;

  int get _nowMs => clock?.call() ?? _clock.elapsedMilliseconds;

  /// What the engine holds right now (queues, running tasks, pauses, waits between transactions): printed by tests
  /// when calls never complete, to show what waits for what.
  @visibleForTesting
  String debugState() {
    final StringBuffer sb = StringBuffer('accepting: $_accepting, generation: $_generation, pending: ${_pendingRequests.keys.toList()}\n');
    sb.writeln('paused: spaces $_pausedSpaces, dbs $_pausedDbs, pause waiters: ${_dbPauseCompleters.keys.toList()}${_spacePauseCompleters.isNotEmpty ? ' + global' : ''}');
    sb.writeln('active reads: $_activeReadsPerDb, active writes: $_activeWritesPerDb, held by pause: ${_heldByPause()}');
    if (_backgroundDbs.isNotEmpty) sb.writeln('background: $_backgroundDbs, held since: $_heldSince, nested calls: $_nestedCalls');
    for (final MapEntry<String, _FluentDbQueue> e in _queues.entries) {
      sb.writeln('queue ${e.key}: ${[for (final FluentTask t in e.value) '#${t.id} ${t.action.name} ${t.table}${_callerZones[t.id] == null ? '' : ' scopes ${FluentTransactionScope._scopesOf(_callerZones[t.id]!).values.map((s) => '${s.dbName}${s.closed ? '(closed)' : ''}').toList()}'}']}');
    }
    sb.writeln('collapses: ${_activeCollapses.keys.length}, calls run in write groups: $_groupedWriteCalls, counts from cache: $_cachedCounts');
    sb.write('waits: ${[for (final _FluentWait w in FluentTransactionScope._waits) '${w.held.map((s) => '${s.dbName}${s.closed ? '(closed)' : ''}').toList()} -> ${w.target}${w.blocked ? ' blocked' : ''}']}');
    return sb.toString();
  }

  // Scheduler counters (see [stats]).
  int _startedTasks = 0;
  int _completedTasks = 0;
  int _collapsedReads = 0;
  int _mergedSaves = 0;
  int _batchedLookups = 0;
  int _splitBatches = 0;
  int _adoptedReads = 0;
  int _totalWaitMs = 0;
  int _maxWaitMs = 0;

  /// Sets the scheduler counters of [stats] back to zero (tests: the counters belong to the process, and test files
  /// that share one process, as on a device, would otherwise see each other's calls).
  @visibleForTesting
  void resetCounters() {
    _startedTasks = _completedTasks = _collapsedReads = _mergedSaves = _batchedLookups = _splitBatches = _adoptedReads = 0;
    _totalWaitMs = _maxWaitMs = 0;
  }

  /// Number of relations per table, per database: adds to the weight of reads that load relations.
  final Map<String, Map<String, int>> _dbRelationsCount = {};

  /// The main (writable) connection of each database, by name.
  final Map<String, Database> _databases = {};

  /// Read-only connections per database (`FluentDbConfig.readConnections`) and the ones not lent right now.
  final Map<String, List<Database>> _readers = {};
  final Map<String, List<Database>> _freeReaders = {};

  /// Hands the read pool of [dbName] to the engine; reads then run on these connections, one read per connection.
  @internal
  void attachReaders(String dbName, List<Database> readers) {
    if (readers.isEmpty) return;
    _readers[dbName] = List.of(readers);
    _freeReaders[dbName] = List.of(readers);
    FluentLog.debug('Read pool attached', tag: 'FluentEngine:readers', context: {'db': dbName, 'connections': readers.length});
  }

  /// Number of read-only connections of [dbName] (0: reads use the main connection).
  @internal
  int readConnectionCount(String dbName) => _readers[dbName]?.length ?? 0;

  /// Makes every connection of [dbName] forget its prepared statements, after a schema change while it is open. Android
  /// keeps up to 25 per connection (100 at most) with their column names, and the first run after a change still answers
  /// with the old names. It has no call for it, so new statements push the old ones out. They read a table, so that each
  /// connection also loads the new schema: a statement prepared against the old one has the old names too. Other
  /// platforms: nothing.
  Future<void> forgetStatements(String dbName, Database main) async {
    if (!Platform.isAndroid) return;
    for (final Database db in [main, ...?_readers[dbName]]) {
      final Batch batch = db.batch();
      for (int i = 0; i < 100; i++) {
        batch.rawQuery('SELECT $i FROM sqlite_master LIMIT 1');
      }
      await batch.commit(noResult: true);
    }
  }

  /// Takes the read pool of [dbName] away: reads then run on its main connection. Free connections close now, a
  /// connection a running read borrows closes when that read ends. Nothing happens without a pool.
  @internal
  Future<void> detachReaders(String dbName) async {
    final List<Database> readers = _readers.remove(dbName) ?? const [];
    final Set<Database> free = Set.identity()..addAll(_freeReaders.remove(dbName) ?? const []);
    // Lent ones are marked first: a read that ends while a free one closes must find its connection an orphan.
    _orphanReaders.addAll(readers.where((r) => !free.contains(r)));
    for (final Database reader in readers.where(free.contains)) {
      await _closeReader(reader);
    }
    if (readers.isNotEmpty) FluentLog.debug('Read pool closed', tag: 'FluentEngine:readers', context: {'db': dbName, 'connections': readers.length});
  }

  /// Called with a database's name when it has nothing queued or running after a task (the accounts close idle
  /// account databases from there), whether a write ended on it since the last call, and whether the app made a call
  /// ([libraryCall]) on it since then. A failing callback is reported.
  @internal
  void Function(String dbName, bool wrote, bool used)? onDatabaseIdle;

  /// Zone key of the library's own calls ([asLibraryTask], the runs of the sync engine): they are no use of the database by
  /// the app, so they do not keep an idle account open.
  static final Object libraryCall = Object();

  /// Databases the app called since their last [onDatabaseIdle] call.
  final Set<String> _usedSinceIdle = {};

  /// Databases a write ended on since their last [onDatabaseIdle] call.
  final Set<String> _wroteSinceIdle = {};

  /// Whether [dbName] has nothing queued or running now.
  @internal
  bool isDatabaseIdle(String dbName) => _isIdle(dbName);

  /// Tasks of the library itself (sync bookkeeping and counts) running now, per database.
  final Map<String, int> _libraryTasks = {};

  /// Runs [call], counted as a task of the library on [dbName]: not one of the app's calls ([libraryTasksOf]).
  @internal
  Future<R> asLibraryTask<R>(String dbName, Future<R> Function() call) {
    _libraryTasks[dbName] = libraryTasksOf(dbName) + 1;
    return runZoned(call, zoneValues: {libraryCall: true}).whenComplete(() => _libraryTasks[dbName] = libraryTasksOf(dbName) - 1);
  }

  /// How many of [tasksOf] are the library's own.
  @internal
  int libraryTasksOf(String dbName) => _libraryTasks[dbName] ?? 0;

  /// Tasks of [dbName] queued or running now.
  @internal
  int tasksOf(String dbName) => (_queues[dbName]?.length ?? 0) + (_activeReadsPerDb[dbName] ?? 0) + (_activeWritesPerDb[dbName] ?? 0);

  /// Closes the read pools. A connection a running read still borrows (a shutdown from inside a task does not wait)
  /// is closed by that read when it gives the connection back.
  /// Only those of [space] when given.
  Future<void> _closeReaders({String? space}) async {
    bool concerned(String db) => space == null || fluentSpaceOf(db) == space;
    final Set<Database> free = {for (final MapEntry<String, List<Database>> e in _freeReaders.entries) if (concerned(e.key)) ...e.value};
    final List<Database> all = [for (final MapEntry<String, List<Database>> e in _readers.entries) if (concerned(e.key)) ...e.value];
    _readers.removeWhere((db, _) => concerned(db));
    _freeReaders.removeWhere((db, _) => concerned(db));
    // Lent ones are marked first: a read that ends while a free one closes must find its connection an orphan.
    _orphanReaders.addAll(all.where((db) => !free.contains(db)));
    for (final Database db in all.where(free.contains)) {
      await _closeReader(db);
    }
  }

  /// Borrowed read connections whose pool was closed: closed when their read ends.
  final Set<Database> _orphanReaders = Set.identity();

  /// Closes of such connections still running ([detachDatabase] and [shutdown] wait for them).
  final Set<Future<void>> _readerCloses = Set.identity();

  Future<void> _closeReader(Database db) async {
    try {
      if (db.isOpen) await db.close();
    } catch (e) {
      FluentLog.issue(FluentIssueKind.closeFailed, 'A read connection could not be closed', tag: 'FluentEngine:readers', hint: 'Harmless: it is released with the app process.', error: e);
    }
  }

  final Map<String, Timer> _dbPauseTimers = {};
  final Map<String, Timer> _spacePauseTimers = {};

  /// Broadcast bus of the change events of every database.
  final StreamController<FluentChangeEvent<dynamic>> _changeEventBus = StreamController.broadcast();

  /// Every change event of every database (keyed by `dbName` + `table`); users subscribe through [FluentDb.onEvent]
  /// and the watch calls, which filter it.
  Stream<FluentChangeEvent<dynamic>> get changeStream => _changeEventBus.stream;

  /// The global settings of the app (`FluentDb.init(config:)` / `FluentDb.configure`).
  FluentConfig _config = const FluentConfig();

  /// The global settings of the other spaces, by name (`FluentSpace.init(config:)` / `configure`).
  final Map<String, FluentConfig> _spaceConfigs = {};

  /// The global settings of the app in use. Code that works for one database reads [configFor].
  @internal
  FluentConfig get config => _config;

  /// The global settings of [space] (`''`: the app).
  @internal
  FluentConfig configOf(String space) => space.isEmpty ? _config : _spaceConfigs[space] ?? const FluentConfig();

  /// The global settings that apply to database [dbName]: those of its space.
  @internal
  FluentConfig configFor(String dbName) => _spaceConfigs.isEmpty ? _config : configOf(fluentSpaceOf(dbName));

  /// `FluentConfig.escapeNul` for the process (asked for every text written): the app's, else the first a space set.
  bool? get escapeNul => _escapeNul;
  bool? _escapeNul;

  /// The settings of database [dbName] (`FluentGroup.config`), `null` before it was initialized.
  @internal
  FluentDbConfig? dbConfig(String dbName) => _configs[dbName];

  /// The diagnostics settings of database [dbName] (its `FluentDbConfig.diagnostics`, else the global ones).
  @internal
  ///
  /// A background worker (`FluentLifecycleHooks.workerMode`) measures, hints and tunes nothing.
  FluentDiagnostics diagnosticsOf(String? dbName) =>
      FluentLifecycleHooks.workerMode ? FluentDiagnostics.none : (dbName == null ? null : _configs[dbName]?.diagnostics ?? configFor(dbName).diagnostics) ?? _config.diagnostics;

  /// Calculates the sum of all currently active read operations across all databases.
  int get _globalActiveReads => _activeReadsPerDb.values.fold(0, (a, b) => a + b);

  /// Calculates the sum of all currently active write operations across all databases.
  int get _globalActiveWrites => _activeWritesPerDb.values.fold(0, (a, b) => a + b);

  /// Starts accepting tasks for the databases of [dbNameWithDb] (their main connections), replacing the previous
  /// settings, connections and read pools of [space]; those of other spaces go on.
  ///
  /// * [configs]: the settings of each database.
  /// * [dbRelationsCount]: relations per table, added to the weight of reads that load relations.
  /// * [stats]: the measured query costs of each database (rows of its `__fluent_stats` table), loaded into
  ///   [FluentTableStatsTracker]; those of [persistStats] databases are written back when they change.
  Future<void> initMultiple({
    required Map<String, FluentDbConfig> configs,
    required Map<String, Map<String, int>> dbRelationsCount,
    required Map<String, Database> dbNameWithDb,
    Map<String, List<Map<String, Object?>>> stats = const {},
    Set<String> persistStats = const {},
    String space = '',
  }) async {
    _accepting = true;
    bool own(String db) => fluentSpaceOf(db) == space;
    _closedDbs.removeWhere(own);
    _backgroundDbs.removeWhere(own);
    _heldSince.removeWhere((db, _) => own(db));
    _configs.removeWhere((db, _) => own(db));
    _dbRelationsCount.removeWhere((db, _) => own(db));
    _databases.removeWhere((db, _) => own(db));
    await _closeReaders(space: space);

    _configs.addAll(configs);
    _dbRelationsCount.addAll(dbRelationsCount);
    _databases.addAll(dbNameWithDb);

    _persistStats
      ..removeWhere(own)
      ..addAll(persistStats);
    for (final String db in dbNameWithDb.keys) {
      FluentTableStatsTracker().discard(db);
      FluentTableStatsTracker().load(db, stats[db] ?? const []);
    }

    FluentLog.debug('FluentEngine: initialized', tag: 'FluentEngine:initMultiple', context: {'databases': dbNameWithDb.keys.toList()});

  }

  /// Starts accepting tasks for one more database [dbName] while the others keep running (a database opened at run
  /// time): its settings [config], relations per table [relationsCount], main connection [db], the measured query
  /// costs [stats] (rows of its `__fluent_stats` table) and whether they are written back ([persistStats]). The read
  /// pool follows with [attachReaders]. A database closed before by [detachDatabase] accepts calls again.
  @internal
  void attachDatabase(
    String dbName, {
    required FluentDbConfig config,
    required Map<String, int> relationsCount,
    required Database db,
    List<Map<String, Object?>> stats = const [],
    bool persistStats = false,
  }) {
    _closedDbs.remove(dbName);
    _configs[dbName] = config;
    _dbRelationsCount[dbName] = relationsCount;
    _databases[dbName] = db;
    if (persistStats) {
      _persistStats.add(dbName);
    } else {
      _persistStats.remove(dbName);
    }
    FluentTableStatsTracker().discard(dbName);
    FluentTableStatsTracker().load(dbName, stats);
    FluentLog.debug('Database attached', tag: 'FluentEngine:attach', context: {'db': dbName});
  }

  /// The relations per table of [dbName] changed (providers were added to it).
  @internal
  void setRelationCounts(String dbName, Map<String, int> counts) => _dbRelationsCount[dbName] = counts;

  /// Makes the settings of one database opened at run time known before its schema sync (like [preloadDbConfigs] for
  /// `init`), without touching the other databases.
  @internal
  void preloadDbConfig(String dbName, FluentDbConfig config) => _configs[dbName] = config;

  /// Forgets the settings [preloadDbConfig] gave [dbName] (its open failed).
  @internal
  void forgetDbConfig(String dbName) => _configs.remove(dbName);

  /// Whether [dbName] was closed on its own at run time ([detachDatabase]) and not opened again.
  @internal
  bool isClosedDatabase(String dbName) => _closedDbs.contains(dbName);

  /// Marks [dbName] as a background database (an account that is not the active one) or, with [background] `false`,
  /// as a foreground one again (the default for every database). Background databases start their tasks after the
  /// foreground ones and, while a foreground database has work, one at a time together; see [_backgroundDbs]. Calls
  /// already queued keep their order; the change applies from the next scheduler pass, which runs at once.
  @internal
  void setBackground(String dbName, {required bool background}) {
    final bool changed = background ? _backgroundDbs.add(dbName) : _backgroundDbs.remove(dbName);
    if (!changed) return;
    if (!background) _heldSince.remove(dbName);
    FluentLog.debug(background ? 'Database moved to the background' : 'Database moved to the foreground', tag: 'FluentEngine:background', context: {'db': dbName});
    _processNext();
  }

  /// Whether [dbName] is a background database ([setBackground]).
  @internal
  bool isBackground(String dbName) => _backgroundDbs.contains(dbName);

  /// Stops one database while the others keep running (closing it at run time); the caller closes the connection
  /// afterwards. Like [shutdown], for that database only:
  ///
  /// 1. New calls of [dbName] fail at once with `databaseNotOpen` (until [attachDatabase]).
  /// 2. Calls already queued run; a started call is never abandoned. Calls that cannot start fail ("nothing of this
  ///    call was written"): those queued while the database (or the whole engine) is paused, and those still queued
  ///    after [drainTimeout].
  /// 3. Its measured query costs are written (when they are kept in the file) and dropped from memory, its read pool
  ///    is closed, its pause and pause watchdog end, the tuner forgets it.
  ///
  /// Must not be called from inside a task or transaction (it would wait for itself): the caller checks
  /// [isInsideTask].
  @internal
  Future<void> detachDatabase(String dbName, {Duration drainTimeout = const Duration(seconds: 5)}) async {
    _closedDbs.add(dbName);
    if (isQueuePaused(dbName)) {
      final int paused = _cancelQueued({dbName}, 'Database "$dbName" was closed while its queue was paused; this call never started.');
      if (paused > 0) FluentLog.debug('Database closed while paused: $paused queued call(s) fail without running', tag: 'FluentEngine:detach', context: {'db': dbName});
    }
    if (!await _waitDbIdle(dbName, drainTimeout)) {
      final int queued = _cancelQueued({dbName}, 'Database "$dbName" was closed before this call ran (it waited too long behind other calls).');
      if (queued > 0) {
        FluentLog.issue(
          FluentIssueKind.shutdownTimeout,
          'Database "$dbName" closed before every queued call ran (${drainTimeout.inSeconds}s): $queued call(s) that had not started fail; running calls are awaited.',
          database: dbName,
          tag: 'FluentEngine:detach',
          hint: 'A long transaction or a slow call held the queue. Await your database calls before closing the database.',
          context: {'queued': queued},
        );
      }
      await _waitDbIdle(dbName, null); // never abandon a started operation
    }
    // Measurements of this database are written now (a running flush first), then forgotten: a later open loads
    // them from the file again.
    while (_flushing != null) {
      await _flushing;
    }
    final FluentTableStatsTracker tracker = FluentTableStatsTracker();
    if (tracker.dirtyDatabases.contains(dbName)) await _writeDbStats(dbName, tracker, onlyIdle: false);
    tracker.discard(dbName);

    final List<Database> readers = _readers.remove(dbName) ?? const [];
    final Set<Database> free = Set.identity()..addAll(_freeReaders.remove(dbName) ?? const []);
    // Only a read of a task that outlived its database (not awaited) can hold one; marked before any await.
    _orphanReaders.addAll(readers.where((r) => !free.contains(r)));
    for (final Database reader in readers.where(free.contains)) {
      await _closeReader(reader);
    }
    await Future.wait(List.of(_readerCloses)); // readers of an earlier detachReaders whose read just ended

    _pausedDbs.remove(dbName);
    _cancelPauseWatchdog(dbName: dbName);
    final Completer<void>? pause = _dbPauseCompleters.remove(dbName);
    if (pause != null && !pause.isCompleted) pause.completeError(_cancelled('Database "$dbName" was closed during its pause.'));
    _databases.remove(dbName);
    _configs.remove(dbName);
    _dbRelationsCount.remove(dbName);
    _persistStats.remove(dbName);
    _queues.remove(dbName);
    _writeEpochs.remove(dbName);
    _seenDataVersions.remove(dbName);
    _activeReadsPerDb.remove(dbName);
    _activeWritesPerDb.remove(dbName);
    _backgroundDbs.remove(dbName);
    _heldSince.remove(dbName);
    _nestedCalls.removeWhere((_, db) => db == dbName);
    _countCache.clear(); // keyed by fingerprint: cheaper to empty than to pick out this database
    _observe('tunerForget', () => FluentTuner().forget(dbName));
    _checkPauseState(); // a global pause no longer waits for this database
    _checkIdle();
    FluentLog.debug('Database detached', tag: 'FluentEngine:detach', context: {'db': dbName});
  }

  /// Waits until [dbName] has nothing queued or running, at most [timeout] (no limit when `null`); returns whether it
  /// did.
  Future<bool> _waitDbIdle(String dbName, Duration? timeout) async {
    if (_isIdle(dbName)) return true;
    final Future<void> idle = (_dbIdle[dbName] ??= Completer<void>()).future;
    if (timeout == null) {
      await idle;
      return true;
    }
    try {
      await idle.timeout(timeout);
      return true;
    } on TimeoutException {
      return false;
    }
  }

  /// Completes the [detachDatabase] waiting for [dbName] once it has nothing queued or running.
  void _checkDbIdle(String dbName) {
    final Completer<void>? waiter = _dbIdle[dbName];
    if (waiter == null || !_isIdle(dbName)) return;
    _dbIdle.remove(dbName);
    if (!waiter.isCompleted) waiter.complete();
  }

  /// Makes the settings of the databases known before their schema sync (`init`), so hints raised while the schema is
  /// applied follow each database's own diagnostics; [initMultiple] replaces them. An empty map forgets them (a failed
  /// init). Only the databases of [space] are concerned.
  @internal
  void preloadDbConfigs(Map<String, FluentDbConfig> configs, {String space = ''}) {
    _configs
      ..removeWhere((db, _) => fluentSpaceOf(db) == space)
      ..addAll(configs);
  }

  /// Applies the global settings of [space] (`''`: the app), at `init` and on `configure`.
  void applyConfig(FluentConfig config, {String space = ''}) {
    if (space.isEmpty) {
      _config = config;
    } else {
      _spaceConfigs[space] = config;
    }
    _escapeNul = _config.escapeNul ?? _spaceConfigs.values.map((c) => c.escapeNul).nonNulls.firstOrNull;
  }

  /// Pauses the queue of [dbName] (every database of [space] when `null`; `''` is the app's): queued and new tasks wait until [resumeQueue];
  /// completes when the tasks already running have finished (at once when none run). A running transaction that waits
  /// for a call the pause holds (a call on a paused database, directly or through other transactions) cannot finish
  /// before [resumeQueue]: the pause does not wait for it (it would wait forever, G12), it goes on after the resume.
  ///
  /// The pause watchdog (`FluentConfig.pauseWatchdog`) resumes a queue left paused too long, with a warning.
  /// Called from inside a running task or transaction, the pause would wait for itself: it is ignored and reported
  /// (`FluentIssueKind.ignoredCall`).
  Future<void> pauseQueue({String? dbName, String space = ''}) async {
    if (_insideTask) {
      FluentLog.issue(
        FluentIssueKind.ignoredCall,
        'pauseQueue was called from inside a running database task or transaction; the pause is cancelled.',
        tag: 'FluentEngine:pause',
        hint: 'A pause waits for the running tasks, including the one that asked for it, so it could never finish. '
            'Pause the queue before starting the task, or after it completed.',
        context: {'db': dbName ?? 'GLOBAL'},
      );
      return;
    }
    _startPauseWatchdog(dbName: dbName, space: space);
    if (dbName != null) {
      _pausedDbs.add(dbName);

      final int active = (_activeReadsPerDb[dbName] ?? 0) + (_activeWritesPerDb[dbName] ?? 0);

      if (active == 0 || _heldByPause().contains(dbName)) {
        FluentLog.debug('Queue for "$dbName" paused (Idle).', tag: 'FluentEngine:pause');
        return;
      }

      FluentLog.debug('Queue for "$dbName" pause: draining $active active tasks.', tag: 'FluentEngine:pause', context: {'db': dbName});

      _dbPauseCompleters[dbName] ??= Completer<void>();
      await _dbPauseCompleters[dbName]!.future;
    } else {
      _pausedSpaces.add(space);
      if (_allDrained(_heldByPause(), space)) {
        FluentLog.debug('Global engine paused (Idle).', tag: 'FluentEngine:pause');
        return;
      }

      FluentLog.debug('Global pause initiated: draining the running tasks.', tag: 'FluentEngine:pause');

      await (_spacePauseCompleters[space] ??= Completer<void>()).future;
    }
  }

  /// Whether the queue of [dbName] is paused (by [pauseQueue] for that database or for every database).
  @internal
  bool isQueuePaused(String dbName) => _pausedDbs.contains(dbName) || (_pausedSpaces.isNotEmpty && _pausedSpaces.contains(fluentSpaceOf(dbName)));

  /// Ends the pause of [dbName] and starts its queued tasks. Without [dbName] it ends every pause of [space], the one of
  /// the whole space and those of its single databases (callers still waiting in [pauseQueue] stop waiting); the watchdogs are cancelled.
  void resumeQueue({String? dbName, String space = ''}) {
    if (dbName != null) {
      _cancelPauseWatchdog(dbName: dbName);
      _pausedDbs.remove(dbName);

      if (_dbPauseCompleters[dbName]?.isCompleted == false) {
        _dbPauseCompleters[dbName]!.complete();
      }
      _dbPauseCompleters.remove(dbName);

      FluentLog.debug('Queue for "$dbName" resumed.', tag: 'FluentEngine:queue');
    } else {
      _pausedSpaces.remove(space);
      _pausedDbs.removeWhere((db) => fluentSpaceOf(db) == space);
      // It ends every pause, also the ones of single databases (their callers stop waiting).
      for (final String db in [for (final String db in _dbPauseCompleters.keys) if (fluentSpaceOf(db) == space) db]) {
        final Completer<void> completer = _dbPauseCompleters.remove(db)!;
        if (!completer.isCompleted) completer.complete();
      }
      for (final String db in [for (final String db in _dbPauseTimers.keys) if (fluentSpaceOf(db) == space) db]) {
        _dbPauseTimers.remove(db)!.cancel();
      }
      _cancelPauseWatchdog(space: space);

      final Completer<void>? drained = _spacePauseCompleters.remove(space);
      if (drained != null && !drained.isCompleted) drained.complete();

      FluentLog.debug('Global queue resumed.', tag: 'FluentEngine:queue');
    }
    _processNext();
  }

  /// Submits [task] and completes with its result.
  ///
  /// An identical read already in flight (same fingerprint) answers this one too, unless the policy sets
  /// `cancelIfDuplicate: false`; every caller gets its own copy of a list result, but the models in it are the same
  /// instances (changing a model changes it for every caller of the collapsed read). When the read is still queued it
  /// runs with the higher priority of the two calls.
  ///
  /// Called from inside an open transaction on another database, the call is refused with a
  /// [FluentErrorCode.deadlock] error when it would close a wait-for cycle between databases (see
  /// [FluentTransactionScope.waitingFor]). A read counts always while the transaction watchdog is off; while it is on,
  /// only as long as a write queued before it waits (the watchdog lets a read into the running transaction of its
  /// database, but never past a queued write: G7). A [FluentTask.committedOnly] read is never let in: it counts always.
  Future<dynamic> dispatch(FluentTask task) {
    if (task.isWriteOp || task.committedOnly || configFor(task.dbName).transactionWatchdog == null) return FluentTransactionScope.waitingFor(task.dbName, () => _dispatch(task));
    // Tasks queued before this read have smaller ids; an identical read it collapses onto is behind the same writes
    // (its collapse key holds the write epoch).
    final int before = _idCounter + 1;
    final String db = task.dbName;
    return FluentTransactionScope.waitingFor(db, () => _dispatch(task), blockedWhile: () => _writeQueuedBefore(db, before));
  }

  /// Publishes an event of [action] on [provider]'s table without items and without running a task (used after a
  /// table or database was emptied outside the queue).
  void broadcastSystemAction(FluentDbAction action, FluentProvider provider) {
    _countCache.clear(); // the table changed outside the queue
    if (!_changeEventBus.isClosed) {
      _changeEventBus.add(_FluentEngineScheduling._event(provider, action, const <dynamic>[]));
      FluentLog.debug('System event broadcasted', tag: 'FluentEngine:broadcast', context: {'action': action.name, 'table': provider.tableName});
    }
  }

  /// Whether [_processNext] is starting the tasks it took (see there).
  bool _starting = false;

  /// Whether [_processNext] was called while [_starting]: it runs again right after.
  bool _scheduleAgain = false;

  /// How often the scheduler compared two waiting reads ([_readOrder]): tests check that picking the next reads does
  /// not grow with the number of waiting reads.
  @visibleForTesting
  int debugReadComparisons = 0;

  /// The (priority, weight) class of a queued read: reads of one class keep their arrival order under [_readOrder].
  String _readClass(FluentTask read) => '${_priorityOf(read)}|${read.executionWeight}';

  /// Order of reads that may run now: aged priority, then aged weight, then arrival.
  int _readOrder(FluentTask a, FluentTask b) {
    debugReadComparisons++;
    final int priority = _agedPriority(b).compareTo(_agedPriority(a));
    if (priority != 0) return priority;
    final int weight = _agedWeight(a).compareTo(_agedWeight(b));
    return weight != 0 ? weight : a.id.compareTo(b.id);
  }

  /// Writes that may share one transaction with their neighbours ([_writeGroup]): each runs through the provider's
  /// write path, which joins an open transaction with its own SAVEPOINT. Raw SQL, table / database wipes, relation
  /// and sync writes (closures that may do anything) and user transactions always run alone.
  static const Set<FluentDbAction> _groupableWrites = {
    FluentDbAction.save,
    FluentDbAction.update,
    FluentDbAction.updateFields,
    FluentDbAction.delete,
    FluentDbAction.hardDelete,
    FluentDbAction.restore,
  };

  /// The most calls one write group runs (it holds the database while it runs).
  static const int _maxWriteGroup = 64;

  /// Group tasks started by [_processNext] (run by [_executeWriteGroup]).
  final Set<FluentTask> _writeGroupTasks = Set.identity();

  /// The caller zone of every call of a running write group, by task id.
  final Map<int, Zone> _groupCallers = {};

  /// Calls run in write groups (see [_executeWriteGroup]).
  int _groupedWriteCalls = 0;

  /// What `findById` calls must share to be answered by one `IN (...)` query: table, relations and visibility.
  static String _lookupShape(FluentTask t) => '${t.table}|${t.maxDepth}|${t.ignoreLazy}|${t.helper?.where}|${t.helper?.whereArgs}';

  /// Starts the watchdog of a user transaction (see `FluentConfig.transactionWatchdog`); `null` when it is off.
  @internal
  Timer? watchTransaction(FluentTransactionScope scope) {
    final Duration? after = configFor(scope.dbName).transactionWatchdog;
    if (after == null) return null;
    bool warned = false;
    final Stopwatch running = Stopwatch()..start();
    // Checked four times per period: reads are let in once the transaction has been idle for a whole period.
    final Duration every = after < const Duration(milliseconds: 4) ? const Duration(milliseconds: 1) : after ~/ 4;
    // Most transactions end long before [after]: one timer until then, the periodic checks only for those still open.
    return _DelayedPeriodicTimer(after, every, (timer) {
      if (running.elapsed < after) return;
      final _FluentDbQueue? queue = _queues[scope.dbName];
      if (queue == null || queue.isEmpty) return;
      final List<FluentTask> reads = [for (final FluentTask t in queue.headReads) if (!t.committedOnly) t];
      final int writes = queue.writeCount;
      if (!warned) {
        warned = true;
        FluentLog.issue(
          FluentIssueKind.transactionWatchdog,
          'A transaction on "${scope.dbName}" has run for ${running.elapsedMilliseconds} ms while ${queue.length} call(s) wait for it'
          '${reads.isEmpty ? '' : '; once it waits ${after.inMilliseconds} ms without a database call, the waiting read(s) run inside it and see its uncommitted changes'}'
          '${writes == 0 ? '' : '; $writes write(s) keep waiting for its end'}.',
          database: scope.dbName,
          tag: 'FluentEngine:transaction',
          hint: 'Keep transactions short (no network or UI waits inside). If the transaction awaits a database call made outside '
              'it (a Future created before or beside it), that call waits behind the transaction: make the call inside '
              'FluentDb.transaction(...), or await it before. Reads are let in after FluentConfig.transactionWatchdog '
              'so they never deadlock; if they roll back, those reads saw data that was never committed.',
          context: {'db': scope.dbName, 'reads': reads.length, 'writes': writes},
        );
      }
      if (scope.closed) return; // the body ended: nothing may start on this transaction any more
      // A transaction that is still working is slow, not stuck: its uncommitted changes stay its own (G7). Only one
      // that waits for something outside it (a call queued behind it) gets the waiting reads.
      if (scope.idleFor < after) return;
      // Reads that must see committed data only are never let in: they wait for the commit (see _refuseCommittedRead).
      for (final FluentTask read in reads) {
        queue.remove(read);
        _countKeys.remove(read.id); // runs inside the transaction: never answered from or kept in the count cache
        _adoptedReads++;
        final Zone caller = _callerZones.remove(read.id) ?? Zone.current;
        _raisedPriority.remove(read.id);
        _collapsedCallers.remove(read.id);
        // Counted as a running read, so whenIdle / settle / shutdown wait for it too.
        _activeReadsPerDb[read.dbName] = (_activeReadsPerDb[read.dbName] ?? 0) + 1;
        final int generation = _generation;
        final Future<void> running = _runInTransaction(read, scope, caller).whenComplete(() {
          _completedTasks++;
          _finalizeTaskCompletion(read.dbName, false, generation);
        });
        // The transaction waits for it before it commits (a read of several statements never hits a closed one).
        scope.adopt(running);
      }
    });
  }

  bool _observerFailureReported = false;

  /// Called with the name of each observer hook right before it runs (`onDispatch`, `onEnqueue`, `onStart`, `onDone`,
  /// `onFinish`, `record`, `recordFailure`, `forget`, `tunerWrite`, `tunerIdle`, `flushStats`); a test makes it throw to
  /// check that a failing hook never changes what the tasks do.
  @visibleForTesting
  static void Function(String hook)? observerProbe;

  /// Runs an observer hook (analyzer, statistics) on the scheduling path: a failing hook never stops tasks from starting
  /// or leaves callers waiting; the first failure is reported once.
  /// Runs an observer [hook] that can never stop a call ([_observe]); for hooks outside the engine (`onSql`).
  void observe(String name, void Function() hook) => _observe(name, hook);

  /// Marks [task] as running and executes it.
  void _dispatchToMain(FluentTask task) {
    final String db = task.dbName;
    if (task.isWriteOp) {
      _activeWritesPerDb[db] = (_activeWritesPerDb[db] ?? 0) + 1;
    } else {
      _activeReadsPerDb[db] = (_activeReadsPerDb[db] ?? 0) + 1;
    }
    final int now = _nowMs;
    // Time the database was held as a background database: by design, so not part of the queue-wait hint.
    final int held = _passHeldMs[db] ?? 0;
    Zone? caller;
    final bool group = _writeGroupTasks.contains(task);
    for (final FluentTask part in task.isBatched ? task.mergedTasks! : [task]) {
      final Zone? zone = _callerZones.remove(part.id);
      caller ??= zone;
      if (group) _groupCallers[part.id] = zone ?? Zone.current;
      _raisedPriority.remove(part.id);
      _collapsedCallers.remove(part.id);
      _nestedCalls.remove(part.id);
      final int waited = now - part.enqueuedAt;
      _startedTasks++;
      _totalWaitMs += waited;
      if (waited > _maxWaitMs) _maxWaitMs = waited;
      _observe('onStart', () => FluentAnalyzer().onStart(part, held > 0 ? math.max(0, waited - held) : waited));
    }
    final int generation = _generation;
    // A read borrows a pooled read-only connection (it never starts before an earlier write committed).
    final List<Database>? free = task.isWriteOp ? null : _freeReaders[db];
    final Database? reader = free == null || free.isEmpty ? null : free.removeLast();
    final Zone base = caller ?? Zone.current;
    final _RunningTask mark = _RunningTask(db, base[_runningTaskKey] as _RunningTask?);
    void done() {
      mark.running = false;
      _observe('onDone', () => FluentAnalyzer().onDone(task, _nowMs - now));
      _completedTasks += task.isBatched ? task.mergedTasks!.length : 1;
        if (reader != null && (_readers[db]?.contains(reader) ?? false)) {
        _freeReaders[db]!.add(reader);
      } else if (reader != null && _orphanReaders.remove(reader)) {
        // Its pool was closed while this read ran; a database close waits for it (the file must be released).
        final Future<void> closing = _closeReader(reader);
        _readerCloses.add(closing);
        unawaited(closing.whenComplete(() => _readerCloses.remove(closing)));
      }
      _finalizeTaskCompletion(db, task.isWriteOp, generation);
    }

    // Started and finished in the caller's zone without the library's scopes: code continuing from another task
    // (a read's connection, a transaction, a running mark) never leaks into this one or into what `done` starts.
    _FluentEngineExecution._taskZone(base, mark, reader == null ? null : FluentReadScope._(db, reader)).run(() {
      _executeInMain(task).then((_) => done(), onError: (Object _) => done());
    });
  }

  /// A snapshot of the queue and scheduler counters.
  FluentEngineStats get stats => FluentEngineStats(
    queued: _queuedCount,
    activeReads: _globalActiveReads,
    activeWrites: _globalActiveWrites,
    completed: _completedTasks,
    collapsedReads: _collapsedReads,
    mergedSaves: _mergedSaves,
    batchedLookups: _batchedLookups,
    splitBatches: _splitBatches,
    adoptedReads: _adoptedReads,
    averageWaitMs: _startedTasks == 0 ? 0 : _totalWaitMs / _startedTasks,
    maxWaitMs: _maxWaitMs,
    slowestQueries: FluentTableStatsTracker().slowest(),
  );

  /// Whether nothing is queued or running (the test package's `settle`).
  bool get isIdle => _queuedCount == 0 && _globalActiveReads == 0 && _globalActiveWrites == 0;

  /// Waits until every queued and running task has finished, at most [timeout]; returns whether it did (the test
  /// package's `settle`).
  Future<bool> whenIdle(Duration timeout) => _waitIdle(timeout);

  /// Writes changed query costs of idle databases to their `__fluent_stats` table, at most once per
  /// [statsFlushInterval]; called after every finished task. Nothing is written while nothing changed.
  void _maybeFlushStats() {
    // Cheap checks first: this runs after every task.
    if (_flushing != null || !_accepting || _saveTimer != null || _persistStats.isEmpty || !FluentTableStatsTracker().hasChanges) return;
    final int wait = _lastStatsFlush + statsFlushInterval.inMilliseconds - _nowMs;
    if (wait > 0) {
      _saveTimer = Timer(Duration(milliseconds: wait), () {
        _saveTimer = null;
        _maybeFlushStats();
      });
      return;
    }
    if (_hasStatsToWrite) unawaited(_flushStats(onlyIdle: true));
  }

  /// Publishes the change event of a finished write [task] on [provider]'s table.
  ///
  /// Called right after the task for queued writes (once per call of a merged batch, with that call's items and tag),
  /// and after the commit for writes made inside [FluentDb.transaction] (rolled-back writes publish nothing).
  /// A write that changed nothing ([result] `0`, or only skipped rows) publishes nothing either.
  @internal
  void publishChange(FluentTask task, FluentProvider provider, Object? result) {
    if (result == 0 || (result is List<FluentRowOutcome> && result.every((o) => o == FluentRowOutcome.skipped))) return;
    // The bus is never closed and delivers asynchronously: a listener that throws reports to its own zone, never here.
    final List<dynamic> items = task.data is List ? List<dynamic>.from(task.data as List) : [?task.data];
    _changeEventBus.add(_FluentEngineScheduling._event(provider, task.action, items, tag: task.tag, origin: task.origin));
  }

  /// Publishes one change event per table in [touched] (grouped by table and action), except the task's own
  /// table and action, which [publishChange] already covers.
  @internal
  void publishTouched(FluentTask task, FluentProvider provider, List<FluentTouchedTable> touched, {bool keepTag = true}) {
    if (touched.isEmpty) return;
    final Map<(FluentProvider, FluentDbAction), List<Object?>> grouped = {};
    for (final (FluentProvider p, FluentDbAction action, List<Object?> items) in touched) {
      if (identical(p, provider) && action == task.action) continue;
      grouped.putIfAbsent((p, action), () => []).addAll(items);
    }
    for (final MapEntry<(FluentProvider, FluentDbAction), List<Object?>> e in grouped.entries) {
      _changeEventBus.add(_FluentEngineScheduling._event(e.key.$1, e.key.$2, e.value, tag: keepTag ? task.tag : null, origin: task.origin));
    }
  }

  /// `FluentDb.clear` of [scope]'s database inside its open transaction (queued, the clear would wait for the
  /// transaction, and the transaction for it): empties the tables in a savepoint (rolled back alone on error); the
  /// change events of [providers] and the forgotten query costs follow the commit.
  @internal
  Future<void> clearInTransaction(FluentTransactionScope scope, Iterable<FluentProvider> providers) async {
    try {
      await scope.savepoint(() => _emptyTables(scope.txn, scope.dbName));
    } on DatabaseException catch (e, s) {
      throw _clearError(scope.dbName, e, s);
    }
    scope._afterCommit.add(() => _observe('forget', () => FluentTableStatsTracker().forget(db: scope.dbName)));
    for (final FluentProvider provider in providers) {
      scope.pendingEvents.add((FluentTask(action: FluentDbAction.clearTable, table: provider.tableName, dbName: scope.dbName), provider, true));
    }
  }

  /// Graceful stop: no new calls are accepted, the calls already queued run (at most [drainTimeout]), telemetry is
  /// flushed. Call it before closing the databases.
  ///
  /// A started call is never abandoned: running calls are always awaited, however long they take. Only calls that
  /// have not started fail ("nothing of this call was written"): those queued on a paused database or while the
  /// whole engine is paused (they would never start), and those still queued after [drainTimeout].
  Future<void> shutdown({Duration drainTimeout = const Duration(seconds: 5)}) async {
    if (_insideTask) {
      // Shutting down waits for the running tasks, including the one that asked: it could never finish. Nothing changes.
      FluentLog.issue(
        FluentIssueKind.ignoredCall,
        'The engine was shut down from inside a running task or transaction; the call is ignored.',
        tag: 'FluentEngine:shutdown',
        hint: 'Close the databases outside FluentDb.transaction and outside provider callbacks.',
      );
      return;
    }
    _accepting = false;
    FluentTuner().stop();
    {
      // Paused queues never start: their calls fail now instead of holding the close.
      final int paused = _cancelQueued({for (final String db in _queues.keys) if (isQueuePaused(db)) db}, 'The database engine was closed while its queue was paused; this call never started.');
      if (paused > 0) FluentLog.debug('Engine shut down while paused: $paused queued call(s) fail without running', tag: 'FluentEngine:shutdown');
      if (!await _waitIdle(drainTimeout)) {
        final int queued = _cancelQueued(null, 'The database engine was closed before this call ran (it waited too long behind other calls).');
        if (queued > 0) {
          FluentLog.issue(
            FluentIssueKind.shutdownTimeout,
            'The engine stopped before every queued call ran (${drainTimeout.inSeconds}s): $queued call(s) that had not started fail; running calls are awaited.',
            tag: 'FluentEngine:shutdown',
            hint: 'A long transaction or a slow call held the queue. Await your database calls before closing.',
            context: {'queued': queued, 'running': _globalActiveReads + _globalActiveWrites},
          );
        }
        await _waitIdle(null); // never abandon a started operation
      }
    }
    _saveTimer?.cancel();
    _saveTimer = null;
    // Explicit close: write what is left (after a running flush) - not from inside a task, where the write would wait
    // for the very task that is closing.
    if (!_insideTask) await _flushStats(onlyIdle: false);
    _generation++;
    await _performCleanup();
  }

  /// The error of calls the closing engine did not run.
  static FluentCancelledException _cancelled(String message) =>
      FluentCancelledException(message, hint: 'Nothing of this call was written. Await pending calls before FluentDb.close().');
}

/// The mark of a running engine task in its zone (see `FluentEngine._runningTaskKey`): [running] turns false when the
/// task ends, so code it left behind (timers, listeners) no longer counts as inside the task.
class _RunningTask {
  /// A mark for a task of [dbName] started from code that ran inside [outer] (kept only while it runs).
  _RunningTask(this.dbName, _RunningTask? outer) : outer = outer?._running;

  /// The database of the task.
  final String dbName;

  /// The task the code that started this one ran in, if any (a task started from inside another task waits for it).
  final _RunningTask? outer;

  bool running = true;

  /// This mark or the nearest outer one that still runs.
  _RunningTask? get _running {
    _RunningTask? mark = this;
    while (mark != null && !mark.running) {
      mark = mark.outer;
    }
    return mark;
  }

  /// Whether this task, or a running task it was started from, belongs to [db]: a queued write of [db] would wait
  /// for it, and it for the write.
  bool holds(String db) {
    for (_RunningTask? mark = _running; mark != null; mark = mark.outer?._running) {
      if (mark.dbName == db) return true;
    }
    return false;
  }
}

/// A periodic timer whose first tick comes after [delay] (then every [period]): one one-shot timer for the short-lived
/// case, the periodic one only when it is still needed.
class _DelayedPeriodicTimer implements Timer {
  _DelayedPeriodicTimer(Duration delay, Duration period, void Function(Timer timer) tick) {
    _first = Timer(delay, () {
      if (_cancelled) return;
      _ticks++;
      tick(this);
      if (!_cancelled) {
        _periodic = Timer.periodic(period, (_) {
          _ticks++;
          tick(this);
        });
      }
    });
  }

  late final Timer _first;
  Timer? _periodic;
  bool _cancelled = false;
  int _ticks = 0;

  @override
  void cancel() {
    _cancelled = true;
    _first.cancel();
    _periodic?.cancel();
  }

  @override
  bool get isActive => !_cancelled && (_first.isActive || (_periodic?.isActive ?? false));

  @override
  int get tick => _ticks;
}
