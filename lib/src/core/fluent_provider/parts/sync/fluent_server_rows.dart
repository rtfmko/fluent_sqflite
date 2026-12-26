// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../../fluent_provider.dart';

// Owns two things a table remembers about the server's rows:
// * the last server version of each row with a local change not sent yet, for merging field by field
//   (`FluentConflictPolicy.mergeFields`);
// * the server time of rows received live, so late data never undoes newer data (`FluentSyncable.applyLive`).

/// The last server version of the changed rows of the tables that merge by fields. The row with an empty key marks such a
/// table: from the next open on, changes made before auto sync starts keep their server version too.
const String _serverRowTable = '__fluent_sync_base';

/// Server times of rows (and deletions) received live since the last complete pull, by server key.
const String _liveTable = '__fluent_live';

/// The tables that keep the server version of changed rows ([FluentServerRows.keepServerRows]).
final Expando<bool> _keepsServerRows = Expando('fluentKeepsServerRows');

/// What merging the server's rows into changed local rows did: `taken`, indexes of rows the server's version covers now
/// (they are stored like any row of a pull); `written`, rows that took some fields of the server and stay unsent.
typedef _FieldMerge = ({Set<int> taken, int written});

/// The bookkeeping of server rows (by the library).
extension FluentServerRows<T extends FluentStorable> on FluentProvider<T> {
  /// Sets which of [providers] keep server versions from now on (a database was opened). [names]: the tables of the file.
  static Future<void> open(DatabaseExecutor db, Iterable<FluentProvider> providers, {required Set<String> names}) async {
    final Set<Object?> tables = names.contains(_serverRowTable) ? {for (final Map<String, Object?> r in await db.rawQuery("SELECT tbl FROM $_serverRowTable WHERE row_key = ''")) r['tbl']} : const {};
    for (final FluentProvider p in providers) {
      _keepsServerRows[p] = p._syncColumns != null && tables.contains(p.tableName);
    }
  }

  /// Turns keeping the server version of changed rows on or [on] `false` off (and forgets the kept ones). Costs nothing when
  /// it is so already. A worker makes no table: it keeps them once the app did.
  Future<void> keepServerRows({bool on = true}) async {
    if ((_keepsServerRows[this] ?? false) == on) return;
    await _run<void>(
      FluentDbAction.relationWrite,
      data: () => _write('Sync', (txn) async {
        if (FluentLifecycleHooks.workerMode) {
          final bool there = (await txn.rawQuery("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?", [_serverRowTable])).isNotEmpty;
          if (!on || !there) return;
        } else {
          await txn.execute('CREATE TABLE IF NOT EXISTS $_serverRowTable (tbl TEXT NOT NULL, row_key TEXT NOT NULL, version INTEGER NOT NULL, data TEXT NOT NULL, PRIMARY KEY (tbl, row_key))');
        }
        if (on) {
          await txn.rawInsert("INSERT OR IGNORE INTO $_serverRowTable (tbl, row_key, version, data) VALUES (?, '', 0, '')", [tableName]);
        } else {
          await txn.rawDelete('DELETE FROM $_serverRowTable WHERE tbl = ?', [tableName]);
        }
        FluentTransactionScope.whenCommitted(dbName, () => _keepsServerRows[this] = on);
      }),
    );
  }

  bool get _keepsServer => _keepsServerRows[this] ?? false;

  /// Before a local write of the rows matching [where]: the ones the server knows as they are now are its version of them.
  /// Rows that changed before keep the version kept then.
  Future<void> _keepBefore(DatabaseExecutor ex, FluentFilter where) async {
    await _flushValueLists(ex);
    final List<Map<String, Object?>> rows = await _wholeRows(ex, where.and(FluentSyncCore._negate(_unsynced)));
    if (rows.isEmpty) return;
    final String synced = _syncColumns!.synced;
    await _putServerRows(ex, [for (final Map<String, Object?> r in rows) (key: FluentSyncCore._encodeKey(idFromRow(r)!), version: r[synced]! as int, row: r)]);
  }

  /// [_keepBefore] for the prepared [rows] of a save, matched by [match].
  Future<void> _keepBeforeSave(DatabaseExecutor ex, List<Map<String, dynamic>> rows, List<String> match) async {
    final List<Map<String, dynamic>> keyed = [for (final Map<String, dynamic> r in rows) if (match.every((c) => r[c] != null)) r];
    final List<Object> ids = (await _existingByMatch(ex, match, keyed, scope: FluentSyncCore._negate(_unsynced))).values.whereType<Object>().toList();
    if (ids.isNotEmpty) await _forKeyChunks(ids, (keys) => _keepBefore(ex, keys).then((_) => 0), stored: true);
  }

