// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../../fluent_provider.dart';

// Owns the table rebuild (copying rows, constraints, triggers), the indexes and the migration steps.

extension _FluentSchemaRebuild<T extends FluentStorable> on FluentProvider<T> {
  /// A migration statement that returns rows and so cannot go through `execute` on Android.
  static final RegExp _returnsRows = RegExp(r'^\s*(SELECT|VALUES)\b', caseSensitive: false);

  /// Copies the rows of the table into the rebuilt [temp] table. [sources] maps every target column to the SQL that
  /// reads its value from the old table (`s`); [rowId] copies the rowid too (FTS content and other references to
  /// rowids stay valid).
  ///
  /// Rows the new schema rejects (a new / stricter CHECK, a new UNIQUE or key) are never dropped: they are moved to
  /// the quarantine table `__fluent_rejected_<table>_r<revision>` with a warning that says how to fix and restore them.
  /// They are found by the copied key, or row by row ([sourceKey]: rowid, or the old key of a WITHOUT ROWID table) when
  /// the key does not tell them apart. When every row would be rejected the schema itself is probably wrong, so the
  /// error is kept (nothing changes).
  Future<void> _copyRows(
    Transaction txn,
    String temp,
    Map<String, String> copyFrom,
    Map<String, String> sources,
    _DesiredSchema desired, {
    required bool rowId,
    required List<String> sourceKey,
    required int revision,
    required List<FluentSchemaChange> changes,
  }) async {
    final String table = tableName.quotedIdentifier;
    final String targets = [if (rowId) '"rowid"', ...copyFrom.keys.map((c) => c.quotedIdentifier)].join(', ');
    final String values = [if (rowId) 's."rowid"', for (final String c in copyFrom.keys) sources[c]!].join(', ');
    try {
      await txn.execute('INSERT INTO $temp ($targets) SELECT $values FROM $table s');
      return;
    } on DatabaseException catch (e) {
      final String text = e.toString();
      if (!_rejectsRow(e)) rethrow;
      final int total = Sqflite.firstIntValue(await txn.rawQuery('SELECT COUNT(*) FROM $table')) ?? 0;
      // A name no table has yet: two rebuilds of one sync (a structure change and a step) must not share a quarantine,
      // and an earlier quarantine table is never overwritten.
      String quarantine = '__fluent_rejected_${tableName}_r$revision';
      for (int n = 2; (await txn.rawQuery("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?", [quarantine])).isNotEmpty; n++) {
        quarantine = '__fluent_rejected_${tableName}_r${revision}_$n';
      }
      final String q = quarantine.quotedIdentifier;
      final String restoreId = quarantine.substring('__fluent_rejected_${tableName}_r'.length);
      int rejected = 0;

      // Fast path: copy what fits, then find the rejected rows by the copied key.
      final bool keyCopied = desired.key.isNotEmpty && desired.key.every(copyFrom.containsKey);
      if (keyCopied) {
        await txn.execute('DELETE FROM $temp');
        await txn.execute('INSERT OR IGNORE INTO $temp ($targets) SELECT $values FROM $table s');
        final String missing = 'NOT EXISTS (SELECT 1 FROM $temp t WHERE ${desired.key.map((k) => 't.${k.quotedIdentifier} IS ${sources[k]!}').join(' AND ')})';
        final int copied = Sqflite.firstIntValue(await txn.rawQuery('SELECT COUNT(*) FROM $temp')) ?? 0;
        rejected = Sqflite.firstIntValue(await txn.rawQuery('SELECT COUNT(*) FROM $table s WHERE $missing')) ?? 0;
        // Valid only when every row not copied is found by its key (duplicates of a new key are not).
        if (rejected > 0 && rejected < total && copied + rejected == total) {
          await txn.execute('DROP TABLE IF EXISTS $q');
          await txn.execute('CREATE TABLE $q AS SELECT * FROM $table s WHERE $missing');
        } else {
          rejected = 0;
        }
      }

      // Row by row: each row is copied or moved to the quarantine on its own.
      if (rejected == 0 && sourceKey.isNotEmpty) {
        await txn.execute('DELETE FROM $temp');
        await txn.execute('DROP TABLE IF EXISTS $q');
        await txn.execute('CREATE TABLE $q AS SELECT * FROM $table WHERE 0');
        final String match = sourceKey.map((c) => 's.${c.quotedIdentifier} IS ?').join(' AND ');
        // Aliased: SQLite names a selected rowid after its INTEGER PRIMARY KEY column.
        final String ids = [for (int i = 0; i < sourceKey.length; i++) '${sourceKey[i].quotedIdentifier} AS "k$i"'].join(', ');
        final String order = [for (int i = 0; i < sourceKey.length; i++) '"k$i"'].join(', ');
        for (final Map<String, Object?> row in await txn.rawQuery('SELECT $ids FROM $table ORDER BY $order')) {
          final List<Object?> args = [for (int i = 0; i < sourceKey.length; i++) row['k$i']];
          try {
            await txn.execute('INSERT INTO $temp ($targets) SELECT $values FROM $table s WHERE $match', args);
          } on DatabaseException catch (rowError) {
            if (!_rejectsRow(rowError)) rethrow;
            await txn.execute('INSERT INTO $q SELECT * FROM $table s WHERE $match', args);
            rejected++;
          }
        }
      }
      if (rejected == 0 || rejected == total) {
        await txn.execute('DROP TABLE IF EXISTS $q');
        rethrow;
      }

      changes.add(_change(FluentSchemaChangeKind.quarantineRows, 'moved $rejected row(s) the new schema rejects to "$quarantine"'));
      FluentLog.issue(
        FluentIssueKind.rowsQuarantined,
        '$rejected of $total row(s) of "$tableName" violate the new schema (${_constraintName(text)}); they were moved to "$quarantine", nothing was deleted.',
        table: tableName,
        tag: '$tableName:schema',
        hint: 'Look at them: rawQuery(\'SELECT * FROM $quarantine\'). Fix and move them back with a migration step, e.g. '
            'FluentDbMigration(id: "restore_rejected_$restoreId", rawSql: [\'INSERT INTO $tableName (...) SELECT ... FROM $quarantine WHERE <now valid>\', '
            '\'DROP TABLE $quarantine\']). To undo the schema change, revert the model: the rows are still in the quarantine table.',
      );
    }
  }

