// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../../fluent_provider.dart';

/// Reading: models, maps and raw SQL.
///
/// Every read sees the same rows: soft-deleted rows are hidden (`withTrash` shows them, only [FluentTrash.find]
/// reads the trash alone) and rows whose expiry date has passed are hidden unless `includeExpired: true`.
/// Filters are [FluentFilter]s; Dart values in them (bool, DateTime, enum, Duration, ...) are stored like their column
/// stores them on save when the query runs. `orderBy` names columns only (`'name'`, `'created_at DESC, id'`, with
/// `COLLATE` / `NULLS FIRST|LAST`); anything else fails with a [FluentArgumentException] when the read runs.
/// [FluentLoad] `relations` says which relations load (default: the eager ones), `maxDepth` how many levels deep.
///
/// An identical read already in flight answers a call too (unless `policy: ExecutionPolicy.fresh`): the callers get
/// their own lists, but the models in them are the same instances.
extension FluentRead<T extends FluentStorable> on FluentProvider<T> {
  /// The model with key [id] (a plain value, or a [FluentKey] for composite keys), or `null` (also for a `null` [id]).
  /// An [id] that does not fit the key fails with a [FluentArgumentException]. Lookups of one table queued together
  /// run as one `IN (...)` query.
  ///
  /// ```dart
  /// final User? user = await users.findById(42);
  /// final Member? member = await members.findById(FluentKey({'team_id': 1, 'user_id': 7}));
  /// ```
  /// [account] runs the call in that account's database (see [FluentDb.signIn]); ignored for shared tables.
  Future<T?> findById(Object? id, {bool includeExpired = false, FluentLoad relations = FluentLoad.eager, int maxDepth = 1, ExecutionPolicy policy = const ExecutionPolicy(), String? account}) async {
    if (account != null) return FluentDbInternals.providerInAccount(this, account).then((other) => (other ?? this).findById(id, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy));
    if (id == null) return null;
    keyFilter(id); // fails early (with a hint) when the id does not fit the key
    // The key travels separately from the visibility filter, so the engine can answer several queued lookups of
    // this table with one IN (...) query.
    final TableHelper helper = _helperFor(
      _visibility(includeExpired: includeExpired),
      shape: _shape(null, includeExpired: includeExpired),
    ).copyWith(id: id);
    return _run<T?>(FluentDbAction.findById, helper: helper, policy: policy, relations: relations, maxDepth: maxDepth);
  }

  /// The models with the keys [ids], in the order of [ids]; `null` keys and keys without a (visible) row are left
  /// out. Long lists are read in chunks (SQLite limits the arguments of one statement).
  ///
  /// ```dart
  /// final List<User> selected = await users.findByIds([3, 1, 2]);
  /// ```
  /// [account] runs the call in that account's database (see [FluentDb.signIn]); ignored for shared tables.
  Future<List<T>> findByIds(
    Iterable<Object?> ids, {
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
    String? account,
  }) async {
    if (account != null) return FluentDbInternals.providerInAccount(this, account).then((other) => (other ?? this).findByIds(ids, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy));
    final List<Object?> wanted = [for (final Object? id in ids) ?id];
    if (wanted.isEmpty) return <T>[];
    final Map<String, T> byKey = {};
    final int step = keysPerChunk(_maxParamsPerChunk);
    for (int i = 0; i < wanted.length; i += step) {
      final List<Object?> chunk = wanted.sublist(i, math.min(i + step, wanted.length));
      for (final T model in await find(where: FluentFilter.ids(chunk), includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy)) {
        byKey[_keyTuple(model.primaryKeyValue)] = model;
      }
    }
    return [for (final Object? id in wanted) ?byKey[_keyTuple(id)]];
  }

  /// Models matching [where] (all without it), ordered by the columns [orderBy] (e.g. `'name DESC, id'`; see the
  /// extension doc), paged with [limit] / [offset]. Paging without [orderBy] publishes an `unordered` hint: SQLite
  /// has no defined row order. For "next page" lists see [findPage].
  ///
  /// ```dart
  /// final List<User> admins = await users.find(where: FluentFilter.eq('role', 'admin'), orderBy: 'name', limit: 20);
  /// ```
  /// [account] runs the call in that account's database (see [FluentDb.signIn]); ignored for shared tables.
  Future<List<T>> find({
    FluentFilter? where,
    String? orderBy,
    int? limit,
    int? offset,
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
    String? account,
  }) async {
    if (account != null) return FluentDbInternals.providerInAccount(this, account).then((other) => (other ?? this).find(where: where, orderBy: orderBy, limit: limit, offset: offset, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy));
    final Object? invalid = _pagingError('find', limit, offset);
    if (invalid != null) throw invalid;
    _hintUnordered('find', orderBy, limit, offset);
    return _run<List<T>>(
    FluentDbAction.find,
    helper: _helperFor(
      _scoped(where, _visibility(includeExpired: includeExpired)),
      orderBy: orderBy,
      limit: limit,
      offset: offset,
      shape: _shape(where, includeExpired: includeExpired),
    ),
    policy: policy,
    relations: relations,
    maxDepth: maxDepth,
  );
  }

  /// The first model matching [where] in [orderBy] order, or `null`.
  ///
  /// ```dart
  /// final Message? latest = await messages.findFirst(where: FluentFilter.eq('chat_id', chatId), orderBy: 'sent_at DESC');
  /// ```
  /// [account] runs the call in that account's database (see [FluentDb.signIn]); ignored for shared tables.
  Future<T?> findFirst({FluentFilter? where, String? orderBy, bool includeExpired = false, FluentLoad relations = FluentLoad.eager, int maxDepth = 1, ExecutionPolicy policy = const ExecutionPolicy(), String? account}) async {
    if (account != null) return FluentDbInternals.providerInAccount(this, account).then((other) => (other ?? this).findFirst(where: where, orderBy: orderBy, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy));
    final List<T> found = await find(where: where, orderBy: orderBy, limit: 1, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy);
    return found.isEmpty ? null : found.first;
  }

