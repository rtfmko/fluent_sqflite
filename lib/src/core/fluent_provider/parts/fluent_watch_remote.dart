// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../fluent_provider.dart';

/// When each `watchRemote` query last got and stored an answer (for `maxAge`).
const String _fetchStateTable = '__fluent_fetch_state';

/// Cache-then-server lists for any [FluentProvider] (offline-first screens).
extension FluentWatchRemote<T extends FluentStorable> on FluentProvider<T> {
  /// The cached rows at once, then the server's: an offline-first list in one stream of [FluentRemoteEvent]s.
  ///
  /// 1. **Cache** (with [source] [FluentRemoteSource.cacheThenRemote], the default): the rows matching [where] (by
  ///    [orderBy], at most [limit]) → `cached`. `remoteOnly` skips this event; `cacheOnly` never calls [fetch].
  /// 2. **Fetch**: [fetch] → `fetching` (the rows are still the cache). A failure (a throw, or
  ///    [FluentRemoteResponse.failed]) is tried again [retries] times after [retryDelay], doubled each time with
  ///    ±50 % jitter (not for HTTP 4xx other than 408 / 429).
  /// 3. **Store** by [store], then the rows are read again → `fresh`: [FluentRemoteStore.merge] (default) saves them,
  ///    `mirror` also deletes the cached rows of [where] the answer lacks, `replace` swaps the cached rows of [where]
  ///    for the answer, `none` stores nothing. `mirror` / `replace` with a [limit] work as `merge`. A failure →
  ///    `failed` with the cached rows and the error; statuses in [clearCacheOn] (e.g. `{401}`) also remove the cached
  ///    rows of [where] (the next `syncWithServer` then pulls everything again).
  /// 4. While [keepWatching] (default), the stream emits the rows again whenever they change, also while the fetch runs
  ///    (the phase and error stay the last ones), and stays open. With `store: none` it ends after the fetched rows.
  ///
  /// **Changes during the fetch.** The answer is about the time of the request, so it never undoes what happened since:
  /// rows edited, deleted, created, pulled or pushed meanwhile (by any code, raw SQL too) stay, the rest is stored. Of two
  /// requests of one query the later one wins, whichever answers first. When it is not known what changed (another
  /// isolate wrote to the file, or a table whose related models the answer carries changed), the answer is dropped and
  /// [fetch] called again, at most twice; after that, or when that call fails, the event is `failed` and the cache stays.
  ///
  /// A big answer can come in pages: pass [fetchPage] instead of [fetch]. It gets a [FluentRemoteRequest] (`page`,
  /// `cursor`) and returns a [FluentRemoteResponse] with `hasMore` and `cursor` set while more pages follow. Every
  /// page is fetched with the retries above and stored when it arrives (like the pages of a `syncWithServer` pull). The first
  /// page shows at once (`fetching`), the others together at the end. `mirror` / `replace` delete the cached rows the
  /// server lacks only with the last page. A page that fails (after its retries), a cancel, or a store
  /// error in between leaves the pages stored so far and deletes nothing. `store: none` collects all pages.
  ///
  /// With [maxAge], the fetch is skipped (→ `fresh`) while the last stored answer of the same query (`where`,
  /// `limit`, with a limit also `orderBy`) is younger, whoever stored it: streams with the same [where] and another
  /// [fetch] share that time. For pull-to-refresh call it again without [maxAge]. Expired rows are shown while
  /// [includeExpired] (default: an old cache is better than an empty screen).
  ///
  /// Rows are matched with the server by `FluentTableConfig.serverKey` (else the key). For `FluentSyncable` providers
  /// fetched rows are stored as synced, and rows with local changes not sent yet are kept as they are by every store
  /// mode and by [clearCacheOn]; the time of the last `syncWithServer` pull is not touched. Cancelling the
  /// subscription stops retries, and an answer that arrives later is not stored. Fetch and store failures arrive as
  /// `failed` events, not as stream errors.
  ///
  /// Give [fetch] a timeout of its own: without one, a server that never answers leaves the stream in `fetching`.
  /// Make the stream once (in the `State`), not in `build`: every new stream asks the server again.
  ///
  /// ```dart
  /// late final Stream<FluentRemoteEvent<Post>> _posts = posts.watchRemote(
  ///   fetch: () async => FluentRemoteResponse(await api.posts(userId: 1).timeout(const Duration(seconds: 20))),
  ///   where: FluentFilter.eq('user_id', 1),
  ///   store: FluentRemoteStore.mirror,
  /// );
  ///
  /// Widget build(BuildContext context) => StreamBuilder<FluentRemoteEvent<Post>>(
  ///   stream: _posts,
  ///   builder: (context, s) => PostList(s.data?.items ?? const [], refreshing: s.data?.isFetching ?? true),
  /// );
  /// ```
  /// [account] pins the stream to that account's database (see [FluentDb.watch]: silent while it is closed, an
  /// `accountRemoved` error when it is deleted); ignored for shared tables. [fetch] must then send the token of that
  /// account. Without [account], a load of an account table stops (`failed`) when another account becomes active.
  Stream<FluentRemoteEvent<T>> watchRemote({
    Future<FluentRemoteResponse<T>> Function()? fetch,
    Future<FluentRemoteResponse<T>> Function(FluentRemoteRequest request)? fetchPage,
    FluentFilter? where,
    String? orderBy,
    int? limit,
    FluentRemoteStore store = FluentRemoteStore.merge,
    FluentRemoteSource source = FluentRemoteSource.cacheThenRemote,
    Duration? maxAge,
    int retries = 0,
    Duration retryDelay = const Duration(milliseconds: 500),
    Set<int> clearCacheOn = const {},
    bool keepWatching = true,
    bool includeExpired = true,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    FluentRelationSyncMode? relationSync,
    ExecutionPolicy policy = const ExecutionPolicy(),
    String? account,
  }) {
    // Made without `account:` while its account is active: fetch sends the active account's token, so the stream stops
    // fetching when another account becomes active (its rows would land in this database).
    final bool ofActive = account == null && _ownerAccount != null && ownerIsActive;
    final Stream<FluentRemoteEvent<T>>? elsewhere = otherAccountStream(
      account,
      (p) => runZoned(
        () => p.watchRemote(fetch: fetch, fetchPage: fetchPage, where: where, orderBy: orderBy, limit: limit, store: store, source: source, maxAge: maxAge, retries: retries, retryDelay: retryDelay, clearCacheOn: clearCacheOn, keepWatching: keepWatching, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, relationSync: relationSync, policy: policy),
        zoneValues: {_RemoteWatch.ofActiveKey: ofActive},
      ),
    );
    if (elsewhere != null) return elsewhere;
    if (fetch == null && fetchPage == null && source != FluentRemoteSource.cacheOnly) {
      return Stream<FluentRemoteEvent<T>>.error(
        FluentLog.raise(
          FluentArgumentException(
            'fetch',
            'watchRemote on "$tableName" got neither fetch nor fetchPage',
            hint: 'Pass fetch: () async => FluentRemoteResponse(rows), or fetchPage: (request) async => ... for an answer in pages (or source: FluentRemoteSource.cacheOnly).',
          ),
          tag: 'sync:$tableName',
        ),
      );
    }
    if (fetch != null && fetchPage != null) {
      FluentLog.issue(
        FluentIssueKind.ignoredCall,
        'watchRemote on "$tableName" got fetch and fetchPage: fetch is ignored.',
        table: tableName,
        tag: 'sync:$tableName',
        hint: 'Pass only fetchPage (a single answer is a page without hasMore).',
      );
    }
    final Future<FluentRemoteResponse<T>> Function(FluentRemoteRequest request)? pager = fetchPage ?? (fetch == null ? null : (_) => fetch());
    try {
      return _RemoteWatch<T>(
        this,
        fetchPage: pager,
        where: where,
        orderBy: orderBy,
        limit: limit,
        store: store,
        source: source,
        maxAge: maxAge,
        retries: retries,
        retryDelay: retryDelay,
        clearCacheOn: clearCacheOn,
        keepWatching: keepWatching,
        includeExpired: includeExpired,
        relations: relations,
        maxDepth: maxDepth,
        relationSync: relationSync,
        policy: policy,
      ).stream;
    } catch (e, s) {
      return Stream<FluentRemoteEvent<T>>.error(e, s); // a provider that is not registered
    }
  }

