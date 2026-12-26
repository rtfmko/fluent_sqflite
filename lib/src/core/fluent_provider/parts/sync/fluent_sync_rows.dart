// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../../fluent_provider.dart';

// Owns the private bookkeeping of sync: the sync and outbox tables, keys, tombstones and the rows a pull must not touch.

extension _FluentSyncRows<T extends FluentStorable> on FluentProvider<T> {
  /// The id of this installation (see [prepareSyncTables]), or a fixed one for a database that never ran it.
  Future<String> _installId() async {
    try {
      final List<Map<String, Object?>> r = await executor.rawQuery("SELECT value FROM $_syncMetaTable WHERE key = 'install'");
      if (r.isNotEmpty) return r.first['value']! as String;
    } catch (_) {
      // read-only database of an older version: no table
    }
    return 'local';
  }

  /// [_ensureOutbox] once per database: every sync write and every captured change calls it, so after a committed
  /// look it costs nothing (a look per write transaction was a fifth of the SQL of sending at x1000). Remembered only
  /// after the commit: a rolled-back transaction may have created what it found.
  Future<void> _ensureOutboxOnce(DatabaseExecutor ex) async {
    final Database db = ex.database;
    if (FluentSyncCore._outboxReady[db] ?? false) return;
    await FluentSyncCore._ensureOutbox(ex);
    FluentTransactionScope.whenCommitted(dbName, () => FluentSyncCore._outboxReady[db] = true);
  }

  /// [FluentSyncCore._ensureSyncTables] once per database, like [_ensureOutboxOnce]: the write paths ask for the tables
  /// on every save, so after a committed look they cost no statement at all.
  Future<void> _ensureSyncTablesOnce(DatabaseExecutor ex) async {
    final Database db = ex.database;
    if (FluentSyncCore._syncTablesReady[db] ?? false) return;
    await FluentSyncCore._ensureSyncTables(ex);
    FluentTransactionScope.whenCommitted(dbName, () => FluentSyncCore._syncTablesReady[db] = true);
  }

  /// Records a send attempt of [batch] (status `sending`): one more attempt for a record that waits, a new count for
  /// one that was sent before (a new change). No UPSERT: old Android SQLite versions lack it.
  Future<void> _recordAttempt(DatabaseExecutor ex, FluentSyncBatch<T> batch) async {
    final List<(String, String, int?, int)> sent = _recordsOf(batch);
    if (sent.isEmpty) return;
    await _ensureOutboxOnce(ex);
    final int now = FluentClock.millis;
    final Batch writes = ex.batch();
    // The missing records are inserted with one multi-row INSERT per chunk (not one statement per record); the attempt
    // update carries the version and pending-since of each record, so it stays one per record.
    final int perInsert = math.max(1, _maxParamsPerChunk ~/ 4);
    for (int i = 0; i < sent.length; i += perInsert) {
      final List<(String, String, int?, int)> chunk = sent.sublist(i, math.min(i + perInsert, sent.length));
      writes.rawInsert(
        "INSERT OR IGNORE INTO $_outboxTable (tbl, kind, row_key, route, status, attempts, created_at) VALUES "
        "${List.filled(chunk.length, "(?, ?, ?, 'state', 'pending', 0, ?)").join(', ')}",
        [for (final (String kind, String key, int? _, int since) in chunk) ...[tableName, kind, key, since]],
      );
    }
    const String setClause = "attempts = CASE WHEN status = 'sent' THEN 1 ELSE attempts + 1 END, "
        "last_error = CASE WHEN status = 'sent' THEN NULL ELSE last_error END, sent_at = NULL, waited_ms = NULL, status = 'sending'";
    for (final String kind in const ['row', 'delete']) {
      final List<(String, String, int?, int)> records = [for (final r in sent) if (r.$1 == kind) r];
      if (records.isEmpty) continue;
      // One UPDATE per chunk: the version and the pending-since of each record come in through CASE lists (5 variables a
      // record). The kind is library text, written into the statement so the partial index `__fluent_outbox_row` is used.
      // The same record twice (never from a batch) keeps the one-by-one form: it counts two attempts there.
      final bool unique = records.map((r) => r.$2).toSet().length == records.length;
      final int perUpdate = !unique ? 1 : (FluentProviderInternals.attemptsPerUpdate > 0 ? FluentProviderInternals.attemptsPerUpdate : math.max(1, (_maxParamsPerChunk - 2) ~/ 5));
      for (int i = 0; i < records.length; i += perUpdate) {
        final List<(String, String, int?, int)> chunk = records.sublist(i, math.min(i + perUpdate, records.length));
        final String keys = List.filled(chunk.length, '?').join(', ');
        final String whens = List.filled(chunk.length, 'WHEN ? THEN ?').join(' ');
        writes.rawUpdate(
          'UPDATE $_outboxTable SET $setClause, '
          "created_at = CASE WHEN status = 'sent' THEN (CASE row_key $whens END) ELSE created_at END, "
          'version = CASE row_key $whens END, last_attempt_at = ? '
          "WHERE tbl = ? AND kind = '$kind' AND kind <> 'event' AND row_key IN ($keys) AND route = 'state'",
          [
            for (final (String _, String key, int? _, int since) in chunk) ...[key, since],
            for (final (String _, String key, int? version, int _) in chunk) ...[key, version],
            now,
            tableName,
            for (final (String _, String key, int? _, int _) in chunk) key,
          ],
        );
      }
    }
    await writes.commit(noResult: true);
  }

