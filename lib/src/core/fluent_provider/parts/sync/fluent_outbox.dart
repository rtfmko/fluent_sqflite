// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../../fluent_provider.dart';

/// An event route a provider captures changes for (sync engine 2): [when] decides, inside the write transaction,
/// whether a change of a row (old → now; `null` for an insert / a deletion) becomes an outbox entry of [route].
@internal
class FluentEventCapture {
  /// Creates a capture (by the sync engine).
  const FluentEventCapture(this.route, this.when, {this.coalesce = false, this.after = const [], this.collapse = true, this.waitsForParents = true});

  /// The route name.
  final String route;

  /// Whether a change becomes an entry; receives models of the provider's type.
  final bool Function(Object? old, Object? now) when;

  /// Whether a new entry replaces the waiting (not taken) entries of the same row and route.
  final bool coalesce;

  /// The routes this one goes after: together they are one description of the row ([collapse] looks at all of them).
  final List<String> after;

  /// Whether the entries of a row the server never got are dropped when the row is deleted.
  final bool collapse;

  /// Whether an entry waits while a parent row is not on the server, and the entries of child rows wait for this route.
  final bool waitsForParents;
}

/// See [FluentOutboxCore.pendingWindow].
typedef FluentPendingWindow = ({int count, int oldest, int newest, int blocked, int rejected});

/// Captures registered per provider instance, and how deep a capturing write is nested (the outermost one captures).
final Expando<List<FluentEventCapture>> _eventCaptures = Expando('fluentEventCaptures');
final Expando<int> _captureDepth = Expando('fluentCaptureDepth');

final math.Random _entryRandom = math.Random.secure();

/// A random idempotency key (UUID v4 text).
String _newEntryKey() {
  final List<int> b = List<int>.generate(16, (_) => _entryRandom.nextInt(256));
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  final String h = b.map((v) => v.toRadixString(16).padLeft(2, '0')).join();
  return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
}

/// A stored row as JSON (blobs as `{"\u0001b64": ...}`), for entry payloads.
String _encodeStoredRow(Map<String, Object?> row) => jsonEncode({
  for (final MapEntry<String, Object?> e in row.entries) e.key: e.value is Uint8List ? {'\u0001b64': base64Encode(e.value! as Uint8List)} : e.value,
});

Map<String, dynamic> _decodeStoredRow(String text) => {
  for (final MapEntry<String, dynamic> e in (jsonDecode(text) as Map<String, dynamic>).entries)
    e.key: e.value is Map && (e.value as Map).containsKey('\u0001b64') ? base64Decode((e.value as Map)['\u0001b64'] as String) : e.value,
};

/// Outbox entries of event routes, bookkeeping access for the sync engine, idempotency keys of state routes.
extension FluentOutboxCore<T extends FluentStorable> on FluentProvider<T> {
  /// The account id of each account database, by database name; a database without an entry is no account database.
  /// The one source of the `account` of entries, batches, sync errors and pull requests: whoever opens an account
  /// database puts it here and removes it when the database closes. Never log an id as it is.
  @internal
  static final Map<String, String> accountsByDb = {};

  /// The account databases whose routes the sync engine has read (`accountRoutes`), also those that got none: only for
  /// them the capture names of a provider tell which event routes the account has (a move drops entries of the others).
  @internal
  static final Set<String> routedDbs = {};

  /// The app's user id of this provider's database, `null` when it is no account database. The database of an earlier
  /// sign-in that still drains ([FluentAccountIds.drainKey]) gives its user's id: the app's callbacks pick credentials
  /// by it.
  @internal
  String? get account => switch (accountsByDb[dbName]) {
    final String key => FluentAccountIds.publicId(key),
    null => null,
  };

  /// Registers the event routes of this provider (the sync engine, before any write of the run).
  @internal
  void setEventCaptures(List<FluentEventCapture> captures) =>
      _eventCaptures[this] = captures.isNotEmpty ? List.unmodifiable(captures) : ((_queuesEarly[this] ?? false) ? FluentEarlyChanges._captures : null);