  /// The last model matching [where], or `null`: the first one of the reversed order.
  ///
  /// With [orderBy] every term is turned around (`ASC` ↔ `DESC`, `NULLS FIRST` ↔ `LAST`) and the key, descending,
  /// breaks ties: `findLast(orderBy: 'sent_at')` is `findFirst(orderBy: 'sent_at DESC, id DESC')`. Without it the
  /// highest key wins, which needs a single numeric key; other keys (text, UUID, composite) have no such order and
  /// fail with a [FluentArgumentException]. A [FluentSingle] table needs no order at all.
  ///
  /// ```dart
  /// final Message? newest = await messages.findLast(where: FluentFilter.eq('chat_id', chatId), orderBy: 'sent_at');
  /// ```
  /// [account] runs the call in that account's database (see [FluentDb.signIn]); ignored for shared tables.
  Future<T?> findLast({FluentFilter? where, String? orderBy, bool includeExpired = false, FluentLoad relations = FluentLoad.eager, int maxDepth = 1, ExecutionPolicy policy = const ExecutionPolicy(), String? account}) async {
    if (account != null) return FluentDbInternals.providerInAccount(this, account).then((other) => (other ?? this).findLast(where: where, orderBy: orderBy, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy));
    return findFirst(where: where, orderBy: _reversedOrder(orderBy), includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy);
  }

  /// [orderBy] turned around for [findLast]; a text that is not a plain order is returned as it is, so the read
  /// refuses it like [find] does.
  String? _reversedOrder(String? orderBy) {
    if (orderBy == null || orderBy.trim().isEmpty) {
      if (_single) return null;
      final List<FluentDbColumn> key = primaryKeyColumns;
      if (key.length == 1 && (key.single.type == FluentDbDataType.integer || key.single.type == FluentDbDataType.real)) {
        return '${key.single.name.quotedIdentifier} DESC';
      }
      throw FluentLog.raise(
        FluentArgumentException(
          'orderBy',
          'findLast on "$tableName" needs an orderBy: its key (${key.map((c) => c.name).join(', ')}) is not a single number, so it does not say which row is last.',
          hint: "Name the order, e.g. findLast(orderBy: 'created_at').",
        ),
        tag: '$tableName:findLast',
      );
    }
    final List<String> terms = _FluentCrudHelper._splitOrderTerms(orderBy);
    if (!terms.every(_FluentCrudHelper._orderTerm.hasMatch)) return orderBy;
    final Set<String> named = {};
    final List<String> reversed = [];
    for (String term in terms) {
      term = term.trim();
      final RegExpMatch? nulls = RegExp(r'\s+NULLS\s+(FIRST|LAST)$', caseSensitive: false).firstMatch(term);
      if (nulls != null) term = term.substring(0, nulls.start);
      final RegExpMatch? direction = RegExp(r'\s+(ASC|DESC)$', caseSensitive: false).firstMatch(term);
      if (direction != null) term = term.substring(0, direction.start);
      named.add(term.split(RegExp(r'\s+COLLATE\s+', caseSensitive: false)).first.replaceAll('"', '').toLowerCase());
      reversed.add(
        '$term ${direction?.group(1)!.toUpperCase() == 'DESC' ? 'ASC' : 'DESC'}'
        "${nulls == null ? '' : ' NULLS ${nulls.group(1)!.toUpperCase() == 'FIRST' ? 'LAST' : 'FIRST'}'}",
      );
    }
    for (final String key in keyColumnNames) {
      if (!named.contains(key.toLowerCase())) reversed.add('${key.quotedIdentifier} DESC');
    }
    return reversed.join(', ');
  }

  /// The only model matching [where], or `null` when none does. Fails with a [FluentQueryException] when several
  /// match: use it where the condition is meant to name one row (a unique column); [findFirst] takes the first of many.
  ///
  /// ```dart
  /// final User? user = await users.findOne(FluentFilter.eq('email', email));
  /// ```
  /// [account] runs the call in that account's database (see [FluentDb.signIn]); ignored for shared tables.
  Future<T?> findOne(FluentFilter where, {bool includeExpired = false, FluentLoad relations = FluentLoad.eager, int maxDepth = 1, ExecutionPolicy policy = const ExecutionPolicy(), String? account}) async {
    if (account != null) return FluentDbInternals.providerInAccount(this, account).then((other) => (other ?? this).findOne(where, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy));
    final List<T> found = await find(where: where, limit: 2, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy);
    if (found.length < 2) return found.firstOrNull;
    throw FluentLog.raise(
      FluentQueryException(
        'findOne on "$tableName" matched several rows (${where.description}).',
        code: FluentErrorCode.invalidArgument,
        hint: 'Narrow the condition to a unique column, or use findFirst(where: ..., orderBy: ...) / find.',
      ),
      tag: '$tableName:findOne',
    );
  }

  /// All models, ordered by [orderBy], at most [limit].
  /// [account] runs the call in that account's database (see [FluentDb.signIn]); ignored for shared tables.
  Future<List<T>> findAll({String? orderBy, int? limit, bool includeExpired = false, FluentLoad relations = FluentLoad.eager, int maxDepth = 1, ExecutionPolicy policy = const ExecutionPolicy(), String? account}) {
    if (account != null) return FluentDbInternals.providerInAccount(this, account).then((other) => (other ?? this).findAll(orderBy: orderBy, limit: limit, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy));
    return find(orderBy: orderBy, limit: limit, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy);
  }