  Future<void> _putServerRows(DatabaseExecutor ex, List<({String key, int version, Map<String, Object?> row})> rows) async {
    if (rows.isEmpty) return;
    final Batch batch = ex.batch();
    for (final ({String key, int version, Map<String, Object?> row}) r in rows) {
      final Map<String, Object?> fields = {
        // JSON has no infinity: such a value counts as unknown (the local one wins).
        for (final MapEntry<String, Object?> e in r.row.entries)
          if ((_isMergeField(e.key) || e.key == _metadataColumn) && !(e.value is double && !(e.value! as double).isFinite)) e.key: e.value,
      };
      batch.rawInsert('INSERT OR REPLACE INTO $_serverRowTable (tbl, row_key, version, data) VALUES (?, ?, ?, ?)', [tableName, r.key, r.version, _encodeStoredRow(fields)]);
    }
    await batch.commit(noResult: true);
  }

  /// Whether [column] is merged as a field: data of the app, not the server's version of the row.
  bool _isMergeField(String column) => column != _serverVersion && _isDataColumn(column);

  /// Whether [column] holds data of the app: not a key and no column the library writes itself.
  bool _isDataColumn(String column) {
    final ({String version, String synced, String changed, String mark}) c = _syncColumns!;
    final ({String created, String updated})? times = _timestampColumns;
    return !keyColumnNames.contains(column) &&
        !_serverKey.contains(column) &&
        !FluentProvider._isInternalColumn(column) &&
        column != c.version &&
        column != c.synced &&
        column != c.changed &&
        column != c.mark &&
        column != _expiryColumn &&
        column != _softDeleteColumn &&
        column != times?.created &&
        column != times?.updated;
  }

  /// The kept server versions of the rows [keys] (key texts).
  Future<Map<String, ({int version, Map<String, Object?> row})>> _serverRowsOf(DatabaseExecutor ex, List<String> keys) async {
    final Map<String, ({int version, Map<String, Object?> row})> found = {};
    const int step = _maxParamsPerChunk - 1;
    for (int i = 0; i < keys.length; i += step) {
      final List<String> chunk = keys.sublist(i, math.min(i + step, keys.length));
      final String where = 'tbl = ? AND row_key IN (${List.filled(chunk.length, '?').join(', ')})';
      List<Map<String, Object?>> rows;
      try {
        rows = await ex.rawQuery('SELECT row_key, version, data FROM $_serverRowTable WHERE $where', [tableName, ...chunk]);
      } on DatabaseException catch (e) {
        if (!_FluentBigRows.isRowTooBig(e)) rethrow;
        rows = [
          for (final Map<String, Object?> r in await ex.rawQuery('SELECT row_key, version, LENGTH(CAST(data AS BLOB)) AS bytes FROM $_serverRowTable WHERE $where', [tableName, ...chunk]))
            {...r, 'data': await FluentOutboxCore.textInChunks(ex, _serverRowTable, 'data', r['bytes'] as int?, 'tbl = ? AND row_key = ?', [tableName, r['row_key']])},
        ];
      }
      for (final Map<String, Object?> r in rows) {
        final Object? data = r['data'];
        if (data is String) found[r['row_key']! as String] = (version: r['version']! as int, row: _decodeStoredRow(data));
      }
    }
    return found;
  }

  /// The changed local rows of [ids] (stored keys), by key text.
  Future<Map<String, Map<String, Object?>>> _changedRows(DatabaseExecutor ex, List<Object> ids) async {
    final Map<String, Map<String, Object?>> rows = {};
    await _forKeyChunks(ids, (keys) async {
      for (final Map<String, Object?> r in await _wholeRows(ex, keys.and(_unsynced))) {
        rows[FluentSyncCore._encodeKey(idFromRow(r)!)] = r;
      }
      return 0;
    }, stored: true);
    return rows;
  }

