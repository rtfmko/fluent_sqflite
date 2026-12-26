// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:io' show Directory, File, FileMode, FileSystemException, Platform, RandomAccessFile;
import 'dart:math' as math;
import 'dart:typed_data' show BytesBuilder;

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' show basename, join;
import 'package:sqflite/sqflite.dart';

import '../../accounts/fluent_account_ids.dart';
import '../../accounts/fluent_account_move.dart';
import '../../exceptions/exceptions.dart';
import '../../interfaces/interfaces.dart';
import '../../models/models.dart';
import '../../relations/relations.dart';
import '../../single/single.dart';
import '../../soft_delete/soft_delete.dart';
import '../../sync/sync.dart';
import '../../timestamps/timestamps.dart';
import '../../utils/utils.dart';
import '../core.dart';
import '../fluent_sqflite_internal.dart';
import '../utils/utils.dart';

part 'parts/crud/fluent_aggregate.dart';
part 'parts/crud/fluent_big_rows.dart';
part 'parts/crud/fluent_execute_crud.dart';
part 'parts/crud/fluent_paged_reads.dart';
part 'parts/crud/fluent_read.dart';
part 'parts/crud/fluent_remove.dart';
part 'parts/crud/fluent_trash.dart';
part 'parts/crud/fluent_watch.dart';
part 'parts/crud/fluent_write.dart';
part 'parts/fluent_account_move.dart';
part 'parts/fluent_crud_helper.dart';
part 'parts/fluent_mapper.dart';
part 'parts/fluent_name_check.dart';
part 'parts/fluent_row_mapping.dart';
part 'parts/fluent_single_rows.dart';
part 'parts/fluent_schema.dart';
part 'parts/fluent_value_lists.dart';
part 'parts/relations/fluent_relation_filter.dart';
part 'parts/relations/fluent_legacy_names.dart';
part 'parts/relations/fluent_relation_graph.dart';
part 'parts/relations/fluent_relation_migration.dart';
part 'parts/schema/fluent_full_text.dart';
part 'parts/schema/fluent_schema_sync.dart';
part 'parts/relations/fluent_relation_reader.dart';
part 'parts/relations/fluent_relation_ops.dart';
part 'parts/relations/fluent_relation_writer.dart';
part 'parts/fluent_watch_remote.dart';
part 'parts/sync/fluent_fetch_log.dart';
part 'parts/sync/fluent_files.dart';
part 'parts/sync/fluent_full_load.dart';
part 'parts/sync/fluent_load_watch.dart';
part 'parts/sync/fluent_sync_core.dart';
part 'parts/sync/fluent_outbox.dart';
part 'parts/sync/fluent_early_changes.dart';
part 'parts/sync/fluent_parent_waits.dart';
part 'parts/sync/fluent_row_versions.dart';
part 'parts/sync/fluent_server_rows.dart';
part 'parts/schema/fluent_schema_model.dart';
part 'parts/schema/fluent_schema_apply.dart';
part 'parts/schema/fluent_schema_rebuild.dart';
part 'parts/schema/fluent_time_units.dart';
part 'parts/relations/fluent_relation_link.dart';
part 'parts/relations/fluent_relation_schema.dart';
part 'parts/fluent_crud_write_rows.dart';
part 'parts/fluent_crud_delete.dart';
part 'parts/fluent_crud_errors.dart';
part 'parts/sync/fluent_sync_rows.dart';

/// The data access object of one table: every read, write, delete, watch and sync call for the models [T].
///
/// A subclass names the model's table ([tableName]), gives a [modelSample] (the schema is read from its
/// `tableSchema` / `buildJson`) and builds models from rows ([fromJson]). Register it in a `FluentGroup` and
/// `await FluentDb.init(...)` before the first call; the table is created and migrated from the model.
///
/// Calls run on the engine queue of the database (writes in call order, reads may be reordered by priority) and join
/// the open transaction of `FluentDb.transaction` when there is one. Reads hide soft-deleted and expired rows; models
/// with [FluentRelations] load and save their relations. The same calls exist as `FluentDb.*<T>` statics.
///
/// **Example:**
/// ```dart
/// class NoteProvider extends FluentProvider<Note> {
///   @override
///   String get tableName => 'notes';
///
///   @override
///   Note get modelSample => Note(title: '');
///
///   @override
///   Note fromJson(Map<String, dynamic> json) => Note(id: json['id'] as int?, title: json['title'] as String);
/// }
///
/// final NoteProvider notes = NoteProvider();
/// await FluentDb.init([FluentGroup(dbKey: FluentDbKey('app'), providerList: [notes])]);
/// final List<Note> recent = await notes.find(orderBy: 'id DESC', limit: 20);
/// ```
///
/// See also:
/// * [FluentStorable], for the model side (schema, migrations, table settings).
/// * [FluentDb], for initialization, transactions and the static call variants.
abstract class FluentProvider<T extends FluentStorable> {
  /// A provider without a subclass: the table [table] of the model [sample] (its schema, as [modelSample]), with
  /// [fromJson] building models from rows (a constructor such as `Note.fromJson`, or a function).
  ///
  /// ```dart
  /// final FluentProvider<Note> notes = FluentProvider<Note>.table('notes', sample: Note(title: ''), fromJson: Note.fromJson);
  /// final FluentProvider<Note> archive = FluentProvider<Note>.table('archived_notes', sample: Note(title: ''), fromJson: Note.fromJson);
  /// ```
  ///
  /// With one model in several tables, keep the providers, or pick one with `FluentDb.providerOf<Note>(table: ...)`.
  /// Mixins of the provider side ([FluentSyncable]) need a subclass.
  factory FluentProvider.table(String table, {required T sample, required T Function(Map<String, dynamic> json) fromJson, ExecutionPolicy policy}) = _FluentTableProvider<T>;