  /// Number of (visible) rows matching [where] (all without it).
  /// [account] runs the call in that account's database (see [FluentDb.signIn]); ignored for shared tables.
  Future<int> count({FluentFilter? where, bool includeExpired = false, ExecutionPolicy policy = const ExecutionPolicy(), String? account}) async {
    if (account != null) return FluentDbInternals.providerInAccount(this, account).then((other) => (other ?? this).count(where: where, includeExpired: includeExpired, policy: policy));
    return _run<int>(
      FluentDbAction.count,
      helper: _helperFor(_scoped(where, _visibility(includeExpired: includeExpired)), shape: _shape(where, includeExpired: includeExpired)),
      policy: policy,
    );
  }

  /// Whether a (visible) row with key [id] (a plain value or a [FluentKey]) exists; `false` for a `null` [id].
  /// [account] runs the call in that account's database (see [FluentDb.signIn]); ignored for shared tables.
  Future<bool> exists(Object? id, {bool includeExpired = false, ExecutionPolicy policy = const ExecutionPolicy(), String? account}) async {
    if (account != null) return FluentDbInternals.providerInAccount(this, account).then((other) => (other ?? this).exists(id, includeExpired: includeExpired, policy: policy));
    if (id == null) return false;
    return _run<bool>(FluentDbAction.exists, helper: _helperFor(keyFilter(id).and(_visibility(includeExpired: includeExpired))), policy: policy);
  }

  /// Whether a (visible) row matching [where] exists. Stops at the first one: cheaper than `count(...) > 0`.
  ///
  /// ```dart
  /// if (await users.existsWhere(FluentFilter.eq('email', email))) showError('This e-mail is taken');
  /// ```
  /// [account] runs the call in that account's database (see [FluentDb.signIn]); ignored for shared tables.
  Future<bool> existsWhere(FluentFilter where, {bool includeExpired = false, ExecutionPolicy policy = const ExecutionPolicy(), String? account}) async {
    if (account != null) return FluentDbInternals.providerInAccount(this, account).then((other) => (other ?? this).existsWhere(where, includeExpired: includeExpired, policy: policy));
    return _run<bool>(
      FluentDbAction.exists,
      helper: _helperFor(where.and(_visibility(includeExpired: includeExpired)), shape: _shape(where, includeExpired: includeExpired)),
      policy: policy,
    );
  }

  /// Rows matching [where] as maps of Dart values (`DateTime`, enums, lists, converted values — as the model gets
  /// them), without models, relations or internal columns. [columns] limits the columns read (a light list);
  /// [distinct] returns each distinct row once. An unknown or empty [columns] fails with a [FluentArgumentException].
  ///
  /// Projections are maps, not models: a model built from some columns would carry defaults in the others, and
  /// saving it would overwrite them.
  ///
  /// ```dart
  /// final List<Map<String, dynamic>> rows = await posts.findMaps(columns: ['id', 'title', 'created_at'], orderBy: 'id');
  /// ```
  /// [account] runs the call in that account's database (see [FluentDb.signIn]); ignored for shared tables.
  Future<List<Map<String, dynamic>>> findMaps({
    FluentFilter? where,
    List<String>? columns,
    bool distinct = false,
    String? orderBy,
    int? limit,
    int? offset,
    bool includeExpired = false,
    ExecutionPolicy policy = const ExecutionPolicy(),
    String? account,
  }) {
    if (account != null) return FluentDbInternals.providerInAccount(this, account).then((other) => (other ?? this).findMaps(where: where, columns: columns, distinct: distinct, orderBy: orderBy, limit: limit, offset: offset, includeExpired: includeExpired, policy: policy));
    return _findMapsAs('findMaps', where: where, columns: columns, distinct: distinct, orderBy: orderBy, limit: limit, offset: offset, includeExpired: includeExpired, policy: policy);
  }

