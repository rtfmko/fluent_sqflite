// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../../fluent_provider.dart';

// Owns the server's version of a row (`FluentTableConfig.serverVersion`), which lets a server see that a pushed change was
// made from an old version of the row. A table without the setting runs nothing of this.
//
// * The column holds the version the local row is based on. Only what the server sends sets it: local saves leave it alone
//   (`_writeRows`), and a row kept over the server's one takes its version ([_takeServerVersions]).
// * A row that is new here, or that the server deleted (also because this device told it to), has none: the server knows no such
//   row, so bringing it back is no change of an old version.
// * A deletion keeps the version of its row in the tombstone (`base`).
// * The server may have applied a push whose answer got lost. The keys of these tries are kept (`entry_key` of the outbox record
//   of the row, `base` of a tombstone) and sent along, so the server knows its version for one of ours.

/// The version of a deleted row and the keys of its pushes, as the tombstone keeps them.
typedef _TombstoneBase = ({Object? version, List<String> keys});

/// Row versions of the server (by the library).
extension FluentRowVersions<T extends FluentStorable> on FluentProvider<T> {
  /// Databases whose tombstones have the column `base` (committed).
  static final Expando<bool> _baseReady = Expando<bool>('tombstoneBase');

  /// How many tries without an answer are remembered per row: only a row edited between so many failing pushes has more.
  static const int _maxKeys = 50;

  /// Whether this table has [FluentTableConfig.serverVersion].
  @internal
  bool get hasServerVersion => _serverVersion != null;

  static String _encodeBase(_TombstoneBase base) => jsonEncode({'v': base.version, 'k': base.keys});

  static _TombstoneBase _decodeBase(Object? text) {
    if (text is! String) return (version: null, keys: const []);
    final Map<String, dynamic> json = jsonDecode(text) as Map<String, dynamic>;
    return (version: json['v'], keys: (json['k'] as List<dynamic>).cast<String>());
  }

  static List<String> _lastKeys(List<String> keys) => keys.length <= _maxKeys ? keys : keys.sublist(keys.length - _maxKeys);

  /// Whether the tombstones have the column `base`; a file of an older version gets it with [add] (not by a worker).
  Future<bool> _hasBase(DatabaseExecutor ex, {bool add = true}) async {
    final Database db = ex.database;
    if (_baseReady[db] ?? false) return true;
    final String sql = (await ex.rawQuery("SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?", [_tombstoneTable])).firstOrNull?['sql'] as String? ?? '';
    if (!RegExp(r'\bbase\b').hasMatch(sql)) {
      if (!add || sql.isEmpty || FluentLifecycleHooks.workerMode) return false;
      await ex.execute('ALTER TABLE $_tombstoneTable ADD COLUMN base TEXT');
    }
    FluentTransactionScope.whenCommitted(dbName, () => _baseReady[db] = true);
    return true;
  }

  /// The stored server version [value] as the Dart value of its column.
  Object? _dartVersion(Object? value) => _plan.decodeValue(_serverVersion!, value, []);

  /// The keys of the pushes of the rows [ids] (Dart keys) whose outcome the server did not tell with a version, by key text.
  Future<Map<String, List<String>>> _pushKeysOf(DatabaseExecutor ex, List<Object> ids) async {
    final List<String> all = [for (final Object id in ids) FluentSyncCore._encodeKey(id)];
    final Map<String, List<String>> found = {};
    const int step = _maxParamsPerChunk - 1;
    for (int i = 0; i < all.length; i += step) {
      final List<String> chunk = all.sublist(i, math.min(i + step, all.length));
      for (final Map<String, Object?> r in await ex.rawQuery(
        "SELECT row_key, entry_key FROM $_outboxTable WHERE tbl = ? AND kind = 'row' AND kind <> 'event' AND route = 'state' AND entry_key IS NOT NULL AND row_key IN (${List.filled(chunk.length, '?').join(', ')})",
        [tableName, ...chunk],
      )) {
        found[r['row_key']! as String] = (jsonDecode(r['entry_key']! as String) as List<dynamic>).cast<String>();
      }
    }
    return found;
  }