  /// One column with a direction, as findPage takes it in `orderBy`.
  static final RegExp _pageOrder = RegExp(r'^\s*(?:"((?:[^"]|"")+)"|(\w+))\s+(ASC|DESC)\s*$', caseSensitive: false);

  /// The table settings of the model (`FluentStorable.tableConfig`), read once.
  late final FluentTableConfig _tableConfig = modelSample.tableConfig;

  /// Columns that identify a row on the server (`FluentTableConfig.serverKey`, else the primary key).
  late final List<String> _serverKey = _checkedServerKey();

  List<String> _checkedServerKey() {
    final List<String>? wanted = _tableConfig.serverKey;
    if (wanted == null || wanted.isEmpty) return keyColumnNames.toList();
    final List<String> unknown = [for (final String c in wanted) if (!tableColumns.contains(c)) c];
    if (unknown.isEmpty) return List.unmodifiable(wanted);
    FluentLog.issue(
      FluentIssueKind.serverKeyIgnored,
      'serverKey of "$tableName" names unknown column(s) ${unknown.join(', ')}; rows are matched with the server by the primary key.',
      table: tableName,
      tag: '$tableName:sync',
      hint: 'List columns of $modelType.tableSchema in FluentTableConfig(serverKey: [...]), e.g. a unique "server_id".',
    );
    return keyColumnNames.toList();
  }

  /// The column with the server's version of a row (`FluentTableConfig.serverVersion`), or `null`.
  late final String? _serverVersion = _checkedServerVersion();

  String? _checkedServerVersion() {
    final String? wanted = _tableConfig.serverVersion;
    if (wanted == null || _syncColumns == null) return null;
    final FluentDbColumn? column = getFullSchema.where((c) => c.name == wanted).firstOrNull;
    final String? wrong = column == null
        ? 'is no column of the table'
        : !_isDataColumn(wanted)
        ? 'is a key or a column the library writes itself'
        : column.isNotNull
        ? 'cannot be empty (NOT NULL)'
        : column.type == FluentDbDataType.blob
        ? 'holds bytes'
        : null;
    if (wrong == null) return wanted;
    FluentLog.issue(
      FluentIssueKind.serverVersionIgnored,
      'serverVersion of "$tableName" is ignored: "$wanted" $wrong. The server is not told which version a change was made from.',
      table: tableName,
      tag: '$tableName:sync',
      hint: 'Name a nullable text or number column of $modelType that only the server sets, e.g. "rev" for a field int? rev.',
    );
    return null;
  }

  /// The global settings of the space this provider's database belongs to (`FluentConfig`).
  FluentConfig get _globalConfig => FluentEngine().configFor(_dbName ?? '');

  /// How long rows of this table stay in the trash: table → database → global setting.
  /// A negative value (it would purge the whole trash at once) is skipped with a `configFallback` warning.
  Duration get _trashRetention {
    final List<(String, Duration?)> levels = [
      ('FluentTableConfig', _tableConfig.trashRetention),
      ('FluentDbConfig', FluentEngine().dbConfig(dbName)?.trashRetention),
      ('FluentConfig', _globalConfig.trashRetention),
    ];
    for (final (String level, Duration? value) in levels) {
      if (value == null) continue;
      if (!value.isNegative) return value;
      FluentLog.issue(
        FluentIssueKind.configFallback,
        '$level.trashRetention of "$tableName" is negative; it would purge the whole trash at once, so the next level (default 7 days) is used.',
        database: dbName,
        table: tableName,
        subject: 'trashRetention',
        tag: '$tableName:config',
        hint: 'Use a positive Duration; Duration.zero purges the trash at the next maintenance on purpose.',
      );
    }
    return const Duration(days: 7);
  }

  /// The default execution policy of this table's calls: what a call's `policy:` leaves unset is taken from here, then
  /// from `FluentConfig.defaultPolicy` (call → provider → global).
  ///
  /// ```dart
  /// @override
  /// ExecutionPolicy get policy => ExecutionPolicy.fresh; // every read of this table runs its own query
  /// ```
  ExecutionPolicy get policy => const ExecutionPolicy();

  /// The unique identifier for the database instance this provider belongs to.
  String? _dbName;

  /// The account whose database this provider belongs to; kept after it closed, so a stream follows a reopened one.
  String? _ownerAccount;

  /// Set while the table is online only (`FluentTableMode.onlineOnly`): its reads and writes go through it.
  FluentOnlineGate? _onlineGate;

  /// The underlying SQLite [Database] connection.
  Database? _db;

  /// How rows of this table become models (built from the schema, reset when it changes).
  _FluentRowPlan<T>? _rowPlan;

  /// The size of this table's rows as far as known, for reads in pages on phones (`_FluentPagedReads`).
  final _FluentRowSizes _rowSizes = _FluentRowSizes();

  // Built here (not in an extension): the plan needs the provider's real model type, extensions only see the static one.
  _FluentRowPlan<T> get _plan => _rowPlan ??= _FluentRowPlan<T>(
    table: tableName,
    modelName: modelType.toString(),
    kinds: {for (final MapEntry<String, FluentValueKind> e in _valueKinds.entries) e.key: e.value.tag},
    converters: _converters,
    enumValues: modelSample.enumValues,
    linkNames: [for (final FluentRelationLink link in _links) link.name],
    factory: fromJson,
    hidden: _hiddenColumns,
    micros: _microsecondColumns,
  );

  /// Columns of the library's own bookkeeping that `fromJson` never receives: the expiry and the sync versions.
  Set<String> get _hiddenColumns {
    final ({String version, String synced, String changed, String mark})? sync = _syncColumns;
    return {_expiryColumn, if (sync != null) ...[sync.version, sync.synced, sync.changed, sync.mark]};
  }

  /// A sample instance of the model [T]: its schema, settings, relations and mixins describe the table. Read once
  /// per fact (it may build a new instance on every access); the values of its fields do not matter.
  T get modelSample;

