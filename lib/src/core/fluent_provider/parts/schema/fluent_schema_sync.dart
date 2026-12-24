// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../../fluent_provider.dart';

/// Table that stores the applied schema snapshot of every table.
const String fluentSchemaTable = '__fluent_schema';

/// Table that stores the schema migration history.
const String fluentSchemaHistoryTable = '__fluent_schema_history';

const String _archivePrefix = '__fluent_removed_';
final RegExp _archiveName = RegExp(r'^__fluent_removed_(.+)_r(\d+)$');

/// Settings and collected results of one schema synchronization run (one database).
class FluentSchemaSyncContext {
  /// Creates a context.
  FluentSchemaSyncContext({
    required this.removal,
    required this.archiveRetention,
    required this.supportsRenameColumn,
    this.supportsDropColumn = false,
    this.fullText,
    this.runCode = true,
    this.foreignKeys = true,
  });

  /// What happens to columns removed from a model.
  final FluentColumnRemoval removal;

  /// Archived columns older than this are purged; `null` keeps them.
  final Duration? archiveRetention;

  /// Whether SQLite supports `ALTER TABLE RENAME COLUMN` (3.25+).
  final bool supportsRenameColumn;

  /// Whether SQLite supports `ALTER TABLE DROP COLUMN` (3.35+).
  final bool supportsDropColumn;

  /// Full-text mode of the database (`FluentDbConfig.fullText`).
  final FluentFullText? fullText;

  /// Whether `onMigrate` code runs; `false` for a migration plan that leaves it out (`FluentDb.planMigrations`).
  final bool runCode;

  /// Whether foreign keys are enforced (`FluentDbConfig.enableForeignKeys`). Part of every table's fingerprint: a switch
  /// from off to on takes the full sync, which then checks the rows for dangling references.
  final bool foreignKeys;

  /// Every change of this run, in order (tables, link tables, relation data, full-text indexes).
  final List<FluentSchemaChange> changes = [];

  /// Steps whose `onMigrate` did not run because of [runCode] (`<table>.<label>`).
  final List<String> skippedCode = [];

  /// Columns of the table being synchronized whose stored times wait for a step to convert them (their unit is not the
  /// one the model reads).
  Map<String, bool> otherUnit = const {};

  /// Table → the columns whose times a step of this run converted (see [checkFluentConvertedReferences]).
  final Map<String, Set<String>> convertedTimes = {};

  /// Reference time of this run.
  final DateTime now = FluentClock.now();

  /// History entries produced by this run.
  final List<FluentSchemaHistoryEntry> history = [];

  /// Table being synchronized (to attribute a failure).
  String? currentTable;
}

/// Creates the schema bookkeeping tables if needed.
Future<void> ensureFluentSchemaTables(DatabaseExecutor executor) async {
  await executor.execute(
    'CREATE TABLE IF NOT EXISTS ${fluentSchemaTable.quotedIdentifier} ('
    '"table_name" TEXT PRIMARY KEY, "revision" INTEGER NOT NULL, "snapshot" TEXT NOT NULL, "updated_at" INTEGER NOT NULL)',
  );
  await executor.execute(
    'CREATE TABLE IF NOT EXISTS ${fluentSchemaHistoryTable.quotedIdentifier} ('
    '"id" INTEGER PRIMARY KEY AUTOINCREMENT, "table_name" TEXT NOT NULL, "from_revision" INTEGER NOT NULL, '
    '"to_revision" INTEGER NOT NULL, "changes" TEXT NOT NULL, "success" INTEGER NOT NULL, "error" TEXT, '
    '"duration_ms" INTEGER NOT NULL, "applied_at" INTEGER NOT NULL)',
  );
}

/// Stores [entries] and keeps at most [limit] entries per table.
Future<void> writeFluentSchemaHistory(DatabaseExecutor executor, List<FluentSchemaHistoryEntry> entries, int limit) async {
  if (entries.isEmpty) return;
  for (final FluentSchemaHistoryEntry e in entries) {
    await executor.insert(fluentSchemaHistoryTable, {
      'table_name': e.table,
      'from_revision': e.fromRevision,
      'to_revision': e.toRevision,
      'changes': jsonEncode(e.changes),
      'success': e.success ? 1 : 0,
      'error': e.error,
      'duration_ms': e.durationMs,
      'applied_at': e.appliedAt.millisecondsSinceEpoch,
    });
  }
  for (final String table in {for (final FluentSchemaHistoryEntry e in entries) e.table}) {
    await executor.rawDelete(
      'DELETE FROM ${fluentSchemaHistoryTable.quotedIdentifier} WHERE "table_name" = ? AND "id" NOT IN '
      '(SELECT "id" FROM ${fluentSchemaHistoryTable.quotedIdentifier} WHERE "table_name" = ? ORDER BY "id" DESC LIMIT ?)',
      [table, table, limit < 1 ? 1 : limit],
    );
  }
}

