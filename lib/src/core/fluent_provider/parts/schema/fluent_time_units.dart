// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../../fluent_provider.dart';

// Owns the unit of stored times. A stored number does not say whether it is milliseconds or microseconds
// (`FluentDateTimeFormat.timestampMicros`), so the snapshot records it (`FluentTableSnapshot.microsecondColumns`). The
// library never converts stored times: a model that reads another unit is refused, until a step of the app converts them
// and says so (`FluentDbMigration.dateTimeFormat`).

/// The unit [format] stores numbers in, in words.
String _unitName({required bool micros}) => micros ? 'microseconds' : 'milliseconds';

/// The part of a `FluentDbMigration` that converts times: a step without SQL and code only says what is stored.
extension _FluentTimeStep on FluentDbMigration {
  bool get _onlyDeclares => rawSql.isEmpty && onMigrate == null;
}

/// Refuses a database opened read-only whose stored times have another unit than its models read, or an unknown one: no
/// step can convert them there, and every time would be wrong by a factor of 1000. A model that knows better says so with
/// a step that has a `dateTimeFormat` and nothing to run.
Future<void> checkFluentTimeUnits(DatabaseExecutor db, Iterable<FluentProvider> providers) async {
  final Set<String> tables = {for (final Map<String, Object?> r in await db.query('sqlite_master', columns: ['name'], where: "type = 'table'")) r['name']! as String};
  final Map<String, FluentTableSnapshot> snapshots = tables.contains(fluentSchemaTable) ? {for (final FluentTableSnapshot s in await readFluentSchemaSnapshots(db)) s.table: s} : const {};
  for (final FluentProvider p in providers) {
    if (tables.contains(p.tableName)) await p._checkReadOnlyUnits(db, snapshots[p.tableName]);
  }
}

/// Refuses a schema sync whose steps converted the times of a key but not the references to it (or the other way round):
/// the start-up clean-up would take those rows for orphans and delete them. [ctx] knows the converted columns; costs
/// nothing when there are none.
Future<void> checkFluentConvertedReferences(DatabaseExecutor txn, Iterable<FluentProvider> providers, FluentSchemaSyncContext ctx) async {
  // A plan without the code of the steps saw only a part of the conversion.
  if (ctx.convertedTimes.isEmpty || ctx.skippedCode.isNotEmpty) return;
  for (final FluentProvider p in providers) {
    for (final _TimeReference r in p._references()) {
      final Set<String> keys = ctx.convertedTimes[r.parent.tableName] ?? const {};
      final Set<String> own = ctx.convertedTimes[r.table] ?? const {};
      final List<int> times = [for (int i = 0; i < r.keys.length; i++) if (keys.contains(r.keys[i]) || own.contains(r.columns[i])) i];
      if (times.isEmpty) continue;
      final String child = r.table.quotedIdentifier;
      final String parent = r.parent.tableName.quotedIdentifier;
      String match(String Function(String key, String column) time) => [
        for (int i = 0; i < r.keys.length; i++)
          times.contains(i) ? time('p.${r.keys[i].quotedIdentifier}', 'c.${r.columns[i].quotedIdentifier}') : 'p.${r.keys[i].quotedIdentifier} = c.${r.columns[i].quotedIdentifier}',
      ].join(' AND ');
      String exists(String condition) => 'EXISTS (SELECT 1 FROM $parent p WHERE $condition)';
      // A reference that finds no row, but would find one in the other unit.
      final List<Map<String, Object?>> found = await txn.rawQuery(
        'SELECT 1 FROM $child c WHERE ${r.only == null ? '' : 'c.${r.only} AND '}NOT ${exists(match((k, c) => '$k = $c'))} '
        'AND (${exists(match((k, c) => '$k = $c * 1000'))} OR ${exists(match((k, c) => 'CAST($k AS INTEGER) = ${_floorToMillis(c)}'))}) LIMIT 1',
      );
      if (found.isEmpty) continue;
      final String columns = [for (final int i in times) '"${r.table}.${r.columns[i]}"'].join(', ');
      throw FluentSchemaException(
        'A migration step converted the times of the key of "${r.parent.tableName}" or of $columns, which references it, but not both; nothing was changed.',
        modelName: r.parent.tableName,
        columnName: r.columns[times.first],
        code: FluentErrorCode.migrationRefused,
        hint: 'Rows whose reference finds no row are deleted as orphans, so convert both in the same step: the key and $columns, with the same factor.',
      );
    }
  }
}