  /// The model type (cached: [modelSample] builds a new instance on every access).
  late final Type _modelType = modelSample.runtimeType;

  /// For relations found in `buildJson`: whether [value] is one model of this provider ([list]: a list of them).
  /// A generic type test, so it works with obfuscated builds.
  bool _stores(Object? value, {required bool list}) => list ? value is Iterable<T> : value is T;

  /// The relation for the `buildJson` field [name] that holds models of this provider; its kind is decided by the graph.
  FluentRelation<FluentStorable, T> _foundRelation(String name) =>
      FluentRelation<FluentStorable, T>(name: name, type: FluentRelationType.auto, select: (parent) => parent.buildJson()[name]);

  // Facts of the model the hot paths need, read once ([modelSample] builds a new model on every access).

  /// The column of the row's expiry (`FluentStorable.expiryColumn`).
  late final String _expiryColumn = modelSample.expiryColumn;

  /// Whether rows of the table may carry an expiry (`timeToLive`): reads hide expired rows only then. `true` until
  /// the start looked ([FluentProviderInternals.detectExpiringRows], one probe of the partial expiry index); set again
  /// by every write of a row with an expiry and by raw SQL ([execute]). Without it every read of a table that never
  /// uses `timeToLive` paid `expiry IS NULL OR expiry > now`, which no index serves: a `count()` read every row.
  bool _mayExpire = true;

  /// Whether the trash of the table may hold rows (soft delete): a save looks for its keys in the trash only then. Same
  /// life as [_mayExpire]: looked at by the start (one probe of the partial trash index), set again by every soft
  /// delete ([_softDeleteWhere], cascades and sync included) and by raw SQL. Saves on a table with an empty trash
  /// skip one query each.
  bool _mayHaveTrash = true;

  /// Whether the table holds one object ([FluentSingle]).
  late final bool _single = this is FluentSingle;

  /// The soft-delete column, or `null` when the model does not support soft delete.
  late final String? _softDeleteColumn = switch (modelSample) {
    final FluentSoftDeletable s => s.softDeleteColumn,
    _ => null,
  };

  /// The columns of [FluentTimestamps], or `null` when the model does not use it.
  late final ({String created, String updated})? _timestampColumns = switch (modelSample) {
    final FluentTimestamps t => (created: t.createdAtColumn, updated: t.updatedAtColumn),
    _ => null,
  };

  /// The keys `buildJson` of the model sample writes (what a cursor can read from a model), or `null` when the sample
  /// cannot build its json (callers then keep their own checks).
  late final Set<String>? _modelFields = () {
    try {
      return modelSample.buildJson().keys.toSet();
    } catch (_) {
      return null;
    }
  }();

  /// The table name in the database; by default the class name of [T] in snake case (`TodoItem` → `todo_item`,
  /// `HTTPLog` → `http_log`, `Item2` → `item2`, `Box<Note>` → `box_note`). A table a 1.x database stored under the 1.x
  /// name (`h_t_t_p_log`, `item_2`) is renamed at start. Override it to keep the name stable (obfuscated or renamed
  /// classes would change the default).
  String get tableName => FluentUtils.toSnakeCase(T.toString());

  /// Runs [action] in the open transaction of this database, or in a new one.
  Future<R> _runInTransaction<R>(Future<R> Function(Transaction txn) action) => FluentTransactionScope.inTransaction(db, dbName, action);

  /// Tracks whether the provider has performed the initial schema discovery.
  bool _isSchemaInitialized = false;

  /// Full structural definition of the table (columns, types, constraints).
  List<FluentDbColumn>? _cachedFullSchema;

  /// A lookup set for quick validation of existing table columns.
  Set<String>? _cachedTableColumns;

  /// Quoted names (lower case) outside the table's columns that a table or view of the database has (see `_checkNames`).
  final Set<String> _namesFound = {};

  /// The columns the table really has, in lower case (read by `_checkNames`; `null` until read, forgotten by
  /// [refreshSchema]). Never the model's columns: the table may have lost one the model still declares.
  Set<String>? _tableColumnsLower;

  /// `where` / `orderBy` texts whose names all passed `_checkNames` (bounded; emptied by [refreshSchema]).
  final Set<String> _clausesChecked = {};

  /// The primary identity column for this table (the first key column for composite keys).
  FluentDbColumn? _cachedPrimaryKey;

  /// All primary key columns, in declaration order.
  List<FluentDbColumn>? _cachedPrimaryKeys;

  /// Column converters by column name.
  Map<String, FluentConverter<Object?, Object?>> _converters = const {};

  /// Dart value kinds of columns by name (see [FluentValueKind]).
  Map<String, FluentValueKind> _valueKinds = const {};

  /// Columns whose `DateTime`s are stored as microseconds: with [FluentDateTimeFormat.timestampMicros] every column that
  /// may hold one through the built-in codec, but not the library's own time columns (always milliseconds).
  Set<String> _microsecondColumns = const {};

  /// The numeric columns (INTEGER / REAL) by name, for the write check ([FluentSqlSanitizer.checkStored]); a converter
  /// column is judged by its converter's `sqlType` (the column type follows it).
  Map<String, FluentDbDataType> _numericColumns = const {};

  /// UNIQUE columns of a soft-deletable table: enforced by partial indexes over the rows that are not in the trash.
  List<String> _softUniqueColumns = const [];

  /// Table-level `FOREIGN KEY` clauses of composite-key relations (see [FluentRelationSchema._addRelationColumns]).
  List<String> _relationConstraints = const [];

  /// Indexes on composite reference columns.
  List<FluentIndex> _relationIndexes = const [];

  /// Relations declared by this provider, resolved at init (see [buildFluentRelationGraph]).
  List<FluentRelationLink> _links = const [];

  Set<String>? _keyNames;
  Object? _keyNamesOf;
  Set<String>? _linkNames;
  List<FluentRelationLink>? _linkNamesOf;
  int _linkNamesCount = -1;