  /// The `maxAge` key of a query: table, condition (with its values), limit, and with a limit the order (another order
  /// is another page).
  String _fetchKey(FluentFilter? where, int? limit, String? orderBy) => jsonEncode([tableName, fluentFilterKey(where), limit, if (limit != null && orderBy != null) orderBy]);

  /// When the query [key] last stored an answer; `null` if never (or the bookkeeping table is missing).
  Future<DateTime?> _lastFetch(String key) => _run<DateTime?>(
    FluentDbAction.relationRead,
    committedOnly: true,
    data: () async {
      try {
        final List<Map<String, Object?>> rows = await executor.query(_fetchStateTable, columns: ['fetched_at'], where: 'query = ?', whereArgs: [key]);
        return rows.isEmpty ? null : DateTime.fromMillisecondsSinceEpoch(rows.first['fetched_at']! as int);
      } on DatabaseException {
        return null; // created with the first stored answer
      }
    },
  );

  /// Queries whose fetch time is remembered (a search screen makes a new one per text): the oldest are forgotten.
  static const int _maxFetchMarks = 1000;

  static final Expando<bool> _fetchStateReady = Expando<bool>();

  /// Records in [txn], the transaction that stores the answer, that the query [key] stored one now.
  Future<void> _markFetched(DatabaseExecutor txn, String key) async {
    final Database db = txn.database;
    if (!(_fetchStateReady[db] ?? false)) {
      await txn.execute('CREATE TABLE IF NOT EXISTS ${_fetchStateTable.quotedIdentifier} (query TEXT PRIMARY KEY, fetched_at INTEGER NOT NULL)');
      FluentTransactionScope.whenCommitted(dbName, () => _fetchStateReady[db] = true);
    }
    final int now = FluentClock.millis;
    if (await txn.rawUpdate('UPDATE $_fetchStateTable SET fetched_at = ? WHERE query = ?', [now, key]) > 0) return;
    await txn.rawInsert('INSERT INTO $_fetchStateTable (query, fetched_at) VALUES (?, ?)', [key, now]);
    await txn.rawDelete('DELETE FROM $_fetchStateTable WHERE rowid IN (SELECT rowid FROM $_fetchStateTable ORDER BY fetched_at DESC, rowid DESC LIMIT -1 OFFSET $_maxFetchMarks)');
  }