  /// Whether [e] is a constraint a row breaks (UNIQUE / key / CHECK): such rows go to the quarantine.
  static bool _rejectsRow(DatabaseException e) {
    final String text = e.toString();
    return e.isUniqueConstraintError() || text.contains('CHECK constraint') || text.contains('UNIQUE constraint');
  }

  static String _constraintName(String text) => RegExp(r'(\w+ constraint failed[^,)\n]*)').firstMatch(text)?.group(1) ?? 'constraint failed';

  /// Rebuilds the table as [target] (name → definition), copying data from [copyFrom] (target → source column).
  ///
  /// Foreign keys must be off (FluentDb does this before the schema transaction). Views, triggers and indexes the
  /// app created itself (not in [managedIndexes] or the model) are recreated; one that no longer fits is reported
  /// and recorded as [FluentSchemaChangeKind.viewOrTriggerLost]. Rowids, the AUTOINCREMENT counter and NOT NULL
  /// columns with a default (NULLs get the default) are carried over.
  Future<void> _rebuild(
    Transaction txn,
    Map<String, String> target,
    Map<String, String> copyFrom,
    _DesiredSchema desired, {
    required Set<String> managedIndexes,
    required int revision,
    required List<FluentSchemaChange> changes,
    Map<String, String> fills = const {},
    Set<String> sourceExists = const {},
  }) async {
    final String table = tableName.quotedIdentifier;
    final String tempName = '__fluent_tmp_$tableName';
    final String temp = tempName.quotedIdentifier;

    final List<Map<String, Object?>> dependents = [
      for (final Map<String, Object?> d in await txn.rawQuery(
        "SELECT type, name, sql FROM sqlite_master WHERE sql IS NOT NULL AND "
        "((type IN ('trigger', 'index') AND tbl_name = ?) OR (type IN ('view', 'trigger') AND sql LIKE ?))",
        [tableName, '%$tableName%'],
      ))
        if (d['type'] != 'index' || !_libraryIndex(d['name']! as String, desired, managedIndexes)) d,
    ];
    // The columns each app index has now: the SQLite of iOS / Android (DQS=3) recreates an index on a removed column as an
    // index on a string (no error), which is caught below by a column that is gone.
    Future<int> indexColumns(String index) async => [
      for (final Map<String, Object?> k in await txn.rawQuery('PRAGMA index_info(${index.quotedIdentifier})')) if (((k['cid'] as int?) ?? -1) >= 0) k,
    ].length;
    final Map<String, int> columnsBefore = {
      for (final Map<String, Object?> d in dependents)
        if (d['type'] == 'index') d['name']! as String: await indexColumns(d['name']! as String),
    };
    // Views and triggers of other tables that use this table would stop the rename below ("no such table").
    for (final Map<String, Object?> d in dependents) {
      final String name = (d['name']! as String).quotedIdentifier;
      if (d['type'] == 'view') await txn.execute('DROP VIEW IF EXISTS $name');
      if (d['type'] == 'trigger') await txn.execute('DROP TRIGGER IF EXISTS $name');
    }

    final List<_DiskColumn> sourceColumns = await _diskColumns(txn);
    final _DiskTable source = await _diskTable(txn);
    Future<bool> hasSequenceTable() async => (await txn.rawQuery("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'sqlite_sequence'")).isNotEmpty;
    final int? sequence = await hasSequenceTable() ? Sqflite.firstIntValue(await txn.rawQuery('SELECT seq FROM sqlite_sequence WHERE name = ?', [tableName])) : null;

    await txn.execute('DROP TABLE IF EXISTS $temp');
    final String createSql = _tableSql(tempName, target.values, desired);
    FluentLog.sql(createSql, tag: '$tableName:schema');
    await txn.execute(createSql);

    if (copyFrom.isNotEmpty) {
      // A NOT NULL column with a default takes the default where the old column has NULL (as an ADD COLUMN would).
      final Map<String, String> sources = {
        for (final MapEntry<String, String> c in copyFrom.entries)
          // A backfill fills the rows that have no value (a new column has no source: its literal is the value).
          c.key: fills.containsKey(c.key) ? (sourceExists.contains(c.key) ? 'COALESCE(s.${c.value.quotedIdentifier}, ${fills[c.key]})' : fills[c.key]!) : 's.${c.value.quotedIdentifier}',
      };
      bool rowIdAlias = false;
      for (final Map<String, Object?> info in await txn.rawQuery('PRAGMA table_info($temp)')) {
        final String name = info['name']! as String;
        final int pk = (info['pk'] as int?) ?? 0;
        if (pk == 1 && desired.key.length == 1 && ((info['type'] as String?) ?? '').toUpperCase() == 'INTEGER') rowIdAlias = true;
        final String? fallback = info['dflt_value'] as String?;
        if (info['notnull'] == 1 && pk == 0 && fallback != null && sources.containsKey(name)) sources[name] = 'COALESCE(${sources[name]}, ($fallback))';
      }
      // Rowids are kept, unless the new table's INTEGER PRIMARY KEY (the rowid itself) is copied.
      final bool rowId = !source.withoutRowId && !desired.withoutRowId && !(rowIdAlias && copyFrom.containsKey(desired.key.single));
      final List<_DiskColumn> oldKey = sourceColumns.where((d) => d.pk > 0).toList()..sort((a, b) => a.pk.compareTo(b.pk));
      final List<String> sourceKey = source.withoutRowId ? [for (final _DiskColumn d in oldKey) d.name] : const ['rowid'];
      await _copyRows(txn, temp, copyFrom, sources, desired, rowId: rowId, sourceKey: sourceKey, revision: revision, changes: changes);
    }
    await txn.execute('DROP TABLE $table');
    await txn.execute('ALTER TABLE $temp RENAME TO $table');

    // AUTOINCREMENT: the copy only knows the highest id left; ids of deleted rows must not come back.
    if (sequence != null && createSql.toUpperCase().contains('AUTOINCREMENT') && await hasSequenceTable()) {
      final int? now = Sqflite.firstIntValue(await txn.rawQuery('SELECT seq FROM sqlite_sequence WHERE name = ?', [tableName]));
      if (now == null) {
        await txn.rawInsert('INSERT INTO sqlite_sequence (name, seq) VALUES (?, ?)', [tableName, sequence]);
      } else if (now < sequence) {
        await txn.rawUpdate('UPDATE sqlite_sequence SET seq = ? WHERE name = ?', [sequence, tableName]);
      }
    }

    // Views first (triggers may use them), then triggers and the app's own indexes.
    final List<Map<String, Object?>> ordered = [...dependents.where((d) => d['type'] == 'view'), ...dependents.where((d) => d['type'] != 'view')];
    for (final Map<String, Object?> d in ordered) {
      try {
        await txn.execute(d['sql']! as String);
        final String name = d['name']! as String;
        if (d['type'] == 'index' && await indexColumns(name) < (columnsBefore[name] ?? 0)) {
          await txn.execute('DROP INDEX IF EXISTS ${name.quotedIdentifier}');
          throw FluentSchemaException(
            'no such column: a column of index "$name" is not in the rebuilt table',
            hint: 'Recreate the index on columns the table still has.',
          );
        }
        // SQLite accepts a view on a missing column and fails only when it is read: try it, and drop it when it is broken
        // (a broken view would also stop every later ALTER TABLE of the database).
        if (d['type'] == 'view') {
          try {
            await txn.rawQuery('SELECT 1 FROM ${(d['name']! as String).quotedIdentifier} LIMIT 0');
          } catch (_) {
            await txn.execute('DROP VIEW IF EXISTS ${(d['name']! as String).quotedIdentifier}');
            rethrow;
          }
        }
      } catch (e) {
        changes.add(_change(FluentSchemaChangeKind.viewOrTriggerLost, 'could not recreate ${d['type']} "${d['name']}" (it is gone)', subject: d['name']! as String));
        FluentLog.issue(
          FluentIssueKind.viewOrTrigger,
          'Could not recreate ${d['type']} "${d['name']}" after rebuilding "$tableName": ${FluentLog.redact('$e')}',
          table: tableName,
          tag: '$tableName:schema',
          hint: 'It probably uses a column that was removed or renamed. Recreate it with the updated SQL:\n${d['sql']}',
        );
      }
    }
    await _reportBrokenTriggers(txn, ordered);
  }