  /// The server took the prepared [rows] of a push, and their local rows changed meanwhile: that is their
  /// server version from now on. A column [rows] do not have (a reference that was not loaded) stays as kept before.
  Future<void> _keepAnswered(DatabaseExecutor ex, List<Map<String, dynamic>> rows) async {
    final Map<String, Map<String, dynamic>> byKey = {for (final Map<String, dynamic> r in rows) if (idFromRow(r) case final Object id) FluentSyncCore._encodeKey(id): r};
    if (byKey.isEmpty) return;
    final String synced = _syncColumns!.synced;
    final Map<String, Map<String, Object?>> local = await _changedRows(ex, [for (final Map<String, dynamic> r in byKey.values) idFromRow(r)!]);
    if (local.isEmpty) return;
    // It took them: known for sure.
    await _forKeyChunks([for (final Map<String, Object?> r in local.values) idFromRow(r)!], (keys) {
      final FluentFilter unknown = keys.and(FluentFilter('${synced.quotedIdentifier} IN (0, -2, -3)'));
      return ex.rawUpdate('UPDATE ${tableName.quotedIdentifier} SET ${synced.quotedIdentifier} = -1 WHERE ${unknown.whereClause}', _sqlArgs(unknown.whereArgs));
    }, stored: true);
    final Map<String, ({int version, Map<String, Object?> row})> kept = await _serverRowsOf(ex, local.keys.toList());
    await _putServerRows(ex, [
      for (final MapEntry<String, Map<String, Object?>> e in local.entries)
        (key: e.key, version: switch (e.value[synced]! as int) { 0 || -2 || -3 => -1, final int v => v }, row: {...?kept[e.key]?.row, ...byKey[e.key]!}),
    ]);
  }

  /// The references of [model] that hold a loaded model: the columns they are stored in, and who saves the referenced row.
  List<({Map<String, Object?> columns, FluentProvider target, FluentStorable model})> _loadedReferences(T model) {
    final FluentRelationSaveContext ctx = FluentRelationSaveContext();
    final List<({Map<String, Object?> columns, FluentProvider target, FluentStorable model})> found = [];
    for (final FluentRelationLink link in _links) {
      if (!link.isReference && link.type != FluentRelationType.oneOf) continue;
      final Object? value = _selectRelation(link, model, ctx);
      if (value is! FluentStorable) continue;
      final FluentProvider? target = link.isReference ? link.target : link.targets.values.where((p) => p._stores(value, list: false)).firstOrNull;
      if (target == null || !target._stores(value, list: false)) continue;
      final Object? id = target.idFromRow(target._prepareSqlJson(value));
      if (id == null) continue;
      found.add((
        columns: link.isReference
            ? link.referenceValues(id)
            : {for (final String c in link.foreignKeys) c: null, link.typeColumn!: target.tableName, ..._zipKey(link.columnsFor(target.tableName), target.keyColumnNames.toList(), id)},
        target: target,
        model: value,
      ));
    }
    return found;
  }

  /// Whether column [c] holds the same value in the stored rows [a] and [b]: also a JSON text with its keys in another
  /// order, but not a value whose note (what the stored form cannot hold) differs.
  bool _sameField(String c, Map<String, Object?> a, Map<String, Object?> b) {
    final FluentDbDataType? type = _columnAffinities[c];
    final Object? x = a[c], y = b[c];
    if (_FluentCrudHelper._storedForm(type, x) != _FluentCrudHelper._storedForm(type, y)) {
      bool json(Object? v) => v is String && (v.startsWith('{') || v.startsWith('['));
      if (!json(x) || !json(y)) return false;
      try {
        return _orderedJson(jsonDecode(x! as String)) == _orderedJson(jsonDecode(y! as String));
      } on FormatException {
        return false;
      }
    }
    final String note = FluentTypeCodecs.noteKey(c);
    return _decodeMeta(a[_metadataColumn])[note] == _decodeMeta(b[_metadataColumn])[note];
  }

  static String _orderedJson(Object? value) {
    Object? ordered(Object? v) => switch (v) {
      final Map<String, Object?> m => {for (final String k in m.keys.toList()..sort()) k: ordered(m[k])},
      final List<Object?> l => [for (final Object? e in l) ordered(e)],
      _ => v,
    };
    return jsonEncode(ordered(value));
  }

