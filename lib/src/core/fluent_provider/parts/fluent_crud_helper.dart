// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../fluent_provider.dart';

/// Parameters per statement chunk: below SQLite's default limit of 999 bound variables.
const int _maxParamsPerChunk = 900;

/// The most arguments one statement may bind on the oldest SQLite in use (before 3.32: Android 11 and older).
const int _maxStatementParams = 999;

/// The name of the type metadata column (`FluentDbColumn.systemMetadata()`), without building the column each time.
const String _metadataColumn = '_fs_metadata';

/// The last soft-delete stamp handed out (epoch milliseconds), see `_softDeleteStamp`.
int _lastSoftDeleteStamp = 0;

/// A saved row: what happened and its key.
typedef _WrittenRow = (FluentRowOutcome outcome, Object? id);

/// Building blocks shared by the CRUD API: visibility, row writing, soft delete / restore, field updates, errors.
extension _FluentCrudHelper<T extends FluentStorable> on FluentProvider<T> {
  // ---------------------------------------------------------------------------
  // Tasks and filters
  // ---------------------------------------------------------------------------

  /// Dispatches a CRUD task of this table through [FluentDbInternals.executeTask].
  ///
  /// [relations] / [maxDepth] say which relations reads load (`FluentLoad.none` travels as depth 0); [tag] marks the
  /// change events; [committedOnly] reads see committed data only (see `FluentTask.committedOnly`).
  Future<R> _run<R>(
    FluentDbAction action, {
    TableHelper? helper,
    Object? data,
    ExecutionPolicy policy = const ExecutionPolicy(),
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    Object? tag,
    bool committedOnly = false,
  }) {
      // Future.sync: an error while the task is built (a provider that is not registered) fails the Future, it never
      // throws at the call. The task is still queued synchronously, so the call order is kept.
      Future<R> task() => Future.sync(
        () => FluentDbInternals.executeTask<T, R>(
          provider: this,
          task: FluentTask(
            action: action,
            table: tableName,
            dbName: dbName,
            data: data,
            helper: helper,
            policy: policy,
            tag: tag,
            maxDepth: relations == FluentLoad.none ? 0 : math.max(1, maxDepth),
            ignoreLazy: relations == FluentLoad.all,
            committedOnly: committedOnly,
            origin: Zone.current[FluentEngine.originKey],
          ),
        ),
      );
    final FluentOnlineGate? gate = _onlineGate;
    if (gate == null) return task();
    // What the gate reads and writes itself is about live rows; only the call keeps its trash scope.
    final _TrashScope scope = _TrashScope.current;
    if (_onlineReads.contains(action)) return FluentOnlineGate._isLocal ? task() : _TrashScope.live.run(gate.read).then((_) => task());
    if (_onlineWrites.contains(action) && Zone.current[FluentOnlineGate._localKey] == null && Zone.current[FluentEngine.libraryCall] == null) {
      return _TrashScope.live.run(() => gate.write(() => scope.run(task)));
    }
    return task();
  }

  /// SQL expression of the current time in epoch milliseconds: SQLite's clock, or the replaced test clock.
  static String get _sqlNow => FluentClock.isReplaced ? '${FluentClock.millis}' : _sqlNowMs;

  /// SQLite's current time in epoch milliseconds.
  static const String _sqlNowMs = "CAST((julianday('now') - 2440587.5) * 86400000 AS INTEGER)";

  /// The version columns of a `FluentSyncable` provider, or `null`.
  ({String version, String synced, String changed, String mark})? get _syncColumns {
    final FluentProvider<T> self = this;
    if (self is! FluentSyncable) return null;
    final FluentSyncable sync = self as FluentSyncable;
    return (version: sync.syncVersionColumn, synced: sync.syncedVersionColumn, changed: sync.syncChangedAtColumn, mark: sync.syncMarkColumn);
  }

  /// The bits of a `sync_mark`: 48, a number short enough for a key and exact everywhere.
  static const int _markMask = 0xFFFFFFFFFFFF;
  static final math.Random _markRandom = math.Random();

  /// The mark of a row inserted here (an update makes its own in SQL).
  static int _newMark() => (_markRandom.nextInt(1 << 24) << 24) | _markRandom.nextInt(1 << 24);