  /// Finds recreated triggers that no longer fit their tables. SQLite accepts a trigger on a missing column and fails
  /// only when it fires (and then fails every write that fires it). But it compiles the triggers of a table when a
  /// statement that fires them is prepared, so `EXPLAIN INSERT / UPDATE / DELETE` (nothing is executed) reports a broken
  /// body. The error does not name the trigger, so each one is tried alone: inside a savepoint that is rolled back
  /// afterwards, every other trigger is dropped. The trigger is kept (it is the app's code): the issue names it and has
  /// the SQL to fix it. A table that cannot be prepared even without triggers is not judged.
  Future<void> _reportBrokenTriggers(Transaction txn, List<Map<String, Object?>> recreated) async {
    final Set<String> names = {
      for (final Map<String, Object?> d in recreated)
        if (d['type'] == 'trigger' && !(d['name']! as String).startsWith('__fluent_')) d['name']! as String,
    };
    if (names.isEmpty) return;
    final List<Map<String, Object?>> triggers = [
      for (final Map<String, Object?> r in await txn.rawQuery("SELECT name, tbl_name, sql FROM sqlite_master WHERE type = 'trigger' AND sql IS NOT NULL")) r,
    ];
    // The dependents were found by a substring search: only triggers on this table or naming it as a word are judged.
    final RegExp mentions = RegExp('(^|[^A-Za-z0-9_])["`]?${RegExp.escape(tableName)}["`]?([^A-Za-z0-9_]|\$)', caseSensitive: false);
    final List<Map<String, Object?>> mine = [
      for (final Map<String, Object?> r in triggers)
        if (names.contains(r['name']) && (r['tbl_name'] == tableName || mentions.hasMatch(_afterTriggerName(r['sql']! as String)))) r,
    ];
    if (mine.isEmpty) return;

    Future<String?> failure(Map<String, Object?> trigger) async {
      final String owner = trigger['tbl_name']! as String;
      final String table = owner.quotedIdentifier;
      final List<String> columns = [for (final Map<String, Object?> c in await txn.rawQuery('PRAGMA table_info($table)')) (c['name']! as String).quotedIdentifier];
      if (columns.isEmpty) return null;
      final String assign = columns.map((c) => '$c = $c').join(', ');
      for (final String sql in ['INSERT INTO $table DEFAULT VALUES', 'UPDATE $table SET $assign', 'DELETE FROM $table']) {
        try {
          await txn.rawQuery('EXPLAIN $sql');
        } on DatabaseException catch (e) {
          return '$e';
        }
      }
      return null;
    }

    final Map<String, String> broken = {};
    const String savepoint = 'fluent_trigger_check';
    await txn.execute('SAVEPOINT $savepoint');
    try {
      for (final Map<String, Object?> t in mine) {
        await txn.execute(FluentTransactionScope.rollbackToSql(savepoint));
        for (final Map<String, Object?> other in triggers) {
          await txn.execute('DROP TRIGGER IF EXISTS ${(other['name']! as String).quotedIdentifier}');
        }
        // Without any trigger the table must prepare, otherwise the failure is not the trigger's.
        if (await failure(t) != null) continue;
        await txn.execute(t['sql']! as String);
        final String? error = await failure(t);
        if (error != null) broken[t['name']! as String] = error;
      }
    } finally {
      await txn.execute(FluentTransactionScope.rollbackToSql(savepoint));
      await txn.execute('RELEASE $savepoint');
    }
    for (final MapEntry<String, String> b in broken.entries) {
      final String sql = mine.firstWhere((t) => t['name'] == b.key)['sql']! as String;
      FluentLog.issue(
        FluentIssueKind.brokenTrigger,
        'Trigger "${b.key}" no longer fits the schema after "$tableName" was rebuilt: ${_triggerReason(b.value)}; the writes that fire it will fail.',
        details: FluentLog.redact(b.value),
        table: tableName,
        subject: b.key,
        tag: '$tableName:schema',
        hint: 'It was kept as it is (it is your code). Replace it with SQL that fits the new table:',
        code: 'DROP TRIGGER IF EXISTS ${b.key.quotedIdentifier};\n$sql;',
      );
    }
  }

