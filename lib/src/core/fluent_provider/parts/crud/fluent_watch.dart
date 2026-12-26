// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../../fluent_provider.dart';

/// Live queries.
extension FluentWatch<T extends FluentStorable> on FluentProvider<T> {
  /// The models matching [where] now, and again after every committed change of this table, of a table its loaded
  /// relations read (all [maxDepth] levels) or of a table a `FluentFilter.related` condition in [where] reads.
  /// Parameters are those of [FluentRead.find]; the trash scope of the call (`withTrash`, `trash`) is kept.
  ///
  /// The query runs when the stream is listened to. Changes within [coalesce] (one frame by default) cause one run;
  /// changes arriving while it runs cause one more run. A change of this table that names its rows (`save`,
  /// `update`, `delete` of models) re-runs the query only when one of those rows is in the current result or matches
  /// the query now; with an [offset], with relations that read this table itself, and for every other change it
  /// always re-runs. The query also runs again when the next shown row expires (`timeToLive`).
  /// A failed run is a stream error; the stream keeps watching. Cancel the subscription to stop: nothing runs or is
  /// emitted afterwards (with `StreamBuilder` this happens automatically). The stream is single-subscription.
  ///
  /// ```dart
  /// StreamBuilder<List<Todo>>(
  ///   stream: todos.watch(where: FluentFilter.eq('done', false), orderBy: 'created_at'),
  ///   builder: (context, snapshot) => TodoList(snapshot.data ?? const []),
  /// );
  /// ```
  ///
  /// [refreshAfter]: while the stream is listened to, rows loaded from the server longer ago than this are loaded again
  /// (in the background, the rows on the device show at once). It needs `FluentDb.autoSync` with a `FluentRoute.state` of
  /// this table that has `onPull`; the shortest time of all open watches and of the route counts.
  ///
  /// [account] pins the stream to that account's database (see [FluentDb.watch]: silent while it is closed, an
  /// `accountRemoved` error when it is deleted); ignored for shared tables.
  Stream<List<T>> watch({
    FluentFilter? where,
    String? orderBy,
    int? limit,
    int? offset,
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
    Duration coalesce = const Duration(milliseconds: 16),
    Duration? refreshAfter,
    String? account,
  }) {
    final Stream<List<T>>? elsewhere = otherAccountStream(account, (p) => p.watch(where: where, orderBy: orderBy, limit: limit, offset: offset, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy, coalesce: coalesce, refreshAfter: refreshAfter));
    if (elsewhere != null) return elsewhere;
    late final StreamController<List<T>> controller;
    final _LiveQuery<T> query;
    try {
      query = _LiveQuery<T>(
        this,
        where: where,
        orderBy: orderBy,
        limit: limit,
        offset: offset,
        includeExpired: includeExpired,
        relations: relations,
        maxDepth: maxDepth,
        policy: policy,
        coalesce: coalesce,
        onRows: (rows) => controller.add(rows),
        onError: (error, stack) => controller.addError(error, stack),
      );
    } catch (e, s) {
      return Stream<List<T>>.error(e, s); // like every other failure of the stream (a provider that is not registered)
    }
    final _WatchLoads loads = _WatchLoads(this, refreshAfter, others: () => query.loadedProviders, onError: (e, s) => controller.addError(e, s), start: () {
      query.follow();
      unawaited(query.refresh());
    });
    controller = StreamController<List<T>>(
      onListen: loads.open,
      onCancel: () {
        loads.close();
        return query.stop();
      },
    );
    return controller.stream;
  }

  /// When the next row matching [where] expires (epoch milliseconds), `null` when none will.
  Future<int?> _nextExpiry(FluentFilter? where, ExecutionPolicy policy) => _run<int?>(
    FluentDbAction.relationRead,
    policy: policy,
    data: () async {
      final String column = _expiryColumn.quotedIdentifier;
      final FluentFilter visible = _resolveRelated(_scoped(where, _visibility()).and(FluentFilter('$column IS NOT NULL')));
      await _flushValueLists();
      final List<Map<String, Object?>> rows = await executor.rawQuery(
        'SELECT MIN($column) AS next FROM ${tableName.quotedIdentifier} WHERE ${visible.whereClause}',
        _sqlArgs(visible.whereArgs),
      );
      return rows.first['next'] as int?;
    },
  );

