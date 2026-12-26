// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../fluent_provider.dart';

// Owns the writing of rows: save strategies, match columns and keys, and partial updates.

extension _FluentCrudWriteRows<T extends FluentStorable> on FluentProvider<T> {
  // ---------------------------------------------------------------------------
  // Writing rows
  // ---------------------------------------------------------------------------

  /// From this many keyed rows an upsert looks the keys up before it writes (see [_writeRows]): the lookup costs one
  /// statement per chunk of keys, an UPDATE that misses costs one per row.
  static const int _upsertLookupRows = 32;

  /// Writes prepared [rows] with [strategy], matching existing rows by the key or by [conflictOn].
  ///
  /// * `upsert`: `UPDATE` the matching rows, then `INSERT` the ones that did not exist (from [_upsertLookupRows] keyed rows
  ///   the existing keys are looked up first: only those are updated). A conflict on another UNIQUE column fails loudly
  ///   (no `INSERT OR IGNORE`).
  /// * `insertOnly`: existing rows are skipped, the others inserted.
  /// * `updateOnly` / `patch`: only existing rows are updated (`patch` leaves `null` fields untouched).
  ///
  /// Soft delete: a row in the trash (matched by the key or by `conflictOn`) counts as missing. `upsert` /
  /// `insertOnly` bring it back (outcome `restored`, together with the children deleted with it; a row whose owner
  /// is still in the trash stays there, outcome `skipped`) and write the new data; `updateOnly` / `patch` skip it.
  /// A live row wins over a trashed one with the same `conflictOn` values. Writes received from the server
  /// ([synced]) update a trashed row in place and leave it in the trash, its sync versions untouched (a local delete
  /// that was not pushed yet stays pending).
  ///
  /// Expiry: a row whose `timeToLive` passed is invisible to reads. `updateOnly` / `patch` skip it (like `findById`),
  /// `insertOnly` writes over it (outcome `inserted`), `upsert` updates it (outcome `updated`; the model's
  /// `timeToLive` renews it; without one it becomes live, no expiry). Server writes ([synced]) match it like any row.
  ///
  /// Rows repeating the same match values in one call are written once (the last one wins; the first for
  /// `insertOnly`) and share its outcome and key. Writes use one `UPDATE` and one `INSERT` batch at most (no
  /// `RETURNING` / `ON CONFLICT`, so every SQLite version works). Returns the outcome and key of every row.
  /// [calls]: the row counts of the calls of a merged batch (the engine's adjacent saves), in call order. One call
  /// writes its updates before its inserts; across calls that order must not change (G7): an insert of an earlier call
  /// that clashes with a UNIQUE value a later call's update frees fails when the calls run one by one. The calls are
  /// then written in groups ([_orderedCallGroups]) that keep the order of every insert and update across calls.
  Future<List<_WrittenRow>> _writeRows(DatabaseExecutor ex, List<Map<String, dynamic>> rows, FluentSaveStrategy strategy, {List<String>? conflictOn, bool synced = false, List<int>? calls, bool single = false}) async {
    final Set<String> keys = keyColumnNames;
    final List<String> match = conflictOn ?? keys.toList();
    // Event routes (sync engine 2): the changes of this write become outbox entries in its transaction.
    if (!synced && _eventCaptures[this] != null && (_captureDepth[this] ?? 0) == 0) return _capturingRows(ex, rows, match, () => _writeRows(ex, rows, strategy, conflictOn: conflictOn, calls: calls));
    if (!synced && (_syncColumns != null || _eventCaptures[this] != null)) await _announceUnsent();
    // FluentSingle: one row per call, the calls of a merged batch one after another ([single]: already prepared).
    if (_single && !single) {
      final List<_WrittenRow> written = [];
      int start = 0;
      for (final int size in calls ?? [rows.length]) {
        if (size > 0) written.addAll(await _writeSingle(ex, rows.sublist(start, start + size), strategy, conflictOn: conflictOn, synced: synced));
        start += size;
      }
      return written;
    }
    if (calls != null && calls.length > 1) {
      final List<int> groups = await _orderedCallGroups(ex, rows, calls, strategy, match);
      if (groups.length > 1) {
        FluentLog.debug('Merged saves written in ${groups.length} groups to keep their order', tag: '$tableName:save', context: {'calls': calls.length, 'rows': rows.length});
        final List<_WrittenRow> written = [];
        int start = 0;
        for (final int size in groups) {
          written.addAll(await _writeRows(ex, rows.sublist(start, start + size), strategy, conflictOn: conflictOn, synced: synced));
          start += size;
        }
        return written;
      }
    }
    if (FluentProviderInternals.pagedReadsOn) _learnRowSizes(rows, whole: false);
    final int n = rows.length;
    final List<FluentRowOutcome?> outcomes = List<FluentRowOutcome?>.filled(n, null);
    final List<Object?> ids = [for (final Map<String, dynamic> r in rows) idFromRow(r)];

    // Which row is written for each distinct match value.
    final List<String?> matchKeys = List<String?>.filled(n, null);
    final Map<String, int> writer = {};
    final _FluentSlicer slicer = _FluentSlicer(_globalConfig, n, budgetFactor: FluentProviderInternals.phaseBudgetFactor); // 100 000 rows of keys were one 200 ms block of the UI isolate
    for (int i = 0; i < n; i++) {
      await slicer.tick();
      final List<Object?> values = [for (final String c in match) rows[i][c]];
      if (values.contains(null)) continue;
      final String key = _valuesKey(match, values);
      matchKeys[i] = key;
      if (strategy == FluentSaveStrategy.insertOnly) {
        writer.putIfAbsent(key, () => i);
      } else {
        writer[key] = i;
      }
    }
    bool writes(int i) => matchKeys[i] == null || writer[matchKeys[i]] == i;
    final ({String created, String updated})? times = _timestampColumns;
    final int now = _FluentCrudHelper._now();
    final String? deleted = _softDeleteColumn;
    final FluentFilter? alive = deleted != null && conflictOn != null ? FluentFilter.isNull(deleted.quotedIdentifier) : null;
    // Expired rows (timeToLive passed) are invisible to reads: `updateOnly` / `patch` treat them as missing (like
    // findById), `insertOnly` writes over them, `upsert` updates them (the model's timeToLive renews them). Server
    // writes keep matching every row.
    final String expiry = _expiryColumn.quotedIdentifier;
    final bool onlyFresh = !synced && (strategy == FluentSaveStrategy.updateOnly || strategy == FluentSaveStrategy.patch);
    final FluentFilter? fresh = onlyFresh ? FluentFilter('$expiry IS NULL OR $expiry > ${_FluentCrudHelper._sqlNow}') : null;
    final bool renews = !synced && (strategy == FluentSaveStrategy.upsert || strategy == FluentSaveStrategy.insertOnly);
    // Rows matched in the trash: written by their stored key (there is no live row with the same match values).
    final Map<int, Object> trashedId = {};
    FluentFilter matchOf(int i) {
      final Object? stored = trashedId[i];
      if (stored != null) return _keyFilterOf(stored, stored: true);
      FluentFilter where = _equalsAll({for (final String c in match) c: rows[i][c]}, stored: true); // rows[i] is stored already
      if (alive != null) where = where.and(alive);
      return fresh == null ? where : where.and(fresh);
    }

    // Rows whose match is in the trash.
    final Set<int> revived = {};
    final Set<int> inPlace = {}; // server writes to a trashed row: updated, left in the trash
    if (deleted != null && _mayHaveTrash) {
      final Map<String, int> byMatch = {for (int i = 0; i < n; i++) if (writes(i) && matchKeys[i] != null) matchKeys[i]!: i};
      final Map<String, Object> trashed = byMatch.isEmpty ? const {} : await _trashedMatches(ex, match, [for (final int i in byMatch.values) rows[i]], live: conflictOn != null);
      if (trashed.isNotEmpty) {
        final List<int> hit = [for (final String k in trashed.keys) byMatch[k]!];
        for (final MapEntry<String, Object> e in trashed.entries) {
          trashedId[byMatch[e.key]!] = e.value;
        }
        if (strategy == FluentSaveStrategy.updateOnly || strategy == FluentSaveStrategy.patch) {
          for (final int i in hit) {
            outcomes[i] = FluentRowOutcome.skipped;
          }
        } else if (synced) {
          inPlace.addAll(hit);
          FluentLog.debug('Server rows written to rows in the trash; they stay there', tag: '$tableName:save', context: {'rows': hit.length});
        } else {
          final List<Object> hitIds = [for (final int i in hit) trashedId[i]!];
          await _forKeyChunks(hitIds, (k) => _restoreWhere(ex, k, synced: synced), stored: true);
          final Set<String> still = await _trashedKeys(ex, hitIds); // children of an owner that is still deleted
          for (final int i in hit) {
            if (still.contains(_keyText(trashedId[i]!))) {
              outcomes[i] = FluentRowOutcome.skipped;
            } else {
              revived.add(i);
            }
          }
          FluentLog.issue(
            FluentIssueKind.trashRevived,
            'Saving ${hit.length} model(s) of "$tableName" whose rows were in the trash: ${revived.length} restored'
            "${still.isEmpty ? '' : ', ${hit.length - revived.length} stay in the trash with their deleted owner'}.",
            table: tableName,
            tag: '$tableName:save',
            hint: 'Saving a deleted key${conflictOn == null ? '' : ' (or conflictOn values)'} brings the row back (outcome "restored"). Use restore() to do it explicitly, or a new key for a new row.',
            context: {'keys': hitIds},
          );
        }
        for (final int i in [...revived, ...inPlace]) {
          // A row matched by other columns than the key keeps its stored key: the caller's own key is not the row's.
          ids[i] = conflictOn == null ? ids[i] ?? trashedId[i] : trashedId[i];
        }
      }
    }
    final Set<int> fromTrash = {...revived, ...inPlace};

    final List<int> toInsert = [];
    final List<int> toUpdate = [...fromTrash];
    // insertOnly over an expired row: written like a new row (outcome `inserted`, new created-at time).
    final Set<int> overExpired = {};
    if (strategy == FluentSaveStrategy.insertOnly) {
      final List<Map<String, dynamic>> candidates = [for (int i = 0; i < n; i++) if (writes(i) && matchKeys[i] != null && outcomes[i] == null && !fromTrash.contains(i)) rows[i]];
      // The same lookup tells which of them expired. Asked also while this connection knows of no row that can expire:
      // another one (a worker, the app's own sqflite) may have written it, and skipping it would lose the save.
      final Map<String, Object?> stale = {};
      final Map<String, Object?> existing = await _existingByMatch(ex, match, candidates, scope: alive, expired: synced ? null : stale);
      for (int i = 0; i < n; i++) {
        if (!writes(i) || outcomes[i] != null || fromTrash.contains(i)) continue;
        final String? key = matchKeys[i];
        if (key != null && stale.containsKey(key)) {
          overExpired.add(i);
          toUpdate.add(i);
          ids[i] = conflictOn == null ? ids[i] ?? stale[key] : stale[key] ?? ids[i];
        } else if (key != null && existing.containsKey(key)) {
          outcomes[i] = FluentRowOutcome.skipped;
          ids[i] = conflictOn == null ? ids[i] ?? existing[key] : existing[key] ?? ids[i];
        } else {
          toInsert.add(i);
        }
      }
    } else {
      // A long upsert asks which keys exist (one query per chunk of keys) and sends an UPDATE only for those: every
      // new row used to cost an UPDATE that touched nothing, then its INSERT (a pull of 1 000 new rows: 2 000 statements).
      final List<int> keyed = [for (int i = 0; i < n; i++) if (writes(i) && outcomes[i] == null && !fromTrash.contains(i) && matchKeys[i] != null) i];
      final bool askFirst = strategy == FluentSaveStrategy.upsert && keyed.length >= _upsertLookupRows;
      final Map<String, Object?> known = askFirst ? await _existingByMatch(ex, match, [for (final int i in keyed) rows[i]], scope: alive) : const {};
      for (int i = 0; i < n; i++) {
        if (!writes(i) || outcomes[i] != null || fromTrash.contains(i)) continue;
        if (matchKeys[i] == null) {
          if (strategy == FluentSaveStrategy.upsert) {
            toInsert.add(i);
          } else {
            outcomes[i] = FluentRowOutcome.skipped;
          }
        } else if (askFirst && !known.containsKey(matchKeys[i])) {
          toInsert.add(i);
        } else {
          toUpdate.add(i);
        }
      }
    }

    if (!synced && _keepsServer && toUpdate.isNotEmpty) await _keepBeforeSave(ex, [for (final int i in toUpdate) rows[i]], match);
    if (toUpdate.isNotEmpty) {
      final _SlicedBatch updates = _SlicedBatch(_globalConfig, ex, toUpdate.length, keepResults: true);
      // patch: the type tags of the patched fields are merged into the stored ones afterwards (see _mergePatchTags).
      const String meta = _metadataColumn;
      final bool patch = strategy == FluentSaveStrategy.patch;
      final Map<int, ({FluentFilter where, Set<String> fields})> patched = {};
      // Rows of one model have the same columns: the statement is built once per shape, only the arguments change.
      final _StatementCache cache = _StatementCache();
      for (final int i in toUpdate) {
        final Map<String, Object?> set = {
          for (final MapEntry<String, dynamic> e in rows[i].entries)
            if (!keys.contains(e.key) && !match.contains(e.key) && (synced || e.key != _serverVersion) && !(patch && (e.value == null || e.key == meta))) e.key: e.value,
          if (times != null) times.updated: now,
          if (times != null && overExpired.contains(i)) times.created: now,
        };
        // A live row matched by values that are all set: the condition is the same SQL for every such row.
        final bool plainMatch = trashedId[i] == null && match.every((c) => rows[i][c] != null);
        final FluentFilter where = plainMatch && cache.matchClause != null && !patch ? FluentFilter.empty : matchOf(i);
        if (plainMatch && cache.matchClause == null && FluentFilterArgs.rawOf(where.whereArgs).length == match.length) cache.matchClause = where.whereClause;
        if (patch) patched[i] = (where: where, fields: set.keys.toSet());
        final String whereClause = plainMatch && cache.matchClause != null ? cache.matchClause! : where.whereClause;
        final List<Object?> whereArgs = plainMatch && cache.matchClause != null ? [for (final String c in match) rows[i][c]] : (_sqlArgs(where.whereArgs) ?? const []);
        final List<String> extra = [
          // A model without timeToLive keeps the stored expiry of a live row; a row that expired already is made
          // live again (the save renews it: it would stay invisible otherwise).
          if (renews && !rows[i].containsKey(_expiryColumn)) '$expiry = CASE WHEN $expiry <= ${_FluentCrudHelper._sqlNow} THEN NULL ELSE $expiry END',
          // A server row over one in the trash: only received, its version stays.
          if (!inPlace.contains(i)) ..._versionSet(synced: synced) else if (_syncColumns case final sync?) '${sync.mark.quotedIdentifier} = NULLIF(${sync.mark.quotedIdentifier}, $_unseenMark)',
        ];
        if (set.isEmpty && extra.isEmpty) {
          // Nothing to change: a no-op update still tells whether the row exists.
          final String first = match.first.quotedIdentifier;
          updates.batch.rawUpdate('UPDATE ${tableName.quotedIdentifier} SET $first = $first WHERE $whereClause', whereArgs);
          await updates.step(whereArgs);
        } else {
          final String sql = cache.update(set.keys, extra, whereClause, () => _updateSql(set, FluentFilter(whereClause), extra).$1);
          final List<Object?> args = [...set.values, ...whereArgs];
          updates.batch.rawUpdate(sql, args);
          await updates.step(args);
        }
      }
      final List<Object?> results = await updates.commit();
      for (int k = 0; k < toUpdate.length; k++) {
        final int i = toUpdate[k];
        if ((results[k] as int? ?? 0) > 0) {
          outcomes[i] = revived.contains(i) ? FluentRowOutcome.restored : (overExpired.contains(i) ? FluentRowOutcome.inserted : FluentRowOutcome.updated);
        } else if (strategy == FluentSaveStrategy.upsert || strategy == FluentSaveStrategy.insertOnly) {
          toInsert.add(i);
        } else {
          outcomes[i] = FluentRowOutcome.skipped;
        }
      }
      patched.removeWhere((i, _) => outcomes[i] != FluentRowOutcome.updated);
      if (patched.isNotEmpty && tableColumns.contains(meta)) await _mergePatchTags(ex, rows, patched);
    }

    toInsert.sort(); // in item order, as one call per item would insert them: generated keys do not depend on merging (G7)
    if (toInsert.isNotEmpty) {
      // Results (row ids) are only read back when a generated key is needed: skipping them saves a lot on big batches.
      final bool rowIdKey = !hasCompositeKey && primaryKeyColumns.first.type == FluentDbDataType.integer;
      final bool needIds = rowIdKey && toInsert.any((i) => ids[i] == null);
      final _SlicedBatch inserts = _SlicedBatch(_globalConfig, ex, toInsert.length, keepResults: needIds);
      final ({String version, String synced, String changed, String mark})? sync = _syncColumns;
      final _StatementCache cache = _StatementCache();
      final String table = tableName.quotedIdentifier;
      for (final int i in toInsert) {
        final Map<String, Object?> row = {
          ...rows[i],
          if (times != null) ...{times.created: now, times.updated: now},
          if (!synced) ?_serverVersion: null, // a new row here, whatever its model was before
          if (sync != null) ...{sync.version: 1, sync.synced: synced ? 1 : 0, sync.changed: synced ? 0 : now, sync.mark: synced ? null : _FluentCrudHelper._newMark()},
        };
        if (row.isEmpty) {
          inserts.batch.insert(table, row);
          await inserts.step(const []);
          continue;
        }
        // Built once per shape of row (same columns in the same order), like sqflite's insert would build it.
        final String sql = cache.insert(row.keys, () => 'INSERT INTO $table (${row.keys.map((k) => k.quotedIdentifier).join(', ')}) VALUES (${List.filled(row.length, '?').join(', ')})');
        final List<Object?> args = row.values.toList();
        inserts.batch.rawInsert(sql, args);
        await inserts.step(args);
      }
      final List<Object?> results = await inserts.commit();
      for (int k = 0; k < toInsert.length; k++) {
        final int i = toInsert[k];
        outcomes[i] = FluentRowOutcome.inserted;
        if (!needIds || ids[i] != null) continue;
        // An insert a trigger skipped (`RAISE(IGNORE)`) answers nothing or, on Android, -1: no row, no key. Elsewhere -1
        // is the rowid of a stored row (the one after -2), and so is 0 everywhere (the one after -1).
        final Object? rowId = results[k];
        if (rowId is int && (rowId != -1 || !(FluentLifecycleHooks.skippedInsertIsMinusOne ?? Platform.isAndroid))) {
          ids[i] = rowId;
        } else {
          outcomes[i] = FluentRowOutcome.skipped;
        }
      }
    }

    // Rows updated through conflictOn: the key of the row that was really updated replaces the one the caller carried
    // (a server id, a different local key, none). Rows brought back from the trash have theirs already.
    if (conflictOn != null && !setEquals(match.toSet(), keys)) {
      final List<Map<String, dynamic>> updatedRows = [for (int i = 0; i < n; i++) if (writes(i) && matchKeys[i] != null && outcomes[i] == FluentRowOutcome.updated && !fromTrash.contains(i)) rows[i]];
      if (updatedRows.isNotEmpty) {
        final Map<String, Object?> found = await _existingByMatch(ex, match, updatedRows, scope: alive);
        for (int i = 0; i < n; i++) {
          if (writes(i) && matchKeys[i] != null && outcomes[i] == FluentRowOutcome.updated && !fromTrash.contains(i)) ids[i] = found[matchKeys[i]] ?? ids[i];
        }
      }
    }

    // Repeated rows share the outcome and key of the row that was written.
    for (int i = 0; i < n; i++) {
      await slicer.tick();
      if (writes(i)) continue;
      final int w = writer[matchKeys[i]]!;
      outcomes[i] = outcomes[w];
      ids[i] = ids[w];
    }
    if (!synced && _syncColumns != null) {
      await _dropTombstonesOfWritten(ex, [for (int i = 0; i < n; i++) if (writes(i) && ids[i] != null && (outcomes[i] == FluentRowOutcome.inserted || outcomes[i] == FluentRowOutcome.updated || outcomes[i] == FluentRowOutcome.restored)) ids[i]!]);
    }
    return [for (int i = 0; i < n; i++) (outcomes[i]!, ids[i])];
  }