  /// The part of a `CREATE TRIGGER` statement after its name (the name itself could contain the table's name).
  static String _afterTriggerName(String sql) {
    final RegExpMatch? m = RegExp(r'\b(BEFORE|AFTER|INSTEAD)\b', caseSensitive: false).firstMatch(sql);
    return m == null ? sql : sql.substring(m.start);
  }

  /// The short reason out of a SQLite prepare error (`no such column: nick`).
  static String _triggerReason(String error) => RegExp(r'(no such \w+: [^\s,)]+)').firstMatch(error)?.group(1) ?? 'SQLite rejects it';

  /// Whether index [name] belongs to the library: the ones it recorded as created ([managed], the snapshot). Every
  /// other index is the app's, whatever its name (also one named like an index of the model).
  bool _libraryIndex(String name, _DesiredSchema desired, Set<String> managed) => managed.contains(name);

  /// Creates new / changed indexes and drops removed ones (only indexes the library created).
  Future<void> _syncIndexes(Transaction txn, _DesiredSchema desired, FluentTableSnapshot snapshot, List<FluentSchemaChange> changes, {required bool rebuilt}) async {
    final Map<String, String> previous = rebuilt ? const {} : Map.of(snapshot.indexes);
    final Map<String, String> applied = {};

    for (final MapEntry<String, FluentIndex> entry in desired.indexes.entries) {
      final String wanted = _normalizeSql(entry.value.createSql(tableName));
      if (previous[entry.key] == wanted) {
        applied[entry.key] = wanted;
        continue;
      }
      if (previous.containsKey(entry.key)) {
        await txn.execute('DROP INDEX IF EXISTS ${entry.key.quotedIdentifier}');
      } else {
        // An index of this name the library did not create is the app's: it is neither adopted nor replaced.
        final Map<String, Object?>? existing = (await txn.rawQuery("SELECT tbl_name, sql FROM sqlite_master WHERE type = 'index' AND name = ?", [entry.key])).firstOrNull;
        if (existing != null) {
          final String? existingSql = existing['sql'] as String?;
          if (existing['tbl_name'] == tableName && existingSql != null && _sameIndexSql(existingSql, wanted)) {
            applied[entry.key] = wanted;
          } else {
            FluentLog.issue(
              FluentIssueKind.indexSkipped,
              'Index "${entry.key}" of the model for "$tableName" was not created: an index with this name already exists in the database${existing['tbl_name'] == tableName ? ' with another definition' : ' on table "${existing['tbl_name']}"'}.',
              table: tableName,
              subject: entry.key,
              tag: '$tableName:schema',
              hint: 'The existing index was not created by the library, so it is left alone. Give the index in $modelType.indexes another name (FluentIndex(name: "...")), '
                  'or drop the existing one yourself.',
              context: {'indexName': entry.key, 'sql': existingSql},
            );
          }
          continue;
        }
      }
      if (await _createIndexSafely(txn, entry.value)) {
        applied[entry.key] = wanted;
        changes.add(_change(FluentSchemaChangeKind.createIndex, '${previous.containsKey(entry.key) ? 'recreated' : 'created'} index "${entry.key}"', subject: entry.key));
      }
    }
    for (final String name in previous.keys) {
      if (desired.indexes.containsKey(name)) continue;
      await txn.execute('DROP INDEX IF EXISTS ${name.quotedIdentifier}');
      changes.add(_change(FluentSchemaChangeKind.dropIndex, 'dropped index "$name"', subject: name));
    }
    snapshot.indexes
      ..clear()
      ..addAll(applied);
  }