  /// Owned-children relations of other providers whose reference column lives in this table.
  List<FluentRelationLink> _incomingLinks = const [];

  /// Whether SQLite enforces foreign keys for this database (deletes cascade by themselves).
  bool _foreignKeysEnforced = true;

  /// Whether reference columns of relations get an index (`indexReferences` of the group / engine).
  bool _indexReferences = true;

  /// The FTS module of this table's full-text index (`fts5` / `fts4`), `null` without one (searches use `LIKE`).
  String? _ftsModule;

  /// Whether the rowid is the table's key (a single INTEGER primary key on a rowid table): `VACUUM` keeps it then.
  bool get _rowidIsKey => !modelSample.withoutRowId && primaryKeyColumns.length == 1 && primaryKeyColumns.single.type == FluentDbDataType.integer;

  /// Providers of the same database that take part in relations (used for orphan clean-up).
  List<FluentProvider> _relationPeers = const [];

  FluentKey _normalizeKey(Object? id) {
    final List<FluentDbColumn> keyColumns = primaryKeyColumns;
    final FluentKey key;

    if (id is FluentKey) {
      key = id;
    } else if (id is Map) {
      key = FluentKey({for (final MapEntry<dynamic, dynamic> e in id.entries) e.key.toString(): e.value});
    } else if (keyColumns.length == 1) {
      key = FluentKey.single(keyColumns.first.name, id);
    } else {
      throw _keyError(id, 'Table "$tableName" has a composite key, a single value cannot identify a row.');
    }

    final Set<String> expected = {for (final FluentDbColumn c in keyColumns) c.name};
    final Set<String> given = key.values.keys.toSet();
    if (given.length != expected.length || !given.containsAll(expected)) {
      throw _keyError(id, 'Key columns ${given.toList()} do not match the key of "$tableName": ${expected.toList()}.');
    }
    return key;
  }

  /// A comparable text of the key [id] with its values in the order of the key columns (a `FluentKey` may list its
  /// columns in any order).
  String _keyTuple(Object? id) {
    final FluentKey key = _normalizeKey(id);
    return [for (final FluentDbColumn c in primaryKeyColumns) '${key[c.name]}'].join('\u0001');
  }

  FluentArgumentException _keyError(Object? id, String reason) {
    final String example = primaryKeyColumns.map((c) => "'${c.name}': ...").join(', ');
    return FluentLog.raise(
      FluentArgumentException('key $id', reason, code: FluentErrorCode.invalidKey, hint: 'Build the key from the model (item.key) or pass FluentKey({$example}).'),
      tag: '$tableName:key',
    );
  }

  FluentConfigException _notInitialized() => FluentLog.raise(
    FluentConfigException(
      '$runtimeType is used before its database was opened.',
      code: FluentErrorCode.notInitialized,
      hint: 'Register it in a group and await init first: await FluentDb.init([FluentGroup(dbKey: ..., providerList: [$runtimeType()])]).',
    ),
    tag: '$runtimeType:init',
  );

  /// [elements] as a `List<T>` (the elements must be [T]s).
  List<T> _createTypedList(Iterable<dynamic> elements) => elements.cast<T>().toList();

  /// The name of the provider's database.
  ///
  /// Throws a [FluentConfigException] ([FluentErrorCode.notInitialized]) before `FluentDb.init` registered it.
  String get dbName => _dbName ?? (throw _notInitialized());

  /// Creates the provider; it is bound to its database by `FluentDb.init`.
  ///
  /// [mockDb] binds a [Database] right away (tests); `FluentDb.init` replaces it with the group's connection.
  FluentProvider({Database? mockDb}) : _db = mockDb;

  /// Builds a model from [json]: one stored row with its values already restored to Dart values (`DateTime`, `bool`,
  /// enums with `enumValues`, converted values, as `buildJson` returned them) and the loaded relations under their names. Internal
  /// columns are left out. `deletedAt` and the timestamps are set by the library after it returns. Runs on the UI
  /// isolate. A `TypeError` here becomes a [FluentSchemaException] listing the
  /// received types.
  ///
  /// Every provider overrides it (a missing override fails at the first row read).
  @protected
  // ignore: deprecated_member_use_from_same_package
  T fromJson(Map<String, dynamic> json) => fromCacheJson(json);

  /// The old name of [fromJson]; an override of it still works.
  @protected
  @Deprecated('Override fromJson instead')
  T fromCacheJson(Map<String, dynamic> json) => throw FluentConfigException(
    '$runtimeType builds no models: it overrides neither fromJson nor fromCacheJson.',
    hint: 'Add `@override $modelType fromJson(Map<String, dynamic> json) => ...` to $runtimeType.',
  );

  /// Builds one model from a stored row [enriched] (with its loaded relations) on the UI isolate: relation values
  /// typed by [_castReadyRelations], stored values restored by the row plan, then [fromJson].
  T _assembleModel(Map<String, dynamic> enriched) {
    final List<_MappingWarning> warnings = [];
    try {
      return _plan.build(_castReadyRelations(enriched), warnings);
    } on FluentException catch (e) {
      throw FluentLog.raise(e, tag: '$tableName:hydration');
    } finally {
      _logWarnings(warnings);
    }
  }

  /// Whether [column] is internal bookkeeping that must not reach models or raw maps.
  static bool _isInternalColumn(String column) => column == '_fs_metadata' || column.startsWith('__fluent_removed_');