  /// [findMaps] for a call named [call] (the name hints and errors use: `pluck` reads through it).
  Future<List<Map<String, dynamic>>> _findMapsAs(
    String call, {
    FluentFilter? where,
    List<String>? columns,
    bool distinct = false,
    String? orderBy,
    int? limit,
    int? offset,
    bool includeExpired = false,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) async {
    final Object? invalid = _pagingError(call, limit, offset);
    if (invalid != null) throw invalid;
    _hintUnordered(call, orderBy, limit, offset);
    final List<String>? selected = columns == null ? null : _checkColumns(columns, call);
    final List<Map<String, dynamic>> rows = await _run<List<Map<String, dynamic>>>(
        FluentDbAction.findMaps,
        helper: _helperFor(
          _scoped(where, _visibility(includeExpired: includeExpired)),
          orderBy: orderBy,
          limit: limit,
          offset: offset,
          columns: selected == null ? null : [...selected, if (!distinct) FluentDbColumn.systemMetadata().name],
          distinct: distinct,
          shape: [_shape(where, includeExpired: includeExpired), if (selected != null) 'columns=${selected.join(',')}', if (distinct) 'distinct'].where((p) => p.isNotEmpty).join(' '),
        ),
        policy: policy,
      );
    if (selected != null) return rows;
    // All columns were asked for: the library's own bookkeeping (expiry, sync versions) is not part of the model's fields.
    final ({String version, String synced, String changed})? sync = _syncColumns;
    final Set<String> hidden = {_expiryColumn, ?sync?.version, ?sync?.synced, ?sync?.changed};
    return [for (final Map<String, dynamic> row in rows) row.keys.any(hidden.contains) ? {for (final MapEntry<String, dynamic> e in row.entries) if (!hidden.contains(e.key)) e.key: e.value} : row];
  }

  /// Models whose full-text indexed columns (`FluentIndex.fullText`) contain every word of [text], best matches first
  /// (FTS5; with FTS4 in index order, or by [orderBy] when given). The last word also matches longer words while
  /// [prefix] (search as you type); quotes and operators in [text] are plain text. Other parameters are those of
  /// [find]; an empty [text] lists every row (by [orderBy]).
  ///
  /// ```dart
  /// final List<Note> found = await notes.search(query, where: FluentFilter.eq('archived', false), limit: 30);
  /// ```
  /// [account] runs the call in that account's database (see [FluentDb.signIn]); ignored for shared tables.
  Future<List<T>> search(
    String text, {
    FluentFilter? where,
    bool prefix = true,
    String? orderBy,
    int? limit,
    int? offset,
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
    String? account,
  }) async {
    if (account != null) return FluentDbInternals.providerInAccount(this, account).then((other) => (other ?? this).search(text, where: where, prefix: prefix, orderBy: orderBy, limit: limit, offset: offset, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy));
    final Object? invalid = _pagingError('search', limit, offset);
    if (invalid != null) throw invalid;
    final FluentSearchCondition condition = FluentSearchCondition(text, prefix: prefix);
    final String? module = _ftsModule;
    final FluentFilter matching = FluentFilter.search(text, prefix: prefix).and(where ?? FluentFilter.empty);
    if (module == null || condition.words.isEmpty || orderBy != null) {
      return find(where: matching, orderBy: orderBy, limit: limit, offset: offset, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy);
    }
    // Ranked: join the hits of the FTS table (their columns are renamed, so the caller's columns stay unambiguous).
    final ({FluentFilter filter, void Function() release}) detached = _resolveDetached(_scoped(where, _visibility(includeExpired: includeExpired)));
    try {
      final FluentFilter scoped = detached.filter;
      final String t = tableName.quotedIdentifier;
      final String fts = _ftsTable.quotedIdentifier;
      final bool ranked = module == 'fts5';
      final StringBuffer sql = StringBuffer(
        'SELECT $t.* FROM $t JOIN (SELECT rowid AS "__fluent_rowid"${ranked ? ', rank AS "__fluent_rank"' : ''} FROM $fts WHERE $fts MATCH ?) AS "__fluent_hits" '
        'ON "__fluent_hits"."__fluent_rowid" = $t."rowid"',
      );
      if (scoped.whereClause.isNotEmpty) sql.write(' WHERE ${scoped.whereClause}');
      if (ranked) sql.write(' ORDER BY "__fluent_hits"."__fluent_rank"');
      if (limit != null || offset != null) sql.write(' LIMIT ${limit ?? -1}${offset == null ? '' : ' OFFSET $offset'}');
      return await _run<List<T>>(
        FluentDbAction.find,
        helper: TableHelper(
          sql: sql.toString(),
          whereArgs: [FluentFullTextSchema._matchQuery(condition, module), ...?_sqlArgs(scoped.whereArgs)],
          limit: limit,
          offset: offset,
          shape: ['search', _shape(where, includeExpired: includeExpired), if (limit != null) 'LIMIT'].where((p) => p.isNotEmpty).join(' '),
        ),
        policy: policy,
        relations: relations,
        maxDepth: maxDepth,
      );
    } finally {
      detached.release(); // also when building the statement throws: the lists never stay behind
    }
  }

  /// The values of [column] of the rows matching [where], as Dart values ([distinct]: each value once). A value that
  /// is not a [V] fails with a [FluentArgumentException] (use a nullable [V] for a nullable column).
  ///
  /// ```dart
  /// final List<String> emails = await users.pluck<String>('email', orderBy: 'email');
  /// final List<Status> used = await posts.pluck<Status>('status', distinct: true);
  /// ```
  /// [account] runs the call in that account's database (see [FluentDb.signIn]); ignored for shared tables.
  Future<List<V>> pluck<V>(
    String column, {
    FluentFilter? where,
    bool distinct = false,
    String? orderBy,
    int? limit,
    int? offset,
    bool includeExpired = false,
    ExecutionPolicy policy = const ExecutionPolicy(),
    String? account,
  }) async {
    if (account != null) return FluentDbInternals.providerInAccount(this, account).then((other) => (other ?? this).pluck<V>(column, where: where, distinct: distinct, orderBy: orderBy, limit: limit, offset: offset, includeExpired: includeExpired, policy: policy));
    final List<Map<String, dynamic>> rows = await _findMapsAs(
      'pluck',
      where: where,
      columns: [column],
      distinct: distinct,
      orderBy: orderBy,
      limit: limit,
      offset: offset,
      includeExpired: includeExpired,
      policy: policy,
    );
    final List<V> values = [];
    for (final Map<String, dynamic> row in rows) {
      final Object? value = row[column];
      if (value is! V) {
        throw FluentLog.raise(
          FluentArgumentException('V', 'pluck<$V>("$column") got a ${value.runtimeType} value from "$tableName".', hint: 'Use the Dart type of the column (pluck<${value.runtimeType}>), or a nullable one (pluck<$V?>) for a nullable column.'),
          tag: '$tableName:pluck',
        );
      }
      values.add(value);
    }
    return values;
  }

  /// One page of models ordered by the column [orderBy] (default: the key), starting [after] the previous page.
  ///
  /// Keyset pagination: unlike `offset`, pages never repeat or skip rows when rows are added or deleted meanwhile,
  /// and a deep page costs as much as the first one. The key is added to the order, so rows with equal [orderBy]
  /// values have a fixed order. An index on [orderBy] makes it fast for big tables. [FluentPage.next] is `null` on the
  /// last page. An unknown [orderBy] column, a [limit] below 1 or a cursor of another order fail with a
  /// [FluentArgumentException].
  ///
  /// ```dart
  /// final FluentPage<Message> first = await messages.findPage(orderBy: 'sent_at', descending: true, limit: 30);
  /// final FluentPage<Message> second = await messages.findPage(orderBy: 'sent_at', descending: true, limit: 30, after: first.next);
  /// ```
  /// [account] runs the call in that account's database (see [FluentDb.signIn]); ignored for shared tables.
  Future<FluentPage<T>> findPage({
    FluentFilter? where,
    String? orderBy,
    bool descending = false,
    int limit = 50,
    FluentCursor? after,
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
    String? account,
  }) async {
    if (account != null) return FluentDbInternals.providerInAccount(this, account).then((other) => (other ?? this).findPage(where: where, orderBy: orderBy, descending: descending, limit: limit, after: after, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy));
    final List<String> keys = keyColumnNames.toList();
    // A direction written in orderBy (a FluentOrder such as `Note.createdAt.desc`, or 'created_at DESC') wins.
    final RegExpMatch? directed = orderBy == null ? null : FluentProvider._pageOrder.firstMatch(orderBy);
    if (directed != null) descending = directed[3]!.toUpperCase() == 'DESC';
    final String column = directed != null ? (directed[1]?.replaceAll('""', '"') ?? directed[2]!) : orderBy ?? keys.first;
    // Columns the model does not carry (type metadata, archives, the expiry computed on save, sync versions) cannot
    // give the cursor its value: refused before reading, not after the first page.
    final ({String version, String synced, String changed})? sync = _syncColumns;
    final bool notInModel = FluentProvider._isInternalColumn(column) || column == _expiryColumn || column == sync?.version || column == sync?.synced || column == sync?.changed;
    // A sample that does not even write the key (a generic or empty sample) says nothing about the fields: no check.
    final Set<String>? sample = _modelFields;
    final Set<String>? fields = sample != null && sample.containsAll(keys) ? sample : null;
    final ({String created, String updated})? times = _timestampColumns;
    final bool managed = (times != null && (column == times.created || column == times.updated)) || column == _softDeleteColumn;
    final bool notCarried = fields != null && !fields.contains(column) && !managed;
    if (!tableColumns.contains(column) || notInModel || notCarried) {
      throw FluentLog.raise(
        FluentArgumentException('orderBy', '"$column" is not a column of "$tableName" that findPage can sort by', hint: "Name one column, e.g. orderBy: 'created_at'; findPage adds the key itself."),
        tag: '$tableName:findPage',
      );
    }
    if (limit < 1) throw FluentLog.raise(FluentArgumentException('limit', 'must be at least 1, got $limit', hint: 'findPage(limit: 50) reads 50 rows per page.'), tag: '$tableName:findPage');
    if (after != null && (after.orderBy != column || after.descending != descending)) {
      throw FluentLog.raise(
        FluentArgumentException(
          'after',
          'the cursor belongs to orderBy "${after.orderBy}"${after.descending ? ' descending' : ''}, not "$column"${descending ? ' descending' : ''}',
          hint: 'Pass the same orderBy / descending as for the page the cursor came from.',
        ),
        tag: '$tableName:findPage',
      );
    }

    if (after != null) _checkCursorValues(after, column, keys);

    final String dir = descending ? 'DESC' : 'ASC';
    final List<String> orderColumns = [column, ...keys.where((k) => k != column)];
    final FluentFilter? position = after == null ? null : _afterCursor(after, column, keys, descending);
    final List<T> rows = await find(
      where: position == null ? where : _scoped(where, position),
      orderBy: orderColumns.map((c) => '${c.quotedIdentifier} $dir').join(', '),
      limit: limit + 1,
      includeExpired: includeExpired,
      relations: relations,
      maxDepth: maxDepth,
      policy: policy,
    );
    if (rows.length <= limit) return FluentPage<T>(rows, null);
    final List<T> items = rows.sublist(0, limit);
    final T last = items.last;
    final Map<String, Object?> stored = _prepareSqlJson(last);
    return FluentPage<T>(items, FluentCursor(orderBy: column, descending: descending, value: _storedValue(last, column, stored), key: {for (final String k in keys) k: _storedValue(last, k, stored)}));
  }

  /// The stored value of [column] in [model] (library-managed columns included: timestamps, soft-delete stamp).
  Object? _storedValue(T model, String column, Map<String, Object?> stored) {
    if (stored.containsKey(column)) return stored[column];
    if (model is FluentTimestamps) {
      final FluentTimestamps t = model as FluentTimestamps;
      if (column == t.createdAtColumn) return t.createdAt?.millisecondsSinceEpoch;
      if (column == t.updatedAtColumn) return t.updatedAt?.millisecondsSinceEpoch;
    }
    if (model is FluentSoftDeletable && column == (model as FluentSoftDeletable).softDeleteColumn) return (model as FluentSoftDeletable).deletedAt?.millisecondsSinceEpoch;
    throw FluentLog.raise(
      FluentArgumentException('orderBy', '"$column" of "$tableName" is not a field of the model, so a cursor cannot be built', hint: 'Order by a column that buildJson writes.'),
      tag: '$tableName:findPage',
    );
  }

  /// Checks the stored values of [cursor] against the columns of this table before any SQL is built: every key column
  /// is present, each value is one SQLite stores (null, number, text, bytes), and a numeric column does not get
  /// text that is no number (a cursor of another table, another version, or edited by hand). A `DateTime` column also
  /// takes ISO text (its stored form in `iso8601` tables); a converter column is checked by its SQL type. Throws a
  /// [FluentArgumentException] with a hint.
  void _checkCursorValues(FluentCursor cursor, String column, List<String> keys) {
    final Map<String, FluentDbDataType?> types = _columnAffinities;
    final List<String> missing = [for (final String k in keys) if (!cursor.key.containsKey(k)) k];
    String? problem;
    if (missing.isNotEmpty) {
      problem = 'it has no value for the key column${missing.length == 1 ? '' : 's'} ${missing.map((k) => '"$k"').join(', ')}';
    } else {
      for (final (String col, Object? value) in [(column, cursor.value), for (final String k in keys) (k, cursor.key[k])]) {
        final bool storable = value == null || value is num || value is String || (value is List && value.every((b) => b is int));
        // The form the column really stores: a converter decides by its SQL type (the declared type may differ); a
        // DateTime column holds epoch milliseconds or ISO text (`FluentDateTimeFormat.iso8601`), whatever its affinity.
        final FluentConverter<Object?, Object?>? converter = _converters[col];
        final FluentDbDataType? type = converter != null ? converter.sqlType : types[col];
        final bool dateText = converter == null && _valueKinds[col] == FluentValueKind.dateTime && value is String && DateTime.tryParse(value.trim()) != null;
        final bool numeric = (type == FluentDbDataType.integer || type == FluentDbDataType.real) && !dateText;
        if (!storable) {
          problem = 'the value of "$col" is a ${value.runtimeType}, not a stored value (null, number, text or bytes)';
        } else if (numeric && value is String && _FluentCrudHelper._parseNumber(value) == null) {
          problem = 'the value of "$col" is text, but the column stores numbers';
        }
        if (problem != null) break;
      }
    }
    if (problem == null) return;
    throw FluentLog.raise(
      FluentArgumentException(
        'after',
        'the cursor does not fit "$tableName": $problem',
        hint: 'Pass the FluentPage.next of a findPage call on this table (or FluentCursor.decode of its encode()); start again without after: when the cursor is from an older version.',
      ),
      tag: '$tableName:findPage',
    );
  }

  /// Rows after [cursor] in the order (`column`, key...) [descending]; SQLite sorts NULL first, so NULL values come
  /// first ascending and last descending.
  FluentFilter _afterCursor(FluentCursor cursor, String column, List<String> keys, bool descending) {
    final String op = descending ? '<' : '>';
    final List<String> tieKeys = keys.where((k) => k != column).toList();
    // Lexicographic "after" over the key columns: (k1 > v1) OR (k1 = v1 AND k2 > v2) ...
    FluentFilter tie(List<String> cols) {
      final List<String> parts = [];
      final List<Object?> args = [];
      for (int i = 0; i < cols.length; i++) {
        final List<String> equal = [for (int j = 0; j < i; j++) '${cols[j].quotedIdentifier} = ?'];
        parts.add([...equal, '${cols[i].quotedIdentifier} $op ?'].join(' AND '));
        args
          ..addAll([for (int j = 0; j < i; j++) cursor.key[cols[j]]])
          ..add(cursor.key[cols[i]]);
      }
      final FluentFilter lexicographic = FluentFilter(parts.map((p) => '($p)').join(' OR '), args);
      if (cols.length == 1) return lexicographic;
      // `k1 >= v1` lets SQLite seek in the key index instead of scanning it from the start on every page.
      return FluentFilter('${cols.first.quotedIdentifier} $op= ? AND (${lexicographic.whereClause})', [cursor.key[cols.first], ...lexicographic.whereArgs]);
    }

    if (tieKeys.isEmpty) return tie(keys); // ordered by the (single) key itself
    final String c = column.quotedIdentifier;
    final FluentFilter rest = tie(tieKeys);
    if (cursor.value == null) {
      final FluentFilter sameNull = FluentFilter('$c IS NULL AND (${rest.whereClause})', rest.whereArgs);
      return descending ? sameNull : FluentFilter('(${sameNull.whereClause}) OR $c IS NOT NULL', sameNull.whereArgs);
    }
    // `c >= v` lets SQLite seek to the cursor in the index of [column]: the OR alone made it scan the index from the
    // first row on every page (a page of a big table cost as much as all the pages before it).
    final FluentFilter beyond = FluentFilter('$c $op= ? AND ($c $op ? OR ($c = ? AND (${rest.whereClause})))', [cursor.value, cursor.value, cursor.value, ...rest.whereArgs]);
    return descending ? FluentFilter('${beyond.whereClause} OR $c IS NULL', beyond.whereArgs) : beyond;
  }

  /// A [FluentArgumentException] when [limit] or [offset] is negative (SQLite reads `LIMIT -1` as "all rows"), else
  /// `null`. Returned, not thrown, so the caller can fail its Future.
  Object? _pagingError(String call, int? limit, int? offset) {
    final String? name = limit != null && limit < 0 ? 'limit' : (offset != null && offset < 0 ? 'offset' : null);
    if (name == null) return null;
    return FluentLog.raise(
      FluentArgumentException(name, '$call on "$tableName" got a negative $name (${name == 'limit' ? limit : offset}).', hint: 'Use $name: 0 or more; leave $name out to read without a ${name == 'limit' ? 'limit' : 'skip'}.'),
      tag: '$tableName:$call',
    );
  }

  /// Without `orderBy`, SQLite returns rows in no defined order: pages may repeat or skip rows. A hint, once per table.
  void _hintUnordered(String call, String? orderBy, int? limit, int? offset) {
    if (orderBy != null || (offset == null && (limit == null || limit <= 1))) return;
    final String key = keyColumnNames.first;
    FluentLog.publish(
      FluentIssue(
        kind: FluentIssueKind.unordered,
        database: dbName,
        table: tableName,
        title: 'Give paged reads of "$tableName" an orderBy',
        details: '$call(${offset != null ? 'offset' : 'limit'}: ...) without orderBy: SQLite returns rows in no defined order, so pages can '
            'repeat or skip rows (after writes, VACUUM or an index change). For "next page" lists findPage is stable even while rows are added.',
        fix: "Pass orderBy (e.g. orderBy: '$key') to $call, or page with findPage.",
        code: "await provider.$call(orderBy: '$key', limit: 20, offset: page * 20);\n"
            '// or, stable while rows change:\n'
            "final FluentPage<$modelType> page = await provider.findPage(orderBy: '$key', limit: 20, after: previous?.next);",
      ),
    );
  }

  /// Runs a read-only SQL query and returns its rows as maps: one `SELECT`, `VALUES`, `WITH ... SELECT` or reading
  /// `PRAGMA` (`PRAGMA user_version`, `PRAGMA table_info(t)`).
  ///
  /// The raw escape hatch: the query is run as written, without soft-delete or expiry filtering. Statements that
  /// write (`WITH ... DELETE`, `PRAGMA x = 1`, `PRAGMA journal_mode(WAL)`, `PRAGMA optimize`, several statements)
  /// fail with a [FluentArgumentException]: run them with [execute], which also publishes their change events.
  /// Dart values in [arguments] are converted with the table settings; internal columns are left out of the rows.
  ///
  /// ```dart
  /// final List<Map<String, dynamic>> rows = await posts.rawQuery(
  ///   'SELECT "author_id", COUNT(*) AS "n" FROM "posts" WHERE "created_at" > ? GROUP BY "author_id"',
  ///   arguments: [since],
  /// );
  /// ```
  /// [account] runs the call in that account's database (see [FluentDb.signIn]); ignored for shared tables.
  Future<List<Map<String, dynamic>>> rawQuery(String sql, {List<Object?>? arguments, ExecutionPolicy policy = const ExecutionPolicy(), String? account}) async {
    if (account != null) return FluentDbInternals.providerInAccount(this, account).then((other) => (other ?? this).rawQuery(sql, arguments: arguments, policy: policy));
    final String? refused = _FluentReadOnlySql.whyNotReadOnly(sql);
    if (refused != null) {
      throw FluentLog.raise(
        FluentArgumentException('sql', 'rawQuery only runs read-only statements: $refused.', hint: 'Use execute() for statements that change data or settings (INSERT / UPDATE / DELETE, writing PRAGMAs).'),
        tag: '$tableName:rawQuery',
      );
    }
    return _run<List<Map<String, dynamic>>>(FluentDbAction.rawQuery, helper: TableHelper(sql: sql, whereArgs: _sqlArgs(arguments)), policy: policy);
  }

  /// Runs a SQL statement that changes data (`INSERT` / `UPDATE` / `DELETE` / DDL) as a write and returns the number
  /// of changed rows (as reported by SQLite). `INSERT` / `UPDATE` / `DELETE` / `REPLACE` publish a change event of
  /// this table (marked with [tag]), so watchers of it re-run; DDL and PRAGMAs do not. Dart values in [arguments]
  /// are converted with the table settings. Statements that return rows (`PRAGMA`, `INSERT ... RETURNING`) run as
  /// a query, so every platform accepts them; the result is `0` for a PRAGMA, the number of returned rows for a
  /// `RETURNING` statement (read the rows with a model call). `BEGIN` / `COMMIT` / `ROLLBACK` / `SAVEPOINT` / `RELEASE`
  /// are refused with a [FluentArgumentException]: use [FluentDb.transaction]. So are several statements in one [sql].
  /// After a statement with `REPLACE` the full-text indexes of the tables it names are rebuilt. Prefer the model calls (`save`, `updateWhere`, `deleteWhere`): raw SQL
  /// skips timestamps, soft delete and sync bookkeeping.
  ///
  /// ```dart
  /// await posts.execute('UPDATE "posts" SET "views" = "views" + 1 WHERE "id" = ?', arguments: [post.id]);
  /// ```
  /// [account] runs the call in that account's database (see [FluentDb.signIn]); ignored for shared tables.
  Future<int> execute(String sql, {List<Object?>? arguments, Object? tag, ExecutionPolicy policy = const ExecutionPolicy(), String? account}) async {
    if (account != null) return FluentDbInternals.providerInAccount(this, account).then((other) => (other ?? this).execute(sql, arguments: arguments, tag: tag, policy: policy));
    final String? control = _FluentReadOnlySql.transactionControlOf(sql);
    if (control != null) {
      throw FluentLog.raise(
        FluentArgumentException(
          'sql',
          'execute does not run transaction control ($control): the library opens, commits and rolls back the transactions of a connection itself, and a raw $control leaves it in a state it does not know.',
          hint: 'Run the statements inside FluentDb.transaction(() async { ... }); it commits on return and rolls back when the body throws. Nested calls use savepoints on their own.',
        ),
        tag: '$tableName:execute',
      );
    }
    if (_FluentReadOnlySql.isSeveralStatements(sql)) {
      throw FluentLog.raise(
        FluentArgumentException(
          'sql',
          'execute runs one statement: Android and iOS would run only the first of these and report nothing.',
          hint: 'Call execute once per statement, inside FluentDb.transaction(() async { ... }) when they belong together.',
        ),
        tag: '$tableName:execute',
      );
    }
    // Raw SQL may write an expiry into any table of the database: every later read checks it again.
    for (final FluentProvider p in FluentDbInternals.providersOf(dbName)) {
      p.markRawWrite();
    }
    markRawWrite();
    return _run<int>(FluentDbAction.execute, helper: TableHelper(sql: sql, whereArgs: _sqlArgs(arguments)), policy: policy, tag: tag);
  }
}

/// Tells read-only SQL from SQL that writes, for [FluentRead.rawQuery] (the driver offers no read-only check). A token
/// scan that skips string literals, quoted identifiers and comments.
// ignore: avoid_classes_with_only_static_members
abstract final class _FluentReadOnlySql {
  /// PRAGMAs that take an argument in parentheses and only read.
  static const Set<String> _readingWithArgument = {
    'TABLE_INFO', 'TABLE_XINFO', 'TABLE_LIST', 'INDEX_INFO', 'INDEX_XINFO', 'INDEX_LIST', 'FOREIGN_KEY_LIST', 'FOREIGN_KEY_CHECK', 'INTEGRITY_CHECK', 'QUICK_CHECK',
  };