  /// SQL assignments keeping the sync versions: a local change raises `sync_version`; a change received from the
  /// server ([synced]) marks the row synced. Empty for providers without sync.
  ///
  /// A local change also sets `sync_changed_at` when the row had nothing waiting (SQLite reads the old values for every
  /// assignment of one `UPDATE`): the time the oldest unsent change was made, in the same statement. A row the server
  /// refused (a negative time) starts anew with the change.
  /// It also sets a new `sync_mark` (a random number per row): the idempotency key of this change and no other, also when
  /// an older copy of the file was put back and the versions count again from there.
  /// A change received from the server takes the mark of a full load away: the row was received ([FluentFullLoad]).
  List<String> _versionSet({required bool synced}) {
    final ({String version, String synced, String changed, String mark})? c = _syncColumns;
    if (c == null) return const [];
    final String v = c.version.quotedIdentifier;
    final String s = c.synced.quotedIdentifier;
    final String at = c.changed.quotedIdentifier;
    final String mark = c.mark.quotedIdentifier;
    return synced ? ['$s = $v', '$mark = NULLIF($mark, $_unseenMark)'] : ['$at = CASE WHEN $v > $s AND $at >= 0 THEN $at ELSE $_sqlNow END', '$v = $v + 1', '$mark = random() & $_markMask'];
  }

  /// `UPDATE` of [set] (+ [extra] SQL assignments, e.g. [FluentUpdate]s) on the rows matching [where].
  (String, List<Object?>) _updateSql(Map<String, Object?> set, FluentFilter where, List<String> extra) {
    final List<String> parts = [for (final String k in set.keys) '${k.quotedIdentifier} = ?', ...extra];
    final String condition = where.whereClause.isEmpty ? '' : ' WHERE ${where.whereClause}';
    return ('UPDATE ${tableName.quotedIdentifier} SET ${parts.join(', ')}$condition', [...set.values, ...?_sqlArgs(where.whereArgs)]);
  }

  /// Called inside a write transaction, before it commits, by every local write that leaves something to send (rows of
  /// a synced table, deletions, outbox entries): see [FluentLifecycleHooks.beforeUnsent]. No cost without a hook.
  Future<void> _announceUnsent() async => FluentLifecycleHooks.beforeUnsent?.call(dbName);

  /// Whether a local write of this table is captured for the sync outbox now (event routes).
  bool get _capturesWrites => _eventCaptures[this] != null && (_captureDepth[this] ?? 0) == 0;

  /// Updates [set] (and the [computed] SQL assignments) on the rows matching [where], keeping the sync versions (see
  /// [_versionSet]). [kept]: the caller kept the server version of the rows already ([FluentServerRows]).
  Future<int> _setRows(DatabaseExecutor ex, Map<String, Object?> set, FluentFilter where, {bool synced = false, List<String> computed = const [], bool kept = false}) async {
    if (!synced && _capturesWrites) return _capturing(ex, where, () => _setRows(ex, set, where, computed: computed, kept: kept));
    if (!synced && _syncColumns != null) await _announceUnsent();
    if (!synced && !kept && _keepsServer) await _keepBefore(ex, where);
    if (FluentProviderInternals.pagedReadsOn) _learnRowSizes([set], whole: false);
    final List<String> extra = [...computed, ..._versionSet(synced: synced)];
    Future<int> update(FluentFilter rows) {
      if (extra.isEmpty) return ex.update(tableName.quotedIdentifier, set.quotedKeys, where: _clause(rows), whereArgs: _args(rows));
      final (String sql, List<Object?> args) = _updateSql(set, rows, extra);
      return ex.rawUpdate(sql, args);
    }

    // Many columns plus a long list in the filter pass the argument limit of old SQLite together: the keys are read
    // first and the rows updated in chunks (the same rows: this runs in the write's transaction).
    if (_setsInOneStatement(set, where, computed, synced: synced)) return update(where);
    final List<Object> keys = await _keysWhere(ex, where);
    final int step = keysPerChunk(math.min(_maxParamsPerChunk, _maxStatementParams - _assigned(set, extra)));
    int total = 0;
    for (int i = 0; i < keys.length; i += step) {
      total += await update(_keysFilterOf(keys.sublist(i, math.min(i + step, keys.length)), stored: true));
    }
    return total;
  }

  /// Arguments the assignments of an update bind.
  static int _assigned(Map<String, Object?> set, List<String> extra) => set.length + extra.fold(0, (n, part) => n + '?'.allMatches(part).length);

  /// Whether [_setRows] writes with one `UPDATE` (its arguments fit the limit of old SQLite, or no chunking helps).
  bool _setsInOneStatement(Map<String, Object?> set, FluentFilter where, List<String> computed, {bool synced = false}) {
    final int assigned = _assigned(set, [...computed, ..._versionSet(synced: synced)]);
    return assigned + where.whereArgs.length <= _maxStatementParams || assigned >= _maxStatementParams;
  }

  /// The one `UPDATE` of [_setRows] added to [batch]; its result is the number of rows changed.
  void _addSet(Batch batch, Map<String, Object?> set, FluentFilter where, List<String> computed) {
    if (FluentProviderInternals.pagedReadsOn) _learnRowSizes([set], whole: false);
    final List<String> extra = [...computed, ..._versionSet(synced: false)];
    if (extra.isEmpty) {
      batch.update(tableName.quotedIdentifier, set.quotedKeys, where: _clause(where), whereArgs: _args(where));
      return;
    }
    final (String sql, List<Object?> args) = _updateSql(set, where, extra);
    batch.rawUpdate(sql, args);
  }