  /// Whether this table records its changes for event routes that are not known yet ([FluentEarlyChanges]).
  @internal
  bool get recordsEarly => _queuesEarly[this] ?? false;

  List<FluentEventCapture>? get _captures => _eventCaptures[this];

  /// Runs the where-based local write [write] of the rows matching [where]; with event routes, the rows before and
  /// after are read in the same transaction and the matching changes become entries. [deletes]: the rows are gone after.
  Future<int> _capturing(DatabaseExecutor ex, FluentFilter where, Future<int> Function() write, {bool deletes = false}) async {
    final List<FluentEventCapture>? captures = _captures;
    if (captures == null || (_captureDepth[this] ?? 0) > 0) return write();
    _captureDepth[this] = 1;
    try {
      await _flushValueLists(ex);
      final List<Map<String, Object?>> before = await _wholeRows(ex, where);
      final int n = await write();
      if (before.isEmpty) return n;
      await _announceUnsent();
      final List<Map<String, Object?>> after = deletes ? const [] : await _rowsByStoredKeys(ex, [for (final Map<String, Object?> r in before) idFromRow(r)!]);
      await _captureChanges(ex, captures, before, after);
      return n;
    } finally {
      _captureDepth[this] = null;
    }
  }

  /// Rows of [where] that SQLite's `ON DELETE CASCADE` is about to delete (their owner's delete runs next): `delete`
  /// entries for the event routes of this table.
  Future<void> _captureCascaded(DatabaseExecutor ex, FluentFilter where) async {
    final List<FluentEventCapture>? captures = _captures;
    if (captures == null) return;
    final List<Map<String, Object?>> before = await _wholeRows(ex, where);
    if (before.isNotEmpty) await _captureChanges(ex, captures, before, const []);
  }

  /// [_writeRows] with event capture: the stored rows the prepared [rows] match are read before, the written rows after.
  Future<List<_WrittenRow>> _capturingRows(DatabaseExecutor ex, List<Map<String, dynamic>> rows, List<String> match, Future<List<_WrittenRow>> Function() write) async {
    final List<FluentEventCapture>? captures = _captures;
    if (captures == null || (_captureDepth[this] ?? 0) > 0) return write();
    _captureDepth[this] = 1;
    try {
      final List<Map<String, dynamic>> keyed = [for (final Map<String, dynamic> r in rows) if (match.every((c) => r[c] != null)) r];
      final Map<String, Object?> existing = _single || keyed.isEmpty ? const {} : await _existingByMatch(ex, match, keyed);
      final List<Map<String, Object?>> before = _single ? await _wholeRows(ex, const FluentFilter(''), limit: 1) : await _rowsByStoredKeys(ex, existing.values.whereType<Object>().toList());
      final List<_WrittenRow> written = await write();
      final List<Object> ids = [for (final _WrittenRow w in written) if (w.$2 != null && w.$1 != FluentRowOutcome.skipped) w.$2!];
      final List<Map<String, Object?>> after = _single
          ? await _wholeRows(ex, const FluentFilter(''), limit: 1)
          : [
              // A skipped row is still there: without it here its entry would say "delete".
              if (written.any((w) => w.$1 == FluentRowOutcome.skipped)) ...await _rowsByStoredKeys(ex, existing.values.whereType<Object>().toList()),
              ...await _rowsByKeys(ex, ids),
            ];
      // FluentSingle: a replaced key is one changed object, never a deletion of the old one.
      final Map<String, Object?> replaced = _single && before.isNotEmpty && after.isNotEmpty ? {for (final String c in keyColumnNames) c: after.first[c]} : const {};
      // Entries in the order of the call's rows (one call per row of a merged batch: call order).
      await _captureChanges(ex, captures, before, after, order: [for (final Object id in ids) _keyText(id)], oldKey: replaced.isEmpty ? null : _keyText(idFromRow(replaced)!));
      return written;
    } finally {
      _captureDepth[this] = null;
    }
  }

  Future<List<Map<String, Object?>>> _rowsByStoredKeys(DatabaseExecutor ex, List<Object> ids) async {
    final List<Map<String, Object?>> rows = [];
    if (ids.isEmpty) return rows;
    await _forKeyChunks(ids, (FluentFilter keys) async {
      rows.addAll(await _wholeRows(ex, keys));
      return 0;
    }, stored: true);
    return rows;
  }