  /// The row counts of the groups the calls of a merged batch are written in (see [_writeRows]); one group when one
  /// `_writeRows` keeps their order.
  ///
  /// One `_writeRows` runs every update before every insert. That is the order of the calls when no call that inserts
  /// a row comes before a call that updates one: a call joins the group unless it updates a row and an earlier call of
  /// the group inserts one. A row without match values inserts (`upsert` / `insertOnly`); a row with them updates
  /// (or is skipped) when a row with those values exists (in the trash, expired or live), and inserts otherwise.
  /// `updateOnly` / `patch` never insert. The engine merges only calls with different match values, so an earlier
  /// group never changes which rows of a later one exist.
  Future<List<int>> _orderedCallGroups(DatabaseExecutor ex, List<Map<String, dynamic>> rows, List<int> calls, FluentSaveStrategy strategy, List<String> match) async {
    final int all = calls.fold(0, (a, b) => a + b);
    if (strategy == FluentSaveStrategy.updateOnly || strategy == FluentSaveStrategy.patch || all != rows.length) return [rows.length];
    bool keyed(Map<String, dynamic> row) => match.every((c) => row[c] != null);
    // Only a call with match values after an earlier call can be reordered: no query otherwise.
    bool laterKeyed = false;
    for (int c = 1, start = calls.first; c < calls.length && !laterKeyed; start += calls[c], c++) {
      laterKeyed = rows.sublist(start, start + calls[c]).any(keyed);
    }
    if (!laterKeyed) return [rows.length];
    final Map<String, Object?> existing = await _existingByMatch(ex, match, rows.where(keyed).toList());
    bool exists(Map<String, dynamic> row) => existing.containsKey(_valuesKey(match, [for (final String c in match) row[c]]));
    final List<int> groups = [];
    bool groupInserts = false;
    int start = 0;
    for (final int size in calls) {
      final List<Map<String, dynamic>> call = rows.sublist(start, start + size);
      start += size;
      final bool updates = call.any((r) => keyed(r) && exists(r));
      final bool inserts = call.any((r) => !keyed(r) || !exists(r));
      if (groups.isEmpty || (updates && groupInserts)) {
        groups.add(size);
        groupInserts = inserts;
      } else {
        groups.last += size;
        groupInserts = groupInserts || inserts;
      }
    }
    return groups;
  }