  /// Runs pending one-time steps of [FluentStorable.migrations] in declaration order. [unitsKnown]: `false` for a table
  /// whose units nobody recorded (adopted from another tool): a step that converts times then runs whatever the units say.
  Future<void> _applySteps(Transaction txn, FluentTableSnapshot snapshot, _DesiredSchema desired, FluentSchemaSyncContext ctx, List<FluentSchemaChange> changes, {required bool fresh, bool unitsKnown = true}) async {
    for (final FluentDbMigration step in modelSample.migrations) {
      if (!step.hasSteps) continue;
      final String? label = step.label;
      if (label == null) {
        FluentLog.issue(
          FluentIssueKind.migrationSkipped,
          'Migration step of "$tableName" skipped: it has no version or id.',
          table: tableName,
          tag: '$tableName:migration',
          hint: 'One-time steps run once per database, so they need a label: FluentDbMigration(version: 2, ...) or FluentDbMigration(id: "fix_names", ...).',
        );
        continue;
      }
      final String hash = step.contentHash;
      final String? appliedHash = snapshot.steps[label];
      if (appliedHash != null) {
        if (appliedHash.isNotEmpty && appliedHash != hash) {
          FluentLog.issue(
            FluentIssueKind.migrationSkipped,
            'Migration step "$label" of "$tableName" was changed after it had been applied; it will not run again.',
            table: tableName,
            tag: '$tableName:migration',
            hint: 'Give new steps a new version / id instead of editing an applied one.',
          );
        }
        continue;
      }
      if (fresh) {
        snapshot.steps[label] = hash;
        if (step.rawSql.any((sql) => RegExp(r'^\s*(INSERT|REPLACE)\b', caseSensitive: false).hasMatch(sql))) {
          FluentLog.issue(
            FluentIssueKind.stepOnNewTable,
            'Step "$label" of "$tableName" inserts rows, but the table was just created, so the step was only marked as applied.',
            details: 'Steps change data that already exists; on a new install there is none, so they never run there.',
            table: tableName,
            database: dbName,
            subject: label,
            tag: '$tableName:migration',
            hint: 'Create rows every install needs in code after init (e.g. when count() is 0), not in a migration step.',
            code: 'if (await FluentDb.count<$modelType>() == 0) await FluentDb.saveAll<$modelType>([...]);',
          );
        }
        continue;
      }

      // Android and iOS would run only the first statement and mark the step applied. Not a FluentSchemaException:
      // resetOnSchemaError must not delete the file over a mistake in the app's code.
      if (step.rawSql.any(_FluentReadOnlySql.isSeveralStatements)) {
        throw FluentArgumentException(
          'rawSql',
          'Migration step "$label" of "$tableName" has several statements in one string: Android and iOS would run only the first.',
          hint: "Give each statement its own entry: rawSql: ['UPDATE ...', 'DELETE ...'].",
        );
      }
      final bool? toMicros = step.dateTimeFormat == null ? null : step.dateTimeFormat == FluentDateTimeFormat.timestampMicros;
      try {
        // The SQL and code of a step that converts times run only where there is something to convert: never twice.
        final Map<String, bool> converts = toMicros == null ? const {} : await _liveTimesInOtherUnit(txn, snapshot, micros: toMicros);
        final bool runs = toMicros == null || !unitsKnown || converts.isNotEmpty;
        if (!runs) FluentLog.info('Step "$label" of "$tableName" had no times to convert', tag: '$tableName:migration');
        for (final String sql in runs ? step.rawSql : const <String>[]) {
          FluentLog.sql(sql, tag: '$tableName:migration');
          // Android's `execSQL` refuses a statement that returns rows ("Queries can be performed using rawQuery"): a
          // SELECT / VALUES runs as a query there (the rows are dropped), everything else as a statement.
          if (_returnsRows.hasMatch(sql)) {
            await txn.rawQuery(sql);
          } else {
            await txn.execute(sql);
          }
        }
        if (runs && step.rawSql.isNotEmpty) changes.add(_change(FluentSchemaChangeKind.runStep, 'step "$label": ${step.rawSql.length} SQL statement(s)', subject: label));

        final Set<String> dropArchives = {};
        final List<String> dropLive = [];
        for (final String name in step.dropColumns) {
          if (desired.definitions.containsKey(name)) {
            FluentLog.issue(
              FluentIssueKind.migrationSkipped,
              'dropColumns of step "$label": "$name" is still part of the model, so it is kept.',
              tag: '$tableName:migration',
              hint: 'Remove "$name" from the model (buildJson / tableSchema) first; the step only deletes columns the model no longer has.',
            );
            continue;
          }
          dropArchives.addAll([for (final FluentArchivedColumn a in snapshot.archived) if (a.original == name) a.archivedAs]);
          dropLive.add(name);
        }

        for (final MapEntry<String, String> r in step.restoreColumns.entries) {
          final List<FluentArchivedColumn> candidates = [for (final FluentArchivedColumn a in snapshot.archived) if (a.original == r.key) a]..sort((a, b) => b.revision.compareTo(a.revision));
          if (candidates.isEmpty) {
            FluentLog.issue(FluentIssueKind.migrationSkipped, 'restoreColumns of step "$label": no archived column "${r.key}" in "$tableName".', table: tableName, tag: '$tableName:migration', hint: snapshot.archived.isEmpty ? '"$tableName" has no archived columns; remove the step.' : 'Archived columns of "$tableName": ${snapshot.archived.map((a) => a.original).join(', ')}. Use the original column name.');
            continue;
          }
          final FluentArchivedColumn archive = candidates.first;
          final FluentDbColumn? targetColumn = desired.columns.where((c) => c.name == r.value).firstOrNull;
          if (targetColumn == null) {
            throw FluentSchemaException(
              'restoreColumns target "${r.value}" of step "$label" is not a column of "$tableName".',
              modelName: tableName,
              columnName: r.value,
              hint: 'Add "${r.value}" to the model first, then restore "${r.key}" into it.',
            );
          }
          final String targetType = targetColumn.type == FluentDbDataType.custom ? (targetColumn.customSql ?? '').trim().split(' ').first : targetColumn.type.sql;
          if (_affinity(archive.type) != _affinity(targetType)) {
            throw FluentSchemaException(
              'Archived "${r.key}" of "$tableName" holds ${archive.type} data but "${r.value}" is $targetType.',
              modelName: tableName,
              columnName: r.value,
              hint: 'Restore into a column of the same type, or convert the data with rawSql / onMigrate.',
            );
          }
          await txn.rawUpdate('UPDATE ${tableName.quotedIdentifier} SET ${r.value.quotedIdentifier} = ${archive.archivedAs.quotedIdentifier} WHERE ${archive.archivedAs.quotedIdentifier} IS NOT NULL');
          final String restored = '${archive.archivedAs.quotedIdentifier} IS NOT NULL';
          final bool hasMetadata = desired.definitions.containsKey(_metadataColumn);
          if (hasMetadata) await _restoreInMetadata(txn, r.key, r.value, originalIsLive: desired.definitions.containsKey(r.key), restored: restored);
          await _adoptArchivedUnit(txn, snapshot, targetColumn, archive.archivedAs, step: label);
          dropArchives.add(archive.archivedAs);
          changes.add(_change(FluentSchemaChangeKind.restoreColumn, 'step "$label": restored "${r.key}" into "${r.value}"', subject: r.value));
        }

        if (dropArchives.isNotEmpty) {
          final List<FluentArchivedColumn> keep = [for (final FluentArchivedColumn a in snapshot.archived) if (!dropArchives.contains(a.archivedAs)) a];
          final Map<String, String> target = Map.of(snapshot.columns);
          for (final FluentArchivedColumn a in keep) {
            target[a.archivedAs] = '${a.archivedAs.quotedIdentifier} ${a.type}';
          }
          await _rebuild(txn, target, {for (final String c in target.keys) c: c}, desired, managedIndexes: snapshot.indexes.keys.toSet(), revision: snapshot.revision + 1, changes: changes);
          await _syncIndexes(txn, desired, snapshot, changes, rebuilt: true);
          snapshot.archived
            ..clear()
            ..addAll(keep);
          for (final String a in dropArchives) {
            changes.add(_change(FluentSchemaChangeKind.dropColumn, 'step "$label": removed archived column "$a"', subject: a));
          }
        }

        if (runs && step.onMigrate != null) {
          if (ctx.runCode) {
            // Provider calls inside join this transaction instead of waiting for it.
            await FluentTransactionScope(dbName, txn).run(() => step.onMigrate!(txn));
            changes.add(_change(FluentSchemaChangeKind.runStep, 'step "$label": onMigrate', subject: label));
          } else {
            ctx.skippedCode.add('$tableName.$label');
            changes.add(_change(FluentSchemaChangeKind.runStep, 'step "$label": onMigrate (not run for the plan)', subject: label));
          }
        }
        if (toMicros != null) {
          if (runs) {
            changes.add(_change(FluentSchemaChangeKind.runStep, 'step "$label": the times are stored in ${_unitName(micros: toMicros)} now', subject: label));
            if (!step._onlyDeclares) (ctx.convertedTimes[tableName] ??= {}).addAll(unitsKnown ? converts.keys : {for (final FluentDbColumn c in getFullSchema) if (_mayHoldTimes(c)) c.name});
          }
          _setTimeUnits(snapshot, micros: toMicros);
          unitsKnown = true;
        }
        await _dropStepColumns(txn, dropLive, snapshot, desired, ctx, changes, label);
        snapshot.steps[label] = hash;
      } catch (e, st) {
        // Reported once by FluentDb.init, which receives it.
        throw FluentSchemaException(
          'Migration step "$label" of "$tableName" failed${e is FluentException ? ': ${e.message}' : ''}. Nothing was changed: all schema changes were rolled back.',
          modelName: modelSample.runtimeType.toString(),
          // Never answered with resetOnSchemaError: rows whose times cannot be converted are no reason to delete the file.
          code: toMicros != null || (e is FluentException && e.code == FluentErrorCode.migrationRefused) ? FluentErrorCode.migrationRefused : FluentErrorCode.migrationFailed,
          hint: '${e is FluentException && e.hint != null ? '${e.hint} ' : ''}'
              'Fix the step "$label" in ${modelSample.runtimeType}.migrations. The database is unchanged, so the corrected step runs on the next start.',
          cause: e is FluentException ? e.cause ?? e : e,
          stackTrace: st,
        );
      }
    }
  }