  /// [store] as it works with [limit]: `mirror` / `replace` of a page are `merge` (with a warning).
  FluentRemoteStore _storeFor(FluentRemoteStore store, int? limit) {
    if (limit == null || (store != FluentRemoteStore.mirror && store != FluentRemoteStore.replace)) return store;
    FluentLog.issue(
      FluentIssueKind.ignoredCall,
      'store: ${store.name} on "$tableName" works as merge: with a limit the answer is a page, not the full set.',
      table: tableName,
      tag: 'sync:$tableName',
      hint: 'Use ${store.name} without limit (with a `where` that matches exactly what the server returns), or merge for pages.',
    );
    return FluentRemoteStore.merge;
  }

  /// Saves [items] and removes the rows of the [missing] server keys inside [txn]: with [forGood] permanently (what
  /// `replace` does; rows with changes not sent yet stay), else like a delete of the server. For a syncable table like a
  /// pull: stored as synced, local changes not sent yet win, the time of the last pull stays. [rows]: the prepared
  /// rows of [items], when there are any.
  Future<void> _mergeAnswer(Transaction txn, List<T> items, List<Map<String, dynamic>>? rows, List<Object> missing, FluentRelationSyncMode? relationSync, {required bool forGood}) async {
    if (_syncColumns != null) {
      await applyPull(FluentPullResult<T>(deletedKeys: forGood ? const [] : missing), remote: items, prepared: rows, relationSync: relationSync);
    } else if (items.isNotEmpty) {
      final List<String>? conflictOn = setEquals(_serverKey.toSet(), keyColumnNames.toSet()) ? null : _serverKey;
      final FluentTask task = FluentTask(action: FluentDbAction.save, table: tableName, dbName: dbName, helper: TableHelper(syncMode: relationSync));
      if (_links.isNotEmpty) {
        await _saveGraph(txn, items, task, FluentRelationSaveContext(keepMissingOverride: _keepMissingOverride(task)), conflictOn: conflictOn);
      } else {
        await _injectKeys(items, await _writeRows(txn, rows ?? await _prepareSqlJsons(items), FluentSaveStrategy.upsert, conflictOn: conflictOn));
        FluentEngine.touch(this, FluentDbAction.save, items);
      }
    }
    if (_syncColumns != null && !forGood) return; // applyPull removed them
    await _forServerKeyChunks(missing, (keys) async {
      final FluentFilter where = _resolveRelated(forGood ? _keepBusyRows(keys) : keys);
      await _flushValueLists(txn);
      await (_softDeleteColumn != null && !forGood ? _softDeleteWhere(txn, where, _softDeleteStamp()) : _hardDeleteWhere(txn, where, synced: forGood));
    });
  }

  /// The tables the related models of [items] are stored in (every level; an empty list counts: saving it removes the
  /// stored rows), as `db/table`, with their key columns: what saving [items] writes besides this table.
  Map<String, List<String>> _carriedTables(List<T> items) {
    final Map<String, List<String>> tables = {};
    final FluentRelationSaveContext ctx = FluentRelationSaveContext();
    final Set<FluentStorable> seen = Set.identity();
    final List<(FluentProvider, List<FluentStorable>)> left = [(this, items)];
    while (left.isNotEmpty) {
      final (FluentProvider p, List<FluentStorable> models) = left.removeLast();
      for (final FluentRelationLink link in p._links) {
        if (link.isThrough) continue; // read-only
        for (final FluentStorable model in models) {
          final Object? value = p._selectRelation(link, model, ctx);
          if (value == null) continue;
          final List<FluentStorable> related = value is Iterable ? value.whereType<FluentStorable>().toList() : [if (value is FluentStorable) value];
          for (final FluentProvider t in link.type == FluentRelationType.oneOf ? link.targets.values : [link.target]) {
            tables['${t.dbName}/${t.tableName}'] = t.keyColumnNames.toList();
            final List<FluentStorable> own = [for (final FluentStorable r in related) if (t._stores(r, list: false) && seen.add(r)) r];
            if (own.isNotEmpty) left.add((t, own));
          }
          if (link.linkTable case final String table) tables['$dbName/$table'] = [...link.linkOwnerColumns, ...link.linkTargetColumns];
        }
      }
    }
    return tables;
  }