  /// PRAGMAs that change the database or the connection without an argument.
  static const Set<String> _writingWithoutArgument = {'OPTIMIZE', 'INCREMENTAL_VACUUM', 'WAL_CHECKPOINT', 'SHRINK_MEMORY'};

  static const Set<String> _writes = {'INSERT', 'UPDATE', 'DELETE', 'REPLACE'};

  /// Statements that start, end or nest a transaction: the library owns the transaction of a connection.
  static const Set<String> _transactionControl = {'BEGIN', 'COMMIT', 'END', 'ROLLBACK', 'SAVEPOINT', 'RELEASE'};

  /// The transaction-control keyword [sql] starts with (`BEGIN`, `COMMIT`, ...), or `null`. Only the first token
  /// counts, so `CREATE TRIGGER ... BEGIN ... END` and words inside other statements never match.
  static String? transactionControlOf(String sql) {
    final List<String> tokens = _tokens(sql);
    return tokens.isNotEmpty && _transactionControl.contains(tokens.first) ? tokens.first : null;
  }

  /// How [FluentRead.execute] must run [sql]: a `PRAGMA` and an `INSERT` / `UPDATE` / `DELETE` / `REPLACE` with
  /// `RETURNING` return rows, which Android refuses through `rawUpdate`, so they run as a query.
  static bool returnsRows(String sql) {
    final List<String> tokens = _tokens(sql);
    if (tokens.isEmpty) return false;
    return tokens.first == 'PRAGMA' || (_writes.contains(tokens.first) && tokens.contains('RETURNING'));
  }