  /// Stored keys of the trashed rows whose [match] columns equal those of [rows], by match value (see
  /// [_valuesKey]); with [live], match values that also have a live row are left out (the live row wins).
  Future<Map<String, Object>> _trashedMatches(DatabaseExecutor ex, List<String> match, List<Map<String, dynamic>> rows, {required bool live}) async {
    final String deleted = _softDeleteColumn!;
    final Map<String, Object> trashed = {
      for (final MapEntry<String, Object?> e in (await _existingByMatch(ex, match, rows, scope: FluentFilter.isNotNull(deleted.quotedIdentifier))).entries)
        if (e.value != null) e.key: e.value!,
    };
    if (!live || trashed.isEmpty) return trashed;
    final List<Map<String, dynamic>> hits = [for (final Map<String, dynamic> r in rows) if (trashed.containsKey(_valuesKey(match, [for (final String c in match) r[c]]))) r];
    final Map<String, Object?> alive = await _existingByMatch(ex, match, hits, scope: FluentFilter.isNull(deleted.quotedIdentifier));
    return trashed..removeWhere((k, _) => alive.containsKey(k));
  }

  /// [id] as a match key over the key columns (see [_valuesKey], [_trashedKeys]).
  String _keyText(Object id) {
    final FluentKey key = _normalizeKey(id);
    return _valuesKey(keyColumnNames.toList(), [for (final String c in keyColumnNames) key[c]]);
  }