  /// Adds the typed server keys of [items] to [answered]. `false` (with a warning) when a fetched row has no server
  /// key: then nothing can be matched safely and `mirror` deletes nothing.
  bool _collectAnswered(List<T> items, _AnsweredKeys<T> answered) {
    final List<String> columns = _serverKey;
    for (final T item in items) {
      final Map<String, dynamic> row = _prepareSqlJson(item);
      final List<Object?> values = [for (final String c in columns) row[c]];
      if (values.contains(null)) {
        FluentLog.issue(
          FluentIssueKind.ignoredCall,
          'store: mirror on "$tableName" deleted nothing: a fetched row has no server key (${columns.join(', ')}).',
          table: tableName,
          tag: 'sync:$tableName',
          hint: 'Fill ${columns.join(', ')} in the rows fetch returns, or set FluentTableConfig(serverKey: [...]) to the columns the server fills.',
        );
        return false;
      }
      answered.add(_valuesKey(columns, values));
    }
    return true;
  }

  /// Rows read per query when `mirror` looks for cached rows the server lacks.
  static const int _mirrorPageSize = 500;

  /// Server keys (by their `_valuesKey`) of the cached rows of [where] whose key is not in [answered]. The cached keys are read page by page
  /// (keyset paging over the primary key), so memory holds one page and the keys to delete, not every cached row.
  Future<Map<String, Object>> _missingOnServer(_AnsweredKeys<T> answered, FluentFilter? where) async {
    final List<String> columns = _serverKey;
    final List<String> keys = keyColumnNames.toList();
    final List<String> selected = {...keys, ...columns}.toList();
    final String order = keys.map((k) => '${k.quotedIdentifier} ASC').join(', ');
    // findMaps returns Dart values, the answer was prepared as stored values: compare both as stored values.
    Object? stored(Object? value) => FluentSqlSanitizer.sanitizeValueOnly(value, _tableConfig);
    final Map<String, Object> missing = {};
    FluentFilter? after;
    for (;;) {
      final List<Map<String, dynamic>> page = await findMaps(where: after == null ? where : _scoped(where, after), columns: selected, orderBy: order, limit: _mirrorPageSize, includeExpired: true);
      final Map<String, Object> cached = {
        for (final Map<String, dynamic> r in page)
          if (_serverKeyOf(r) case final Object key) _valuesKey(columns, [for (final String c in columns) stored(r[c])]): key,
      };
      final Set<String> known = await answered.among(cached.keys);
      missing.addAll({for (final MapEntry<String, Object> e in cached.entries) if (!known.contains(e.key)) e.key: e.value});
      if (page.length < _mirrorPageSize) return missing;
      final Map<String, dynamic> last = page.last;
      after = _afterCursor(FluentCursor(orderBy: keys.first, descending: false, value: stored(last[keys.first]), key: {for (final String k in keys) k: stored(last[k])}), keys.first, keys, false);
    }
  }
}

/// How storing (a page of) an answer ended.
enum _Stored {
  /// The rows are in the database.
  done,

  /// The answer may be older than what the database holds, and which rows is not known: ask again.
  stale,

  /// The answer to a later request of the same query is stored already.
  superseded,
}

/// One listened `watchRemote` stream: its [_LiveQuery] shows the rows from the first event on, whoever writes them, and
/// this class runs the load beside it and says in which phase it is.
///
/// Responsibilities: the order of the events ([_run]), the request with its retries ([_fetch]), storing an answer
/// without undoing what changed while the server was asked ([_storePage], with a [_FetchLog]), asking again when that is not
/// possible ([_load]), and stopping at once on a cancel.
final class _RemoteWatch<T extends FluentStorable> {
  _RemoteWatch(
    this._provider, {
    required this.fetchPage,
    required this.where,
    required this.orderBy,
    required this.limit,
    required this.store,
    required this.source,
    required this.maxAge,
    required this.retries,
    required this.retryDelay,
    required this.clearCacheOn,
    required this.keepWatching,
    required bool includeExpired,
    required FluentLoad relations,
    required int maxDepth,
    required this.relationSync,
    required ExecutionPolicy policy,
  }) {
    _query = _LiveQuery<T>(
      _provider,
      where: where,
      orderBy: orderBy,
      limit: limit,
      includeExpired: includeExpired,
      relations: relations,
      maxDepth: maxDepth,
      policy: policy,
      onRows: (rows) {
        _rows = rows;
        _hasRows = true;
        _emit();
      },
      onError: (error, stack) => _events.addError(error, stack),
      // Read once after storing, not once per change event (and per page) as well.
      ignores: (event) => identical(FluentEngine.originOf(event), _log),
    );
    _events = StreamController<FluentRemoteEvent<T>>(onListen: _start, onCancel: _cancel);
  }