  /// The current time as stored in timestamp columns (epoch milliseconds).
  static int _now() => FluentClock.now().millisecondsSinceEpoch;

  /// The rows reads see: not soft-deleted (any with [includeDeleted], only soft-deleted with [deletedOnly]) and
  /// not expired (unless [includeExpired]).
  FluentFilter _visibility({bool includeExpired = false, bool? deletedOnly, bool? includeDeleted}) {
    final _TrashScope scope = _TrashScope.current;
    deletedOnly ??= scope == _TrashScope.only;
    includeDeleted ??= scope == _TrashScope.all;
    if (deletedOnly) includeExpired = true; // the trash shows everything that was deleted
    FluentFilter filter = FluentFilter.empty;
    final String? deleted = _softDeleteColumn;
    if (deleted != null && !includeDeleted) filter = deletedOnly ? FluentFilter.isNotNull(deleted.quotedIdentifier) : FluentFilter.isNull(deleted.quotedIdentifier);
    if (!includeExpired && _mayExpire) {
      // "Now" is evaluated by SQLite when the query runs (not when it is queued), and identical reads keep identical
      // SQL, so the engine can still answer them with one query.
      final String expiry = _expiryColumn.quotedIdentifier;
      filter = filter.and(FluentFilter('$expiry IS NULL OR $expiry > $_sqlNow'));
    }
    return filter;
  }

  /// One term of `orderBy`: a column (plain, quoted — `""` escapes a quote inside — or `table.column`) or a function of one, optionally with
  /// `COLLATE`, `ASC` / `DESC` and `NULLS FIRST` / `LAST`.
  static final RegExp _orderTerm = RegExp(
    r'^\s*(?:[A-Za-z_]\w*\(\s*(?:(?:"(?:[^"]|"")+"|[A-Za-z_]\w*)(?:\.(?:"(?:[^"]|"")+"|[A-Za-z_]\w*))?)?\s*\)|(?:"(?:[^"]|"")+"|[A-Za-z_]\w*)(?:\.(?:"(?:[^"]|"")+"|[A-Za-z_]\w*))?)'
    r'(?:\s+COLLATE\s+\w+)?(?:\s+(?:ASC|DESC))?(?:\s+NULLS\s+(?:FIRST|LAST))?\s*$',
    caseSensitive: false,
  );

  /// [orderBy] when it only orders by columns; anything else (sub-queries, comments, `;`) is refused, so a sort
  /// order taken from user input can never run SQL of its own.
  String? _checkedOrderBy(String? orderBy) {
    if (orderBy == null || orderBy.trim().isEmpty) return orderBy;
    if (_splitOrderTerms(orderBy).every(_orderTerm.hasMatch)) return orderBy;
    throw FluentLog.raise(
      FluentArgumentException(
        'orderBy',
        'orderBy of "$tableName" may only name columns (with ASC / DESC, COLLATE, NULLS FIRST / LAST).',
        hint: "Order by columns, e.g. orderBy: 'created_at DESC, id'. Never pass user input as SQL: map the choice to a "
            "column name (switch (sort) { 'new' => 'created_at DESC', ... }). For anything else use rawQuery."
            "${_unquotedNameHint(orderBy, 'orderBy')}",
      ),
      tag: '$tableName:orderBy',
    );
  }

  static final RegExp _orderWords = RegExp(r'^(.*?)(\s+COLLATE\s+\w+)?(?:\s+(ASC|DESC))?(?:\s+NULLS\s+(FIRST|LAST))?$', caseSensitive: false, dotAll: true);

  /// The parts of one [term] of an order: the ordered `value`, its `COLLATE` words (with the space before them, or
  /// empty), the direction and the place of `NULL` (`null`: not said).
  static ({String value, String collate, bool descending, bool? nullsFirst}) _parseOrderTerm(String term) {
    final RegExpMatch m = _orderWords.firstMatch(term.trim())!; // every group is optional: it always matches
    return (value: m[1]!, collate: m[2] ?? '', descending: m[3]?.toUpperCase() == 'DESC', nullsFirst: m[4] == null ? null : m[4]!.toUpperCase() == 'FIRST');
  }

  /// [orderBy] as the SQLite of this device takes it: before 3.30 (Android 11 and older) there is no
  /// `NULLS FIRST` / `LAST`. SQLite sorts `NULL` first, so the default place only loses the words and the other one
  /// orders by `x IS [NOT] NULL` first.
  static String? _portableOrder(String? orderBy) {
    if (orderBy == null || !orderBy.toUpperCase().contains('NULLS') || fluentSqliteAtLeast(30)) return orderBy;
    return _splitOrderTerms(orderBy).map((term) {
      final (:String value, :String collate, :bool descending, :bool? nullsFirst) = _parseOrderTerm(term);
      if (nullsFirst == null) return term.trim();
      final String plain = '$value$collate${descending ? ' DESC' : ''}';
      return nullsFirst != descending ? plain : '$value IS ${nullsFirst ? 'NOT ' : ''}NULL, $plain';
    }).join(', ');
  }