  /// Merges the server's [rows] (of the models [items]) at [busy] (their local rows have unsent changes) field by field: a
  /// field only one side changed since the kept server version takes that change; a field both changed keeps the local value,
  /// or the server's with [serverWinsFields]. The columns of one reference are one field. Without a kept version the local
  /// row stays whole. The merge is no change for event routes.
  Future<_FieldMerge> _mergeFields(DatabaseExecutor ex, List<String> match, List<T> items, List<Map<String, dynamic>> rows, Set<int> busy, {required bool serverWinsFields}) async {
    final Set<int> taken = {};
    int written = 0;
    final Map<String, Object?> ids = await _existingByMatch(ex, match, [for (final int i in busy) rows[i]], scope: _unsynced);
    final Map<String, Map<String, Object?>> local = await _changedRows(ex, ids.values.whereType<Object>().toList());
    final Map<String, ({int version, Map<String, Object?> row})> kept = await _serverRowsOf(ex, local.keys.toList());
    final String? deleted = _softDeleteColumn;
    final String synced = _syncColumns!.synced;
    final Map<String, Map<String, Object?>> answered = {}; // the server version of the rows that stay unsent
    final Set<String> done = {};
    final Batch updates = ex.batch();
    // The last one first: of a row the server sent twice only the last version counts.
    for (final int i in busy.toList()..sort((a, b) => b - a)) {
      final Object? id = ids[_valuesKey(match, [for (final String c in match) rows[i][c]])];
      if (id == null) continue;
      final String key = FluentSyncCore._encodeKey(id);
      final Map<String, Object?>? mine = local[key];
      if (mine == null || (deleted != null && mine[deleted] != null)) continue; // a deletion not sent yet wins
      if (!done.add(key)) continue;
      final List<({Map<String, Object?> columns, FluentProvider target, FluentStorable model})> references = _loadedReferences(items[i]);
      final Map<String, Object?> theirs = {...rows[i], for (final r in references) ...r.columns};
      final ({int version, Map<String, Object?> row})? base = kept[key];
      final bool valid = base != null && base.version == mine[synced];
      answered[key] = {if (valid) ...base.row, ...theirs};
      if (!valid) continue; // nothing to compare with (changed before the table merged by fields): from this version on
      final List<List<String>> fields = [for (final r in references) r.columns.keys.where(_isMergeField).toList()];
      final Set<String> grouped = {for (final List<String> f in fields) ...f};
      fields.addAll([for (final String c in theirs.keys) if (_isMergeField(c) && !grouped.contains(c)) [c]]);
      final Set<String> take = {};
      bool ahead = false; // the server lacks something of the local row
      for (final List<String> field in fields) {
        if (field.every((c) => _sameField(c, mine, theirs))) continue;
        final bool known = field.every(base.row.containsKey);
        final bool theirsChanged = !known || !field.every((c) => _sameField(c, base.row, theirs));
        final bool mineChanged = !known || !field.every((c) => _sameField(c, base.row, mine));
        if (theirsChanged && (!mineChanged || (known && serverWinsFields))) {
          take.addAll(field);
        } else {
          ahead = true;
        }
      }
      // A local change of a column the server's row does not have (a reference that was not loaded) is still to be sent.
      ahead = ahead || base.row.keys.any((c) => _isMergeField(c) && !theirs.containsKey(c) && !_sameField(c, base.row, mine));
      if (!ahead) {
        taken.add(i);
        answered.remove(key);
        await _dropServerRows(ex, [key]);
        continue;
      }
      if (take.isEmpty) continue;
      // The rows it points to now, stored like by a pull.
      for (final r in references) {
        if (!r.columns.keys.any(take.contains)) continue;
        final FluentTask task = FluentTask(action: FluentDbAction.save, table: r.target.tableName, dbName: dbName, helper: TableHelper(syncWrite: true));
        await r.target._saveGraph(ex as Transaction, r.target._createTypedList([r.model]), task, FluentRelationSaveContext());
      }
      final Map<String, Object?> set = {for (final String c in take) c: theirs[c]};
      if (tableColumns.contains(_metadataColumn)) {
        final Map<String, Object?> tags = {
          for (final MapEntry<String, Object?> e in _decodeMeta(mine[_metadataColumn]).entries) if (!take.contains(FluentTypeCodecs.columnOfKey(e.key))) e.key: e.value,
          for (final MapEntry<String, Object?> e in _decodeMeta(theirs[_metadataColumn]).entries) if (take.contains(FluentTypeCodecs.columnOfKey(e.key))) e.key: e.value,
        };
        set[_metadataColumn] = tags.isEmpty ? null : jsonEncode(tags);
      }
      final ({String created, String updated})? times = _timestampColumns;
      if (times != null) set[times.updated] = _FluentCrudHelper._now();
      _addSet(updates, set, _keyFilterOf(id, stored: true), const []); // not captured: the event routes have the local change already
      written++;
    }
    if (written > 0) {
      await _announceUnsent();
      await updates.commit(noResult: true);
      _touched(FluentDbAction.update, written);
    }
    await _putServerRows(ex, [for (final MapEntry<String, Map<String, Object?>> e in answered.entries) (key: e.key, version: local[e.key]![synced]! as int, row: e.value)]);
    return (taken: taken, written: written);
  }

  /// Forgets the kept server versions of [keys] (key texts).
  Future<void> _dropServerRows(DatabaseExecutor ex, Iterable<String> keys) async {
    final List<String> all = keys.toList();
    const int step = _maxParamsPerChunk - 1;
    for (int i = 0; i < all.length; i += step) {
      final List<String> chunk = all.sublist(i, math.min(i + step, all.length));
      await ex.rawDelete('DELETE FROM $_serverRowTable WHERE tbl = ? AND row_key IN (${List.filled(chunk.length, '?').join(', ')})', [tableName, ...chunk]);
    }
  }