  /// Drops the live columns a finished step lists in `dropColumns` (they were kept while its code ran): with one
  /// `ALTER TABLE` when SQLite can, else with a rebuild.
  Future<void> _dropStepColumns(
    Transaction txn,
    List<String> names,
    FluentTableSnapshot snapshot,
    _DesiredSchema desired,
    FluentSchemaSyncContext ctx,
    List<FluentSchemaChange> changes,
    String label,
  ) async {
    if (names.isEmpty) return;
    final Set<String> onDisk = {for (final _DiskColumn d in await _diskColumns(txn)) d.name};
    final List<String> pendingDrops = [];
    for (final String name in names) {
      if (!onDisk.contains(name)) continue;
      if (ctx.supportsDropColumn && await _alterInPlace(txn, 'ALTER TABLE ${tableName.quotedIdentifier} DROP COLUMN ${name.quotedIdentifier}')) {
        snapshot.columns.remove(name);
        changes.add(_change(FluentSchemaChangeKind.dropColumn, 'step "$label": dropped column "$name" with its data', subject: name));
      } else {
        pendingDrops.add(name);
      }
    }
    if (pendingDrops.isEmpty) return;
    final Map<String, String> target = Map.of(snapshot.columns)..removeWhere((name, _) => pendingDrops.contains(name));
    for (final FluentArchivedColumn a in snapshot.archived) {
      target[a.archivedAs] = '${a.archivedAs.quotedIdentifier} ${a.type}';
    }
    await _rebuild(txn, target, {for (final String c in target.keys) c: c}, desired, managedIndexes: snapshot.indexes.keys.toSet(), revision: snapshot.revision + 1, changes: changes);
    await _syncIndexes(txn, desired, snapshot, changes, rebuilt: true);
    snapshot.columns.removeWhere((name, _) => pendingDrops.contains(name));
    for (final String name in pendingDrops) {
      changes.add(_change(FluentSchemaChangeKind.dropColumn, 'step "$label": dropped column "$name" with its data', subject: name));
    }
  }
}