/// Reads the history of a database, newest first.
Future<List<FluentSchemaHistoryEntry>> readFluentSchemaHistory(DatabaseExecutor executor) async {
  final List<Map<String, Object?>> rows = await executor.query(fluentSchemaHistoryTable, orderBy: '"id" DESC');
  return [
    for (final Map<String, Object?> r in rows)
      FluentSchemaHistoryEntry(
        table: r['table_name']! as String,
        fromRevision: r['from_revision']! as int,
        toRevision: r['to_revision']! as int,
        changes: (jsonDecode(r['changes']! as String) as List<dynamic>).cast<String>(),
        success: r['success'] == 1,
        error: r['error'] as String?,
        durationMs: r['duration_ms']! as int,
        appliedAt: DateTime.fromMillisecondsSinceEpoch(r['applied_at']! as int),
      ),
  ];
}

/// Reads the applied snapshots of a database.
Future<List<FluentTableSnapshot>> readFluentSchemaSnapshots(DatabaseExecutor executor) async {
  final List<Map<String, Object?>> rows = await executor.query(fluentSchemaTable, orderBy: '"table_name"');
  final List<FluentTableSnapshot> snapshots = [];
  for (final Map<String, Object?> r in rows) {
    try {
      snapshots.add(FluentTableSnapshot.fromJson(r['table_name']! as String, r['revision']! as int, r['snapshot']! as String));
    } catch (_) {
      // Damaged: left out here; the next schema sync of the table reports it and stores a new one.
    }
  }
  return snapshots;
}

/// What a damaged snapshot still told (its revision, and the labels of applied steps when they could be read), so the
/// snapshot read back from the table keeps them: archive names stay unique and applied steps never run twice. `micros`:
/// the columns that hold microseconds, `null` when the text does not tell.
final Expando<({int revision, Map<String, String> steps, Map<String, bool>? micros})> _damagedSnapshots = Expando('damagedSnapshot');

/// The [FluentTableSnapshot.microsecondColumns] of a damaged snapshot text [raw] (they stand at its start, so a cut text still has them), or
/// `null` when it does not tell.
Map<String, bool>? fluentMicrosecondColumnsOf(String raw) {
  if (raw.startsWith('{"columns"')) return {};
  final String? list = RegExp(r'^\{"microsecondColumns":(\{(?:"(?:[^"\\]|\\.)*":(?:true|false),?)*\})').firstMatch(raw)?[1];
  return list == null ? null : (jsonDecode(list) as Map<String, dynamic>).cast<String, bool>();
}

/// Version of the schema sync rules: raising it makes every database take the full sync once.
const int _schemaSyncVersion = 1;

/// FNV-1a 32-bit: stable across runs and Dart versions (String.hashCode is not guaranteed to be).
String _fnv1a(String content) {
  int hash = 0x811c9dc5;
  for (final int unit in content.codeUnits) {
    hash ^= unit;
    hash = (hash * 0x01000193) & 0xffffffff;
  }
  return hash.toRadixString(16).padLeft(8, '0');
}

/// What one look at the schema tables returns: the `CREATE TABLE` text of every table, the snapshots of the last full sync and the
/// full-text meta. The fast-start check and the foreign-key probe of one start compare it under two contexts (one read, not two).
class FluentSchemaState {
  /// Creates the state from the three reads.
  FluentSchemaState(this.sqlOf, this.snapshots, this.fullText, this.fullTextRevision);

  /// `sqlite_master.sql` by table name.
  final Map<String, String?> sqlOf;

  /// The snapshots of `__fluent_schema` by table.
  final Map<String, FluentTableSnapshot> snapshots;

  /// The full-text definition by table (`__fluent_fts`).
  final Map<String, String> fullText;

  /// The revision the full-text index was built for, by table.
  final Map<String, int?> fullTextRevision;
}