  /// Match keys (see [_valuesKey], key column order) of the rows among [ids] that are in the trash.
  Future<Set<String>> _trashedKeys(DatabaseExecutor ex, List<Object> ids) async {
    final String deleted = _softDeleteColumn!;
    final List<String> keys = keyColumnNames.toList();
    final Set<String> found = {};
    await _forKeyChunks(ids, (filter) async {
      final FluentFilter where = filter.and(FluentFilter.isNotNull(deleted.quotedIdentifier));
      for (final Map<String, Object?> r in await ex.query(tableName.quotedIdentifier, columns: keys.quotedAll, where: where.whereClause, whereArgs: _sqlArgs(where.whereArgs))) {
        found.add(_valuesKey(keys, [for (final String c in keys) r[c]]));
      }
      return 0;
    }, stored: true);
    return found;
  }

  /// After a `patch`: replaces the stored type tags of the patched fields with their new tags and keeps the tags of
  /// the untouched fields. Two batches: read the stored tags, write the changed ones.
  Future<void> _mergePatchTags(DatabaseExecutor ex, List<Map<String, dynamic>> rows, Map<int, ({FluentFilter where, Set<String> fields})> patched) async {
    const String meta = _metadataColumn;
    final List<int> order = patched.keys.toList();
    final Batch reads = ex.batch();
    for (final int i in order) {
      reads.query(tableName.quotedIdentifier, columns: [meta].quotedAll, where: patched[i]!.where.whereClause, whereArgs: _sqlArgs(patched[i]!.where.whereArgs), limit: 1);
    }
    final List<Object?> stored = await reads.commit();
    final Batch writes = ex.batch();
    bool changed = false;
    for (int k = 0; k < order.length; k++) {
      final int i = order[k];
      final ({FluentFilter where, Set<String> fields}) p = patched[i]!;
      final List<Object?> found = stored[k]! as List<Object?>;
      final Map<String, Object?> current = found.isEmpty ? {} : _decodeMeta((found.first! as Map<String, Object?>)[meta]);
      final Map<String, Object?> merged = {...current}
        ..removeWhere((key, _) => p.fields.contains(FluentTypeCodecs.columnOfKey(key)))
        ..addAll({for (final MapEntry<String, Object?> e in _decodeMeta(rows[i][meta]).entries) if (p.fields.contains(FluentTypeCodecs.columnOfKey(e.key))) e.key: e.value});
      if (mapEquals(merged, current)) continue;
      writes.update(tableName.quotedIdentifier, {meta: merged.isEmpty ? null : jsonEncode(merged)}.quotedKeys, where: p.where.whereClause, whereArgs: _sqlArgs(p.where.whereArgs));
      changed = true;
    }
    if (changed) await writes.commit(noResult: true);
  }