  /// The outbox records of [batch]: rows (`row`, stored key text, version, pending since) and deletions (`delete`).
  ///
  /// The kind is `row` or `delete` (library text, written into statements: a bound kind cannot use the partial
  /// index `__fluent_outbox_row`, and every update of a record would scan the outbox).
  List<(String, String, int?, int)> _recordsOf(FluentSyncBatch<T> batch) => [
    for (int i = 0; i < batch.versions.length; i++) ('row', FluentSyncCore._encodeKey(batch.versions[i].$1), batch.versions[i].$2, i < batch.rowSince.length ? batch.rowSince[i] : 0),
    for (int i = 0; i < batch.tombstones.length; i++) ('delete', batch.tombstones[i], null, i < batch.tombstoneSince.length ? batch.tombstoneSince[i] : 0),
  ];

  /// Reads on the main connection still create the tables when missing (databases opened before they existed); once
  /// per database, like the write paths ([_ensureSyncTablesOnce]): a known database costs no statement.
  Future<void> _ensureSyncTablesForRead() async {
    if (FluentReadScope.of(dbName) == null) await _ensureSyncTablesOnce(executor);
  }

  /// The same for the outbox.
  Future<void> _ensureOutboxForRead() async {
    if (FluentReadScope.of(dbName) == null) await _ensureOutboxOnce(executor);
  }

  Object _decodeKey(String raw) {
    final Object? value = jsonDecode(raw);
    return value is Map ? FluentKey(Map<String, Object?>.from(value)) : value!;
  }

  /// The server key of the stored [row] (a plain value, or a [FluentKey] of the server key columns) as Dart values, like
  /// the server knows it (a column converter is applied backwards); `null` while one is empty.
  Object? _serverKeyOf(Map<String, Object?> row) {
    final List<String> columns = _serverKey;
    final Object? metadata = row['_fs_metadata'];
    Object? value(String c) => _plan.decodeValue(c, row[c], [], metadata: metadata);
    if (columns.length == 1) return value(columns.first);
    final Map<String, Object?> values = {for (final String c in columns) c: value(c)};
    return values.values.contains(null) ? null : FluentKey(values);
  }

  /// Runs [action] for [keys] (server keys) in chunks that stay below the bound-variable limit.
  Future<void> _forServerKeyChunks(List<Object> keys, Future<void> Function(FluentFilter where) action) async {
    final int step = math.max(1, _maxParamsPerChunk ~/ _serverKey.length);
    for (int i = 0; i < keys.length; i += step) {
      await action(_tupleFilter(_serverKey, _serverKey, keys.sublist(i, math.min(i + step, keys.length))));
    }
  }