/// Reads the [FluentSchemaState] (three statements; the bookkeeping tables may be missing: then it is empty).
Future<FluentSchemaState> readFluentSchemaState(DatabaseExecutor db) async {
  final Map<String, String?> sqlOf = {
    for (final Map<String, Object?> r in await db.rawQuery("SELECT name, sql FROM sqlite_master WHERE type = 'table'")) r['name']! as String: r['sql'] as String?,
  };
  if (!sqlOf.containsKey(fluentSchemaTable) || !sqlOf.containsKey(_ftsMetaTable)) return FluentSchemaState(sqlOf, const {}, const {}, const {});
  final Map<String, FluentTableSnapshot> snapshots = {for (final FluentTableSnapshot s in await readFluentSchemaSnapshots(db)) s.table: s};
  final Map<String, String> fullText = {};
  final Map<String, int?> fullTextRevision = {};
  for (final Map<String, Object?> r in await db.query(_ftsMetaTable, columns: ['tbl', 'definition', 'revision'])) {
    fullText[r['tbl']! as String] = r['definition']! as String;
    fullTextRevision[r['tbl']! as String] = r['revision'] as int?;
  }
  return FluentSchemaState(sqlOf, snapshots, fullText, fullTextRevision);
}

/// Fast start: `true` when every table of [providers] is exactly as the last full schema sync left it (same
/// fingerprint, tables present, nothing pending or expired), so the sync and its write transaction can be skipped.
///
/// Costs three reads instead of several statements per table (or none with a [state] read before). Anything unusual returns
/// `false` (the full sync).
Future<bool> fluentSchemaUpToDate(DatabaseExecutor db, Iterable<FluentProvider> providers, FluentSchemaSyncContext ctx, {FluentSchemaState? state}) async {
  final FluentSchemaState read = state ?? await readFluentSchemaState(db);
  final Map<String, String?> sqlOf = read.sqlOf;
  final Set<String> tables = sqlOf.keys.toSet();
  if (!tables.contains(fluentSchemaTable) || !tables.contains(_ftsMetaTable)) return false;
  final Map<String, FluentTableSnapshot> snapshots = read.snapshots;
  final Map<String, String> fullText = read.fullText;
  final Map<String, int?> fullTextRevision = read.fullTextRevision;
  for (final FluentProvider p in providers) {
    final FluentTableSnapshot? snapshot = snapshots[p.tableName];
    // DDL run outside the library (or another tool) changed the table: the full sync looks at it again.
    if (snapshot?.tableSql == null || snapshot!.tableSql != _tableSqlHash(sqlOf[p.tableName])) return false;
    if (!p._unchangedSince(snapshot, ctx, tables: tables, fullText: fullText[p.tableName])) return false;
    // A full-text index built for another revision of the table may point at the wrong rows: the full sync rebuilds it.
    if (fullText.containsKey(p.tableName) && fullTextRevision[p.tableName] != snapshot.revision) return false;
  }
  // The FTS module is not part of the file: a copied file or restored backup may meet a SQLite without the module the
  // index was built with (its triggers would fail every write), or one that has it now. The full sync drops / builds it.
  for (final FluentProvider p in providers) {
    if (!await p._fullTextModuleUpToDate(db, ctx.fullText, fullText[p.tableName])) return false;
  }
  for (final FluentProvider p in providers) {
    p._adoptFullText(fullText[p.tableName]);
  }
  return true;
}

/// Fingerprint of a table's `CREATE TABLE` statement as SQLite keeps it (`sqlite_master.sql`).
String? _tableSqlHash(String? sql) => sql == null ? null : _fnv1a(_normalizeSql(sql));

/// SQLite type affinity of a declared column type (https://sqlite.org/datatype3.html#affinity).
String _affinity(String declared) {
  final String t = declared.toUpperCase();
  if (t.contains('INT')) return 'INTEGER';
  if (t.contains('CHAR') || t.contains('CLOB') || t.contains('TEXT')) return 'TEXT';
  if (t.isEmpty || t.contains('BLOB')) return 'BLOB';
  if (t.contains('REAL') || t.contains('FLOA') || t.contains('DOUB')) return 'REAL';
  return 'NUMERIC';
}

/// Declared type of a stored column definition (`"x" INTEGER NOT NULL` → `INTEGER`).
String _declaredType(String definition) => _definitionBody(definition).trim().split(' ').first;

/// `CREATE INDEX IF NOT EXISTS "x" ON ...;` and `CREATE INDEX "x" ON ...` compare equal.
String _normalizeSql(String sql) => sql.replaceAll(RegExp(r'\s+'), ' ').replaceAll('IF NOT EXISTS ', '').replaceAll(RegExp(r';\s*$'), '').trim();