  /// Keeps [keys] (by row key text; empty: none) as the pushes of these rows.
  Future<void> _putPushKeys(DatabaseExecutor ex, Map<String, List<String>> keys) async {
    if (keys.isEmpty) return;
    await _ensureOutboxOnce(ex);
    final Batch writes = ex.batch();
    final int now = FluentClock.millis;
    for (final MapEntry<String, List<String>> e in keys.entries) {
      // Without a record: a write of an online-only table, or a row deleted and created again.
      if (e.value.isNotEmpty) {
        writes.rawInsert(
          "INSERT OR IGNORE INTO $_outboxTable (tbl, kind, row_key, route, status, attempts, created_at, sent_at) VALUES (?, 'row', ?, 'state', 'sent', 1, ?, ?)",
          [tableName, e.key, now, now],
        );
      }
      writes.rawUpdate(
        "UPDATE $_outboxTable SET entry_key = ? WHERE tbl = ? AND kind = 'row' AND kind <> 'event' AND row_key = ? AND route = 'state'",
        [e.value.isEmpty ? null : jsonEncode(_lastKeys(e.value)), tableName, e.key],
      );
    }
    await writes.commit(noResult: true);
  }

  /// Before [batch] is sent: its keys may reach the server without an answer.
  Future<void> _keepTries(DatabaseExecutor ex, FluentSyncBatch<T> batch) async {
    await _putPushKeys(ex, {
      for (final (Object id, int _) in batch.versions)
        if (batch.rowKeys[FluentSyncBatch.keyText(id)] case final String key) FluentSyncCore._encodeKey(id): [...?batch.rowEarlierKeys[FluentSyncBatch.keyText(id)], key],
    });
    if (batch.tombstones.isEmpty || !await _hasBase(ex)) return;
    await _changeBases(ex, batch.tombstones, (key, base) {
      final String own = batch.deletedIdempotencyKeys[batch.tombstones.indexOf(key)];
      return base.keys.contains(own) ? null : (version: base.version, keys: [...base.keys, own]);
    });
  }

  /// The server took or refused [batch]. A row it took has the version it got there, known or not: its key stays, so that a
  /// next change is no conflict with this one. A [refused] key never reached the row.
  Future<void> _keepOutcome(DatabaseExecutor ex, FluentSyncBatch<T> batch, Set<String> refused) => _putPushKeys(ex, {
    for (final (Object id, int _) in batch.versions)
      if (batch.rowKeys[FluentSyncBatch.keyText(id)] case final String key)
        FluentSyncCore._encodeKey(id): refused.contains(_keyText(id)) ? [...?batch.rowEarlierKeys[FluentSyncBatch.keyText(id)]] : [key],
  });

  /// Changes the `base` of the tombstones [keys] to what [change] returns (`null`: as it is); with [renew] the deletion counts
  /// as another one (a new idempotency key).
  Future<void> _changeBases(DatabaseExecutor ex, List<String> keys, _TombstoneBase? Function(String key, _TombstoneBase base) change, {bool renew = false}) async {
    const int step = _maxParamsPerChunk - 1;
    final Batch writes = ex.batch();
    for (int i = 0; i < keys.length; i += step) {
      final List<String> chunk = keys.sublist(i, math.min(i + step, keys.length));
      for (final Map<String, Object?> r in await ex.rawQuery('SELECT key, base FROM $_tombstoneTable WHERE tbl = ? AND key IN (${List.filled(chunk.length, '?').join(', ')})', [tableName, ...chunk])) {
        final _TombstoneBase? next = change(r['key']! as String, _decodeBase(r['base']));
        if (next == null) continue;
        writes.rawUpdate('UPDATE $_tombstoneTable SET base = ?${renew ? ', deleted_at = deleted_at + 1' : ''} WHERE tbl = ? AND key = ?', [_encodeBase((version: next.version, keys: _lastKeys(next.keys))), tableName, r['key']]);
      }
    }
    await writes.commit(noResult: true);
  }