  /// A hint line when a term of [orderBy] looks like a column name with a space or dash that is not quoted.
  static String _unquotedNameHint(String orderBy, String argument) {
    for (final String term in _splitOrderTerms(orderBy)) {
      final String name = _parseOrderTerm(term).value;
      if (!name.startsWith('"') && RegExp(r'^[\p{L}_][\p{L}\p{N}_]*[ -][\p{L}\p{N}_ -]*$', unicode: true).hasMatch(name)) {
        return " A column name with a space or dash must be quoted: $argument: '\"$name\"'.";
      }
    }
    return '';
  }

  /// Splits [orderBy] at the commas outside quoted names.
  static List<String> _splitOrderTerms(String orderBy) {
    final List<String> terms = [];
    final StringBuffer term = StringBuffer();
    bool quoted = false;
    for (final int unit in orderBy.codeUnits) {
      final String c = String.fromCharCode(unit);
      if (c == '"') quoted = !quoted;
      if (c == ',' && !quoted) {
        terms.add(term.toString());
        term.clear();
      } else {
        term.write(c);
      }
    }
    terms.add(term.toString());
    return terms;
  }

  /// [where] narrowed by [scope] (both optional).
  FluentFilter _scoped(FluentFilter? where, FluentFilter scope) => (where ?? FluentFilter.empty).and(scope);

  /// A [TableHelper] carrying [filter] as `where` / `whereArgs` (none for an empty filter).
  TableHelper _helperFor(
    FluentFilter filter, {
    String? orderBy,
    int? limit,
    int? offset,
    Map<String, dynamic>? dataMap,
    Object? value,
    String? shape,
    List<String>? columns,
    bool distinct = false,
  }) => TableHelper(
    where: filter.whereClause.isEmpty ? null : filter.whereClause,
    whereArgs: filter.whereClause.isEmpty ? null : _sqlArgs(filter.whereArgs),
    orderBy: orderBy,
    limit: limit,
    offset: offset,
    dataMap: dataMap,
    value: value,
    shape: shape,
    columns: columns,
    distinct: distinct,
    deferred: filter.deferred.isEmpty ? null : filter.deferred,
  );

  /// The cost-model shape of a read: the caller's [where] plus the visibility flags.
  String _shape(FluentFilter? where, {bool includeExpired = false}) {
    final _TrashScope scope = _TrashScope.current;
    return [where?.description ?? '', if (scope == _TrashScope.only) '[trash]', if (scope == _TrashScope.all) '[+deleted]', if (includeExpired) '[+expired]'].where((p) => p.isNotEmpty).join(' ');
  }

  /// [columns] checked against the table (user columns only); an unknown one fails with the list of valid ones.
  List<String> _checkColumns(List<String> columns, String call) {
    final Set<String> known = {for (final FluentDbColumn c in getFullSchema) if (!FluentProvider._isInternalColumn(c.name)) c.name};
    if (columns.isEmpty) {
      throw FluentLog.raise(FluentArgumentException('columns', '$call on "$tableName" got an empty column list.', hint: 'Pass the columns to read, or leave columns out to read all of them.'), tag: '$tableName:$call');
    }
    for (final String column in columns) {
      if (!known.contains(column)) {
        throw FluentLog.raise(
          FluentArgumentException('columns', '$call: "$tableName" has no column "$column".', hint: 'Columns of "$tableName": ${known.join(', ')}. Use stored column names (as in buildJson), not Dart field names.'),
          tag: '$tableName:$call',
        );
      }
    }
    return columns;
  }

  /// Stored [rows] as maps of Dart values, without internal columns (see `findMaps`).
  List<Map<String, dynamic>> _decodeMaps(List<Map<String, dynamic>> rows) {
    final List<_MappingWarning> warnings = [];
    final List<Map<String, dynamic>> maps = [for (final Map<String, dynamic> row in rows) _plan.decodeRow(row, warnings)];
    _logWarnings(warnings);
    return maps;
  }

  /// The task's filter (`helper.where` / `helper.whereArgs`).
  FluentFilter _taskFilter(FluentTask task) {
    final String? where = task.helper?.where;
    return where == null || where.isEmpty ? FluentFilter.empty : FluentFilter(where, [...?task.helper?.whereArgs]);
  }