  Future<List<Map<String, Object?>>> _rowsByKeys(DatabaseExecutor ex, List<Object> ids) async {
    final List<Map<String, Object?>> rows = [];
    if (ids.isEmpty) return rows;
    await _forKeyChunks(ids, (FluentFilter keys) async {
      rows.addAll(await _wholeRows(ex, keys));
      return 0;
    });
    return rows;
  }

  /// Pairs [before] / [after] by key, asks every capture and inserts the entries (one per matching change and route).
  ///
  /// [madeAt]: when the change was made, for one recorded before auto sync started ([FluentEarlyChanges]).
  Future<void> _captureChanges(DatabaseExecutor ex, List<FluentEventCapture> captures, List<Map<String, Object?>> before, List<Map<String, Object?>> after, {List<String>? order, String? oldKey, int? madeAt}) async {
    // [oldKey]: the key the (one) old row is paired under, when its key changed.
    final Map<String, Map<String, Object?>> old = {for (final Map<String, Object?> r in before) oldKey ?? _keyText(idFromRow(r)!): r};
    final Map<String, Map<String, Object?>> now = {for (final Map<String, Object?> r in after) _keyText(idFromRow(r)!): r};
    final Set<String> ordered = {...?order};
    final List<String> keys = [
      for (final String k in ordered) if (old.containsKey(k) || now.containsKey(k)) k,
      for (final String k in old.keys) if (!ordered.contains(k)) k,
      for (final String k in now.keys) if (!old.containsKey(k) && !ordered.contains(k)) k,
    ];
    if (keys.isEmpty) return;
    if (identical(captures, FluentEarlyChanges._captures)) return _recordEarly(ex, keys, old, now);
    final List<T> oldModels = _mapRowsSync([for (final String k in keys) ?old[k]]);
    final List<T> newModels = _mapRowsSync([for (final String k in keys) ?now[k]]);
    final Map<String, T> oldBy = {};
    final Map<String, T> newBy = {};
    int o = 0, n = 0;
    for (final String k in keys) {
      if (old.containsKey(k)) oldBy[k] = oldModels[o++];
      if (now.containsKey(k)) newBy[k] = newModels[n++];
    }
    final Batch writes = ex.batch();
    bool any = false;
    final int at = madeAt ?? FluentClock.millis;
    await _ensureOutboxOnce(ex);
    final Map<String, List<_UnsentLife>> unsent = await _unsentLives(ex, captures, [for (final String k in keys) if (now[k] == null) FluentSyncCore._encodeKey(_dartIdOf(old[k]!)!)]);
    final Map<String, List<_ParentWait>> parents = await _unsentParents(ex, captures, old, now);
    for (final String k in keys) {
      final Map<String, Object?> row = now[k] ?? old[k]!;
      if (now[k] != null && old[k] != null && _sameRow(old[k]!, now[k]!)) continue; // nothing changed
      final String rowKey = FluentSyncCore._encodeKey(_dartIdOf(row)!);
      final Set<_UnsentLife> collapsed = {};
      for (final FluentEventCapture c in captures) {
        bool hit;
        try {
          hit = c.when(oldBy[k], newBy[k]);
        } catch (e, st) {
          hit = false;
          FluentLog.issue(
            FluentIssueKind.syncFailed,
            'The "when" test of route "${c.route}" threw for a change of "$tableName"; the change is not an entry of that route.',
            table: tableName,
            subject: c.route,
            tag: 'sync:${c.route}',
            hint: 'Make the test total: it receives null for an insert (old) and a deletion (now).',
            error: e,
            stackTrace: st,
          );
        }
        if (!hit) continue;
        // The server never heard of this row: neither its creation nor its deletion is sent.
        final _UnsentLife? life = now[k] == null ? unsent[rowKey]?.where((l) => l.routes.contains(c.route)).firstOrNull : null;
        if (life != null) {
          if (collapsed.add(life)) {
            life.drop(writes);
            any = true;
          }
          continue;
        }
        final String op = now[k] == null ? 'delete' : (old[k] == null ? 'insert' : 'update');
        final String entryKey = _newEntryKey();
        if (c.coalesce) {
          // One entry for the changes not sent yet; its operation is what the server has to do: an insert stays an
          // insert, an insert deleted again is nothing, a delete followed by an insert is an update.
          const String waiting = "tbl = ? AND kind = 'event' AND row_key = ? AND route = ? AND status = 'pending' AND attempts = 0 AND version IS NULL";
          writes.rawInsert(
            'INSERT INTO $_outboxTable (tbl, kind, row_key, route, status, attempts, created_at, entry_key, payload, op) '
            "SELECT ?, 'event', ?, ?, 'pending', 0, ?, ?, ?, o FROM (SELECT CASE (SELECT op FROM $_outboxTable WHERE $waiting ORDER BY id DESC LIMIT 1) "
            "WHEN 'insert' THEN CASE WHEN ? = 'delete' THEN NULL ELSE 'insert' END WHEN 'delete' THEN CASE WHEN ? = 'insert' THEN 'update' ELSE ? END ELSE ? END AS o) "
            'WHERE o IS NOT NULL',
            [tableName, rowKey, c.route, at, entryKey, _encodeStoredRow(row), tableName, rowKey, c.route, op, op, op, op],
          );
          writes.rawDelete('DELETE FROM $_outboxTable WHERE $waiting AND entry_key <> ?', [tableName, rowKey, c.route, entryKey]);
        } else {
          writes.rawInsert(
            "INSERT INTO $_outboxTable (tbl, kind, row_key, route, status, attempts, created_at, entry_key, payload, op) VALUES (?, 'event', ?, ?, 'pending', 0, ?, ?, ?, ?)",
            [tableName, rowKey, c.route, at, entryKey, _encodeStoredRow(row), op],
          );
        }
        if (c.waitsForParents) {
          for (final _ParentWait w in parents[k] ?? const <_ParentWait>[]) {
            writes.rawInsert(
              'INSERT OR IGNORE INTO $_waitsTable (entry_id, tbl, route, row_key) '
              "SELECT id, ?, ?, ? FROM $_outboxTable WHERE kind = 'event' AND tbl = ? AND route = ? AND row_key = ? AND entry_key = ?",
              [w.table, w.route, w.rowKey, tableName, c.route, rowKey, entryKey],
            );
          }
        }
        any = true;
      }
    }
    if (!any) return;
    await writes.commit(noResult: true);
  }