  /// Before a permanent delete of [where] (not one received from the server): remember the server keys of rows the
  /// server already knows, so the next push can report the deletion.
  Future<void> _writeTombstones(DatabaseExecutor ex, FluentFilter where) async {
    final ({String version, String synced, String changed, String mark})? c = _syncColumns;
    if (c == null) return;
    final String? deleted = _softDeleteColumn;
    final String synced = c.synced.quotedIdentifier;
    final String version = c.version.quotedIdentifier;
    // Known to the server (-1: a new row over a key whose deletion was never sent, see _dropTombstonesOfWritten), and
    // not a deletion that was already pushed (trash purge).
    FluentFilter known = where.and(FluentFilter('$synced <> 0'));
    if (deleted != null) known = known.and(FluentFilter('${deleted.quotedIdentifier} IS NULL OR $version > $synced'));
    final List<String> columns = {..._serverKey, if (_serverVersion case final String version) ...[...keyColumnNames, version]}.toList();
    final List<Map<String, Object?>> rows = await ex.query(tableName.quotedIdentifier, columns: columns.quotedAll, where: known.whereClause, whereArgs: _sqlArgs(known.whereArgs));
    if (rows.isEmpty) return;
    final List<Object> keys = [];
    final List<Map<String, Object?>> keyed = []; // aligned with keys
    for (final Map<String, Object?> r in rows) {
      final Object? key = _serverKeyOf(r);
      if (key == null) continue;
      keys.add(key);
      keyed.add(r);
    }
    if (keys.length < rows.length) {
      FluentLog.issue(
        FluentIssueKind.tombstoneWithoutKey,
        '${rows.length - keys.length} deleted row(s) of "$tableName" have no server key (${_serverKey.join(', ')}); the server is not told about their deletion.',
        table: tableName,
        tag: '$tableName:sync',
        hint: 'Store the key the server gives a pushed row: return it in FluentPushResult.accepted(updated: [...]).',
      );
    }
    await _insertTombstones(ex, keys, bases: hasServerVersion && keys.isNotEmpty ? await _basesOf(ex, keyed) : null);
  }