  /// Keys of existing rows whose [match] columns equal those of [rows], by match value; those of expired rows are also
  /// put into [expired].
  Future<Map<String, Object?>> _existingByMatch(DatabaseExecutor ex, List<String> match, List<Map<String, dynamic>> rows, {FluentFilter? scope, Map<String, Object?>? expired}) async {
    final Map<String, Object?> found = {};
    if (rows.isEmpty) return found;
    final _FluentSlicer slicer = _FluentSlicer(_globalConfig, rows.length, budgetFactor: FluentProviderInternals.phaseBudgetFactor);
    final String expiry = _expiryColumn.quotedIdentifier;
    final List<String> columns = [
      ...{...keyColumnNames, ...match}.toList().quotedAll,
      if (expired != null && tableColumns.contains(_expiryColumn)) '($expiry IS NOT NULL AND $expiry <= ${_FluentCrudHelper._sqlNow}) AS __fluent_expired',
    ];
    final int step = math.max(1, _maxParamsPerChunk ~/ match.length);
    for (int i = 0; i < rows.length; i += step) {
      final List<Object> tuples = [
        for (final Map<String, dynamic> r in rows.sublist(i, math.min(i + step, rows.length)))
          match.length == 1 ? r[match.first] as Object : FluentKey({for (final String c in match) c: r[c]}),
      ];
      final FluentFilter where = scope == null ? _tupleFilter(match, match, tuples, stored: true) : _tupleFilter(match, match, tuples, stored: true).and(scope); // rows are stored
      for (final Map<String, Object?> r in await ex.query(tableName.quotedIdentifier, columns: columns, where: where.whereClause, whereArgs: _sqlArgs(where.whereArgs))) {
        final String key = _valuesKey(match, [for (final String c in match) r[c]]);
        found[key] = idFromRow(r);
        if (r['__fluent_expired'] == 1) expired![key] = found[key];
        await slicer.tick();
      }
    }
    return found;
  }