  /// Whether [sql] holds more than one statement. The Android and iOS plugins run only the first one and report
  /// nothing. A `;` inside the body of a `CREATE TRIGGER` does not count: that statement ends with `; END`.
  static bool isSeveralStatements(String sql) {
    final List<String> tokens = _tokens(sql);
    while (tokens.isNotEmpty && tokens.last == ';') {
      tokens.removeLast();
    }
    int from = 0;
    final int trigger = tokens.indexOf('TRIGGER');
    if (trigger > 0 && trigger < 4 && tokens.sublist(0, trigger).contains('CREATE')) {
      final int end = [for (int i = 1; i < tokens.length; i++) if (tokens[i] == 'END' && tokens[i - 1] == ';') i].firstOrNull ?? -1;
      from = end < 0 ? tokens.length : end; // incomplete: SQLite reports the syntax error
    }
    return tokens.indexOf(';', from) >= 0;
  }

  /// Whether [sql] deletes rows through a `REPLACE` conflict rule, which fires no delete trigger.
  static bool replacesRows(String sql) {
    final List<String> tokens = _tokens(sql);
    for (int i = 0; i < tokens.length; i++) {
      // `replace(...)` is the text function.
      if (tokens[i] == 'REPLACE' && (i + 1 >= tokens.length || tokens[i + 1] != '(')) return true;
    }
    return false;
  }