  /// Zone key of the inner stream of an account table: whether fetch works for the active account only.
  static const Symbol ofActiveKey = #fluentRemoteOfActive;

  /// Pages one fetch may have: a server that never says `hasMore: false` fails the fetch instead of looping.
  static const int _maxPages = 10000;

  /// How often an answer that cannot be stored is asked for again.
  static const int _maxAgain = 2;

  final FluentProvider<T> _provider;
  final Future<FluentRemoteResponse<T>> Function(FluentRemoteRequest request)? fetchPage;
  final FluentFilter? where;
  final String? orderBy;
  final int? limit;
  final FluentRemoteStore store;
  final FluentRemoteSource source;
  final Duration? maxAge;
  final int retries;
  final Duration retryDelay;
  final Set<int> clearCacheOn;
  final bool keepWatching;
  final FluentRelationSyncMode? relationSync;

  late final _LiveQuery<T> _query;
  late final StreamController<FluentRemoteEvent<T>> _events;
  late final _FetchLog _log = _FetchLog(_provider, fluentFilterKey(where));
  final bool _ofActive = Zone.current[ofActiveKey] == true;

  FluentRemotePhase _phase = FluentRemotePhase.cached;
  Object? _error;
  List<T> _rows = const [];
  bool _hasRows = false;
  bool _cancelled = false;

  /// The keys the pages of one load answered; its temporary table is dropped however the load ends.
  _AnsweredKeys<T>? _answered;

  String get _tag => 'sync:${_provider.tableName}';

  Stream<FluentRemoteEvent<T>> get stream => _events.stream;

  void _start() => unawaited(
    _run().then<void>((open) {
      if (!open) _finish();
    }, onError: (Object e, StackTrace s) {
      if (!_cancelled) _events.addError(e, s);
      _finish();
    }),
  );

  void _finish() {
    unawaited(_query.stop());
    if (!_cancelled) unawaited(_events.close());
  }

  /// Not awaited by the listener: an answer in flight may never come. It is not stored any more.
  Future<void>? _cancel() {
    _cancelled = true;
    unawaited(_log.drop());
    return _query.stop();
  }

  void _emit([List<T>? items]) {
    if (!_cancelled) _events.add(FluentRemoteEvent(phase: _phase, items: items ?? _rows, error: _error));
  }

  /// Reads the rows and shows them in [phase]; later changes show in it too.
  Future<bool> _show(FluentRemotePhase phase, [Object? error]) {
    if (keepWatching && !_cancelled) _query.follow();
    return _query.refreshNow(() {
      _phase = phase;
      _error = error;
    });
  }

  /// The events of the stream; `false` when it ends after them.
  Future<bool> _run() async {
    if (source != FluentRemoteSource.remoteOnly) {
      final bool shown = await _show(FluentRemotePhase.cached);
      if (source == FluentRemoteSource.cacheOnly) return keepWatching;
      if (!shown) return false; // the error of the read is out
    }
    final String key = _provider._fetchKey(where, limit, orderBy);
    if (maxAge != null) {
      final DateTime? stored = await _provider._lastFetch(key);
      final Duration? age = stored == null ? null : FluentClock.now().difference(stored);
      // A time in the future (the clock was set back) says nothing about the age.
      if (age != null && !age.isNegative && age < maxAge!) {
        FluentLog.debug('watchRemote of "${_provider.tableName}": the cache is fresh (stored ${age.inSeconds} s ago), fetch skipped', tag: _tag);
        if (_hasRows) {
          _phase = FluentRemotePhase.fresh;
          _emit();
        } else {
          await _show(FluentRemotePhase.fresh);
        }
        return keepWatching;
      }
    }
    if (_cancelled) return false;
    _phase = FluentRemotePhase.fetching;
    _emit();
    final List<T> collected = []; // the answer itself with `store: none`
    Object? error;
    try {
      error = await _load(key, collected);
    } catch (e) {
      _reportStoreFailed('The cache keeps its previous rows. Check the error above (constraint, schema) and the rows fetch returns.');
      error = e;
    } finally {
      unawaited(_log.drop());
      await _answered?.drop();
    }
    if (_cancelled) {
      FluentLog.debug('watchRemote of "${_provider.tableName}" was cancelled during the fetch; nothing more is stored', tag: _tag);
      return false;
    }
    if (error == null && store == FluentRemoteStore.none) {
      _phase = FluentRemotePhase.fresh;
      _emit(collected);
      return false;
    }
    await _show(error == null ? FluentRemotePhase.fresh : FluentRemotePhase.failed, error);
    return keepWatching;
  }