  /// Tables (`db/table`) the relations a read loads come from, [depth] levels deep: every target of a `oneOf`, the link
  /// model of a `through` relation; lazy relations only with [all].
  Set<String> _loadedTables(int depth, {required bool all}) => {for (final FluentProvider p in _loadedProviders(depth, all: all)) '${p.dbName}/${p.tableName}'};

  /// The providers of [_loadedTables].
  List<FluentProvider> _loadedProviders(int depth, {required bool all}) {
    final Set<FluentProvider> tables = Set.identity();
    // Level by level, every table once: [depth] may be any number, and relations may form cycles.
    final Set<String> seen = {'$dbName/$tableName'};
    List<FluentProvider> level = [this];
    for (int left = depth; left > 0 && level.isNotEmpty; left--) {
      final List<FluentProvider> next = [];
      for (final FluentProvider p in level) {
        for (final FluentRelationLink l in p._links) {
          if (l.relation.lazy && !all) continue;
          final FluentProvider? linkModel = l.linkModel;
          if (linkModel != null) tables.add(linkModel);
          for (final FluentProvider t in l.type == FluentRelationType.oneOf ? l.targets.values : [l.target]) {
            tables.add(t);
            if (seen.add('${t.dbName}/${t.tableName}')) next.add(t);
          }
        }
      }
      level = next;
    }
    return tables.toList();
  }

  /// The result of [query] now, and again after every committed change of this table, of a table its relations
  /// (lazy ones too, one level) load from, or of the tables of [alsoOn]; a new result equal to the last one (lists
  /// and maps compared deeply) is not emitted. Changes within [coalesce] cause one run; a failed run is a stream
  /// error. Cancel the subscription to stop watching.
  ///
  /// For values that are not lists of models: aggregates, counts, projections.
  ///
  /// ```dart
  /// StreamBuilder<num>(
  ///   stream: orders.watchValue(() => orders.sum('total', where: FluentFilter.eq('status', OrderStatus.paid))),
  ///   builder: (context, s) => Text('${s.data ?? 0}'),
  /// );
  /// ```
  ///
  /// [refreshAfter]: while the stream is listened to, rows loaded from the server longer ago than this are loaded again
  /// (in the background, the rows on the device show at once). It needs `FluentDb.autoSync` with a `FluentRoute.state` of
  /// this table that has `onPull`; the shortest time of all open watches and of the route counts.
  ///
  /// [account] pins the stream to that account's database (see [FluentDb.watch]: silent while it is closed, an
  /// `accountRemoved` error when it is deleted); ignored for shared tables.
  Stream<R> watchValue<R>(Future<R> Function() query, {List<FluentProvider> alsoOn = const [], Duration coalesce = const Duration(milliseconds: 16), Duration? refreshAfter, String? account}) {
    final Stream<R>? elsewhere = otherAccountStream(account, (p) => p.watchValue<R>(query, alsoOn: alsoOn, coalesce: coalesce, refreshAfter: refreshAfter));
    if (elsewhere != null) return elsewhere;
    late final StreamController<R> controller;
    StreamSubscription<FluentChangeEvent<dynamic>>? changes;
    Timer? frame;
    bool running = false;
    bool dirty = false;
    bool emitted = false;
    bool cancelled = false;
    R? last;
    final Set<String> watched;
    try {
      watched = {
        '$dbName/$tableName',
        ..._loadedTables(1, all: true),
        for (final FluentProvider p in alsoOn) '${p.dbName}/${p.tableName}',
      };
    } catch (e, s) {
      return Stream<R>.error(e, s); // a provider that is not registered
    }

    Future<void> refresh() async {
      if (cancelled) return;
      if (running) {
        dirty = true;
        return;
      }
      running = true;
      try {
        do {
          dirty = false;
          final R result = await FluentOnlineGate.locally(query);
          if (cancelled || controller.isClosed) return;
          if (!emitted || !_sameValue(result, last)) {
            emitted = true;
            last = result;
            controller.add(result);
          }
        } while (dirty && !cancelled);
      } catch (e, s) {
        if (!cancelled && !controller.isClosed) controller.addError(e, s);
      } finally {
        running = false;
      }
      // A change that arrived while the failed query ran: the error ended the loop, the change still counts.
      if (dirty && !cancelled) unawaited(refresh());
    }

    final _WatchLoads loads = _WatchLoads(this, refreshAfter, others: () => alsoOn, onError: (e, s) => controller.addError(e, s), start: () {
        changes = FluentEngine().changeStream.where((e) => watched.contains('${e.dbName}/${e.table}')).listen((_) {
          if (cancelled) return;
          frame ??= Timer(coalesce, () {
            frame = null;
            refresh();
          });
        });
        refresh();
      });
    controller = StreamController<R>(
      onListen: loads.open,
      onCancel: () {
        loads.close();
        cancelled = true;
        frame?.cancel();
        return changes?.cancel();
      },
    );
    return controller.stream;
  }