  /// Converts Dart values in query arguments (bool, DateTime, enum, ...) to SQLite values: arguments of a
  /// [FluentFilter] ([FluentFilterArgs]) like their column on save (see [_filterValue]), others with the table settings.
  List<Object?>? _sqlArgs(List<Object?>? args) {
    if (args == null || args.isEmpty) return args;
    if (args is FluentFilterArgs) return [for (int i = 0; i < args.raw.length; i++) _filterValue(args.raw[i], args.columnAt(i))];
    if (args.every((a) => a == null || a is String || a is num || a is Uint8List)) return args;
    return [for (final Object? a in args) FluentSqlSanitizer.sanitizeValueOnly(a, _tableConfig)];
  }

  /// Runs [action] for [ids] in chunks that stay below the bound-variable limit. [stored]: [ids] are SQLite values (read
  /// from rows) and are used as they are; otherwise they are Dart values that the key columns convert like on save.
  Future<int> _forKeyChunks(List<Object> ids, Future<int> Function(FluentFilter keys) action, {bool stored = false}) async {
    final int step = keysPerChunk(_maxParamsPerChunk);
    int total = 0;
    for (int i = 0; i < ids.length; i += step) {
      total += await action(_keysFilterOf(ids.sublist(i, math.min(i + step, ids.length)), stored: stored));
    }
    return total;
  }

  /// Keys of the rows matching [where]: the stored values (to put back into filters of this table or its references),
  /// or with [dart] the Dart values (to compare with the keys of models).
  Future<List<Object>> _keysWhere(DatabaseExecutor ex, FluentFilter where, {bool dart = false}) async {
    final List<Map<String, Object?>> rows = await ex.query(tableName.quotedIdentifier, columns: keyColumnNames.toList().quotedAll, where: _clause(where), whereArgs: _args(where));
    return [for (final Map<String, Object?> r in rows) ?(dart ? _dartIdOf(r) : idFromRow(r))];
  }

  static String? _clause(FluentFilter f) => f.whereClause.isEmpty ? null : f.whereClause;

  /// [f]'s arguments as SQLite values (converted per column, see [_sqlArgs]).
  List<Object?>? _args(FluentFilter f) => f.whereClause.isEmpty ? null : _sqlArgs(f.whereArgs);

  static final Expando<({List<FluentDbColumn> schema, Map<String, FluentDbDataType?> types})> _affinityCache = Expando('fluentColumnAffinities');

  /// SQLite's affinity of [column] as one of the types (`integer` also stands for NUMERIC); `null` for BLOB / none.
  static FluentDbDataType? _affinityOf(FluentDbColumn column) {
    if (column.type != FluentDbDataType.custom) return column.type == FluentDbDataType.blob ? null : column.type;
    final String declared = (column.customSql ?? '').trimLeft().toUpperCase();
    final String word = RegExp(r'^[A-Z0-9_]*').stringMatch(declared) ?? '';
    if (word.contains('INT')) return FluentDbDataType.integer;
    if (word.contains('CHAR') || word.contains('CLOB') || word.contains('TEXT')) return FluentDbDataType.text;
    if (word.isEmpty || word.contains('BLOB')) return null;
    if (word.contains('REAL') || word.contains('FLOA') || word.contains('DOUB')) return FluentDbDataType.real;
    return FluentDbDataType.integer; // NUMERIC
  }

  /// [value] as a column of affinity [type] stores it: a tagged text, equal exactly when the stored values are equal.
  /// Tags: `N` null, `S` text, `I` integer, `R` real, `B` bytes (hex).
  static String _storedForm(FluentDbDataType? type, Object? value) {
    if (value == null) return 'N';
    Object v = value;
    if (v is bool) v = v ? 1 : 0;
    if (v is List<int>) return 'B${v.map((b) => b.toRadixString(16).padLeft(2, '0')).join()}';
    if (type == FluentDbDataType.text) return 'S$v';
    // Numeric affinities also convert text that looks like a number; no affinity keeps text as text.
    final num? number = v is num ? v : (v is String && type != null ? _parseNumber(v) : null);
    if (number == null) return 'S$v';
    if (type == FluentDbDataType.real) return 'R${number.toDouble()}';
    if (number is double && !(number.isFinite && number == number.truncateToDouble() && number.abs() < 9.2e18)) return 'R$number';
    return 'I${number.toInt()}';
  }

  /// The number [text] stands for (blanks around it allowed), or `null`.
  static num? _parseNumber(String text) {
    final String t = text.trim();
    if (t.isEmpty) return null;
    final int? whole = int.tryParse(t);
    if (whole != null) return whole;
    final double? real = double.tryParse(t);
    return real != null && real.isFinite ? real : null;
  }

  // ---------------------------------------------------------------------------
  // Field updates
  // ---------------------------------------------------------------------------