  /// Asks the server and stores the answer, page by page; `null`, or the error of the `failed` event.
  Future<Object?> _load(String key, List<T> collected) async {
    if (store == FluentRemoteStore.none) return _loadOnce(key, collected);
    Map<String, List<String>> carried = const {};
    for (int again = 0; again <= _maxAgain; again++) {
      // Asked again, the tables are compared with a copy: a connection that writes all the time (a worker) must not make
      // every answer useless.
      await _log.start(compare: again > 0, also: carried);
      if (_cancelled) return null;
      try {
        return await _loadOnce(key, collected);
      } on _StaleAnswer catch (e) {
        carried = {...carried, ...e.carried};
        FluentLog.debug('An answer for "${_provider.tableName}" is older than what changed meanwhile; it is not stored (request ${again + 1})', tag: _tag);
      }
    }
    _reportStoreFailed('The table or its related tables changed during each of ${_maxAgain + 1} requests. The cached rows stay; load again when the writes are done.');
    return FluentSyncException(
      'The answers for "${_provider.tableName}" were older than what changed while the server was asked',
      hint: 'Nothing old was stored; the cached rows stay. Call watchRemote again when the writes to this table (and its related tables) are done.',
    );
  }

  /// One load from the first page to the last; throws [_StaleAnswer] when it has to be repeated.
  Future<Object?> _loadOnce(String key, List<T> collected) async {
    // `mirror` / `replace` delete the rows the server lacks only with the last page, so a failure or a cancel in between
    // deletes nothing.
    final FluentRemoteStore mode = _provider._storeFor(store, limit);
    final bool deletes = mode == FluentRemoteStore.mirror || mode == FluentRemoteStore.replace;
    await _answered?.drop();
    final _AnsweredKeys<T> answered = _answered = _AnsweredKeys<T>(_provider);
    bool keyless = false;
    FluentRemoteRequest request = const FluentRemoteRequest();
    for (int number = 0;; number++) {
      final (FluentRemoteResponse<T>? page, Object? error) = await _fetch(request);
      if (_cancelled) return null;
      if (error != null) {
        await _reportFetchFailed(error);
        return error;
      }
      final bool last = !page!.hasMore;
      if (store == FluentRemoteStore.none) {
        collected.addAll(page.items);
      } else {
        // One answer of `replace` swaps all rows of [where]; in pages it deletes what no page had, like `mirror`.
        final bool swaps = mode == FluentRemoteStore.replace && number == 0 && last;
        Map<String, Object> missing = const {};
        if (deletes && !swaps) {
          keyless = keyless || !_provider._collectAnswered(page.items, answered);
          if (number > 0 || !last) await answered.spill();
          if (last && !keyless) missing = await _provider._missingOnServer(answered, where);
        }
        if (_cancelled) return null;
        if (_accountGone() case final Object gone) {
          await _reportFetchFailed(gone);
          return gone;
        }
        switch (await _storePage(page.items, missing, key: key, mode: mode, swaps: swaps, last: last)) {
          case _Stored.stale:
            throw _StaleAnswer(_provider._links.isEmpty ? const {} : _carriedHere(page.items));
          case _Stored.superseded:
            FluentLog.debug('A newer answer for "${_provider.tableName}" is stored already; this one is dropped', tag: _tag);
            return null;
          case _Stored.done:
        }
      }
      if (last || _cancelled) return null;
      if (number + 1 >= _maxPages) {
        final Object error = FluentSyncException(
          'The server of "${_provider.tableName}" kept sending pages (more than $_maxPages)',
          code: FluentErrorCode.apiError,
          hint: 'Return hasMore: false on the last page, and a cursor that moves on with every page.',
        );
        await _reportFetchFailed(error);
        return error;
      }
      // The first page fills the screen; the others show together at the end.
      if (number == 0 && store != FluentRemoteStore.none) await _show(FluentRemotePhase.fetching);
      if (_cancelled) return null;
      request = FluentRemoteRequest(cursor: page.cursor, page: number + 1);
    }
  }

  /// The tables of this database that [items] carry rows of.
  Map<String, List<String>> _carriedHere(List<T> items) => {
    for (final MapEntry<String, List<String>> e in _provider._carriedTables(items).entries)
      if (e.key.startsWith('${_provider.dbName}/')) e.key.substring(_provider.dbName.length + 1): e.value,
  };