/// The time [column] (SQL, microseconds) as milliseconds, rounded down like `DateTime.millisecondsSinceEpoch`, also
/// before 1970.
String _floorToMillis(String column) {
  final String us = 'CAST($column AS INTEGER)';
  return '($us - (($us % 1000) + 1000) % 1000) / 1000';
}

/// Reference columns stored in [table] (a model or a link table) that hold the [keys] of [parent]; [only]: the SQL
/// condition (on a column of [table]) of a polymorphic one.
class _TimeReference {
  _TimeReference(this.table, this.columns, this.parent, this.keys, {this.only});

  final String table;
  final List<String> columns;
  final FluentProvider parent;
  final List<String> keys;
  final String? only;
}

extension _FluentTimeUnits<T extends FluentStorable> on FluentProvider<T> {
  bool get _readsMicros => _tableConfig.dateTimeFormat == FluentDateTimeFormat.timestampMicros;

  /// Whether [c] may hold a `DateTime` in the format of the table: through the built-in codec, and not one of the
  /// library's own time columns (always milliseconds). What a converter stores only the app knows.
  bool _mayHoldTimes(FluentDbColumn c) =>
      !_converters.containsKey(c.name) &&
      (c.valueKind == null || c.valueKind == FluentValueKind.dateTime) &&
      !_isTimeColumn(c.name) && !_hiddenColumns.contains(c.name) && c.name != _metadataColumn;

  /// SQL: the row holds a time as a number in [column]. [everyNumber]: the column holds nothing but times; else only the
  /// rows whose type tag says so. ISO text is no number.
  String _holdsTime(String column, {required bool everyNumber}) {
    final String q = column.quotedIdentifier;
    final String number = "(typeof($q) IN ('integer', 'real') OR (typeof($q) = 'text' AND $q GLOB '*[0-9]*' AND $q NOT GLOB '*[^0-9.-]*' AND $q NOT GLOB '?*-*'))";
    return everyNumber ? number : '$number AND (${_tagLike(column, 'datetime')} OR ${_tagLike(column, 'datetime_utc')})';
  }

  /// The columns of [sources] (model column → its name on disk) that hold times in another unit than [micros], given the
  /// recorded [units]; the value: the column holds nothing but times (see [_holdsTime]). One statement, and none while
  /// every recorded unit fits.
  Future<Map<String, bool>> _timesInOtherUnit(DatabaseExecutor ex, Map<String, String> sources, Map<String, bool> units, {required bool micros, required bool hasMetadata}) async {
    final Map<String, bool> candidates = {
      for (final FluentDbColumn c in getFullSchema)
        if (sources[c.name] case final String source when _mayHoldTimes(c) && units.containsKey(source) != micros)
          // A column that was declared as a DateTime holds only times, also when it lost its kind.
          if (c.valueKind == FluentValueKind.dateTime || (units[source] ?? false)) c.name: true else if (hasMetadata) c.name: false,
    };
    if (candidates.isEmpty) return {};
    final List<String> names = candidates.keys.toList();
    final Map<String, Object?> found = (await ex.rawQuery(
      'SELECT ${[for (int i = 0; i < names.length; i++) 'EXISTS (SELECT 1 FROM ${tableName.quotedIdentifier} WHERE ${_holdsTime(sources[names[i]]!, everyNumber: candidates[names[i]]!)}) AS c$i'].join(', ')}',
    )).single;
    return {for (int i = 0; i < names.length; i++) if (found['c$i'] == 1) names[i]: candidates[names[i]]!};
  }