  /// Runs a column converter and turns a failure into a [FluentSchemaException] with a hint.
  Object? _convert(String column, Object? value, FluentConverter<Object?, Object?> converter, {required bool toSql}) {
    try {
      return toSql ? converter.encode(value) : converter.decode(value);
    } catch (e, s) {
      throw FluentLog.raise(
        FluentSchemaException(
          'Converter ${converter.runtimeType} failed to ${toSql ? 'store' : 'read'} a ${value.runtimeType} value of "$tableName.$column": ${FluentLog.redact('$e')}',
          modelName: modelType.toString(),
          columnName: column,
          hint: toSql
              ? 'buildJson() must return the Dart type the converter expects for "$column".'
              : 'The stored value does not match the converter. If the column held data before the converter was added, migrate it (e.g. with a migration rawSql step).',
          cause: e,
          stackTrace: s,
        ),
        tag: '$tableName:converter',
      );
    }
  }

  Future<dynamic> _route(FluentTask task) {
    return switch (task.action) {
      FluentDbAction.find => _executeFind(task),
      FluentDbAction.findById => _executeFindById(task),
      FluentDbAction.count => _executeCount(task),
      FluentDbAction.exists => _executeExists(task),
      FluentDbAction.findMaps => _executeFindMaps(task),
      FluentDbAction.rawQuery || FluentDbAction.aggregate => _executeRawQuery(task),
      FluentDbAction.execute => _executeSql(task),
      FluentDbAction.save || FluentDbAction.update => _executeSave(task),
      FluentDbAction.updateFields => _executeUpdateFields(task),
      FluentDbAction.delete || FluentDbAction.hardDelete || FluentDbAction.restore => _executeRemove(task),
      FluentDbAction.purgeDeleted => _executePurgeDeleted(task),
      FluentDbAction.clearExpired => _executeClearExpired(task),
      FluentDbAction.clearTable => _executeClearTable(task),
      FluentDbAction.relationRead || FluentDbAction.relationWrite => (task.data! as Future<Object?> Function())(),
      _ => Future<dynamic>.error(FluentEngineException('Action ${task.action.name} cannot run on a table.', hint: 'This is a bug of fluent_sqflite; please report it.')),
    };
  }
}

/// Members the library itself uses (database binding, keys, task execution); not part of the public API.
extension FluentProviderInternals<T extends FluentStorable> on FluentProvider<T> {
  /// Set when the database of [account] claims its file.
  set ownerAccount(String account) => _ownerAccount = account;

  /// Makes the table online only ([gate]) or offline first (`null`); by the sync engine.
  set onlineGate(FluentOnlineGate? gate) => _onlineGate = gate;

  /// Whether a `VACUUM` of the database leaves this table's full-text index pointing at the wrong rows: it has one and
  /// its rowid is not the key, so it may change.
  bool get fullTextNeedsRebuildAfterVacuum => _ftsModule != null && !_rowidIsKey;

  /// A stream of this table that belongs to an account: of [account], else of the account this provider's database
  /// belongs to (also after that database closed and opened again, with new provider objects). [open] makes the stream
  /// on one provider. `null` when the caller's own stream is the one (a shared table, or already inside this).
  Stream<R>? otherAccountStream<R>(String? account, Stream<R> Function(FluentProvider<T> p) open) {
    final String? target = account ?? (Zone.current[FluentDbInternals.followedKey] == true ? null : _ownerAccount);
    if (target == null) return null;
    final _TrashScope scope = _TrashScope.current; // the inner stream is made later, outside the zone of this call
    return FluentDbInternals.accountStream(this, target, (FluentProvider<T>? other) => scope.run(() => open(other ?? this)));
  }

  /// Whether the account this provider's database belongs to is the active one (`true` for a shared table).
  bool get ownerIsActive => _ownerAccount == null || FluentDbInternals.spaceOfDb(dbName).account == _ownerAccount;

  /// Runs [reset], which empties tables of [dbName] on purpose: no local change for the answers `watchRemote` waits for.
  static Future<R> resettingRows<R>(DatabaseExecutor ex, String dbName, Future<R> Function() reset) => _FetchLog.forgetting(ex, dbName, reset);

  /// Whether reads that may return many rows are fetched through a cursor in pages (`_FluentPagedReads`); `null`
  /// (default): on Android and iOS, where sqflite sends a query result as one platform-channel message. Tests set it.
  static bool? pagedReads;

  /// Forgets the last soft-delete stamp of the process (tests: a test that moved the clock far ahead would otherwise
  /// stamp the deletes of later tests in that future, see `_softDeleteStamp`).
  static void forgetSoftDeleteStamp() => _lastSoftDeleteStamp = 0;

  /// Tests: the size of a simulated Android `CursorWindow` in bytes. A read of whole rows with a row over it fails with
  /// the error Android gives (desktop SQLite has no window), so the fallback by chunks can be tested. `null`: none.
  @visibleForTesting
  static int? cursorWindowBytes;

  /// The bytes of one chunk when a row too big for the Android window is read piece by piece (`_FluentBigRows`); a
  /// text / blob column bigger than this is read in chunks. 512 KB: four of them (and the small columns) fit the 2 MB
  /// window, and a text chunk is cut at a quarter of it in characters (four bytes each at most). Tests make it small.
  static int chunkBytes = 512 * 1024;

  /// Server keys a paged `watchRemote` (`mirror` / `replace`) holds in memory; more go into a temporary table
  /// (`_AnsweredKeys`). Tests make it small.
  @visibleForTesting
  static int pageKeysInMemory = 5000;

  /// How many rows were read in chunks since the process started (tests and diagnostics).
  static int chunkedRows = 0;

  /// Whether reads are paged now (see [pagedReads]).
  static bool get pagedReadsOn => pagedReads ?? (Platform.isAndroid || Platform.isIOS);

  /// The bytes of statement arguments after which a long batch of row writes is sent as a slice (`_SlicedBatch`), however little
  /// time building it took: the hand-over of the operations to sqflite grows with the bytes, so a slice of wide rows must not
  /// wait for the time budget (10 000 rows of 46 columns were 44 gaps over 50 ms on a phone). Tests lower it.
  @visibleForTesting
  static int sliceBytes = 256 << 10;

  /// How many slices of row writes were sent since the process started (tests and diagnostics).
  static int batchSlices = 0;