  /// [value] of the column [i] of [columns] for [_valuesKey]: a `DateTime` as its column stores it.
  Object? _keyValue(List<String> columns, int i, Object? value) => value is DateTime ? _filterValue(value, i < columns.length ? columns[i] : null) : value;

  /// A lookup key for the [values] of [columns] (same order): every value is normalized the way SQLite stores it in
  /// its column (see [_storedForm]), so the Dart value and the stored value of the same row give the same key, and
  /// different values never do (`1` / `'1'` / `'01'` in a TEXT column are `'1'`, `'1'`, `'01'`; in an INTEGER column
  /// all three are `1`; `null` differs from the text `'null'`).
  String _valuesKey(List<String> columns, List<Object?> values) {
    final Map<String, FluentDbDataType?> types = _columnAffinities;
    final StringBuffer key = StringBuffer();
    for (int i = 0; i < values.length; i++) {
      if (i > 0) key.write('\u0001');
      key.write(_FluentCrudHelper._storedForm(i < columns.length ? types[columns[i]] : null, _keyValue(columns, i, values[i])));
    }
    return key.toString();
  }

  /// The column affinities of this table by column name (`null`: no affinity, the value keeps its type); rebuilt
  /// when the schema was.
  Map<String, FluentDbDataType?> get _columnAffinities {
    final List<FluentDbColumn> schema = getFullSchema;
    final ({List<FluentDbColumn> schema, Map<String, FluentDbDataType?> types})? cached = _FluentCrudHelper._affinityCache[this];
    if (cached != null && identical(cached.schema, schema)) return cached.types;
    final Map<String, FluentDbDataType?> types = {for (final FluentDbColumn c in schema) c.name: _FluentCrudHelper._affinityOf(c)};
    _FluentCrudHelper._affinityCache[this] = (schema: schema, types: types);
    return types;
  }