  /// Tables (`db/table`) the related conditions of [filter] read, along their relation paths.
  Set<String> _relatedTables(FluentFilter? filter) {
    final Set<String> tables = {};
    for (final FluentRelatedCondition c in (filter?.deferred ?? const <FluentDeferredCondition>[]).whereType<FluentRelatedCondition>()) {
      FluentProvider current = this;
      for (final String name in c.relation.split('.')) {
        final FluentRelationLink? link = current._links.where((l) => l.name == name).firstOrNull;
        if (link == null) break;
        current = link.target;
        tables.add('${current.dbName}/${current.tableName}');
        if (link.linkTable != null) tables.add('$dbName/${link.linkTable}');
      }
      tables.addAll(current._relatedTables(c.where));
    }
    return tables;
  }

  /// Deep equality of query results (lists and maps of plain values).
  static bool _sameValue(Object? a, Object? b) {
    if (a is List && b is List) {
      if (a.length != b.length) return false;
      for (int i = 0; i < a.length; i++) {
        if (!_sameValue(a[i], b[i])) return false;
      }
      return true;
    }
    if (a is Map && b is Map) {
      if (a.length != b.length) return false;
      for (final Object? key in a.keys) {
        if (!b.containsKey(key) || !_sameValue(a[key], b[key])) return false;
      }
      return true;
    }
    return a == b;
  }

  /// The model with key [id] now, and again whenever it (or a table its relations load from) changes; `null` while
  /// it does not exist (a `null` [id] gives one `null`). Parameters are those of [FluentRead.findById] and [watch].
  ///
  /// ```dart
  /// StreamBuilder<Order?>(stream: orders.watchById(orderId), builder: (context, s) => OrderCard(s.data));
  /// ```
  ///
  /// [refreshAfter]: while the stream is listened to, rows loaded from the server longer ago than this are loaded again
  /// (in the background, the rows on the device show at once). It needs `FluentDb.autoSync` with a `FluentRoute.state` of
  /// this table that has `onPull`; the shortest time of all open watches and of the route counts.
  ///
  /// [account] pins the stream to that account's database (see [FluentDb.watch]: silent while it is closed, an
  /// `accountRemoved` error when it is deleted); ignored for shared tables.
  Stream<T?> watchById(
    Object? id, {
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
    Duration coalesce = const Duration(milliseconds: 16),
    Duration? refreshAfter,
    String? account,
  }) {
    final Stream<T?>? elsewhere = otherAccountStream(account, (p) => p.watchById(id, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy, coalesce: coalesce, refreshAfter: refreshAfter));
    if (elsewhere != null) return elsewhere;
    if (id == null) return Stream<T?>.value(null);
    final FluentFilter byKey;
    try {
      byKey = keyFilter(id);
    } catch (e, s) {
      return Stream<T?>.error(e, s); // like every other failure of the stream
    }
    return watch(
      where: byKey,
      limit: 1,
      includeExpired: includeExpired,
      relations: relations,
      maxDepth: maxDepth,
      policy: policy,
      coalesce: coalesce,
      refreshAfter: refreshAfter,
    ).map((found) => found.isEmpty ? null : found.first);
  }
}

/// The server side of one watch: it starts the query (at once; for an online-only table after its rows were loaded, and
/// not before a load succeeded) and keeps the tables marked as watched until [close].
final class _WatchLoads {
  _WatchLoads(this._provider, this._after, {required this.others, required this.start, required this.onError});

  final FluentProvider _provider;
  final Duration? _after;

  /// The other providers the result is read from.
  final List<FluentProvider> Function() others;

  /// Starts the query; called once.
  final void Function() start;
  final void Function(Object error, StackTrace stack) onError;
  void Function()? _end;
  bool _started = false, _closed = false;