  /// Sets [fields] on the rows matching [where]; Dart values are converted like on save.
  ///
  /// Type metadata is kept exact: tags of the updated columns are replaced (rows that already carry metadata are
  /// merged one by one, only where the stored tags change; all others get the new tags in one statement). Key columns
  /// and the columns the library keeps (trash, sync versions, expiry, type metadata, archived columns) throw
  /// [FluentArgumentException].
  Future<int> _updateFields(DatabaseExecutor ex, FluentFilter where, Map<String, Object?> fields) async {
    for (final String k in fields.keys) {
      final String? hint = _libraryColumnHint(k);
      if (hint == null) continue;
      throw FluentLog.raise(
        FluentArgumentException('fields', '"$tableName.$k" is kept by the library and cannot be set with updateById / updateWhere', hint: hint),
        tag: '$tableName:update',
      );
    }
    final List<String> unknown = [for (final String k in fields.keys) if (!tableColumns.contains(k) || keyColumnNames.contains(k)) k];
    if (unknown.isNotEmpty) {
      throw FluentLog.raise(
        FluentArgumentException(
          'fields',
          'unknown or key column(s) ${unknown.join(', ')} in "$tableName"',
          hint: 'Use column names of the table (see the model\'s buildJson). Keys are changed by saving the model under a new key.',
        ),
        tag: '$tableName:update',
      );
    }

    final Map<String, Object?> set = {};
    final Map<String, String> tags = {};
    final List<String> computed = [];
    for (MapEntry<String, Object?> e in fields.entries) {
      final Object? value = e.value;
      if (value is FluentUpdate) {
        if (value.operation == FluentUpdateOperation.now) {
          e = MapEntry(e.key, FluentClock.now()); // stored like every DateTime of the column (format, converter)
        } else {
          computed.add(_computedAssignment(e.key, value));
          continue;
        }
      }
      final FluentConverter<Object?, Object?>? converter = _converters[e.key];
      if (converter != null) {
        final ({Object? value, String? note}) stored = FluentSqlSanitizer.converted(_convert(e.key, e.value, converter, toSql: true), _tableConfig);
        FluentSqlSanitizer.checkStored(stored.value, _numericColumns[e.key], tableName: tableName, key: e.key);
        set[e.key] = stored.value;
        if (stored.note case final String note) FluentTypeCodecs.addNote(tags, e.key, note);
        continue;
      }
      final ({dynamic value, String? metaType, String? note}) result = FluentSqlSanitizer.sanitize(value: e.value, config: _isTimeColumn(e.key) ? const FluentTableConfig() : _tableConfig, tableName: tableName, key: e.key);
      FluentSqlSanitizer.checkStored(result.value, _numericColumns[e.key], tableName: tableName, key: e.key);
      set[e.key] = result.value;
      if (result.metaType != null && result.metaType != _valueKinds[e.key]?.tag) tags[e.key] = result.metaType!;
      if (result.note case final String note) FluentTypeCodecs.addNote(tags, e.key, note);
    }
    if (set.isEmpty && computed.isEmpty) return 0;
    final ({String created, String updated})? times = _timestampColumns;
    if (times != null) set.putIfAbsent(times.updated, _now);

    if (_keepsServer) await _keepBefore(ex, where); // with the tags as they are now
    const String meta = _metadataColumn;
    if (tableColumns.contains(meta)) {
      // Rows whose stored tags change: with new tags every row carrying metadata, otherwise only rows whose tags name
      // an updated column (a text pre-filter on the JSON keys, checked exactly below).
      final Set<String> updated = {...set.keys, ...fields.keys};
      FluentFilter tagged = where.and(FluentFilter.isNotNull(meta.quotedIdentifier));
      // Only a pre-filter, left out where its parameters would pass the limit of old SQLite next to a long list.
      if (tags.isEmpty && where.whereArgs.length + updated.length * 2 <= _maxStatementParams) {
        tagged = tagged.and(updated.expand((k) => [k, FluentTypeCodecs.noteKey(k)]).map((k) => FluentFilter('${meta.quotedIdentifier} LIKE ?', ['%${jsonEncode(k)}:%'])).reduce((a, b) => a.or(b)));
      }
      final List<String> columns = [...keyColumnNames, meta].quotedAll;
      // A plain update (no new tags, no event capture, one statement) goes to SQLite together with this read: one
      // round trip instead of two. The read is first in the batch, so it sees the rows before the update.
      if (tags.isEmpty && !_capturesWrites && !_keepsServer && _setsInOneStatement(set, where, computed)) {
        if (_syncColumns != null) await _announceUnsent();
        final Batch first = ex.batch()..query(tableName.quotedIdentifier, columns: columns, where: tagged.whereClause, whereArgs: _sqlArgs(tagged.whereArgs));
        _addSet(first, set, where, computed);
        final List<Object?> results = await first.commit();
        await _retag(ex, (results.first! as List).cast<Map<String, Object?>>(), updated, tags);
        return results.last! as int;
      }
      final List<Map<String, Object?>> rows = await ex.query(tableName.quotedIdentifier, columns: columns, where: tagged.whereClause, whereArgs: _sqlArgs(tagged.whereArgs));
      await _retag(ex, rows, updated, tags);
      if (tags.isNotEmpty) {
        final FluentFilter untagged = where.and(FluentFilter.isNull(meta.quotedIdentifier));
        await ex.update(tableName.quotedIdentifier, {meta: jsonEncode(tags)}.quotedKeys, where: untagged.whereClause, whereArgs: _sqlArgs(untagged.whereArgs));
      }
    }
    return _setRows(ex, set, where, computed: computed, kept: true);
  }