  /// How many pauses the sliced loops (`_FluentSlicer`: preparation and phases of saves, the mapping of reads) gave the
  /// event loop since the process started (tests).
  @visibleForTesting
  static int slicerPauses = 0;

  /// The wall time those pauses took in total (what a pause costs; tests and the probes).
  @visibleForTesting
  static int slicerPausedMicros = 0;

  /// The budget of the plain loops of a save (match keys, lookup result, keys handed back) in frame budgets; 0 turns their
  /// pauses off (the probes compare both in one run).
  @visibleForTesting
  static int phaseBudgetFactor = 3;

  /// About the bytes one page of a paged read carries.
  static const int pageBytes = 4 << 20;

  /// Whether some row of this table may carry an expiry (the start probed it; every save with a time to live sets it).
  bool get mayExpire => _mayExpire;

  /// Whether the trash of this table may hold rows (the start probed it; every delete since sets it).
  bool get mayHaveTrash => _mayHaveTrash;

  /// Looks whether any row has an expiry and whether the trash holds rows (after the schema sync of the start; see
  /// [FluentProvider._mayExpire], [FluentProvider._mayHaveTrash]); both probes use partial indexes. A failed probe
  /// keeps the check.
  Future<void> detectRowFlags(DatabaseExecutor db) async {
    Future<bool> any(String column) async {
      if (!tableColumns.contains(column)) return false;
      try {
        return (await db.rawQuery('SELECT 1 FROM ${tableName.quotedIdentifier} WHERE ${column.quotedIdentifier} IS NOT NULL LIMIT 1')).isNotEmpty;
      } catch (_) {
        return true;
      }
    }

    _mayExpire = await any(_expiryColumn);
    final String? deleted = _softDeleteColumn;
    _mayHaveTrash = deleted != null && await any(deleted);
  }

  /// How many outbox records one attempt UPDATE of a state push holds (0: as many as the variable limit allows); tests and probes set it.
  static int attemptsPerUpdate = 0;

  /// How many row-flag probes one combined query holds (SQLite allows 2000 result columns; the start stays far below).
  static int rowFlagProbesPerQuery = 50; // not final: tests lower it to reach the chunk boundaries

  /// [detectRowFlags] for every provider of [providers] (the tables of one database) with one query per
  /// [rowFlagProbesPerQuery] probes instead of one per probe: `SELECT EXISTS(...) AS p0, EXISTS(...) AS p1, ...`. The
  /// result is the one of the single probes (each `EXISTS` is the same partial-index look); when the combined query fails,
  /// every provider runs its own probes, so a failed probe still keeps the check of its table only.
  static Future<void> detectRowFlagsOf(DatabaseExecutor db, Iterable<FluentProvider> providers) async {
    final List<FluentProvider> all = providers.toList();
    final List<(FluentProvider, bool)> probes = []; // (provider, true for the trash probe)
    final List<String> sql = [];
    for (final FluentProvider p in all) {
      final Set<String> columns = p.tableColumns;
      p._mayExpire = false;
      p._mayHaveTrash = false;
      final String? deleted = p._softDeleteColumn;
      for (final (bool trash, String? column) in [(false, p._expiryColumn), (true, deleted)]) {
        if (column == null || !columns.contains(column)) continue;
        probes.add((p, trash));
        sql.add('EXISTS (SELECT 1 FROM ${p.tableName.quotedIdentifier} WHERE ${column.quotedIdentifier} IS NOT NULL)');
      }
    }
    try {
      for (int start = 0; start < probes.length; start += rowFlagProbesPerQuery) {
        final int end = math.min(start + rowFlagProbesPerQuery, probes.length);
        final Map<String, Object?> row = (await db.rawQuery('SELECT ${[for (int i = start; i < end; i++) '${sql[i]} AS p$i'].join(', ')}')).single;
        for (int i = start; i < end; i++) {
          final bool found = row['p$i'] == 1;
          if (probes[i].$2) {
            probes[i].$1._mayHaveTrash = found;
          } else {
            probes[i].$1._mayExpire = found;
          }
        }
      }
    } catch (_) {
      for (final FluentProvider p in all) {
        await p.detectRowFlags(db);
      }
    }
  }

  /// Marks the table as possibly holding rows with an expiry or in the trash (raw SQL may have written them).
  void markRawWrite() {
    _mayExpire = true;
    _mayHaveTrash = true;
  }

  /// The model type of this provider.
  Type get modelType => _modelType;

  /// Empties the trash past its retention (no-op for tables without soft delete); run by the library's maintenance.
  Future<int> purgeTrash() => _purgeTrash(policy: ExecutionPolicy.background);

  /// The primary [DatabaseExecutor] used for operations.
  ///
  /// Returns the open transaction of this database in the current zone (see [FluentDb.transaction]),
  /// otherwise the persistent [_db] connection. Throws if the provider is not initialized.
  /// Inside a pooled read task it is that task's read-only connection (`FluentDbConfig.readConnections`).
  DatabaseExecutor get executor => FluentTransactionScope.of(dbName)?.txn ?? FluentReadScope.of(dbName) ?? _db ?? (throw _notInitialized());

  /// Names of the declared relations; their values are never written as columns.
  Set<String> get relationKeys => _relationNames;

  /// The resolved relations of this provider.
  List<FluentRelationLink> get relationLinks => List.unmodifiable(_links);

  /// The set of all physical database columns defined for this table.
  Set<String> get tableColumns {
    if (!_isSchemaInitialized) getFullSchema;
    return _cachedTableColumns!;
  }

  /// The definitive primary key column definition for this table (the schema always has one: without a declared key
  /// it falls back to `id` and reports it).
  FluentDbColumn get primaryKeyColumn {
    if (!_isSchemaInitialized) getFullSchema;
    return _cachedPrimaryKey!;
  }