/// Whether two `CREATE INDEX` statements define the same index: spacing, `IF NOT EXISTS`, the final `;`, case and the
/// quoting of identifiers do not matter (1.x wrote `CREATE INDEX idx_t_c ON t (c)`, 2.0 quotes every name).
bool _sameIndexSql(String a, String b) => _canonicalSql(_normalizeSql(a)) == _canonicalSql(_normalizeSql(b));

/// Column definition without its leading quoted name (renames keep the same body).
String _definitionBody(String definition) {
  final int end = definition.startsWith('"') ? definition.indexOf('" ', 1) : -1;
  return end < 0 ? definition : definition.substring(end + 2);
}

/// Schema synchronization of one table: compares the model with the applied snapshot and applies the difference.
extension FluentSchemaSync<T extends FluentStorable> on FluentProvider<T> {
  /// Brings the table in line with the model, runs pending one-time migration steps and records the result.
  ///
  /// * Unchanged model → no DDL at all.
  /// * New column → `ADD COLUMN`; rename → `RENAME COLUMN` (or rebuild on old SQLite).
  /// * Removed column → archived or dropped (see [FluentColumnRemoval]) with one `ALTER TABLE` when possible.
  /// * Type / key / constraint change → safe rebuild (data, rowids, `AUTOINCREMENT` counter, triggers, views and the
  ///   app's own indexes are kept; rejected rows go to a quarantine table).
  /// * NOT NULL columns without default on a non-empty table are added nullable and enforced later.
  /// * A table without snapshot (adopted) is compared with its real definition on disk and rebuilt once if its
  ///   rules differ from the model.
  Future<void> syncTable(Transaction txn, FluentSchemaSyncContext ctx, {required bool existsOnDisk}) async {
    ctx.currentTable = tableName;
    final Stopwatch watch = Stopwatch()..start();
    _checkStepLabels();
    refreshSchema();

    final _DesiredSchema desired = _desiredSchema();
    final String fingerprint = _fingerprint(desired, ctx);
    final List<FluentSchemaChange> changes = [];
    FluentTableSnapshot? snapshot = existsOnDisk ? await _readSnapshot(txn) : null;
    final bool bootstrapped = existsOnDisk && snapshot == null;
    int fromRevision = snapshot?.revision ?? 0;
    bool unitsKnown = true;

    if (!existsOnDisk) {
      snapshot = await _createFresh(txn, desired, changes);
      _recordTimeUnits(snapshot);
    } else {
      final List<_DiskColumn> disk = await _diskColumns(txn);
      if (snapshot == null) {
        snapshot = await _bootstrapSnapshot(txn, desired, disk);
        unitsKnown = false;
        final ({int revision, Map<String, String> steps, Map<String, bool>? micros})? damaged = _damagedSnapshots[this];
        if (damaged != null) {
          _damagedSnapshots[this] = null;
          snapshot.steps.addAll(damaged.steps);
          // A text that tells no unit: the times are taken as the model stores them, like its steps count as applied.
          snapshot.microsecondColumns.addAll(damaged.micros ?? {..._unitsWith(const {}), if (_readsMicros) for (final _DiskColumn d in disk) if (d.name.startsWith(_archivePrefix)) d.name: false});
          unitsKnown = true;
          if (damaged.revision > snapshot.revision) snapshot.revision = damaged.revision;
        }
        fromRevision = snapshot.revision;
      }
      final Map<String, bool> micros = Map.of(snapshot.microsecondColumns);
      final Set<String> archives = {for (final _DiskColumn d in disk) if (d.name.startsWith(_archivePrefix)) d.name};
      await _applyStructure(txn, desired, disk, snapshot, ctx, changes, stepDrops: _pendingStepDrops(snapshot));
      _recordTimeUnits(snapshot, other: ctx.otherUnit, before: micros, known: archives);
    }

    await _applySteps(txn, snapshot, desired, ctx, changes, fresh: !existsOnDisk, unitsKnown: unitsKnown);
    if (existsOnDisk) {
      // A step may have restored or declared times in the other unit; what holds none has the unit of the model.
      final Map<String, bool> other = await _liveTimesInOtherUnit(txn, snapshot, micros: _readsMicros);
      if (other.isNotEmpty) throw _otherUnit(other);
      _setTimeUnits(snapshot, micros: _readsMicros);
      await _fillAfterConversion(txn, desired, snapshot, ctx);
    }
    if (existsOnDisk) await _adoptMillisStamps(txn); // soft-delete stamps stored as ISO text by older versions
    if (existsOnDisk) await _adoptIsoFraction(txn); // ISO text with a three-digit fraction (fluent_row_mapping.dart)
    await _checkColumnsOnDisk(txn, desired);
    // After the steps (one of them may remove the extra rows). Without the mixin only a changed model is looked at.
    if (_single || (existsOnDisk && snapshot.fingerprint != fingerprint)) await _syncSingleIndex(txn, changes);

    if (changes.isNotEmpty) snapshot.revision = fromRevision + 1;
    snapshot.relations
      ..clear()
      ..addAll({for (final FluentRelationLink l in _links) l.name: _storageOf(l)});
    final String? tableSql = _tableSqlHash(
      (await txn.rawQuery("SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?", [tableName])).firstOrNull?['sql'] as String?,
    );
    if (changes.isNotEmpty || bootstrapped || snapshot.fingerprint != fingerprint || snapshot.tableSql != tableSql) {
      snapshot.fingerprint = fingerprint;
      snapshot.tableSql = tableSql;
      await txn.insert(
        fluentSchemaTable,
        {'table_name': tableName, 'revision': snapshot.revision, 'snapshot': snapshot.toJson(), 'updated_at': ctx.now.millisecondsSinceEpoch},
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
    watch.stop();

    ctx.changes.addAll(changes);
    if (changes.isEmpty) {
      FluentLog.debug('Schema of "$tableName" is up to date', tag: '$tableName:schema', context: {'revision': snapshot.revision});
      return;
    }
    FluentLog.info('Schema of "$tableName" updated to revision ${snapshot.revision}', tag: '$tableName:schema', context: {'changes': changes});
    ctx.history.add(
      FluentSchemaHistoryEntry(
        table: tableName,
        fromRevision: fromRevision,
        toRevision: snapshot.revision,
        changes: [for (final FluentSchemaChange c in changes) c.description],
        success: true,
        durationMs: watch.elapsedMilliseconds,
        appliedAt: ctx.now,
      ),
    );
  }

  /// Two steps with the same label (`id: 'v2'` and `version: 2`, or equal ids) would share one "applied" mark, so the
  /// second would never run: refused before anything runs.
  void _checkStepLabels() {
    final Map<String, FluentDbMigration> seen = {};
    for (final FluentDbMigration step in modelSample.migrations) {
      final String? label = step.label;
      if (!step.hasSteps || label == null) continue;
      if (seen.containsKey(label)) {
        throw FluentSchemaException(
          'Two migration steps of "$tableName" have the label "$label".',
          modelName: tableName,
          hint: 'A step runs once per label (id, or "v<version>"), so the second one would never run. Give every step of ${modelSample.runtimeType}.migrations its own id / version '
              '(note that version: 2 and id: "v2" are the same label).',
        );
      }
      seen[label] = step;
    }
  }

  /// The table must have every column of the model after the sync: a snapshot (and its fingerprint) stored for a table
  /// that lacks one would let the fast start keep it broken, and every write would fail. Refused instead (the schema
  /// transaction is rolled back, nothing changes).
  Future<void> _checkColumnsOnDisk(Transaction txn, _DesiredSchema desired) async {
    final Set<String> onDisk = {for (final _DiskColumn d in await _diskColumns(txn)) d.name};
    final List<String> missing = [for (final String name in desired.definitions.keys) if (!onDisk.contains(name)) name];
    if (missing.isEmpty) return;
    throw FluentSchemaException(
      'The schema sync of "$tableName" left the table without the column(s) ${missing.map((m) => '"$m"').join(', ')} of the model; nothing was changed.',
      modelName: tableName,
      columnName: missing.first,
      hint: 'A migration step of ${modelSample.runtimeType} probably renamed or dropped the column (rawSql / onMigrate): steps must leave every column '
          'of the model in place. Check the steps and the oldName of the columns.',
    );
  }

  /// Fingerprint of everything a full sync of this table depends on (see [FluentTableSnapshot.fingerprint]).
  String _fingerprint(_DesiredSchema desired, FluentSchemaSyncContext ctx) {
    final FluentFullText fullText = _tableConfig.fullText ?? ctx.fullText ?? FluentEngine().config.fullText;
    return _fnv1a(
      [
        'v$_schemaSyncVersion',
        ctx.removal.name,
        for (final MapEntry<String, String> c in desired.definitions.entries) '${c.key}=${c.value}',
        for (final FluentDbColumn c in desired.columns) if (c.backfill != null) '${c.name}:backfill=${fluentSqlLiteral(c.backfill, enumsAsNames: _tableConfig.storeEnumsAsNames)}', // a backfill fills the rows of a later rebuild
        // An oldName onto a column of the model itself (a swap) changes nothing in the definitions, but it is a change.
        '#renames',
        for (final FluentDbColumn c in desired.columns) if (c.oldName != null && c.oldName != c.name && desired.definitions.containsKey(c.oldName)) '${c.name}<${c.oldName}',
        '#key', ...desired.key,
        '#checks', ...desired.checks,
        '#rowid:${desired.withoutRowId}',
        '#indexes',
        for (final MapEntry<String, FluentIndex> i in desired.indexes.entries) '${i.key}=${_normalizeSql(i.value.createSql(tableName))}',
        '#steps',
        for (final FluentDbMigration step in modelSample.migrations) if (step.hasSteps) '${step.label}=${step.contentHash}',
        '#links', ..._linkTableStatements(),
        for (final FluentRelationLink l in _links) '${l.name}=${_storageOf(l)}',
        '#sync:${_syncColumns != null}',
        if (_single) '#single',
        if (_softDeleteColumn != null) '#stamp:ms', // ISO stamps of older versions are converted once (_adoptMillisStamps)
        if (_microsecondColumns.isNotEmpty) '#us:${_microsecondColumns.join(',')}', // a changed unit is checked against the stored times (_refuseOtherUnit)
        '#iso:6', // ISO dates are padded to six fraction digits once (_adoptIsoFraction)
        '#fk:${ctx.foreignKeys}',
        '#fts:${fullText.name}:${fullTextColumns.join(',')}',
      ].join('\u0001'),
    );
  }

  /// See [fluentSchemaUpToDate]: whether this table needs no sync at all.
  bool _unchangedSince(FluentTableSnapshot? snapshot, FluentSchemaSyncContext ctx, {required Set<String> tables, required String? fullText}) {
    if (snapshot == null || snapshot.fingerprint == null || snapshot.pendingNotNull.isNotEmpty) return false;
    final Duration? retention = ctx.archiveRetention;
    if (retention != null && snapshot.archived.any((a) => ctx.now.difference(a.removedAt) > retention)) return false;
    // Unlabeled steps and indexes that could not be created are reported / retried by the full sync on every start.
    if (modelSample.migrations.any((m) => m.hasSteps && m.label == null)) return false;
    refreshSchema();
    final _DesiredSchema desired = _desiredSchema();
    if (!desired.indexes.keys.every(snapshot.indexes.containsKey)) return false;
    // A column the snapshot does not record was never created (an older version could store such a snapshot).
    if (!desired.definitions.keys.every(snapshot.columns.containsKey)) return false;
    final List<String> needed = [
      tableName,
      for (final FluentRelationLink l in _links) if (l.isManyToMany) l.linkTable!,
      if (_syncColumns != null) ...[_tombstoneTable, _syncStateTable, _outboxTable, _syncMetaTable],
      if (fullText != null) _ftsTable,
    ];
    return needed.every(tables.contains) && snapshot.fingerprint == _fingerprint(desired, ctx);
  }

  FluentSchemaChange _change(FluentSchemaChangeKind kind, String description, {String? subject}) =>
      FluentSchemaChange(kind: kind, table: tableName, description: description, subject: subject);

  /// Columns that a step not yet applied removes for good: they are dropped right away instead of being archived first.
  Set<String> _pendingStepDrops(FluentTableSnapshot snapshot) => {
    for (final FluentDbMigration step in modelSample.migrations)
      if (step.label != null && !snapshot.steps.containsKey(step.label)) ...step.dropColumns,
  };

  _DesiredSchema _desiredSchema() {
    final List<FluentDbColumn> columns = getFullSchema;
    final List<FluentDbColumn> keyColumns = primaryKeyColumns;
    final bool composite = keyColumns.length > 1;
    return _DesiredSchema(
      columns,
      {for (final FluentDbColumn c in columns) c.name: c.sqlDefinitionWith(inlinePrimaryKey: !composite, enumsAsNames: _tableConfig.storeEnumsAsNames)},
      [for (final FluentDbColumn c in keyColumns) c.name],
      [for (final FluentCheck c in modelSample.checks) c.sql, ..._relationConstraints],
      _useWithoutRowId,
      {for (final FluentIndex i in tableIndexes) i.nameFor(tableName): i},
    );
  }

  String _tableSql(String name, Iterable<String> definitions, _DesiredSchema desired) {
    final List<String> parts = [...definitions];
    if (desired.key.length > 1) parts.add('PRIMARY KEY (${desired.key.map((c) => c.quotedIdentifier).join(', ')})');
    parts.addAll(desired.checks);
    return 'CREATE TABLE ${name.quotedIdentifier} (\n  ${parts.join(',\n  ')}\n)${desired.withoutRowId ? ' WITHOUT ROWID' : ''}';
  }

  String _nullableDefinition(FluentDbColumn column) => column.withoutNotNull.sqlDefinitionWith(inlinePrimaryKey: !hasCompositeKey, enumsAsNames: _tableConfig.storeEnumsAsNames);

  Future<FluentTableSnapshot?> _readSnapshot(DatabaseExecutor executor) async {
    final List<Map<String, Object?>> rows = await executor.query(fluentSchemaTable, where: '"table_name" = ?', whereArgs: [tableName], limit: 1);
    if (rows.isEmpty) return null;
    final Object? revision = rows.first['revision'];
    final Object? raw = rows.first['snapshot'];
    try {
      return FluentTableSnapshot.fromJson(tableName, revision! as int, raw! as String);
    } catch (e) {
      // A damaged snapshot must not stop the app: the applied state is read back from the table itself. Applied steps
      // are kept when their labels can be read, else every declared step counts as applied (never run one twice).
      Map<String, String>? steps;
      try {
        steps = ((jsonDecode(raw! as String) as Map<String, dynamic>)['steps'] as Map<String, dynamic>).map((k, v) => MapEntry(k, '$v'));
      } catch (_) {
        steps = null;
      }
      final Map<String, bool>? micros = fluentMicrosecondColumnsOf('$raw');
      // While the units are known, a step with a dateTimeFormat never converts twice: it may still have to run.
      steps ??= {for (final FluentDbMigration m in modelSample.migrations) if (m.hasSteps && m.label != null && (m.dateTimeFormat == null || micros == null)) m.label!: ''};
      _damagedSnapshots[this] = (revision: revision is int ? revision : 0, steps: steps, micros: micros);
      FluentLog.issue(
        FluentIssueKind.schemaFallback,
        'The stored schema snapshot of "$tableName" cannot be read; the applied state is read from the table instead.',
        table: tableName,
        database: dbName,
        tag: '$tableName:schema',
        error: e,
        hint: 'Nothing to do: the next sync stores a new snapshot. Data and archived columns are kept; migration steps are not run again.',
      );
      return null;
    }
  }

  Future<List<_DiskColumn>> _diskColumns(DatabaseExecutor executor) async => [
    for (final Map<String, Object?> r in await executor.rawQuery('PRAGMA table_info(${tableName.quotedIdentifier})'))
      _DiskColumn(
        r['name']! as String,
        ((r['type'] as String?) ?? '').toUpperCase(),
        (r['pk'] as int?) ?? 0,
        notNull: r['notnull'] == 1,
        defaultValue: r['dflt_value'] as String?,
      ),
  ];

  /// The table as it is on disk (`sqlite_master.sql`, parsed).
  Future<_DiskTable> _diskTable(DatabaseExecutor executor) async => _DiskTable.parse(
    (await executor.rawQuery("SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?", [tableName])).firstOrNull?['sql'] as String?,
  );

  Future<bool> _hasRows(DatabaseExecutor executor) async =>
      (await executor.rawQuery('SELECT EXISTS(SELECT 1 FROM ${tableName.quotedIdentifier}) AS e')).first['e'] == 1;

  Future<bool> _hasNulls(DatabaseExecutor executor, String column) async =>
      (await executor.rawQuery('SELECT EXISTS(SELECT 1 FROM ${tableName.quotedIdentifier} WHERE ${column.quotedIdentifier} IS NULL) AS e')).first['e'] == 1;

  Future<FluentTableSnapshot> _createFresh(Transaction txn, _DesiredSchema desired, List<FluentSchemaChange> changes) async {
    final String sql = _tableSql(tableName, desired.definitions.values, desired);
    FluentLog.sql(sql, tag: '$tableName:schema');
    await txn.execute(sql);
    final FluentTableSnapshot snapshot = FluentTableSnapshot(
      table: tableName,
      columns: Map.of(desired.definitions),
      key: desired.key,
      checks: desired.checks,
      withoutRowId: desired.withoutRowId,
    );
    changes.add(_change(FluentSchemaChangeKind.createTable, 'created table with ${desired.definitions.length} columns'));
    await _syncIndexes(txn, desired, snapshot, changes, rebuilt: true);
    return snapshot;
  }

  /// First sync of a table without snapshot (created before snapshots existed, or by other code): reconstruct the
  /// applied state from the database.
  ///
  /// The snapshot records what is really on disk (column definitions and table constraints of `sqlite_master.sql`),
  /// so every rule of the model the table lacks (NOT NULL, UNIQUE, REFERENCES, CHECK, ...) is seen as a change and
  /// applied by this first sync (usually one rebuild). A definition that already matches is recorded as the model's.
  Future<FluentTableSnapshot> _bootstrapSnapshot(Transaction txn, _DesiredSchema desired, List<_DiskColumn> disk) async {
    final _DiskTable table = await _diskTable(txn);
    final Map<String, String> columns = {};
    final List<FluentArchivedColumn> archived = [];

    for (final _DiskColumn d in disk) {
      final RegExpMatch? archive = _archiveName.firstMatch(d.name);
      if (archive != null) {
        archived.add(FluentArchivedColumn(original: archive.group(1)!, archivedAs: d.name, type: d.type, revision: int.parse(archive.group(2)!), removedAt: FluentClock.now()));
        continue;
      }
      final String? wanted = desired.definitions[d.name];
      final String? onDisk = table.columns[d.name];
      if (onDisk == null) {
        // The statement could not be read: the declared type only (a difference in rules then takes one rebuild).
        columns[d.name] = '${d.name.quotedIdentifier} ${d.type}${d.notNull ? ' NOT NULL' : ''}${d.defaultValue != null ? ' DEFAULT ${d.defaultValue}' : ''}';
      } else {
        columns[d.name] = wanted != null && _canonicalSql(_definitionBody(onDisk)) == _canonicalSql(_definitionBody(wanted)) ? wanted : onDisk;
      }
    }

    final List<_DiskColumn> pk = disk.where((d) => d.pk > 0).toList()..sort((a, b) => a.pk.compareTo(b.pk));
    // Table constraints as on disk (a composite PRIMARY KEY is the snapshot's key, not a check).
    final Map<String, String> wantedChecks = {for (final String c in desired.checks) _canonicalSql(c): c};
    final List<String> checks = [
      for (final String c in table.constraints)
        if (!RegExp(r'^PRIMARY\s+KEY', caseSensitive: false).hasMatch(c)) wantedChecks[_canonicalSql(c)] ?? c,
    ];

    // Only indexes of the model's names and definitions are the library's; every other index (even one named idx_<table>_...) is the app's.
    final Map<String, String> indexes = {};
    for (final Map<String, Object?> r in await txn.query('sqlite_master', columns: ['name', 'sql'], where: "type = 'index' AND tbl_name = ? AND sql IS NOT NULL", whereArgs: [tableName])) {
      final String name = r['name']! as String;
      final FluentIndex? wanted = desired.indexes[name];
      // Only an identical index is taken over; one of the same name with another definition is the app's (reported by _syncIndexes).
      // 1.x wrote its indexes without quotes (`CREATE INDEX idx_t_c ON t (c)`): the same index, recorded as the model's.
      if (wanted != null && _sameIndexSql(r['sql']! as String, wanted.createSql(tableName))) indexes[name] = _normalizeSql(wanted.createSql(tableName));
    }

    final Map<String, String> steps = {};
    final bool legacy = (await txn.query('sqlite_master', where: "type = 'table' AND name = '__fluent_migrations'")).isNotEmpty;
    if (legacy) {
      for (final Map<String, Object?> r in await txn.query('__fluent_migrations', columns: ['version'], where: '"table_name" = ?', whereArgs: [tableName])) {
        steps['v${r['version']}'] = '';
      }
    }

    FluentLog.debug('Schema snapshot of "$tableName" initialized from the database', tag: '$tableName:schema');
    return FluentTableSnapshot(
      table: tableName,
      columns: columns,
      key: [for (final _DiskColumn d in pk) d.name],
      checks: checks,
      withoutRowId: table.withoutRowId,
      indexes: indexes,
      archived: archived,
      steps: steps,
      // Past the archives on disk, so a new archive never takes the name of an old one.
      revision: archived.fold<int>(0, (m, a) => a.revision > m ? a.revision : m),
    );
  }

  /// Removes archived columns older than `ctx.archiveRetention` right away (see `FluentDb.purgeArchivedColumns`), and
  /// brings the full-text index in line with the table again (its triggers and revision follow a rebuild).
  Future<void> purgeArchives(Transaction txn, FluentSchemaSyncContext ctx) async {
    await syncTable(txn, ctx, existsOnDisk: true);
    await syncFullText(txn, ctx.fullText, changes: ctx.changes);
  }
}