  /// Writes the type tags of [rows] (key and metadata, as read before the update) with the tags of the [updated]
  /// columns replaced by [tags]; only rows whose stored tags change are written, in one batch.
  Future<void> _retag(DatabaseExecutor ex, List<Map<String, Object?>> rows, Set<String> updated, Map<String, String> tags) async {
    const String meta = _metadataColumn;
    final Batch batch = ex.batch();
    bool changed = false;
    for (final Map<String, Object?> r in rows) {
      final Map<String, Object?> current = _decodeMeta(r[meta]);
      final Map<String, Object?> merged = {...current}
        ..removeWhere((k, _) => updated.contains(FluentTypeCodecs.columnOfKey(k)))
        ..addAll(tags);
      if (mapEquals(merged, current)) continue;
      final FluentFilter byKey = _keyFilterOf(idFromRow(r), stored: true);
      batch.update(tableName.quotedIdentifier, {meta: merged.isEmpty ? null : jsonEncode(merged)}.quotedKeys, where: byKey.whereClause, whereArgs: _sqlArgs(byKey.whereArgs));
      changed = true;
    }
    if (changed) await batch.commit(noResult: true);
  }

  /// Converts soft-delete stamps stored as ISO text (`iso8601` tables before 2.0.0-dev.2, 1.x, or a cascade from
  /// such a table) to epoch milliseconds, so filters, cursors and the order on the column see one form. Runs in the
  /// schema sync of the table (the stamp format is part of its fingerprint, so an older database is converted once).
  ///
  /// The text is read the way Dart wrote it (`DateTime.parse`: local time without an offset), so stamps that were
  /// equal stay equal and restore still finds the children deleted together with their owner. Only the stamp
  /// changes: sync versions are kept (no change for the server). Text that is no date is left as it is (the row
  /// stays in the trash; the purge matches text stamps too). Reported as an autoFix issue.
  Future<void> _adoptMillisStamps(DatabaseExecutor ex) async {
    final String? column = _softDeleteColumn;
    if (column == null) return;
    final String c = column.quotedIdentifier;
    final List<Map<String, Object?>> rows = await ex.query(tableName.quotedIdentifier, columns: [...keyColumnNames, column].quotedAll, where: "typeof($c) = 'text'");
    if (rows.isEmpty) return;
    final Batch batch = ex.batch();
    int converted = 0;
    for (final Map<String, Object?> r in rows) {
      final Object? id = idFromRow(r);
      final DateTime? at = DateTime.tryParse((r[column]! as String).trim());
      if (id == null || at == null) continue;
      final FluentFilter byKey = _keyFilterOf(id, stored: true);
      batch.update(tableName.quotedIdentifier, {column: at.millisecondsSinceEpoch}.quotedKeys, where: byKey.whereClause, whereArgs: _sqlArgs(byKey.whereArgs));
      converted++;
    }
    if (converted > 0) await batch.commit(noResult: true);
    final int kept = rows.length - converted;
    FluentLog.issue(
      FluentIssueKind.storedFormatAdopted,
      'Soft-delete stamps of "$tableName" stored as ISO text were converted to epoch milliseconds: $converted row(s)'
      "${kept == 0 ? '' : ', $kept stamp(s) that are no date were left as they are'}.",
      table: tableName,
      subject: column,
      tag: '$tableName:schema',
      hint: 'Nothing to do: the trash keeps its rows and dates. The soft-delete column always holds epoch milliseconds now, '
          'so filters and findPage on "$column" work with DateTime values in every table.',
      context: {'converted': converted, 'kept': kept},
    );
  }

  static String _constraintDetail(String text) {
    final RegExpMatch? m = RegExp(r'constraint failed: ([^,)\n"]+)').firstMatch(text);
    return m?.group(1)?.trim() ?? 'see the original error';
  }

  /// Runs a write in the open transaction (or a new one) and maps SQLite errors to typed exceptions.
  Future<R> _write<R>(String operation, Future<R> Function(Transaction txn) action) async {
    try {
      return await _runInTransaction(action);
    } on DatabaseException catch (e, s) {
      throw _sqlError(e, s, operation);
    }
  }

  bool? _keepMissingOverride(FluentTask task) => switch (task.helper?.syncMode) {
    FluentRelationSyncMode.preserveLocal => true,
    FluentRelationSyncMode.replace => false,
    null => null,
  };
}