  /// [_timesInOtherUnit] for the columns of the model under their own names.
  Future<Map<String, bool>> _liveTimesInOtherUnit(DatabaseExecutor ex, FluentTableSnapshot snapshot, {required bool micros}) => _timesInOtherUnit(
    ex,
    {for (final FluentDbColumn c in getFullSchema) c.name: c.name},
    snapshot.microsecondColumns,
    micros: micros,
    hasMetadata: true, // every synchronized table has the column
  );

  /// Before anything is changed: the columns of [sources] whose stored times the model reads in another unit. They need a
  /// step that is still to run and ends in the unit of the model; without one the start is refused.
  Future<Map<String, bool>> _refuseOtherUnit(DatabaseExecutor ex, Map<String, String> sources, FluentTableSnapshot snapshot, {required bool hasMetadata}) async {
    final Map<String, bool> other = await _timesInOtherUnit(ex, sources, snapshot.microsecondColumns, micros: _readsMicros, hasMetadata: hasMetadata);
    if (other.isEmpty) return other;
    final FluentDateTimeFormat? last = modelSample.migrations.where((m) => m.dateTimeFormat != null && m.label != null && !snapshot.steps.containsKey(m.label)).lastOrNull?.dateTimeFormat;
    if (last == null || (last == FluentDateTimeFormat.timestampMicros) != _readsMicros) throw _otherUnit(other);
    return other;
  }

  /// The error for [columns] (value: see [_timesInOtherUnit]) whose stored times have another unit than the model reads.
  FluentSchemaException _otherUnit(Map<String, bool> columns, {bool readOnly = false}) {
    final bool micros = _readsMicros;
    final String format = 'FluentDateTimeFormat.${_tableConfig.dateTimeFormat.name}';
    final String names = columns.keys.map((c) => '"$c"').join(', ');
    // A label of its own: a table may change its format more than once.
    final Set<String?> labels = {for (final FluentDbMigration m in modelSample.migrations) m.label};
    final String base = '${tableName}_times_${micros ? 'us' : 'ms'}';
    String id = base;
    for (int n = 2; labels.contains(id); n++) {
      id = '${base}_$n';
    }
    final String declare = 'If the numbers are ${_unitName(micros: micros)} already (written by a converter of the app or by another tool), use the step without rawSql.';
    return FluentSchemaException(
      'The times stored in $names of "$tableName" are recorded as ${_unitName(micros: !micros)} (or their unit is not known), but the model reads ${_unitName(micros: micros)} ($format); nothing was changed.',
      modelName: modelType.toString(),
      columnName: columns.keys.first,
      code: FluentErrorCode.migrationRefused,
      hint: readOnly
          ? 'A read-only database cannot be converted: set the dateTimeFormat the file was written with, or write the file again with the current models. '
                "If the numbers are ${_unitName(micros: micros)} already, say so with a step: FluentDbMigration(id: '$id', dateTimeFormat: $format)."
          : 'Stored times are never converted by themselves. Go back to the old dateTimeFormat, or add a step that converts them once and says so '
                '(add your own tables that hold the same times):\n'
                "FluentDbMigration(id: '$id', dateTimeFormat: $format, rawSql: [\n"
                // Double quotes: a statement may end with a text in single quotes, never with an identifier.
                '${_conversionSql(columns).map((s) => '  r"""$s""",\n').join()}'
                ']),\n$declare',
    );
  }