  /// The conflicts of [answer] that are about [batch]: the rows (key texts) and tombstones the server did not take, and its rows
  /// and deletions for them. Refused rows are refused. A deletion of a row the server deleted too is done.
  @internal
  ({Set<String> rows, Set<String> tombstones, List<T> items, List<Object> deletedKeys}) conflictsOf(FluentSyncBatch<T> batch, FluentPushResult<T> answer, Set<String> refused) {
    final Map<String, String> rowOf = {
      for (final T m in [...batch.changed, ...batch.deleted])
        if (_serverKeyOf(_prepareSqlJson(m)) case final Object key when !refused.contains(FluentSyncBatch.keyText(m.primaryKeyValue as Object))) FluentSyncCore._encodeKey(key): FluentSyncBatch.keyText(m.primaryKeyValue as Object),
    };
    final Set<String> rows = {}, tombstones = {};
    final List<T> items = [];
    final List<Object> deletedKeys = [];
    int others = 0;
    for (final T item in answer.conflicts) {
      final Object? key = _serverKeyOf(_prepareSqlJson(item));
      final String text = key == null ? '' : FluentSyncCore._encodeKey(key);
      if (rowOf[text] case final String row) {
        rows.add(row);
      } else if (batch.tombstones.contains(text)) {
        tombstones.add(text);
      } else {
        others++;
        continue;
      }
      items.add(item);
    }
    for (final Object key in answer.deletedConflicts) {
      final String text = FluentSyncCore._encodeKey(key);
      if (rowOf[text] case final String row) {
        rows.add(row);
        deletedKeys.add(key);
      } else if (!batch.tombstones.contains(text)) {
        others++;
      }
    }
    if (others > 0) FluentLog.debug('$others conflict(s) of "$tableName" name no row of the pushed batch; ignored', tag: 'sync:$tableName');
    return (rows: rows, tombstones: tombstones, items: items, deletedKeys: deletedKeys);
  }

  /// The server answered "conflict" for all of [batch]: nothing of it was applied, by no try. The changes wait again.
  @internal
  Future<void> markConflicted(FluentSyncBatch<T> batch) async {
    await recordPushFailed(batch, null);
    if (!hasServerVersion) return;
    await _run<void>(
      FluentDbAction.relationWrite,
      data: () => _write('Sync', (txn) async {
        await _putPushKeys(txn, {for (final (Object id, int _) in batch.versions) FluentSyncCore._encodeKey(id): const []});
        if (batch.tombstones.isNotEmpty && await _hasBase(txn)) await _changeBases(txn, batch.tombstones, (_, base) => (version: base.version, keys: const []));
      }),
    );
  }

  /// Local rows with an unsent change that were kept over the server's [rows] (prepared, matched by [match]) are based on
  /// these from now on. [renew] (after a conflict): the change counts as another one (a new `sync_mark`, so a new idempotency
  /// key), since the server may have kept the conflict as the outcome of the old key. A pull leaves the key: the server may have
  /// applied this change already. [all]: rows without a change too (the answer to a push for a row in the trash). [only]: the rows
  /// (key texts) a merge was stored for; of the others only the ones in the trash.
  Future<void> _takeServerVersions(DatabaseExecutor ex, List<String> match, List<Map<String, dynamic>> rows, {required bool renew, bool all = false, Set<String>? only}) async {
    final String column = _serverVersion!;
    final List<Map<String, dynamic>> known = [for (final Map<String, dynamic> r in rows) if (r[column] != null && match.every((c) => r[c] != null)) r];
    final Map<String, Object?> ids = await _existingByMatch(ex, match, known, scope: all ? null : _unsynced);
    if (ids.isEmpty) return;
    final Set<String> trashed = only == null || _softDeleteColumn == null ? const {} : await _trashedKeys(ex, ids.values.whereType<Object>().toList());
    final String name = column.quotedIdentifier, mark = _syncColumns!.mark.quotedIdentifier;
    final Batch updates = ex.batch();
    for (final Map<String, dynamic> r in known) {
      final Object? id = ids[_valuesKey(match, [for (final String c in match) r[c]])];
      if (id == null || (only != null && !only.contains(_keyText(id)) && !trashed.contains(_keyText(id)))) continue;
      final FluentFilter where = _keyFilterOf(id, stored: true);
      updates.rawUpdate('UPDATE ${tableName.quotedIdentifier} SET $name = ?${renew ? ', $mark = random() & ${_FluentCrudHelper._markMask}' : ''} WHERE ${where.whereClause}${renew ? '' : ' AND $name IS NOT ?'}', [r[column], ...?_sqlArgs(where.whereArgs), if (!renew) r[column]]);
    }
    final int changed = (await updates.commit()).fold(0, (n, r) => n + (r as int? ?? 0));
    _touched(FluentDbAction.update, changed);
  }