  /// Stores tombstones for the server [keys]: the next push reports their deletion. [bases] (aligned): see [FluentRowVersions].
  Future<void> _insertTombstones(DatabaseExecutor ex, List<Object> keys, {List<_TombstoneBase>? bases}) async {
    if (keys.isEmpty) return;
    await _ensureSyncTablesOnce(ex);
    await _announceUnsent();
    final Batch batch = ex.batch();
    final int now = FluentClock.now().millisecondsSinceEpoch;
    final bool based = bases != null && await _hasBase(ex);
    for (int i = 0; i < keys.length; i++) {
      batch.insert(_tombstoneTable, {'tbl': tableName, 'key': FluentSyncCore._encodeKey(keys[i]), 'deleted_at': now, if (based) 'base': FluentRowVersions._encodeBase(bases[i])}, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    await batch.commit(noResult: true);
  }

  /// After a local write: the rows with the stored keys [ids] exist again, so a tombstone with their server key is
  /// obsolete (their `sync_version` sends an upsert; a push must not also report the deletion). The server key is read
  /// from the stored rows: it may be set by the server only, or be composite.
  Future<void> _dropTombstonesOfWritten(DatabaseExecutor ex, List<Object> ids) async {
    if (ids.isEmpty || !await _hasTombstones(ex)) return;
    final List<Object> keys = [];
    final List<Object> rowIds = []; // stored keys, aligned with keys
    final List<String> columns = {..._serverKey, ...keyColumnNames}.toList();
    await _forKeyChunks(ids, (filter) async {
      for (final Map<String, Object?> r in await ex.query(tableName.quotedIdentifier, columns: columns.quotedAll, where: filter.whereClause, whereArgs: _sqlArgs(filter.whereArgs))) {
        final Object? key = _serverKeyOf(r);
        if (key != null) {
          keys.add(key);
          rowIds.add(idFromRow(r)!);
        }
      }
      return 0;
    }, stored: true);
    if (keys.isEmpty) return;
    if (hasServerVersion) await _takeBackBases(ex, rowIds, [for (final Object key in keys) FluentSyncCore._encodeKey(key)]);
    final Batch batch = ex.batch();
    for (final Object key in keys) {
      batch.delete(_tombstoneTable, where: 'tbl = ? AND key = ?', whereArgs: [tableName, FluentSyncCore._encodeKey(key)]);
    }
    final List<Object?> dropped = await batch.commit();
    // The server still has these keys (their deletion was never sent): a new row written over one counts as known
    // (`synced_version` -1, still pending), so deleting it again before a push writes the tombstone again.
    final List<Object> known = [for (int i = 0; i < rowIds.length; i++) if ((dropped[i] as int? ?? 0) > 0) rowIds[i]];
    if (known.isEmpty) return;
    final String synced = _syncColumns!.synced.quotedIdentifier;
    await _forKeyChunks(known, (filter) {
      final FluentFilter where = filter.and(FluentFilter('$synced = 0'));
      return ex.rawUpdate('UPDATE ${tableName.quotedIdentifier} SET $synced = -1 WHERE ${where.whereClause}', _sqlArgs(where.whereArgs));
    }, stored: true);
  }

  /// Whether this table has any tombstone (deletion not pushed yet): one index probe (`LIMIT 1`), where a count would
  /// walk every tombstone of the table on each save.
  Future<bool> _hasTombstones(DatabaseExecutor ex) async {
    await _ensureSyncTablesOnce(ex);
    return (await ex.rawQuery('SELECT 1 FROM $_tombstoneTable WHERE tbl = ? LIMIT 1', [tableName])).isNotEmpty;
  }

  /// Number of tombstones (deletions not pushed yet) of this table (the report of `clearTable`; [_hasTombstones]
  /// answers "any?").
  Future<int> _countTombstones(DatabaseExecutor ex) async {
    await _ensureSyncTablesOnce(ex);
    return Sqflite.firstIntValue(await ex.rawQuery('SELECT COUNT(*) FROM $_tombstoneTable WHERE tbl = ?', [tableName])) ?? 0;
  }

  /// Drops every tombstone of this table (a local reset: the deletions are not reported any more).
  Future<void> _dropAllTombstones(DatabaseExecutor ex) async {
    await _ensureSyncTablesOnce(ex);
    await ex.delete(_tombstoneTable, where: 'tbl = ?', whereArgs: [tableName]);
  }

  /// Indexes of the prepared [rows] whose local row (matched by [match]) has a change not pushed yet.
  Future<Set<int>> _busyRows(DatabaseExecutor ex, List<String> match, List<Map<String, dynamic>> rows) async {
    bool keyed(Map<String, dynamic> r) => match.every((c) => r[c] != null);
    final Map<String, Object?> busy = await _existingByMatch(ex, match, [for (final Map<String, dynamic> r in rows) if (keyed(r)) r], scope: _unsynced);
    if (busy.isEmpty) return const <int>{};
    return {
      for (int i = 0; i < rows.length; i++)
        if (keyed(rows[i]) && busy.containsKey(_valuesKey(match, [for (final String c in match) rows[i][c]]))) i,
    };
  }

  /// A pull kept unsent local changes over the server's [rows] (matched by [match]) and [deletedKeys]. The server may have applied
  /// such a change already, its answer got lost, and another device changed the row after that: with the same idempotency key
  /// the next push would count as a repeat, and both sides would stay different. The kept change is a decision over the newer
  /// row, so it counts as another change: a new mark. A row that came back just as it is here keeps its key.
  Future<void> _renewKept(DatabaseExecutor ex, List<String> match, List<Map<String, dynamic>> rows, List<Object> deletedKeys) async {
    final String mark = 'UPDATE ${tableName.quotedIdentifier} SET ${_syncColumns!.mark.quotedIdentifier} = random() & ${_FluentCrudHelper._markMask}';
    final List<Map<String, dynamic>> keyed = [for (final Map<String, dynamic> r in rows) if (match.every((c) => r[c] != null)) r];
    final Map<String, Object?> kept = keyed.isEmpty ? const {} : await _existingByMatch(ex, match, keyed, scope: _unsynced);
    // The mark alone is no change of the row: a `watchRemote` answer on its way may still be stored over it.
    await _FetchLog.unnoticed(ex, dbName, () async {
      if (kept.isNotEmpty) {
        final Batch updates = ex.batch();
        for (final Map<String, dynamic> r in keyed) {
          final Object? id = kept[_valuesKey(match, [for (final String c in match) r[c]])];
          if (id == null) continue;
          final FluentFilter where = _keyFilterOf(id, stored: true);
          final List<String> fields = [for (final String c in r.keys) if (_isMergeField(c)) c];
          final String differs = [
            for (final String c in fields) '${c.quotedIdentifier} IS NOT ?',
            if (_softDeleteColumn case final String deleted) '${deleted.quotedIdentifier} IS NOT NULL',
          ].join(' OR ');
          if (differs.isEmpty) continue;
          updates.rawUpdate('$mark WHERE ${where.whereClause} AND ($differs)', [...?_sqlArgs(where.whereArgs), for (final String c in fields) r[c]]);
        }
        await updates.commit(noResult: true);
      }
      await _forServerKeyChunks(deletedKeys, (keys) async {
        final FluentFilter where = keys.and(_unsynced);
        await ex.rawUpdate('$mark WHERE ${where.whereClause}', _sqlArgs(where.whereArgs));
      });
    });
  }

  /// The deletions not sent yet with the server [keys] (encoded; `null`: all of the table) count as other ones, see [_renewKept].
  Future<void> _renewTombstones(DatabaseExecutor ex, [List<String>? keys]) async {
    const String renew = 'UPDATE $_tombstoneTable SET deleted_at = deleted_at + 1 WHERE tbl = ?';
    if (keys == null) {
      await ex.rawUpdate(renew, [tableName]);
      return;
    }
    final int step = math.max(1, _maxParamsPerChunk - 1);
    for (int i = 0; i < keys.length; i += step) {
      final List<String> chunk = keys.sublist(i, math.min(i + step, keys.length));
      await ex.rawUpdate('$renew AND key IN (${List.filled(chunk.length, '?').join(', ')})', [tableName, ...chunk]);
    }
  }

  /// Indexes of the prepared [rows] whose server key has a tombstone: the row was deleted locally and the deletion is
  /// not pushed yet. Bringing the server's row back would undo that newer local change.
  Future<Set<int>> _tombstonedRows(DatabaseExecutor ex, List<Map<String, dynamic>> rows) async {
    if (_syncColumns == null || rows.isEmpty) return const <int>{};
    final Map<String, List<int>> byKey = {};
    for (int i = 0; i < rows.length; i++) {
      final Object? key = _serverKeyOf(rows[i]);
      if (key != null) (byKey[FluentSyncCore._encodeKey(key)] ??= []).add(i);
    }
    if (byKey.isEmpty) return const <int>{};
    await _ensureSyncTablesOnce(ex);
    final List<String> encoded = byKey.keys.toList();
    final Set<int> found = {};
    final int step = math.max(1, _maxParamsPerChunk - 1);
    for (int i = 0; i < encoded.length; i += step) {
      final List<String> chunk = encoded.sublist(i, math.min(i + step, encoded.length));
      final List<Map<String, Object?>> hits = await ex.query(
        _tombstoneTable,
        columns: ['key'],
        where: 'tbl = ? AND key IN (${List.filled(chunk.length, '?').join(', ')})',
        whereArgs: [tableName, ...chunk],
      );
      for (final Map<String, Object?> hit in hits) {
        found.addAll(byKey[hit['key']! as String] ?? const <int>[]);
      }
    }
    return found;
  }

  /// Drops the tombstones of the prepared [rows] at [indexes] (the server's row won over the local deletion).
  Future<void> _dropTombstones(DatabaseExecutor ex, List<Map<String, dynamic>> rows, Iterable<int> indexes) async {
    final Batch batch = ex.batch();
    for (final int i in indexes) {
      final Object? key = _serverKeyOf(rows[i]);
      if (key != null) batch.delete(_tombstoneTable, where: 'tbl = ? AND key = ?', whereArgs: [tableName, FluentSyncCore._encodeKey(key)]);
    }
    await batch.commit(noResult: true);
  }

  /// Keeps the creation / modification times the server sent: the row writer stamps stored rows with the local time,
  /// so after a synced write the times a received model carries (`createdAt` / `updatedAt` of `FluentTimestamps`)
  /// are written over them. Models without a time keep the local one. The rows stay synced.
  Future<void> _keepServerTimes(DatabaseExecutor ex, List<T> items) async {
    final ({String created, String updated})? times = _timestampColumns;
    if (times == null) return;
    // One batch for the whole page (a pull page can hold hundreds of rows).
    final Batch batch = ex.batch();
    bool any = false;
    for (final T item in items) {
      if (item is! FluentTimestamps) continue;
      final Object? id = item.primaryKeyValue;
      final DateTime? created = item.createdAt;
      final DateTime? updated = item.updatedAt;
      if (id == null || (created == null && updated == null)) continue;
      final Map<String, Object?> set = {if (created != null) times.created: created.millisecondsSinceEpoch, if (updated != null) times.updated: updated.millisecondsSinceEpoch};
      final (String sql, List<Object?> args) = _updateSql(set, keyFilter(id), _versionSet(synced: true));
      batch.rawUpdate(sql, args);
      any = true;
    }
    if (any) await batch.commit(noResult: true);
  }

  /// Rows after the key [after] in key order (the order of [keyColumnNames]). A composite key is spelled out
  /// (`a > ? OR (a = ? AND b > ?)`): row values (`(a, b) > (?, ?)`) need SQLite 3.15, older than some Android phones.
  FluentFilter _beyondKey(Object after) {
    final List<String> columns = keyColumnNames.toList();
    final Object? stored = _storedId(after);
    if (columns.length == 1) return FluentFilter('${columns.single.quotedIdentifier} > ?', [stored]);
    final FluentKey key = stored! as FluentKey;
    final List<String> terms = [];
    final List<Object?> args = [];
    for (int i = 0; i < columns.length; i++) {
      final List<String> parts = [];
      for (int j = 0; j < i; j++) {
        parts.add('${columns[j].quotedIdentifier} = ?');
        args.add(key[columns[j]]);
      }
      parts.add('${columns[i].quotedIdentifier} > ?');
      args.add(key[columns[i]]);
      terms.add('(${parts.join(' AND ')})');
    }
    return FluentFilter('(${terms.join(' OR ')})', args);
  }

  /// Records the answer to [batch]: every row and deletion the server took is `sent` (with the time it waited), the
  /// [refused] keys are `dead` with their reason ([reasons], by key text). A row edited while the push ran counts as sent too: the version that was pushed
  /// arrived, its newer change is a new send. Only records still in flight change (`status = 'sending'`): one an
  /// attempt already ended (put back to `pending` by a cancel, `failed`) keeps its state. Pushes of one table never
  /// overlap (one sync per provider, one executor per file), so a record in flight is this attempt's.
  Future<void> _recordPushed(DatabaseExecutor ex, FluentSyncBatch<T> batch, Set<String> refused, Map<String, String> reasons) async {
    final List<(String, String, int?, int)> sent = _recordsOf(batch);
    if (sent.isEmpty) return;
    await _ensureOutboxOnce(ex);
    final int now = FluentClock.millis;
    final Set<String> refusedKeys = {for (final (Object id, int _) in batch.versions) if (refused.contains(_keyText(id))) FluentSyncCore._encodeKey(id)};
    final Map<String, String> reasonOf = {
      for (final (Object id, int _) in batch.versions)
        if (reasons[_keyText(id)] case final String reason) FluentSyncCore._encodeKey(id): reason,
    };
    final Batch writes = ex.batch();
    // One UPDATE per chunk of keys and outcome (the kind is spelled into the SQL for the partial index, see _recordsOf).
    const int perChunk = _maxParamsPerChunk - 3;
    for (final String kind in const ['row', 'delete']) {
      final List<String> accepted = [];
      final List<String> rejected = [];
      for (final (String k, String key, int? _, int _) in sent) {
        if (k != kind) continue;
        (kind == 'row' && refusedKeys.contains(key) ? rejected : accepted).add(key);
      }
      String where(int keys) => "tbl = ? AND kind = '$kind' AND kind <> 'event' AND route = 'state' AND status = 'sending' AND row_key IN (${List.filled(keys, '?').join(', ')})";
      for (int i = 0; i < accepted.length; i += perChunk) {
        final List<String> keys = accepted.sublist(i, math.min(i + perChunk, accepted.length));
        writes.rawUpdate(
          "UPDATE $_outboxTable SET status = 'sent', sent_at = ?, waited_ms = CASE WHEN created_at > 0 THEN MAX(0, ? - created_at) END, last_error = NULL WHERE ${where(keys.length)}",
          [now, now, tableName, ...keys],
        );
      }
      for (final String key in rejected) {
        writes.rawUpdate("UPDATE $_outboxTable SET status = 'dead', last_error = ? WHERE ${where(1)}", [reasonOf[key] ?? 'rejected by the server', tableName, key]);
      }
    }
    await writes.commit(noResult: true);
  }

  /// Tombstones for the pushed rows [ids] that were deleted for good while the push ran (that delete wrote none: the
  /// server did not know them yet). The server key and version come from [known] (the server's answer first); [pushKeys]: the
  /// idempotency keys of the push, by key text.
  Future<void> _tombstonesOfGone(DatabaseExecutor ex, List<Object> ids, List<T> known, Map<String, String> pushKeys) async {
    final Set<String> alive = {};
    await _forKeyChunks(ids, (keys) async {
      for (final Object id in await _keysWhere(ex, keys, dart: true)) {
        alive.add(_keyText(id));
      }
      return 0;
    });
    final List<Object> gone = [for (final Object id in ids) if (!alive.contains(_keyText(id))) id];
    if (gone.isEmpty) return;
    final Map<String, Object> serverKeys = {};
    final Map<String, Object?> versions = {};
    for (final T model in known) {
      final Map<String, dynamic> row = _prepareSqlJson(model);
      final Object? id = _dartIdOf(row);
      final Object? key = _serverKeyOf(row);
      if (id == null || key == null || serverKeys.containsKey(_keyText(id))) continue;
      serverKeys[_keyText(id)] = key;
      versions[_keyText(id)] = row[_serverVersion];
    }
    final List<Object> keys = [for (final Object id in gone) ?serverKeys[_keyText(id)]];
    if (keys.length < gone.length) {
      FluentLog.issue(
        FluentIssueKind.tombstoneWithoutKey,
        '${gone.length - keys.length} row(s) of "$tableName" were deleted while their first push ran, and the server gave no key (${_serverKey.join(', ')}); the server is not told about their deletion.',
        table: tableName,
        tag: '$tableName:sync',
        hint: 'Store the key the server gives a pushed row: return it in FluentPushResult.accepted(updated: [...]).',
      );
    }
    await _insertTombstones(
      ex,
      keys,
      bases: !hasServerVersion ? null : [for (final Object id in gone) if (serverKeys.containsKey(_keyText(id))) (version: versions[_keyText(id)], keys: [?pushKeys[FluentSyncBatch.keyText(id)]])],
    );
  }

  /// The answer to a push for rows that must not take all of it ([busy]: edited while the push ran; [trashed]):
  /// only the server key columns are written, so the next push (or the tombstone of a later delete) carries the key.
  /// Busy rows stay pending, trashed rows stay synced. Nothing to do when the server key is the primary key.
  Future<void> _storeServerKeys(DatabaseExecutor ex, List<Map<String, dynamic>> rows, Set<int> busy, Set<int> trashed) async {
    final List<String> columns = [for (final String c in _serverKey) if (!keyColumnNames.contains(c)) c];
    if (columns.isEmpty) return;
    int changed = 0;
    for (final int i in {...busy, ...trashed}) {
      final Object? id = idFromRow(rows[i]);
      final Map<String, Object?> set = {for (final String c in columns) c: rows[i][c]};
      if (id == null || set.values.contains(null)) continue;
      final FluentFilter differs = FluentFilter(columns.map((c) => '${c.quotedIdentifier} IS NOT ?').join(' OR '), set.values.toList());
      changed += await _setRows(ex, set, _keyFilterOf(id, stored: true).and(differs), synced: !busy.contains(i)); // id and set come from a prepared row
    }
    _touched(FluentDbAction.update, changed);
  }

  /// The merged rows of [resolved] whose local row still has the version the merge was made from; the others
  /// changed (or went away) while the merge callback ran: the newer local row wins and stays pending.
  Future<List<T>> _unchangedMerges(DatabaseExecutor ex, List<({T model, Object id, int version})> resolved) async {
    if (resolved.isEmpty) return const [];
    final String version = _syncColumns!.version;
    final Map<String, int> current = {};
    await _forKeyChunks([for (final ({T model, Object id, int version}) r in resolved) r.id], (keys) async {
      for (final Map<String, Object?> row in await ex.query(tableName.quotedIdentifier, columns: [...keyColumnNames, version].quotedAll, where: keys.whereClause, whereArgs: _sqlArgs(keys.whereArgs))) {
        current[_keyText(_dartIdOf(row)!)] = row[version]! as int;
      }
      return 0;
    });
    final List<T> fresh = [for (final ({T model, Object id, int version}) r in resolved) if (current[_keyText(r.id)] == r.version) r.model];
    if (fresh.length < resolved.length) {
      FluentLog.debug('${resolved.length - fresh.length} merged row(s) of "$tableName" were not written: the local row changed while the merge ran (it stays pending)', tag: 'sync:$tableName');
    }
    return fresh;
  }

  /// [where] without the rows a local-only removal must keep: rows with local changes not pushed yet, and rows
  /// whose cascade (`ON DELETE CASCADE` or a polymorphic `oneOf` list / reference, at any depth) would remove such rows of another table.
  FluentFilter _keepBusyRows(FluentFilter where) {
    final FluentFilter own = _syncColumns == null ? where : where.and(FluentSyncCore._negate(_unsynced));
    final String? busy = _busyBelow(tableName.quotedIdentifier, {this}, [0]);
    return busy == null ? own : own.and(FluentFilter('NOT ($busy)'));
  }

  /// SQL: the row of [outer] (a table name or alias) has a cascade descendant with local changes not pushed yet;
  /// `null` when no syncable table is reachable.
  String? _busyBelow(String outer, Set<FluentProvider> path, List<int> counter) {
    final List<String> parts = [];
    for (final (FluentProvider child, List<String> references, List<String> referenced) in _cascadeEdges) {
      if (path.contains(child)) continue; // a cycle: the rows of this branch are checked at its first visit
      final String alias = '"__c${counter[0]++}"';
      final String? below = child._busyBelow(alias, {...path, child}, counter);
      final String? own = child._syncColumns == null ? null : child._unsynced.whereClause;
      final String? busy = own == null ? below : below == null ? own : '($own) OR ($below)';
      if (busy == null) continue;
      final String link = [for (int i = 0; i < references.length; i++) '$alias.${references[i].quotedIdentifier} = $outer.${referenced[i].quotedIdentifier}'].join(' AND ');
      parts.add('EXISTS (SELECT 1 FROM ${child.tableName.quotedIdentifier} AS $alias WHERE $link AND ($busy))');
    }
    // Polymorphic (oneOf) references: deleted or cleared by `_polymorphicCascade`, either way the unsynced row is lost.
    final List<String> keys = keyColumnNames.toList();
    for (final (FluentProvider child, FluentRelationLink ref) in _oneOfPointing) {
      if (path.contains(child)) continue;
      final List<String> references = ref.columnsFor(tableName);
      if (references.length != keys.length) continue;
      final String alias = '"__c${counter[0]++}"';
      final String? below = child._busyBelow(alias, {...path, child}, counter);
      final String? own = child._syncColumns == null ? null : child._unsynced.whereClause;
      final String? busy = own == null ? below : below == null ? own : '($own) OR ($below)';
      if (busy == null) continue;
      final String link = [for (int i = 0; i < references.length; i++) '$alias.${references[i].quotedIdentifier} = $outer.${keys[i].quotedIdentifier}'].join(' AND ');
      final String type = "'${tableName.replaceAll("'", "''")}'";
      parts.add('EXISTS (SELECT 1 FROM ${child.tableName.quotedIdentifier} AS $alias WHERE $alias.${ref.typeColumn!.quotedIdentifier} = $type AND $link AND ($busy))');
    }
    return parts.isEmpty ? null : parts.join(' OR ');
  }
}