  /// The outbox records of `SELECT * FROM __fluent_outbox` + [tail] (`WHERE` / `ORDER BY` / `LIMIT`), whole. A payload is
  /// a whole row as text: when a record does not fit into Android's window, the other columns are read first and the
  /// payloads in chunks (a payload never changes; a record deleted meanwhile is left out).
  @internal
  static Future<List<Map<String, Object?>>> outboxRows(DatabaseExecutor ex, String tail, List<Object?> args) async {
    try {
      return await ex.rawQuery('SELECT * FROM $_outboxTable $tail', args);
    } on DatabaseException catch (e) {
      if (!_FluentBigRows.isRowTooBig(e)) rethrow;
    }
    final List<Map<String, Object?>> records = await ex.rawQuery('SELECT $_smallOutboxColumns, LENGTH(CAST(payload AS BLOB)) AS bytes FROM $_outboxTable $tail', args);
    final List<Map<String, Object?>> rows = [];
    for (final Map<String, Object?> record in records) {
      final int? length = record['bytes'] as int?;
      final String? payload = await textInChunks(ex, _outboxTable, 'payload', length, 'id = ?', [record['id']]);
      if (length == null || payload != null) rows.add({...record, 'payload': payload}..remove('bytes'));
    }
    return rows;
  }

  /// The text in [column] of the one row matching [where] ([length] bytes long), read in chunks that fit into Android's
  /// window; `null` when it is `NULL` or the row went away meanwhile.
  @internal
  static Future<String?> textInChunks(DatabaseExecutor ex, String table, String column, int? length, String where, List<Object?> args) async {
    if (length == null) return null;
    final int chunk = FluentProviderInternals.chunkBytes;
    final BytesBuilder bytes = BytesBuilder(copy: false);
    for (int start = 1; start <= length; start += chunk) {
      final Object? part = (await ex.rawQuery('SELECT SUBSTR(CAST($column AS BLOB), ?, $chunk) AS v FROM $table WHERE $where', [start, ...args])).firstOrNull?['v'];
      if (part is! Uint8List) break;
      bytes.add(part);
    }
    return bytes.length == length ? utf8.decode(bytes.takeBytes(), allowMalformed: true) : null;
  }