/// A batch of row writes that is sent in slices when it is long: after one frame budget of building statements the
/// operations so far are committed (inside the same transaction) and the event loop runs, so the UI isolate neither
/// builds nor encodes 100 000 operations in one block (an 800 ms freeze on a phone). A short batch is one commit.
class _SlicedBatch {
  _SlicedBatch(FluentConfig config, this._ex, int rows, {required this.keepResults}) : _sliced = config.sliceAfterRows > 0 && rows >= config.sliceAfterRows {
    if (_sliced) _budget = FluentTuner().frameBudget(config).inMicroseconds;
  }

  final DatabaseExecutor _ex;

  /// Whether the result of every operation is wanted (updated row counts, inserted row ids).
  final bool keepResults;
  final bool _sliced;
  int _budget = 0;
  final Stopwatch _work = Stopwatch()..start();
  int _sliceStart = 0;
  int _sliceBytes = 0;
  late int _byteLimit = FluentProviderInternals.sliceBytes;
  late Batch batch = _ex.batch();

  /// Operations added to [batch] since it was last sent (a slice that closed on the last operation leaves none).
  int _pending = 0;
  final List<Object?> _results = [];

  /// Call after adding an operation with the arguments [args] to [batch]: sends the operations so far and lets the event
  /// loop run when this slice used up its time budget, or when its arguments passed [FluentProviderInternals.sliceBytes]
  /// (the hand-over to sqflite grows with the bytes: wide rows are a long block although building them took no time).
  /// A slice that took longer than three budgets to send halves the byte limit of the rest of this batch (down to 16 KB).
  Future<void> step(List<Object?> args) async {
    _pending++;
    if (!_sliced) return;
    for (final Object? a in args) {
      _sliceBytes += a is String ? _utf8Bytes(a) : (a is List<int> ? a.length : 8);
    }
    if (_work.elapsedMicroseconds - _sliceStart < _budget && _sliceBytes < _byteLimit) return;
    final int sent = _work.elapsedMicroseconds;
    await _flush();
    if (_work.elapsedMicroseconds - sent > _budget * 3) _byteLimit = math.max(16 << 10, _byteLimit ~/ 2);
    await Future<void>.delayed(Duration.zero); // let the UI render a frame
    _sliceStart = _work.elapsedMicroseconds;
  }

  /// About the UTF-8 bytes of [text] (what the hand-over to SQLite carries), without encoding it. The first
  /// [_sampledUnits] UTF-16 code units are counted (ASCII 1 byte, up to U+07FF 2, any other unit 3, so a surrogate
  /// pair is 6 instead of 4: an upper bound); a longer text is extrapolated from them. Exact for short values,
  /// a cheap estimate for long ones: Cyrillic text counts twice its length, CJK three times, ASCII once.
  static int _utf8Bytes(String text) {
    final int sampled = math.min(text.length, _sampledUnits);
    int bytes = sampled;
    for (int i = 0; i < sampled; i++) {
      final int unit = text.codeUnitAt(i);
      if (unit >= 0x80) bytes += unit >= 0x800 ? 2 : 1;
    }
    return sampled == text.length ? bytes : text.length * bytes ~/ sampled;
  }

  /// The code units [_utf8Bytes] counts before it extrapolates.
  static const int _sampledUnits = 64;

  Future<void> _flush() async {
    final List<Object?> done = await batch.commit(noResult: !keepResults);
    FluentProviderInternals.batchSlices++;
    _sliceBytes = 0;
    _pending = 0;
    if (keepResults) _results.addAll(done);
    batch = _ex.batch();
  }

  /// Sends the rest (nothing when the last slice already sent every operation); the results of all operations in
  /// order (empty when [keepResults] is false).
  Future<List<Object?>> commit() async {
    if (_pending > 0) await _flush();
    return _results;
  }
}

/// The last statement built for a batch of row writes: rows with the same columns (and condition) reuse it.
class _StatementCache {
  /// The condition of a live row matched by non-null values (the same SQL for every such row).
  String? matchClause;

  List<String>? _keys;
  List<String>? _extra;
  String? _where;
  String? _sql;

  /// The `UPDATE` for [keys] / [extra] / [where]: the last one when they are the same, else [build]'s.
  String update(Iterable<String> keys, List<String> extra, String where, String Function() build) {
    final List<String> k = keys.toList(growable: false);
    if (_sql != null && _where == where && listEquals(_keys, k) && listEquals(_extra, extra)) return _sql!;
    _keys = k;
    _extra = extra;
    _where = where;
    return _sql = build();
  }

  /// The `INSERT` for [keys]: the last one when they are the same, else [build]'s.
  String insert(Iterable<String> keys, String Function() build) {
    final List<String> k = keys.toList(growable: false);
    if (_sql != null && listEquals(_keys, k)) return _sql!;
    _keys = k;
    return _sql = build();
  }
}