  void _start() {
    if (_started || _closed) return;
    _started = true;
    start();
  }

  void open() {
    final FluentOnlineGate? gate = _provider._onlineGate;
    if (gate == null || FluentOnlineGate._isLocal) {
      _start();
    } else {
      gate.read().then((_) => _start(), onError: (Object e, StackTrace s) {
        if (!_started && !_closed) onError(e, s); // the next load that succeeds starts the query
      });
    }
    if (!_closed) _end = FluentLoadWatch.open(_provider, _after, others: others(), onLoaded: Zone.current.bindCallback(_start));
  }

  void close() {
    _closed = true;
    _end?.call();
  }
}

/// A query that runs again when its result may have changed: the core of [FluentWatch.watch], also used by
/// `watchRemote`, which decides itself when the first run happens and what an event says about the rows.
///
/// Responsibilities: follow the change events of every table the result reads ([follow]), read once per frame of
/// changes ([refresh]), look again when a shown row expires, and stop everything at once ([stop]).
final class _LiveQuery<T extends FluentStorable> {
  /// Throws when the relations of the provider cannot be read (it is not registered).
  _LiveQuery(
    this._provider, {
    required this.where,
    required this.orderBy,
    required this.limit,
    this.offset,
    required this.includeExpired,
    required this.relations,
    required this.maxDepth,
    required this.policy,
    this.coalesce = const Duration(milliseconds: 16),
    required this.onRows,
    required this.onError,
    this.ignores,
  }) : _loaded = {
         ..._provider._loadedTables(relations == FluentLoad.none ? 0 : maxDepth, all: relations == FluentLoad.all),
         ..._provider._relatedTables(where),
       };

  final FluentProvider<T> _provider;

  /// The providers the loaded relations of the result come from.
  List<FluentProvider> get loadedProviders => _provider._loadedProviders(relations == FluentLoad.none ? 0 : maxDepth, all: relations == FluentLoad.all);

  final FluentFilter? where;
  final String? orderBy;
  final int? limit;
  final int? offset;
  final bool includeExpired;
  final FluentLoad relations;
  final int maxDepth;
  final ExecutionPolicy policy;

  /// Changes within this time cause one read.
  final Duration coalesce;

  /// Gets every result; [onError] gets the error of a failed read.
  final void Function(List<T> rows) onRows;
  final void Function(Object error, StackTrace stack) onError;

  /// Changes that cause no read (the owner reads by itself after them).
  final bool Function(FluentChangeEvent<dynamic> event)? ignores;

  // Re-runs happen in event callbacks, outside the zone of the call: keep its trash scope (withTrash / trash).
  final _TrashScope _scope = _TrashScope.current;

  // Tables (not model types: one model may live in several tables or databases) whose changes can alter the result.
  final Set<String> _loaded;
  late final String _own = '${_provider.dbName}/${_provider.tableName}';

  // A table whose relations load (or filter by) rows of itself: a changed row may be a child of a shown one.
  late final bool _selfLoaded = _loaded.contains(_own);

  StreamSubscription<FluentChangeEvent<dynamic>>? _changes;
  final List<FluentChangeEvent<dynamic>> _pending = [];
  Timer? _frame;
  FluentClockAlarm? _expiry; // follows the library clock (a test that moves it sees rows expire)
  Completer<void>? _running;
  bool _dirty = false;

  // Set by [stop]: nothing runs, emits or arms a timer afterwards (a refresh in flight stops at its next step).
  bool _stopped = false;

  // The table was emptied since the last result: with its database gone (`deleteDatabases`) the result is empty.
  bool _cleared = false;

  // [refreshNow] waits for the running read: that one does not repeat itself, the waiting one sees every change.
  bool _awaited = false;
  Set<String> _shown = {};

  /// Reads again from now on when a change may alter the result.
  void follow() {
    _changes ??= FluentEngine().changeStream.where((e) => (_own == '${e.dbName}/${e.table}' || _loaded.contains('${e.dbName}/${e.table}')) && !(ignores?.call(e) ?? false)).listen((event) {
      if (_stopped) return;
      if (event.kind == FluentChangeKind.clear && event.table == _provider.tableName && event.dbName == _provider.dbName) _cleared = true;
      _pending.add(event);
      _frame ??= Timer(coalesce, _onFrame);
    });
  }