  /// Stores one page in one transaction with what belongs to it: the deletions of the last page, the fetch time. Rows that
  /// changed since the request stay as they are ([_FetchLog]).
  Future<_Stored> _storePage(List<T> items, Map<String, Object> missing, {required String key, required FluentRemoteStore mode, required bool swaps, required bool last}) => runZoned(
    () => _provider._run<_Stored>(
      FluentDbAction.relationWrite,
      data: () async {
        final FluentProvider<T> p = _provider;
        // Prepared before the transaction opens: the write lock is held only while statements run. A graph save prepares
        // its rows itself, level by level.
        List<Map<String, dynamic>>? rows = p._syncColumns != null || p._links.isEmpty ? await p._prepareSqlJsons(items) : null;
        return p._write('Store the answer', (txn) async {
          if (_log.superseded || _cancelled) return _Stored.superseded;
          Set<String> carried() => p._carriedTables(items).keys.toSet();
          final Set<String>? changed = await _log.changed(txn, carried);
          final Set<String>? sinceStart = changed == null || missing.isEmpty ? changed : await _log.changed(txn, carried, sinceStart: true);
          if (changed == null || sinceStart == null) return _Stored.stale;
          List<T> fresh = items;
          if (changed.isNotEmpty) {
            final List<String> columns = p._serverKey;
            bool stays(int i) {
              final Map<String, dynamic> row = rows == null ? p._prepareSqlJson(items[i]) : rows![i];
              return changed.contains(p._valuesKey(columns, [for (final String c in columns) row[c]]));
            }

            final List<int> kept = [for (int i = 0; i < items.length; i++) if (!stays(i)) i];
            if (kept.length < items.length) {
              FluentLog.debug('${items.length - kept.length} fetched row(s) of "${p.tableName}" were not stored: they changed while the server was asked', tag: _tag);
            }
            fresh = [for (final int i in kept) items[i]];
            rows = rows == null ? null : [for (final int i in kept) rows![i]];
          }
          await _log.storing(txn, last: last, full: last && mode != FluentRemoteStore.merge, () async {
            if (swaps) {
              final FluentFilter all = where ?? FluentFilter.empty;
              await p.replaceLocally(changed.isEmpty ? all : p._scoped(all, _log.untouched), fresh, relationSync: relationSync, ready: rows);
            } else {
              final List<Object> gone = [for (final MapEntry<String, Object> e in missing.entries) if (!sinceStart.contains(e.key)) e.value];
              await p._mergeAnswer(txn, fresh, rows, gone, relationSync, forGood: mode == FluentRemoteStore.replace);
            }
          });
          if (last) {
            await p._markFetched(txn, key);
          } else {
            await _log.nextRequest(txn);
          }
          return _Stored.done;
        });
      },
    ),
    zoneValues: {FluentEngine.originKey: _log},
  );

  /// Calls [fetchPage] with retries (none once cancelled); the answer, or the last error.
  Future<(FluentRemoteResponse<T>?, Object?)> _fetch(FluentRemoteRequest request) async {
    for (int attempt = 0;; attempt++) {
      if (_accountGone() case final Object gone) return (null, gone);
      Object error;
      try {
        final FluentRemoteResponse<T> response = await FluentNetworkGate.pass(() => fetchPage!(request));
        if (response.isSuccess) return (response, null);
        error = FluentSyncException(
          'The server answered ${response.statusCode} for "${_provider.tableName}"',
          statusCode: response.statusCode,
          code: FluentErrorCode.apiError,
          hint: 'Nothing was stored; the cached rows stay. Statuses 200–299 count as success.',
          cause: response.error,
        );
      } catch (e, stack) {
        // The failed event carries a typed error; the error of fetch is its cause.
        error = e is FluentException
            ? e
            : FluentSyncException(
                'The fetch of "${_provider.tableName}" failed: ${FluentLog.redact('$e')}',
                code: FluentErrorCode.apiError,
                hint: 'Nothing was stored; the cached rows stay. The cause is the error thrown by fetch (network, timeout, parsing): fix it or retry later (retries: / retryDelay:).',
                cause: e,
                stackTrace: stack,
              );
      }
      if (attempt >= retries || !fluentRetryCanHelp(error) || _cancelled) return (null, error);
      await Future<void>.delayed(fluentRetryDelay(retryDelay, attempt));
      if (_cancelled) return (null, error);
      if (store != FluentRemoteStore.none) await _log.renew();
    }
  }

  /// The error of a stream made for the active account (no `account:`) once another one, or nobody, is active: fetch
  /// would send the other user's token, and its rows would be stored in this user's database.
  Object? _accountGone() => !_ofActive || _provider.ownerIsActive
      ? null
      : FluentSyncException(
          'The active account changed while watchRemote loaded "${_provider.tableName}": nothing more is fetched or stored',
          code: FluentErrorCode.syncCancelled,
          hint: 'Use FluentDb.watchRemote, which follows the active account, or pass account: and send the token of that account in fetch.',
        );