  /// Checks `conflictOn` columns before a save: they must exist ([FluentArgumentException]) and should be unique (a
  /// `conflictOn` issue otherwise).
  void _checkConflictOn(List<String>? conflictOn) {
    if (conflictOn == null) return;
    final List<String> unknown = [for (final String c in conflictOn) if (!tableColumns.contains(c)) c];
    if (conflictOn.isEmpty || unknown.isNotEmpty) {
      throw FluentLog.raise(
        FluentArgumentException(
          'conflictOn',
          conflictOn.isEmpty ? 'is empty' : 'unknown column(s) ${unknown.join(', ')} in "$tableName"',
          hint: 'List the columns that identify a row, e.g. conflictOn: ["email"].',
        ),
        tag: '$tableName:save',
      );
    }
    final Set<String> wanted = conflictOn.toSet();
    final String? deleted = _softDeleteColumn;
    final bool unique =
        setEquals(wanted, keyColumnNames) ||
        (conflictOn.length == 1 && getFullSchema.any((c) => c.name == conflictOn.first && c.isUnique)) ||
        tableIndexes.any((i) => i.unique && setEquals(i.columns.toSet(), wanted) && (i.where == null || (deleted != null && i.where == '${deleted.quotedIdentifier} IS NULL')));
    if (!unique) {
      FluentLog.issue(
        FluentIssueKind.conflictOn,
        'conflictOn ${conflictOn.join(', ')} of "$tableName" is not backed by a UNIQUE constraint; one save may update several rows.',
        table: tableName,
        subject: conflictOn.join(','),
        tag: '$tableName:save',
        hint: 'Mark the column isUnique, or add FluentIndex.unique([${conflictOn.map((c) => "'$c'").join(', ')}]) to the model\'s indexes.',
      );
    }
  }