  /// The deletions not sent yet of the server's [rows] at [indexes] are based on these rows from now on.
  Future<void> _takeDeletedVersions(DatabaseExecutor ex, List<Map<String, dynamic>> rows, Iterable<int> indexes, {required bool renew}) async {
    final Map<String, Object?> versions = {
      for (final int i in indexes)
        if (_serverKeyOf(rows[i]) case final Object key when rows[i][_serverVersion] != null) FluentSyncCore._encodeKey(key): rows[i][_serverVersion],
    };
    if (versions.isEmpty || !await _hasBase(ex)) return;
    await _changeBases(ex, versions.keys.toList(), (key, base) => !renew && base.version == versions[key] ? null : (version: versions[key], keys: base.keys), renew: renew);
  }

  /// The server deleted the rows with the server [keys]; the local ones with an unsent change stay and are based on nothing: the
  /// change is sent as a new row.
  Future<void> _dropServerVersions(DatabaseExecutor ex, List<Object> keys, {required bool renew}) async {
    final String name = _serverVersion!.quotedIdentifier;
    int changed = 0;
    await _forServerKeyChunks(keys, (filter) async {
      FluentFilter where = filter.and(_unsynced);
      if (!renew) where = where.and(FluentFilter.isNotNull(name));
      changed += await ex.rawUpdate('UPDATE ${tableName.quotedIdentifier} SET $name = NULL${renew ? ', ${_syncColumns!.mark.quotedIdentifier} = random() & ${_FluentCrudHelper._markMask}' : ''} WHERE ${where.whereClause}', _sqlArgs(where.whereArgs));
    });
    _touched(FluentDbAction.update, changed);
  }

  /// The server has the rows with the [stored] or Dart keys [ids] no more: brought back from the trash they are new rows to it.
  Future<void> _forgetVersions(DatabaseExecutor ex, List<Object> ids, {bool stored = false}) async {
    if (!hasServerVersion || ids.isEmpty) return;
    final String name = _serverVersion!.quotedIdentifier;
    await _forKeyChunks(ids, (keys) => ex.rawUpdate('UPDATE ${tableName.quotedIdentifier} SET $name = NULL WHERE ${keys.whereClause}', _sqlArgs(keys.whereArgs)), stored: stored);
  }

  /// The version and pushes of the stored [rows] (with their key and version columns) for the tombstones of these rows.
  Future<List<_TombstoneBase>> _basesOf(DatabaseExecutor ex, List<Map<String, Object?>> rows) async {
    await _ensureOutboxOnce(ex);
    final List<Object> ids = [for (final Map<String, Object?> r in rows) _dartIdOf(r)!];
    final Map<String, List<String>> keys = await _pushKeysOf(ex, ids);
    return [for (int i = 0; i < rows.length; i++) (version: rows[i][_serverVersion], keys: keys[FluentSyncCore._encodeKey(ids[i])] ?? const [])];
  }

  /// Rows with the stored keys [rowIds] were written over their own unsent deletion ([tombstones], aligned): they go on from the
  /// version that was deleted.
  Future<void> _takeBackBases(DatabaseExecutor ex, List<Object> rowIds, List<String> tombstones) async {
    if (!await _hasBase(ex)) return;
    final Map<String, _TombstoneBase> bases = {};
    await _changeBases(ex, tombstones, (key, base) {
      bases[key] = base;
      return null;
    });
    final Batch updates = ex.batch();
    final Map<String, List<String>> keys = {};
    for (int i = 0; i < rowIds.length; i++) {
      final _TombstoneBase? base = bases[tombstones[i]];
      if (base == null) continue;
      final FluentFilter where = _keyFilterOf(rowIds[i], stored: true);
      updates.rawUpdate('UPDATE ${tableName.quotedIdentifier} SET ${_serverVersion!.quotedIdentifier} = ? WHERE ${where.whereClause}', [base.version, ...?_sqlArgs(where.whereArgs)]);
      if (base.keys.isNotEmpty) keys[FluentSyncCore._encodeKey(_dartIdOf(_rowOfKey(rowIds[i]))!)] = base.keys;
    }
    await updates.commit(noResult: true);
    await _putPushKeys(ex, keys);
  }

  /// The key columns of the stored key [id] as a row.
  Map<String, Object?> _rowOfKey(Object id) => id is FluentKey ? {for (final String c in keyColumnNames) c: id[c]} : {keyColumnNames.first: id};
}