  /// All primary key columns of the table (one for a simple key, several for a composite key).
  List<FluentDbColumn> get primaryKeyColumns {
    if (!_isSchemaInitialized) getFullSchema;
    return _cachedPrimaryKeys ?? [primaryKeyColumn];
  }

  /// Whether the table has a composite primary key.
  bool get hasCompositeKey => primaryKeyColumns.length > 1;

  /// Builds a filter matching the row identified by [id].
  ///
  /// [id] is a plain value for simple keys, or a [FluentKey] / `Map<String, Object?>` for
  /// composite keys. A [FluentKey] is also accepted for simple keys.
  ///
  /// Throws a [FluentArgumentException] with a hint when [id] does not fit the table key, or is `null` for a simple
  /// key (like [keysFilter]: a missing key identifies no row).
  FluentFilter keyFilter(Object? id) => _keyFilterOf(id);

  /// [keyFilter]; with [stored] the key values are SQLite values (read from rows) used as they are, without the
  /// converters of the key columns.
  FluentFilter _keyFilterOf(Object? id, {bool stored = false}) {
    final FluentKey key = _normalizeKey(id);
    if (!hasCompositeKey && key[primaryKeyColumns.first.name] == null) throw _keyError(id, 'The key value is null.');
    if (!stored) return key.filter;
    return key.values.entries.map((e) => _storedEq(e.key, e.value)).reduce((a, b) => a.and(b));
  }

  /// The key [id] (Dart values: a plain value or a [FluentKey]) as it is stored: each value converted like its column
  /// converts it on save (converter, codec); a value that is stored already stays as it is. Same shape as [id].
  Object? _storedId(Object? id) {
    if (id == null) return null;
    final FluentKey key = _normalizeKey(id);
    final Map<String, Object?> values = {for (final FluentDbColumn c in primaryKeyColumns) c.name: _filterValue(key[c.name], c.name)};
    return hasCompositeKey ? FluentKey(values) : values[primaryKeyColumns.first.name];
  }

  /// Builds a filter matching all rows identified by [ids] (`pk IN (...)` for simple keys,
  /// `(a = ? AND b = ?) OR ...` for composite keys).
  ///
  /// ```dart
  /// final FluentFilter selected = keysFilter([1, 2, 3]); // users: FluentFilter.ids([1, 2, 3])
  /// ```
  /// Always bound arguments: internal callers split long lists ([keysPerChunk]); users pass [FluentFilter.ids], which
  /// takes any number of keys.
  FluentFilter keysFilter(Iterable<Object?> ids) => _keysFilterOf(ids);

  /// [keysFilter]; with [stored] the key values are SQLite values (read from rows) used as they are.
  FluentFilter _keysFilterOf(Iterable<Object?> ids, {bool stored = false}) {
    if (ids.isEmpty) return const FluentFilter('1 = 0');
    if (!hasCompositeKey) {
      final String column = primaryKeyColumns.first.name;
      final List<Object> values = [for (final Object? id in ids) (_normalizeKey(id)[column]) ?? (throw _keyError(id, 'The key value is null.'))];
      return stored ? _storedIn(column, values) : _dartIn(column, values);
    }
    // One flat `(a = ? AND b = ?) OR ...`: nesting `or` would deepen the parentheses with every key, and old SQLite
    // parsers overflow their stack on a few hundred levels.
    final List<String> columns = [for (final FluentDbColumn c in primaryKeyColumns) c.name];
    final List<String> parts = [];
    final List<Object?> values = [];
    final List<String?> valueColumns = [];
    for (final Object? id in ids) {
      final FluentKey key = _normalizeKey(id);
      final List<String> terms = [];
      for (final String c in columns) {
        final Object? value = key[c];
        if (value == null) {
          terms.add('${c.quotedIdentifier} IS NULL');
        } else {
          terms.add('${c.quotedIdentifier} = ?');
          values.add(value);
          valueColumns.add(stored ? null : c);
        }
      }
      parts.add('(${terms.join(' AND ')})');
    }
    return FluentFilter(parts.join(' OR '), FluentFilterArgs(values, valueColumns));
  }

  /// The names of all primary key columns.
  Set<String> get keyColumnNames {
    // Asked for every row and filter: built once per key definition (the schema may be rebuilt, then it is again).
    final Set<String>? cached = _keyNames;
    if (cached != null && identical(_keyNamesOf, _cachedPrimaryKeys ?? _cachedPrimaryKey)) return cached;
    final Set<String> names = Set.unmodifiable({for (final FluentDbColumn c in primaryKeyColumns) c.name});
    _keyNamesOf = _cachedPrimaryKeys ?? _cachedPrimaryKey;
    return _keyNames = names;
  }

  /// How many keys fit into one statement of [chunkSize] SQL variables.
  int keysPerChunk(int chunkSize) => (chunkSize ~/ primaryKeyColumns.length).clamp(1, chunkSize);

  /// Extracts the key of a raw row / payload map, or `null` if a key column is missing.
  FluentKey? keyFromRow(Map<String, dynamic> row) {
    final Map<String, Object?> values = {};
    for (final FluentDbColumn column in primaryKeyColumns) {
      final Object? value = row[column.name];
      if (value == null) return null;
      values[column.name] = value;
    }
    return FluentKey(values);
  }

  /// The id value to pass back to callers for [row]: the plain value for simple keys,
  /// a [FluentKey] for composite keys.
  Object? idFromRow(Map<String, dynamic> row) => hasCompositeKey ? keyFromRow(row) : row[primaryKeyColumns.first.name];

  /// The underlying [Database], or `null` if this provider has not been bound to one yet.
  ///
  /// Used by lifecycle code (close/drop) that must not fail for half-initialized registries.
  Database? get dbOrNull => _db;

  /// The name of the provider's database, or `null` before `FluentDb.init` registered it (an account group's template).
  String? get dbNameOrNull => _dbName;