  /// The failure of a fetch: logged, and the cache is cleared for the statuses of [clearCacheOn].
  Future<void> _reportFetchFailed(Object error) async {
    FluentLog.issue(
      FluentIssueKind.apiFailed,
      'fetch of watchRemote on "${_provider.tableName}" failed',
      table: _provider.tableName,
      tag: _tag,
      hint: 'The cached rows stay; the error is in the failed event.',
      error: error,
    );
    final int? status = error is FluentSyncException ? error.statusCode : null;
    if (status != null && clearCacheOn.contains(status)) {
      try {
        await runZoned(() => _provider.clearLocally(where ?? FluentFilter.empty), zoneValues: {FluentEngine.originKey: _log});
      } catch (e) {
        // The failed write logged itself; the event still carries the fetch error.
        FluentLog.debug('Clearing the cache after HTTP $status failed: $e', tag: _tag);
      }
    }
  }

  /// The failure of storing fetched rows: a failed write logged its error itself; this says what it means.
  void _reportStoreFailed(String hint) {
    FluentLog.issue(
      FluentIssueKind.syncStoreFailed,
      'watchRemote could not store the fetched rows of "${_provider.tableName}"',
      table: _provider.tableName,
      tag: _tag,
      hint: hint,
    );
  }
}

/// An answer that cannot be stored and is asked for again; [carried]: the related tables (name → key columns) it has
/// rows of.
final class _StaleAnswer implements Exception {
  const _StaleAnswer(this.carried);

  final Map<String, List<String>> carried;
}

/// The typed server keys of the rows a paged `watchRemote` fetched (`mirror` / `replace` delete the cached rows whose
/// key is not among them after the last page): a few in memory, more in a temporary table of the main connection, so a
/// very large answer never holds its keys in Dart. The table is made once: when the connection it was made on is gone
/// (a restart during the fetch), the next statement fails and nothing is deleted.
final class _AnsweredKeys<T extends FluentStorable> {
  _AnsweredKeys(this._provider);

  static int _counter = 0;

  final FluentProvider<T> _provider;
  final Set<String> _memory = {};
  String? _table;

  void add(String key) => _memory.add(key);

  /// Moves the keys to the table once more than [FluentProviderInternals.pageKeysInMemory] wait in memory.
  Future<void> spill() async {
    if (_memory.length <= FluentProviderInternals.pageKeysInMemory) return;
    await _onMain((db) async {
      if (_table == null) {
        final String name = 'temp.${'__fluent_answered_${++_counter}'.quotedIdentifier}';
        await db.execute('CREATE TABLE $name (k TEXT PRIMARY KEY) WITHOUT ROWID');
        _table = name;
      }
      for (final List<String> chunk in _chunks(_memory)) {
        await db.rawInsert('INSERT OR IGNORE INTO $_table (k) VALUES ${List.filled(chunk.length, '(?)').join(', ')}', chunk.map(_stored).toList());
      }
    });
    _memory.clear();
  }

  /// The ones of [keys] the server answered.
  Future<Set<String>> among(Iterable<String> keys) async {
    final Set<String> known = {for (final String k in keys) if (_memory.contains(k)) k};
    if (_table == null) return known;
    final Map<String, String> asked = {for (final String k in keys) if (!known.contains(k)) _stored(k): k};
    if (asked.isEmpty) return known;
    await _onMain((db) async {
      for (final List<String> chunk in _chunks(asked.keys)) {
        final List<Map<String, Object?>> rows = await db.rawQuery('SELECT k FROM $_table WHERE k IN (${List.filled(chunk.length, '?').join(', ')})', chunk);
        known.addAll([for (final Map<String, Object?> r in rows) asked[r['k']! as String]!]);
      }
    });
    return known;
  }

  /// Drops the table (best effort: with a closed connection it is gone already).
  Future<void> drop() async {
    final String? table = _table;
    _memory.clear();
    _table = null;
    if (table == null || !(_provider._db?.isOpen ?? false)) return;
    try {
      await _onMain((db) => db.execute('DROP TABLE IF EXISTS $table'));
    } catch (e) {
      FluentLog.debug('The keys of a watchRemote answer were not dropped: $e', tag: 'sync:${_provider.tableName}');
    }
  }

  /// A write task always runs on the main connection, the only one that has the table (never on a pooled read one).
  Future<void> _onMain(Future<void> Function(DatabaseExecutor db) body) => _provider._run<void>(FluentDbAction.relationWrite, data: () => body(_provider.executor));

  static Iterable<List<String>> _chunks(Iterable<String> keys) sync* {
    final List<String> all = keys.toList();
    const int size = FluentFilterInternals.maxListArguments;
    for (int i = 0; i < all.length; i += size) {
      yield all.sublist(i, math.min(i + size, all.length));
    }
  }

  /// SQLite text functions of old systems end at a NUL character, so none is stored.
  static String _stored(String key) => key.contains('\u0000') ? key.replaceAll('\u0000', '\u0001\u0002') : key;
}