  /// Writes the generated / found keys back into the saved models: a missing key is filled, and a key that differs
  /// from the written row's (`conflictOn` matched another row) is replaced.
  ///
  /// At once (later calls of the same transaction need the keys), and taken back when the transaction or savepoint
  /// of the write rolls back: SQLite reuses a rolled-back rowid, so a kept key would make the next save of the model
  /// overwrite another row.
  Future<void> _injectKeys(List<FluentStorable> items, List<_WrittenRow> written) async {
    if (hasCompositeKey) return;
    final String key = primaryKeyColumns.first.name;
    final _FluentSlicer slicer = _FluentSlicer(_globalConfig, items.length, budgetFactor: FluentProviderInternals.phaseBudgetFactor); // `buildJson` is called again for every item here
    for (int i = 0; i < items.length; i++) {
      await slicer.tick();
      final Object? stored = written[i].$2;
      if (stored == null) continue;
      // The written key is a stored value; the model carries the Dart value (converter, codec).
      final Object? id = _plan.decodeValue(key, stored, []);
      final Object? given = items[i].buildJson()[key];
      if (given == null) {
        if (fluentSameKeyValue(items[i].metadata[key], id)) continue;
        FluentTransactionScope.whenRolledBack(dbName, items[i].keyRestorer(key));
        items[i].injectRelationId(key, id);
      } else if (!fluentSameKeyValue(given, id)) {
        FluentTransactionScope.whenRolledBack(dbName, items[i].keyRestorer(key));
        items[i].forceKey(key, id, replaced: given); // a conflictOn match: the stored row has another key
      }
    }
  }

  /// Why [column] cannot be set by a field update (a column the library keeps), or `null` when it can.
  String? _libraryColumnHint(String column) {
    if (column == _softDeleteColumn) return 'Use delete() / deleteWhere() to move rows to the trash and trash.restore() / trash.restoreWhere() to bring them back.';
    final ({String version, String synced, String changed, String mark})? sync = _syncColumns;
    if (sync != null && (column == sync.version || column == sync.synced || column == sync.changed || column == sync.mark)) {
      return 'Sync versions are kept by the library: every local write marks the row changed, syncWithServer marks it pushed.';
    }
    if (column == _expiryColumn) return "The expiry comes from the model's timeToLive: save the model again to renew it; clearExpired() removes expired rows.";
    if (FluentProvider._isInternalColumn(column)) return 'Type metadata and archived columns are written by the library; set the model fields instead.';
    return null;
  }

  /// The SQL assignment of a computed [update] of [column], checked against the column's type.
  String _computedAssignment(String column, FluentUpdate update) {
    final FluentDbColumn c = getFullSchema.firstWhere((c) => c.name == column);
    final String q = column.quotedIdentifier;
    final bool number = (c.type == FluentDbDataType.integer || c.type == FluentDbDataType.real) && c.valueKind == null && !_converters.containsKey(column);
    switch (update.operation) {
      case FluentUpdateOperation.add:
        if (!number || !update.amount.isFinite) {
          throw FluentLog.raise(
            FluentArgumentException('fields', '$update needs a number column; "$tableName.$column" is ${c.valueKind?.name ?? c.type.name}.', hint: 'Use increment / decrement on int or double fields only.'),
            tag: '$tableName:update',
          );
        }
        return '$q = COALESCE($q, 0) + ${update.amount}';
      case FluentUpdateOperation.toggle:
        if (c.valueKind != FluentValueKind.boolean) {
          throw FluentLog.raise(
            FluentArgumentException('fields', 'FluentUpdate.toggle needs a bool column; "$tableName.$column" is ${c.valueKind?.name ?? c.type.name}.', hint: 'Use toggle on bool fields only.'),
            tag: '$tableName:update',
          );
        }
        return '$q = CASE WHEN $q THEN 0 ELSE 1 END';
      case FluentUpdateOperation.now:
        return '$q = $q'; // never reached: _updateFields writes `now` as a DateTime value
    }
  }

  Map<String, Object?> _decodeMeta(Object? raw) {
    if (raw is! String || raw.isEmpty) return {};
    try {
      final Object? decoded = jsonDecode(raw);
      return decoded is Map<String, dynamic> ? Map<String, Object?>.from(decoded) : {};
    } catch (e) {
      // Damaged type metadata: the column kinds decide (the row mapping reports it when the row is read).
      FluentLog.debug('Type metadata of a row of "$tableName" cannot be read; column kinds are used: $e', tag: '$tableName:update');
      return {};
    }
  }
}