  /// Forgets the kept server versions of rows without an unsent change (deleted by a cascade, dropped changes).
  Future<void> _sweepServerRows(DatabaseExecutor ex) async {
    final List<Map<String, Object?>> kept = await ex.rawQuery("SELECT row_key FROM $_serverRowTable WHERE tbl = ? AND row_key <> ''", [tableName]);
    if (kept.isEmpty) return;
    final Set<String> changed = {for (final Object id in await _keysWhere(ex, _unsynced)) FluentSyncCore._encodeKey(id)};
    await _dropServerRows(ex, [for (final Map<String, Object?> r in kept) if (!changed.contains(r['row_key'])) r['row_key']! as String]);
  }

  // Live data -------------------------------------------------------------------------------------------------------

  /// The rows ([items]) and deletions ([deletedKeys]) of live data of the server time [at] that are not older than what the
  /// device has: the last complete pull, and live data of the same row.
  @internal
  Future<({List<T> items, List<Object> deletedKeys})> freshLive(List<T> items, List<Object> deletedKeys, DateTime at) async {
    final int time = at.millisecondsSinceEpoch;
    final int? pulled = (await pullState()).serverTime?.millisecondsSinceEpoch;
    if (pulled != null && time < pulled) return (items: <T>[], deletedKeys: const <Object>[]);
    final List<Map<String, dynamic>> rows = await _prepareSqlJsons(items);
    String? keyOf(int i) => switch (_serverKeyOf(rows[i])) { final Object key => FluentSyncCore._encodeKey(key), null => null };
    final Set<String> keys = {for (int i = 0; i < rows.length; i++) ?keyOf(i), for (final Object k in deletedKeys) FluentSyncCore._encodeKey(k)};
    final Set<Object?> newer = await _run<Set<Object?>>(
      FluentDbAction.relationRead,
      committedOnly: true,
      data: () async {
        await _ensureSyncTablesForRead();
        final List<String> all = keys.toList();
        final Set<Object?> found = {};
        const int step = _maxParamsPerChunk - 2;
        for (int i = 0; i < all.length; i += step) {
          final List<String> chunk = all.sublist(i, math.min(i + step, all.length));
          found.addAll([for (final Map<String, Object?> r in await executor.rawQuery('SELECT key FROM $_liveTable WHERE tbl = ? AND at > ? AND key IN (${List.filled(chunk.length, '?').join(', ')})', [tableName, time, ...chunk])) r['key']]);
        }
        return found;
      },
    );
    if (newer.isEmpty) return (items: items, deletedKeys: deletedKeys);
    return (
      items: [for (int i = 0; i < items.length; i++) if (!newer.contains(keyOf(i))) items[i]],
      deletedKeys: [for (final Object k in deletedKeys) if (!newer.contains(FluentSyncCore._encodeKey(k))) k],
    );
  }

  /// Remembers that live data of the server time [at] brought the prepared [rows] and [deletedKeys].
  Future<void> _rememberLive(DatabaseExecutor ex, List<Map<String, dynamic>> rows, List<Object> deletedKeys, DateTime at) async {
    await _ensureSyncTablesOnce(ex);
    final Batch batch = ex.batch();
    for (final String key in {for (final Map<String, dynamic> r in rows) if (_serverKeyOf(r) case final Object k) FluentSyncCore._encodeKey(k), for (final Object k in deletedKeys) FluentSyncCore._encodeKey(k)}) {
      batch.rawInsert('INSERT OR REPLACE INTO $_liveTable (tbl, key, at) VALUES (?, ?, ?)', [tableName, key, at.millisecondsSinceEpoch]);
    }
    // Data this late does not come any more (a table whose pulls bring no server time would keep every key).
    batch.rawDelete('DELETE FROM $_liveTable WHERE tbl = ? AND at < ?', [tableName, at.subtract(const Duration(days: 7)).millisecondsSinceEpoch]);
    await batch.commit(noResult: true);
  }

  /// Forgets the live times a complete pull of the server time [upTo] covers; `null`: all of them (the table is emptied).
  Future<void> _forgetLive(DatabaseExecutor ex, DateTime? upTo) async {
    await _ensureSyncTablesOnce(ex);
    await ex.rawDelete('DELETE FROM $_liveTable WHERE tbl = ?${upTo == null ? '' : ' AND at < ?'}', [tableName, ?upTo?.millisecondsSinceEpoch]);
  }
}