  static const String _smallOutboxColumns =
      'id, tbl, kind, row_key, route, version, status, attempts, created_at, last_attempt_at, next_attempt_at, sent_at, waited_ms, last_error, lease_owner, lease_until, entry_key, op, run_id';

  static bool _sameRow(Map<String, Object?> a, Map<String, Object?> b) {
    const Set<String> skip = {'sync_version', 'synced_version', 'sync_changed_at', 'sync_mark', 'updated_at'};
    for (final MapEntry<String, Object?> e in a.entries) {
      if (skip.contains(e.key)) continue;
      final Object? other = b[e.key];
      if (e.value is Uint8List && other is Uint8List) {
        if (!listEquals(e.value! as Uint8List, other)) return false;
      } else if (e.value != other) {
        return false;
      }
    }
    return true;
  }

  /// Models of stored rows without relations, synchronously (inside a write; capture only).
  List<T> _mapRowsSync(List<Map<String, Object?>> rows) => [for (final Map<String, Object?> r in rows) _plan.build(Map<String, dynamic>.from(r), <_MappingWarning>[])];

  /// The model a stored entry payload holds, or `null` when it cannot be read.
  @internal
  T? modelOfPayload(String? payload) {
    if (payload == null) return null;
    try {
      return _mapRowsSync([_decodeStoredRow(payload)]).single;
    } catch (e, st) {
      FluentLog.report(e, stackTrace: st, tag: 'sync:$tableName');
      return null;
    }
  }

  /// The key of a stored entry row key text as a Dart value.
  @internal
  Object rowKeyOf(String text) => _decodeKey(text);

  /// Runs [body] with this database's executor: as a write (a transaction of the queue, typed errors) or a read.
  @internal
  Future<R> bookkeeping<R>(Future<R> Function(DatabaseExecutor ex) body, {required bool write}) => _ownTask(() => _run<R>(
    write ? FluentDbAction.relationWrite : FluentDbAction.relationRead,
    data: () => write
        ? _write('Sync', (Transaction txn) async {
            await _ensureOutboxOnce(txn);
            return body(txn);
          })
        : body(executor),
  ));

  /// [call] counted as a task of the library (`FluentEngine.asLibraryTask`); inside a transaction nothing is queued.
  Future<R> _ownTask<R>(Future<R> Function() call) =>
      Future.sync(() => FluentTransactionScope.of(dbName) != null ? call() : FluentEngine().asLibraryTask(dbName, call));

  /// The count of rows waiting (`pending`) and refused (`rejected`) in a file that may be older than the models: [tableSql]
  /// is its `CREATE TABLE`.
  @internal
  String unsentCountSql(String tableSql) {
    final String from = 'FROM ${tableName.quotedIdentifier} WHERE ';
    if (!tableSql.contains(_syncColumns!.changed)) return 'SELECT COUNT(*) AS pending, 0 AS rejected $from${_unsynced.whereClause}';
    final String changed = _syncColumns!.changed.quotedIdentifier;
    final bool trash = _softDeleteColumn != null && tableSql.contains(_softDeleteColumn);
    return 'SELECT SUM($changed >= 0) AS pending, SUM($changed < 0) AS rejected $from${(trash || _softDeleteColumn == null ? _unsettled : _unsynced).whereClause}';
  }