  /// Why [sql] is not one read-only statement, or `null` when it is.
  static String? whyNotReadOnly(String sql) {
    final List<String> tokens = _tokens(sql);
    while (tokens.isNotEmpty && tokens.last == ';') {
      tokens.removeLast();
    }
    if (tokens.isEmpty) return 'the statement is empty';
    if (tokens.contains(';')) return 'it holds several statements';
    final String first = tokens.first;
    if (first == 'SELECT' || first == 'VALUES') return null;
    if (first == 'WITH') {
      // The statement after the common table expressions decides (their bodies are always SELECTs).
      int depth = 0;
      for (final String t in tokens.skip(1)) {
        if (t == '(') depth++;
        if (t == ')') depth--;
        if (depth != 0) continue;
        if (t == 'SELECT' || t == 'VALUES') return null;
        if (_writes.contains(t)) return 'WITH ... $t changes data';
      }
      return null; // incomplete: SQLite reports the syntax error
    }
    if (first == 'PRAGMA') {
      int i = 1;
      if (tokens.length > i + 2 && tokens[i + 1] == '.') i += 2; // schema.name
      final String name = tokens.length > i ? tokens[i] : '';
      final String? next = tokens.length > i + 1 ? tokens[i + 1] : null;
      if (next == '=') return 'PRAGMA $name = ... changes a setting';
      if (next == '(' && !_readingWithArgument.contains(name)) return 'PRAGMA $name(...) changes a setting or the database';
      if (next == null && _writingWithoutArgument.contains(name)) return 'PRAGMA $name changes the database';
      return null;
    }
    return 'it starts with $first';
  }