  /// The statements that convert the times in [columns], and in the references to them, to the unit of the model.
  List<String> _conversionSql(Map<String, bool> columns) {
    String converted(String column) {
      final String q = column.quotedIdentifier;
      // Whole milliseconds exactly (also far in the future), then the fraction: it holds microseconds, see below.
      if (_readsMicros) return 'CAST($q AS INTEGER) * 1000 + CAST(round(($q - CAST($q AS INTEGER)) * 1000) AS INTEGER)';
      // ISO text keeps microseconds, so the numbers beside it keep theirs: milliseconds with a fraction.
      return _tableConfig.dateTimeFormat == FluentDateTimeFormat.iso8601 ? "printf('%.3f', $q / 1000.0)" : _floorToMillis(q);
    }

    String update(String table, String column, String where) => 'UPDATE ${table.quotedIdentifier} SET ${column.quotedIdentifier} = ${converted(column)} WHERE $where';
    final Set<String> references = {
      for (final FluentProvider p in <FluentProvider>{this, ..._relationPeers})
        for (final _TimeReference r in p._references())
          if (identical(r.parent, this))
            for (int i = 0; i < r.keys.length; i++)
              // A reference the other model declares as a DateTime is converted by a step of that model.
              if (columns.containsKey(r.keys[i]) && !(r.table == p.tableName && p._valueKinds[r.columns[i]] == FluentValueKind.dateTime))
                update(r.table, r.columns[i], '${r.columns[i].quotedIdentifier} IS NOT NULL${r.only == null ? '' : ' AND ${r.only}'}'),
    };
    return [
      for (final MapEntry<String, bool> c in columns.entries) update(tableName, c.key, _holdsTime(c.key, everyNumber: c.value)),
      ...references,
    ];
  }

  /// The references stored in this table and in the link tables of its relations.
  Iterable<_TimeReference> _references() sync* {
    for (final FluentRelationLink link in _incomingLinks) {
      if (!link.isPolymorphic) yield _TimeReference(tableName, link.foreignKeys, link.owner, link.referencedColumns);
    }
    for (final FluentRelationLink link in _links) {
      if (link.type == FluentRelationType.oneOf) {
        for (final MapEntry<String, FluentProvider> t in link.targets.entries) {
          yield _TimeReference(tableName, link.columnsFor(t.key), t.value, t.value.keyColumnNames.toList(), only: '${link.typeColumn!.quotedIdentifier} = ${fluentSqlLiteral(t.key)}');
        }
      } else if (link.isReference) {
        yield _TimeReference(tableName, link.foreignKeys, link.target, link.referencedColumns);
      } else if (link.isManyToMany && !link.isThrough) {
        yield _TimeReference(link.linkTable!, link.linkOwnerColumns, this, keyColumnNames.toList());
        yield _TimeReference(link.linkTable!, link.linkTargetColumns, link.target, link.target.keyColumnNames.toList());
      }
    }
  }

  /// Records the units after the structure was applied: a column of the model has the unit of the model, but those [other]
  /// (their times wait for a step) the other one; an archived column keeps the unit it had [before] (an archive that is not
  /// in [known] was the live column of its original name until now).
  void _recordTimeUnits(FluentTableSnapshot snapshot, {Map<String, bool> other = const {}, Map<String, bool> before = const {}, Set<String> known = const {}}) {
    snapshot.microsecondColumns
      ..clear()
      ..addAll(_unitsWith(other))
      ..addAll({for (final FluentArchivedColumn a in snapshot.archived) a.archivedAs: ?before[known.contains(a.archivedAs) ? a.archivedAs : a.original]});
  }

  /// The microsecond columns of the model (see [FluentTableSnapshot.microsecondColumns]) while [other] have the other unit.
  Map<String, bool> _unitsWith(Map<String, bool> other) => {
    for (final FluentDbColumn c in getFullSchema) if (_mayHoldTimes(c) && other.containsKey(c.name) != _readsMicros) c.name: other[c.name] ?? c.valueKind == FluentValueKind.dateTime,
  };

  /// Every column of the model is stored in microseconds ([micros]) or milliseconds now: a step said so.
  void _setTimeUnits(FluentTableSnapshot snapshot, {required bool micros}) {
    for (final FluentDbColumn c in getFullSchema) {
      if (!_mayHoldTimes(c)) continue;
      micros ? snapshot.microsecondColumns[c.name] = c.valueKind == FluentValueKind.dateTime : snapshot.microsecondColumns.remove(c.name);
    }
  }