  /// The waiting changes of a state route: rows and deletions that may be pushed now (`count`), their oldest and newest
  /// change (epoch ms; 0 when unknown), the rows that wait for a parent the server does not have (`blocked`) and the ones the
  /// server refused (`rejected`).
  @internal
  Future<FluentPendingWindow> pendingWindow() => _ownTask(() => _run<FluentPendingWindow>(
    FluentDbAction.relationRead,
    data: () async {
      final ({String version, String synced, String changed, String mark}) c = _syncColumns!;
      final String at = c.changed.quotedIdentifier;
      final String table = tableName.quotedIdentifier;
      final Map<String, Object?> rows = (await executor.rawQuery(
        'SELECT SUM(CASE WHEN t >= 0 AND NOT w THEN 1 END) AS n, MIN(CASE WHEN t >= 0 AND NOT w THEN t END) AS o, MAX(CASE WHEN t >= 0 AND NOT w THEN t END) AS m, '
        'SUM(CASE WHEN t >= 0 AND w THEN 1 END) AS b, SUM(CASE WHEN t < 0 THEN 1 END) AS r '
        'FROM (SELECT $at AS t, ${_waitsForParent(table) ?? '0'} AS w FROM $table WHERE ${_unsettled.whereClause})',
      )).first;
      final Map<String, Object?> gone = (await executor.rawQuery('SELECT COUNT(*) AS n, MIN(deleted_at) AS o, MAX(deleted_at) AS m FROM $_tombstoneTable WHERE tbl = ?', [tableName])).first;
      final int n = (rows['n'] as int? ?? 0) + (gone['n'] as int? ?? 0);
      final List<int> times = [for (final Object? v in [rows['o'], rows['m'], gone['o'], gone['m']]) if (v is int && v > 0) v];
      return (blocked: rows['b'] as int? ?? 0, rejected: rows['r'] as int? ?? 0, count: n, oldest: times.isEmpty ? 0 : times.reduce(math.min), newest: times.isEmpty ? 0 : times.reduce(math.max));
    },
  ));

  /// Forgets what this table waits to send and since when it pulled (a sign-out): rows stay, but count as synced; the
  /// deletions not pushed yet are dropped; the next pull asks for everything. With [keepPending] only the pull state is
  /// forgotten. Returns the number of changes dropped (reported as `unsentChangesDiscarded`).
  @internal
  Future<int> forgetPendingChanges({bool keepPending = false}) => _run<int>(
    FluentDbAction.relationWrite,
    data: () => _write('Sync reset', (txn) async {
      await FluentSyncCore._ensureSyncTables(txn);
      await txn.delete(_syncStateTable, where: 'tbl = ?', whereArgs: [tableName]);
      if (keepPending) return 0;
      final ({String version, String synced, String changed, String mark}) c = _syncColumns!;
      final int rows = await txn.rawUpdate(
        'UPDATE ${tableName.quotedIdentifier} SET ${c.synced.quotedIdentifier} = ${c.version.quotedIdentifier}, ${c.changed.quotedIdentifier} = 0 '
        'WHERE ${c.version.quotedIdentifier} > ${c.synced.quotedIdentifier}',
      );
      final int gone = await txn.delete(_tombstoneTable, where: 'tbl = ?', whereArgs: [tableName]);
      if (rows + gone > 0) {
        FluentLog.issue(
          FluentIssueKind.unsentChangesDiscarded,
          'The sync reset of "$tableName" dropped ${rows + gone} change(s) the server never received.',
          table: tableName,
          tag: '$tableName:sync',
          hint: 'Call syncNow() before reset() to send them, or reset(keepPending: true) to keep them for the next user.',
          context: {'rows': rows + gone},
        );
      }
      return rows + gone;
    }),
  );

  /// The stored text of a key (entry row keys, deferred deletions).
  @internal
  String rowKeyText(Object key) => FluentSyncCore._encodeKey(key);

  /// The idempotency key of the state record of the row [id] at [version]: stable across retries and isolates, new
  /// for every new change. [mark]: the row's `sync_mark` (`null` for a change made before the column existed).
  @internal
  String stateEntryKey(String install, Object id, int version, int? mark) => '$install:$tableName:${FluentSyncCore._encodeKey(id)}:$version${mark == null ? '' : ':$mark'}';
}