  /// Upper-case words, single punctuation characters, `'` for a string literal and `"` for a quoted identifier.
  static List<String> _tokens(String sql) {
    final List<String> tokens = [];
    int i = 0;
    bool isWord(int unit) => (unit >= 65 && unit <= 90) || (unit >= 97 && unit <= 122) || (unit >= 48 && unit <= 57) || unit == 95 || unit == 36 || unit > 127;
    while (i < sql.length) {
      final String c = sql[i];
      final int unit = sql.codeUnitAt(i);
      if (c.trim().isEmpty) {
        i++;
      } else if (c == "'" || c == '"' || c == '`' || c == '[') {
        final int end = sql.indexOf(c == '[' ? ']' : c, i + 1);
        tokens.add(c == "'" ? "'" : '"');
        i = end < 0 ? sql.length : end + 1;
      } else if (c == '-' && i + 1 < sql.length && sql[i + 1] == '-') {
        final int end = sql.indexOf('\n', i);
        i = end < 0 ? sql.length : end + 1;
      } else if (c == '/' && i + 1 < sql.length && sql[i + 1] == '*') {
        final int end = sql.indexOf('*/', i + 2);
        i = end < 0 ? sql.length : end + 2;
      } else if (isWord(unit)) {
        final int start = i;
        while (i < sql.length && isWord(sql.codeUnitAt(i))) {
          i++;
        }
        tokens.add(sql.substring(start, i).toUpperCase());
      } else {
        tokens.add(c);
        i++;
      }
    }
    return tokens;
  }
}