  /// Rows without a value in a column that became NOT NULL in the same start as its times were converted get its backfill
  /// or default now: before the step, the column would have held both units.
  Future<void> _fillAfterConversion(Transaction txn, _DesiredSchema desired, FluentTableSnapshot snapshot, FluentSchemaSyncContext ctx) async {
    for (final FluentDbColumn c in desired.columns) {
      if (!ctx.otherUnit.containsKey(c.name) || !snapshot.pendingNotNull.contains(c.name)) continue;
      final Object? value = c.defaultValue ?? c.backfill;
      if (value == null || value is FluentSqlExpression) continue; // an expression runs at the next start
      final String q = c.name.quotedIdentifier;
      await txn.rawUpdate('UPDATE ${tableName.quotedIdentifier} SET $q = ${fluentSqlLiteral(value, enumsAsNames: _tableConfig.storeEnumsAsNames)} WHERE $q IS NULL');
    }
  }

  /// After `restoreColumns` copied the archive [archivedAs] into [target] (with its type tags): the restored times keep the
  /// unit they were archived in, so a later step has to convert them. A column cannot hold both units.
  Future<void> _adoptArchivedUnit(Transaction txn, FluentTableSnapshot snapshot, FluentDbColumn target, String archivedAs, {required String step}) async {
    final bool micros = snapshot.microsecondColumns.containsKey(archivedAs);
    if (!_mayHoldTimes(target) || micros == snapshot.microsecondColumns.containsKey(target.name)) return;
    final String holds = _holdsTime(target.name, everyNumber: target.valueKind == FluentValueKind.dateTime || (snapshot.microsecondColumns[archivedAs] ?? false));
    final String archive = archivedAs.quotedIdentifier;
    Future<bool> any(String where) async => (await txn.rawQuery('SELECT EXISTS (SELECT 1 FROM ${tableName.quotedIdentifier} WHERE $holds AND $where) AS e')).single['e'] == 1;
    if (!await any('$archive IS NOT NULL')) return;
    if (await any('$archive IS NULL')) {
      throw FluentSchemaException(
        'The archived times were stored in ${_unitName(micros: micros)}, but "${target.name}" of "$tableName" already holds times in ${_unitName(micros: !micros)}; one column cannot hold both.',
        modelName: modelType.toString(),
        columnName: target.name,
        code: FluentErrorCode.migrationRefused,
        hint: 'Restore them into a column of their own in step "$step", and convert that column in a later step with dateTimeFormat.',
      );
    }
    micros ? snapshot.microsecondColumns[target.name] = target.valueKind == FluentValueKind.dateTime : snapshot.microsecondColumns.remove(target.name);
  }

  /// See [checkFluentTimeUnits]. [snapshot] `null`: nobody recorded a unit; milliseconds are taken as they always were,
  /// microseconds are not guessed.
  Future<void> _checkReadOnlyUnits(DatabaseExecutor db, FluentTableSnapshot? snapshot) async {
    final Map<String, bool> units = snapshot?.microsecondColumns ?? const {};
    if (units.isEmpty && !_readsMicros) return;
    final FluentDbMigration? last = modelSample.migrations.where((m) => m.dateTimeFormat != null).lastOrNull;
    if (last != null && last._onlyDeclares && (last.dateTimeFormat == FluentDateTimeFormat.timestampMicros) == _readsMicros) return;
    final Set<String> onDisk = {for (final _DiskColumn d in await _diskColumns(db)) d.name};
    final Map<String, bool> other = await _timesInOtherUnit(db, {for (final String c in onDisk) c: c}, units, micros: _readsMicros, hasMetadata: onDisk.contains(_metadataColumn));
    if (other.isNotEmpty) throw _otherUnit(other, readOnly: true);
  }
}