  /// Stops for good.
  Future<void>? stop() {
    _stopped = true;
    _pending.clear();
    _frame?.cancel();
    _expiry?.cancel();
    return _changes?.cancel();
  }

  /// Reads and emits; a call while a read runs makes that one read once more. `false` when the last read failed.
  Future<bool> refresh() async {
    if (_stopped) return false;
    if (_running != null) {
      _dirty = true;
      return true;
    }
    final Completer<void> running = _running = Completer<void>();
    bool ok = true;
    try {
      do {
        _dirty = false;
        final List<T> result = await _scope.run(() => FluentOnlineGate.locally(() => _provider.find(
          where: where,
          orderBy: orderBy,
          limit: limit,
          offset: offset,
          includeExpired: includeExpired,
          relations: relations,
          maxDepth: maxDepth,
          policy: policy,
        )));
        if (_stopped) return false;
        if (!_dirty) _cleared = false;
        _shown = {for (final T m in result) if (m.primaryKeyValue != null) _tupleKey(m.primaryKeyValue as Object)};
        onRows(result);
        // Rows that expire leave the result without any change event: look again when the next one does.
        _expiry?.cancel();
        _expiry = null;
        // Not asked while no row of the table can expire (the flag reads hide expired rows by), or nobody follows.
        if (!includeExpired && _changes != null && _provider._mayExpire && result.isNotEmpty) {
          final int? next = await _scope.run(() => _provider._nextExpiry(where, policy));
          if (next != null && !_stopped && !_dirty) _expiry = FluentClockAlarm(next + 1, refresh, tag: '${_provider.tableName}:watch');
        }
      } while (_dirty && !_stopped && !_awaited);
    } catch (e, s) {
      ok = false;
      if (_stopped) return false;
      if (_cleared && e is FluentException && const {FluentErrorCode.engineClosed, FluentErrorCode.databaseNotOpen, FluentErrorCode.notInitialized}.contains(e.code)) {
        _shown = {};
        onRows(const []);
      } else {
        onError(e, s);
      }
    } finally {
      _running = null;
      running.complete();
    }
    // A change that arrived while the failed query ran: the error ended the loop, the change still counts.
    if (_dirty && !_stopped && !_awaited) unawaited(refresh());
    return ok;
  }

  /// One read that sees everything written until now, after the one that may run: [before] runs just before it (the
  /// owner switches there what its events say). `false` when it failed or the query was stopped.
  Future<bool> refreshNow([void Function()? before]) async {
    _awaited = true;
    try {
      while (_running != null) {
        await _running!.future;
      }
    } finally {
      _awaited = false;
    }
    if (_stopped) return false;
    before?.call();
    // The changes that wait for their frame are in this read.
    _pending.clear();
    _frame?.cancel();
    _frame = null;
    return refresh();
  }

  Future<void> _onFrame() async {
    _frame = null;
    if (_stopped) return;
    final List<FluentChangeEvent<dynamic>> batch = [..._pending];
    _pending.clear();
    if (_running != null) {
      _dirty = true;
    } else if (await _affects(batch) && !_stopped) {
      await refresh();
    }
  }

  /// Whether [events] can change the result (see [FluentWatch.watch]); errors count as "yes".
  Future<bool> _affects(List<FluentChangeEvent<dynamic>> events) async {
    // With an offset, a change in front of the window moves it; with self-loading relations, a changed row may be
    // a loaded child: neither shows in the keys of the result.
    if (offset != null || _selfLoaded) return true;
    final List<Object> keys = [];
    for (final FluentChangeEvent<dynamic> event in events) {
      if (event.table != _provider.tableName || event.dbName != _provider.dbName || event.items.isEmpty) return true;
      for (final Object? item in event.items) {
        final Object? key = item is FluentStorable ? item.primaryKeyValue : null;
        if (key == null || _shown.contains(_tupleKey(key))) return true;
        keys.add(key);
      }
    }
    if (keys.length > 500) return true;
    try {
      return await _scope.run(() => FluentOnlineGate.locally(() => _provider.count(where: _provider._scoped(where, _provider.keysFilter(keys)), includeExpired: includeExpired, policy: policy))) > 0;
    } catch (e) {
      // Cannot tell whether the change matters: query again (safe, only costs one read).
      FluentLog.debug('Relevance check of a change failed; the watch reads again: $e', tag: '${_provider.tableName}:watch');
      return true;
    }
  }
}