  /// Returns the underlying [Database] instance.
  ///
  /// Throws a [FluentConfigException] ([FluentErrorCode.notInitialized]) before `FluentDb.init` opened it.
  Database get db => _db ?? (throw _notInitialized());

  /// [row] without internal bookkeeping columns (used for the raw map API).
  Map<String, dynamic> withoutInternalColumns(Map<String, dynamic> row) =>
      row.keys.any(FluentProvider._isInternalColumn) ? {for (final MapEntry<String, dynamic> e in row.entries) if (!FluentProvider._isInternalColumn(e.key)) e.key: e.value} : row;

  /// Runs [task] on this table: the one place where a call's error reaches the caller.
  ///
  /// SQLite errors become typed [FluentException]s with a hint, and the error is logged once (as a warning: the
  /// caller receives it). Errors created inside wait for this point ([FluentLog.raise] defers), so a merged batch
  /// that fails and is re-run call by call logs only the calls that really fail.
  Future<dynamic> internalExecute(FluentTask task) async {
    final _FluentValueLists lists = _FluentValueLists();
    try {
      return await runZoned(() {
        final FluentTask resolved = (task.helper?.deferred?.isEmpty ?? true) ? task : _withDeferredResolved(task);
        lists.adoptFrom(task.helper?.sql);
        // Without long lists or unknown names the task starts right away (no extra asynchronous step).
        final Future<void>? names = _checkNames(resolved);
        if (names != null) return names.then((_) => lists.hasPending ? _flushValueLists().then((_) => _route(resolved)) : _route(resolved));
        return lists.hasPending ? _flushValueLists().then((_) => _route(resolved)) : _route(resolved);
      }, zoneValues: {FluentLog.deferKey: true, FluentLog.groupKey: null, _FluentValueLists._key: lists});
    } catch (e, s) {
      // A pooled read connection that was opened before a table existed (created later by another connection) can
      // answer "no such table" for it, where the main connection knows it: the read runs again on the main connection.
      if (e is DatabaseException && (e.isNoSuchTableError() || e.toString().contains('no such table')) && !task.isWriteOp && FluentReadScope.of(dbName) != null && FluentTransactionScope.of(dbName) == null) {
        FluentLog.debug('A read connection does not know "$tableName" yet: the ${task.action.name} runs again on the main connection', tag: '$tableName:${task.action.name}');
        return FluentReadScope.onMain(() => internalExecute(task));
      }
      final Object error = switch (e) {
        DatabaseException() => _sqlError(e, s, task.action.name),
        FluentException() => e,
        // Code of the app (buildJson, a converter, fromJson, a callback) threw: the caller gets a typed error.
        _ => FluentArgumentException(
          '$modelType',
          '${task.action.name} on "$tableName" failed because code of the app threw ${e.runtimeType}: ${FluentLog.redactError(e)}',
          hint: 'Check ${modelType.toString()}.buildJson / fromJson and the converters of "$tableName": they must not throw. The original error is in cause.',
          cause: e,
          stackTrace: s,
        ),
      };
      if (!task.isBatched && Zone.current[FluentLog.groupKey] != true) FluentLog.report(error, stackTrace: s, tag: '$tableName:${task.action.name}');
      if (identical(error, e)) rethrow;
      Error.throwWithStackTrace(error, s);
    } finally {
      if (lists.hasTables) {
        final DatabaseExecutor? db = FluentTransactionScope.of(dbName)?.txn ?? FluentReadScope.of(dbName) ?? _db;
        if (db != null) await lists.drop(db);
      }
    }
  }

  /// Injects the underlying SQLite [Database] instance into this provider.
  ///
  /// Used during the initialization phase to establish the connection
  /// before the provider begins processing any CRUD tasks.
  void setDb(Database db) {
    _db = db;
    FluentLog.debug('Database instance assigned', tag: '$runtimeType:init');
  }

  /// Sets the database name identifier, used for multi-database configurations.
  void setDbName(String dbName) {
    _dbName = dbName;
    FluentLog.debug('Database name set to "$dbName"', tag: '$runtimeType:init', context: {'hashCode': hashCode, 'modelType': modelType});
  }

  /// Retrieves a provider for a related model within the same database context.
  ///
  /// Relations resolve related providers only in the current database (`dbName`).
  ///
  /// By using [relatedProvider], you ensure that relations are never resolved
  /// across different databases (e.g., trying to join a 'core_app' Wishlist
  /// with a 'history' GoodsCard), which prevents "no such table" runtime errors.
  ///
  /// [type] is the model [Type] of the related provider.
  ///
  /// Returns a [FluentProvider] instance scoped to the current [dbName].
  /// Throws [FluentConfigException] ([FluentErrorCode.providerNotFound]) if the provider for the given type
  /// is not registered in this specific database group.
  FluentProvider relatedProvider(Type type) => FluentDbInternals.providerForType(type, dbName: dbName);

  /// Self-registers this provider instance with the central system registry.
  ///
  /// This allows the [FluentDb] to discover this provider dynamically
  /// without requiring manual instantiation throughout the application.
  ///
  /// [registerFn] The callback provided by the registry to handle
  /// type-safe registration of the [FluentProvider].
  void registerSelf(void Function<M extends FluentStorable>(FluentProvider<M>, String dbName) registerFn) {
    FluentLog.debug('Registering provider instance', tag: '$runtimeType:init');
    registerFn<T>(this, dbName);
  }
}

/// The provider of [FluentProvider.table].
final class _FluentTableProvider<T extends FluentStorable> extends FluentProvider<T> {
  _FluentTableProvider(this.tableName, {required T sample, required this._fromJson, this.policy = const ExecutionPolicy()})
    : modelSample = sample;

  final T Function(Map<String, dynamic> json) _fromJson;

  @override
  final String tableName;

  @override
  final T modelSample;

  @override
  final ExecutionPolicy policy;

  @override
  T fromJson(Map<String, dynamic> json) => _fromJson(json);
}
