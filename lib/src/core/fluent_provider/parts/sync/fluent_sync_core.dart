// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../../fluent_provider.dart';

/// Bookkeeping tables `syncWithServer` keeps per database: deletions waiting to be pushed, and the last pull.
const String _tombstoneTable = '__fluent_tombstones';
const String _syncStateTable = '__fluent_sync_state';

/// Deletions a background worker received (server keys): the app applies them. Whoever stores a row the server has takes
/// its key off the list in the same transaction: the server brought the row back after it deleted it.
const String _deferredTable = '__fluent_deferred_deletes';

/// Where the pull of a table broke off: the `since`, and with [cursor] the next page and the time of the first one.
/// `loadedAt`: when the last complete pull was stored (the clock of the device); `serverTime`: the server's time of that pull,
/// `null` when it gave none (`since` is the time of the device then).
typedef FluentPullState = ({DateTime? since, Object? cursor, int page, DateTime? started, DateTime? loadedAt, DateTime? serverTime});

/// What applying a pull does with the server's deletions: apply them, keep them for the app (a worker), or apply the
/// ones a worker kept that still stand.
@internal
enum FluentPullDeletes { apply, defer, deferred }

/// One record per row / deletion a push sent or tried to send (sync engine 2): attempts, status, error, when it was
/// sent and how long it waited. Written only by syncs, never by a local write.
const String _outboxTable = '__fluent_outbox';

/// Settings of the sync engine per database (the installation id).
const String _syncMetaTable = '__fluent_sync_meta';

/// What applying a pull did.
typedef FluentPullStats = ({int pulled, int conflicts, int remoteDeleted});

/// The sync engine of `FluentSyncable` providers: change tracking, push batches, pull with conflicts, tombstones.
///
/// * Every local write raises `sync_version`; a push records the version it sent in `synced_version`, only if the row
///   did not change meanwhile — an edit made during a push stays pending and goes with the next one.
/// * Writes received from the server are stored as synced (no echo), and never overwrite a row with a local change
///   that was not pushed yet (the local change wins, unless the conflict policy says otherwise).
/// * Server rows and deletions are matched by the server key (`FluentTableConfig.serverKey`, else the primary key);
///   permanent deletes of rows the server knows leave a tombstone with that key, which the next push reports.
extension FluentSyncCore<T extends FluentStorable> on FluentProvider<T> {
  FluentFilter get _unsynced {
    final ({String version, String synced, String changed, String mark}) c = _syncColumns!;
    return FluentFilter('${c.version.quotedIdentifier} > ${c.synced.quotedIdentifier}');
  }

  /// [_unsynced] rows that are not done with: without the ones created and trashed before the server heard of them
  /// (nothing to tell it; a restore makes them wait again).
  FluentFilter get _unsettled {
    final String? deleted = _softDeleteColumn;
    if (deleted == null) return _unsynced;
    return _unsynced.and(FluentFilter('${deleted.quotedIdentifier} IS NULL OR ${_syncColumns!.synced.quotedIdentifier} <> 0'));
  }

  /// Rows to be sent: [_unsettled] and not refused by the server. A refused row has a negative `sync_changed_at` (minus the
  /// time of the refusal); the next local change of the row makes it positive again (`_versionSet`).
  FluentFilter get _pending => _unsettled.and(FluentFilter('${_syncColumns!.changed.quotedIdentifier} >= 0'));

  /// Rows the server refused, unchanged since.
  FluentFilter get _refusedRows => _unsettled.and(FluentFilter('${_syncColumns!.changed.quotedIdentifier} < 0'));

  /// [_pending] rows that may go now: the server has their parents ([FluentParentWaits]).
  FluentFilter get _sendable {
    final String? waits = _waitsForParent(tableName.quotedIdentifier);
    return waits == null ? _pending : _pending.and(FluentFilter('NOT $waits'));
  }

  /// Creates the sync bookkeeping tables at init (schema sync), so reads never have to (they may run on a read-only
  /// pooled connection).
  @internal
  Future<void> prepareSyncTables(DatabaseExecutor ex) async {
    if (_syncColumns == null) return;
    await _ensureSyncTables(ex);
    if (hasServerVersion) await _hasBase(ex);
    await _ensureOutbox(ex);
    // The id of this installation: part of every idempotency key (made once, kept by backups and restores of the file).
    await ex.execute('CREATE TABLE IF NOT EXISTS $_syncMetaTable (key TEXT PRIMARY KEY, value TEXT)');
    await ex.rawInsert("INSERT OR IGNORE INTO $_syncMetaTable (key, value) VALUES ('install', ?)", [_newEntryKey()]);
  }

  /// Databases whose outbox was found complete by a committed write (keyed by the connection: a database deleted and
  /// opened again is a new one).
  static final Expando<bool> _outboxReady = Expando<bool>('outbox');

  /// Databases whose tombstone and sync-state tables are known to exist (committed); see [_ensureSyncTablesOnce].
  static final Expando<bool> _syncTablesReady = Expando<bool>('syncTables');

  /// Databases whose sync-state table has every column (committed); see [_hasStateColumn].
  static final Expando<bool> _stateTableReady = Expando<bool>('syncState');

  /// The indexes of the outbox as they are now, and the old ones it must not have.
  static const List<String> _outboxIndexes = ['__fluent_outbox_row', '__fluent_outbox_event', '__fluent_outbox_pending', '__fluent_outbox_retry', '__fluent_outbox_dead', '__fluent_outbox_waits_parent'];
  static const List<String> _oldOutboxIndexes = ['__fluent_outbox_due', '__fluent_outbox_queue'];

  /// The outbox table (created at init; by the push path for databases that started before it existed). Every sync
  /// write calls it: one look at the schema when all is there (it ran nine statements per write transaction, half of
  /// what a worker sent to SQLite).
  static Future<void> _ensureOutbox(DatabaseExecutor ex) async {
    final Set<String> found = {
      for (final Map<String, Object?> r in await ex.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'index' AND name IN (${List.filled(_outboxIndexes.length + _oldOutboxIndexes.length, '?').join(', ')})",
        [..._outboxIndexes, ..._oldOutboxIndexes],
      ))
        r['name']! as String,
    };
    if (found.containsAll(_outboxIndexes) && !_oldOutboxIndexes.any(found.contains)) return;
    await ex.execute(
      'CREATE TABLE IF NOT EXISTS $_outboxTable (id INTEGER PRIMARY KEY AUTOINCREMENT, tbl TEXT NOT NULL, kind TEXT NOT NULL, '
      "row_key TEXT NOT NULL, route TEXT NOT NULL DEFAULT 'state', version INTEGER, status TEXT NOT NULL, "
      'attempts INTEGER NOT NULL DEFAULT 0, created_at INTEGER NOT NULL DEFAULT 0, last_attempt_at INTEGER, '
      'next_attempt_at INTEGER, sent_at INTEGER, waited_ms INTEGER, last_error TEXT, lease_owner TEXT, lease_until INTEGER, payload TEXT, entry_key TEXT, op TEXT, run_id INTEGER)',
    );
    // One record per row / deletion and route (event entries, later, have one per change).
    await ex.execute("CREATE UNIQUE INDEX IF NOT EXISTS __fluent_outbox_row ON $_outboxTable (tbl, kind, row_key, route) WHERE kind <> 'event'");
    // Event entries: the per-row order check and the due entries of a route search these (no scan of the outbox).
    await ex.execute("CREATE INDEX IF NOT EXISTS __fluent_outbox_event ON $_outboxTable (tbl, route, row_key, id) WHERE kind = 'event'");
    // Replaced by the partial indexes below: the planner took it for "the waiting entries in queue order" and sorted
    // all of them for every take.
    await ex.execute('DROP INDEX IF EXISTS __fluent_outbox_due');
    // Partial indexes of the states the engine asks for: taking the next entries, counting what waits, never passing the
    // sent ones nor the entries waiting for a later retry (their cost does not grow with the queue).
    await ex.execute('DROP INDEX IF EXISTS __fluent_outbox_queue');
    await ex.execute("CREATE INDEX IF NOT EXISTS __fluent_outbox_pending ON $_outboxTable (tbl, route, id) WHERE kind = 'event' AND status = 'pending'");
    await ex.execute("CREATE INDEX IF NOT EXISTS __fluent_outbox_retry ON $_outboxTable (tbl, route, next_attempt_at) WHERE kind = 'event' AND status IN ('failed', 'sending')");
    await ex.execute("CREATE INDEX IF NOT EXISTS __fluent_outbox_dead ON $_outboxTable (tbl, route) WHERE kind = 'event' AND status = 'dead'");
    // The parents an entry waits for (see `fluent_parent_waits.dart`); empty while every parent is on the server.
    await ex.execute('CREATE TABLE IF NOT EXISTS $_waitsTable (entry_id INTEGER NOT NULL, tbl TEXT NOT NULL, route TEXT NOT NULL, row_key TEXT NOT NULL, PRIMARY KEY (entry_id, tbl, route, row_key))');
    await ex.execute('CREATE INDEX IF NOT EXISTS __fluent_outbox_waits_parent ON $_waitsTable (tbl, row_key, route)');
  }

  /// Ends the attempt of [batch] that got no answer: `failed` with [error], or back to `pending` ([error] `null`:
  /// cancelled; the attempt still counts). Never fails the sync: the records are bookkeeping.
  @internal
  Future<void> recordPushFailed(FluentSyncBatch<T> batch, String? error) async {
    final List<(String, String, int?, int)> sent = _recordsOf(batch);
    if (sent.isEmpty) return;
    try {
      await _run<void>(
        FluentDbAction.relationWrite,
        data: () => _write('Sync', (txn) async {
          await _ensureOutboxOnce(txn);
          final Batch writes = txn.batch();
          for (final (String kind, String key, int? _, int _) in sent) {
            writes.rawUpdate(
              "UPDATE $_outboxTable SET status = ?, last_error = COALESCE(?, last_error) WHERE tbl = ? AND kind = '$kind' AND kind <> 'event' AND row_key = ? AND route = 'state' AND status = 'sending'",
              [error == null ? 'pending' : 'failed', error, tableName, key],
            );
          }
          await writes.commit(noResult: true);
        }),
      );
    } catch (e, st) {
      FluentLog.report(e, stackTrace: st, tag: 'sync:$tableName', context: const {'what': 'outbox records of a failed push'});
    }
  }

  /// The outbox records of this table, oldest first (tests and the observability API).
  @internal
  Future<List<Map<String, Object?>>> outboxRecords() => _run<List<Map<String, Object?>>>(
    FluentDbAction.relationRead,
    data: () => FluentOutboxCore.outboxRows(executor, 'WHERE tbl = ? ORDER BY id', [tableName]),
  );

  /// Drops the outbox records of [table] (a local reset of the table).
  static Future<void> _dropOutbox(DatabaseExecutor ex, String table) async {
    await _ensureOutbox(ex);
    await ex.delete(_outboxTable, where: 'tbl = ?', whereArgs: [table]);
  }

  /// The tombstone, sync-state and deferred-deletion tables. Every sync write calls it: one look at the schema when all exist (it was two
  /// `CREATE TABLE IF NOT EXISTS` writes per write transaction).
  static Future<void> _ensureSyncTables(DatabaseExecutor ex) async {
    final Set<String> found = {
      for (final Map<String, Object?> r in await ex.rawQuery("SELECT name FROM sqlite_master WHERE type = 'table' AND name IN (?, ?, ?, ?)", [_tombstoneTable, _syncStateTable, _deferredTable, _liveTable])) r['name']! as String,
    };
    if (!found.contains(_tombstoneTable)) {
      await ex.execute('CREATE TABLE IF NOT EXISTS $_tombstoneTable (tbl TEXT NOT NULL, key TEXT NOT NULL, deleted_at INTEGER NOT NULL, PRIMARY KEY (tbl, key))');
    }
    if (!found.contains(_syncStateTable)) await ex.execute('CREATE TABLE IF NOT EXISTS $_syncStateTable (tbl TEXT PRIMARY KEY, last_pull INTEGER, $_cursorColumns, $_loadedColumn, $_serverTimeColumn)');
    if (!found.contains(_liveTable)) await ex.execute('CREATE TABLE IF NOT EXISTS $_liveTable (tbl TEXT NOT NULL, key TEXT NOT NULL, at INTEGER NOT NULL, PRIMARY KEY (tbl, key))');
    if (!found.contains(_deferredTable)) await ex.execute('CREATE TABLE IF NOT EXISTS $_deferredTable (tbl TEXT NOT NULL, key TEXT NOT NULL, PRIMARY KEY (tbl, key))');
  }

  /// The columns of an interrupted pull (dev.8.4; an older table gets them with its first pull in pages).
  static const String _cursorColumns = 'cursor TEXT, cursor_page INTEGER, cursor_time INTEGER';

  /// When the last pull that reached its last page was stored, by the clock of the device (dev.9): how old the rows are.
  static const String _loadedColumn = 'loaded_at INTEGER';

  /// The server's time of that pull, empty when it gave none (dev.9): live data older than it is not stored.
  static const String _serverTimeColumn = 'server_time INTEGER';

  /// How often this isolate added columns to the state table. Part of the text of the read in [pullState]: the first run
  /// of a statement Android 8 prepared before an `ADD COLUMN` still answers with the old columns.
  static int _cursorUpgrades = 0;

  /// Stores where the pull goes on ([rememberCursor] of [applyPull]). A worker does not change an older table: its pull
  /// starts over until the app pulled once.
  Future<void> _storeCursor(DatabaseExecutor ex, ({String cursor, int page, DateTime started}) next) async {
    if (!await _hasStateColumn(ex, 'cursor_time')) return;
    await ex.rawInsert('INSERT OR IGNORE INTO $_syncStateTable (tbl) VALUES (?)', [tableName]);
    await ex.rawUpdate('UPDATE $_syncStateTable SET cursor = ?, cursor_page = ?, cursor_time = ? WHERE tbl = ?', [next.cursor, next.page, next.started.millisecondsSinceEpoch, tableName]);
  }

  /// Whether the state table has [wanted], a column added since dev.8.4; an older table gets the missing ones, except from
  /// a worker. Looked at once per database, like the tables themselves ([_ensureSyncTablesOnce]).
  Future<bool> _hasStateColumn(DatabaseExecutor ex, String wanted) async {
    await _ensureSyncTablesOnce(ex);
    final Database db = ex.database;
    if (_stateTableReady[db] ?? false) return true;
    final String sql = (await ex.rawQuery("SELECT sql FROM sqlite_master WHERE type = 'table' AND name = ?", [_syncStateTable])).first['sql']! as String;
    bool has(String column) => RegExp('\\b$column\\b').hasMatch(sql);
    final List<String> missing = [for (final String column in [..._cursorColumns.split(', '), _loadedColumn, _serverTimeColumn]) if (!has(column.split(' ').first)) column];
    if (missing.isEmpty) {
      FluentTransactionScope.whenCommitted(dbName, () => _stateTableReady[db] = true);
      return true;
    }
    if (FluentLifecycleHooks.workerMode) return has(wanted);
    for (final String column in missing) {
      await ex.execute('ALTER TABLE $_syncStateTable ADD COLUMN $column');
    }
    _cursorUpgrades++;
    FluentTransactionScope.whenCommitted(dbName, () => _stateTableReady[db] = true);
    return true;
  }

  /// Takes the server keys of [rows] (prepared rows the server has) off the deletions a worker kept. [more]: models of
  /// other rows the server has, prepared only when the list holds something (nearly never).
  Future<void> _dropDeferred(DatabaseExecutor ex, List<Map<String, dynamic>> rows, [List<T> more = const []]) async {
    if (rows.isEmpty && more.isEmpty) return;
    await _ensureSyncTablesOnce(ex);
    if ((await ex.rawQuery('SELECT 1 FROM $_deferredTable WHERE tbl = ? LIMIT 1', [tableName])).isEmpty) return;
    final Set<String> keys = {
      for (final Map<String, dynamic> row in [...rows, for (final T m in more) _prepareSqlJson(m)])
        if (_serverKeyOf(row) case final Object key) _encodeKey(key),
    };
    await _takeDeferred(ex, keys);
  }

  /// Deletes [keys] (stored key texts) from the deletions a worker kept; returns the ones that were there.
  Future<List<String>> _takeDeferred(DatabaseExecutor ex, Iterable<String> keys) async {
    final List<String> all = keys.toList();
    final List<String> taken = [];
    const int step = _maxParamsPerChunk - 1;
    for (int i = 0; i < all.length; i += step) {
      final List<String> chunk = all.sublist(i, math.min(i + step, all.length));
      final String where = 'WHERE tbl = ? AND key IN (${List.filled(chunk.length, '?').join(', ')})';
      final List<Map<String, Object?>> found = await ex.rawQuery('SELECT key FROM $_deferredTable $where', [tableName, ...chunk]);
      if (found.isEmpty) continue;
      taken.addAll([for (final Map<String, Object?> r in found) r['key']! as String]);
      await ex.rawDelete('DELETE FROM $_deferredTable $where', [tableName, ...chunk]);
    }
    return taken;
  }

  static String _encodeKey(Object id) => jsonEncode(id is FluentKey ? id.values : id);

  /// Local changes not pushed yet (matching [where], except the rows with a key in [skip]), at most [limit] of them,
  /// in key order.
  ///
  /// Committed data only: the transaction watchdog never lets this read into a transaction it was not called in (a
  /// batch with changes that roll back later would leave the server with them, and the committed rows marked synced).
  @internal
  ///
  /// [after]: the key of the last row of the batch before (simple or composite): the read goes on from there in the
  /// key index instead of passing every row again, so a big push is linear. Rows before it wait for the next sync.
  ///
  /// Rows (but trashed ones) that name kept files are left out and listed in [FluentSyncBatch.fileRows]: their files go
  /// first. [withFiles] keeps them in the batch too. [only]: the one row with this primary key, no deletions.
  /// [skipTombstones]: deletions (as stored) to leave out.
  Future<FluentSyncBatch<T>> pendingSyncBatch({FluentFilter? where, int? limit, List<Object> skip = const [], Set<String> skipTombstones = const {}, Object? after, Object? only, bool withFiles = false}) => _run<FluentSyncBatch<T>>(
    FluentDbAction.relationRead,
    committedOnly: true,
    data: () async {
      final ({String version, String synced, String changed, String mark}) c = _syncColumns!;
      final FluentFilter beyond = only != null ? _sendable.and(keyFilter(only)) : (after == null ? _sendable : _sendable.and(_beyondKey(after)));
      final FluentFilter pending = _resolveRelated(_scoped(where, beyond));
      await _flushValueLists();
      // Skipped keys are dropped here, not in SQL (one NOT IN of every refused key passes the variable limit): at
      // most skip.length of the first limit + skip.length rows are skipped, so a full batch remains.
      final Set<String> skipped = {for (final Object id in skip) _keyText(_storedId(id)!)}; // keyed like the stored rows
      final List<Map<String, Object?>> found = await executor.query(
        tableName.quotedIdentifier,
        columns: [...keyColumnNames, c.version, c.changed, c.mark].quotedAll,
        where: pending.whereClause,
        whereArgs: _sqlArgs(pending.whereArgs),
        orderBy: keyColumnNames.map((k) => k.quotedIdentifier).join(', '),
        limit: limit == null ? null : limit + skipped.length,
      );
      List<Map<String, Object?>> rows = [for (final Map<String, Object?> r in found) if (!skipped.contains(_keyText(idFromRow(r)!))) r].take(limit ?? found.length).toList();
      // The keys of the batch are Dart values (what the models carry); filters convert them like on save.
      List<(Object, int)> versions = [for (final Map<String, Object?> r in rows) (_dartIdOf(r)!, r[c.version]! as int)];
      final Object? last = versions.lastOrNull?.$1;
      final Map<String, (Object, Set<String>)> fileRows = {}; // by key text
      final String install = await _installId();
      final List<T> models = [];
      final int step = keysPerChunk(_maxParamsPerChunk);
      for (int i = 0; i < versions.length; i += step) {
        final FluentFilter keys = keysFilter([for (final (Object id, int _) in versions.sublist(i, math.min(i + step, versions.length))) id]);
        List<Map<String, dynamic>> found = await _wholeRows(executor, keys);
        for (final Map<String, dynamic> row in found) {
          final Set<String> files = FluentFilesInternals.namesIn(row);
          if (files.isNotEmpty && (_softDeleteColumn == null || row[_softDeleteColumn] == null)) fileRows[_keyText(idFromRow(row)!)] = (_dartIdOf(row)!, files);
        }
        if (fileRows.isNotEmpty && !withFiles) found = [for (final Map<String, dynamic> row in found) if (!fileRows.containsKey(_keyText(idFromRow(row)!))) row];
        models.addAll(await _assembleRows(found, FluentTask(action: FluentDbAction.find, table: tableName, dbName: dbName)));
      }
      final int left = only != null ? 0 : (limit == null ? -1 : limit - rows.length);
      if (fileRows.isNotEmpty && !withFiles) {
        rows = [for (final Map<String, Object?> r in rows) if (!fileRows.containsKey(_keyText(idFromRow(r)!))) r];
        versions = [for (final Map<String, Object?> r in rows) (_dartIdOf(r)!, r[c.version]! as int)];
      }
      final bool soft = _softDeleteColumn != null;
      List<Map<String, Object?>> tombstones = const [];
      if (left != 0) {
        await _ensureSyncTablesForRead();
        final bool based = hasServerVersion && await _hasBase(executor, add: false);
        tombstones = await executor.query(_tombstoneTable, columns: ['key', 'deleted_at', if (based) 'base'], where: 'tbl = ?', whereArgs: [tableName], orderBy: 'deleted_at, key', limit: left < 0 ? null : left + skipTombstones.length);
        if (skipTombstones.isNotEmpty) tombstones = [for (final Map<String, Object?> t in tombstones) if (!skipTombstones.contains(t['key'])) t].take(left < 0 ? tombstones.length : left).toList();
      }
      final Map<String, String> rowKeys = {for (int i = 0; i < rows.length; i++) FluentSyncBatch.keyText(versions[i].$1): stateEntryKey(install, versions[i].$1, versions[i].$2, rows[i][c.mark] as int?)};
      final Map<String, List<String>> rowEarlierKeys = {};
      if (hasServerVersion && rows.isNotEmpty) {
        await _ensureOutboxForRead();
        final Map<String, List<String>> kept = await _pushKeysOf(executor, [for (final (Object id, int _) in versions) id]);
        for (final (Object id, int _) in versions) {
          final String text = FluentSyncBatch.keyText(id);
          if (kept[_encodeKey(id)] case final List<String> keys) rowEarlierKeys[text] = [for (final String k in keys) if (k != rowKeys[text]) k];
        }
      }
      String deleteKey(Map<String, Object?> t) => '$install:$tableName:delete:${t['key']}:${t['deleted_at']}';
      final List<_TombstoneBase> bases = hasServerVersion ? [for (final Map<String, Object?> t in tombstones) FluentRowVersions._decodeBase(t['base'])] : const [];
      return FluentSyncBatch<T>(
        changed: [for (final T m in models) if (!soft || (m as FluentSoftDeletable).deletedAt == null) m],
        deleted: [for (final T m in models) if (soft && (m as FluentSoftDeletable).deletedAt != null) m],
        deletedKeys: [for (final Map<String, Object?> t in tombstones) _decodeKey(t['key']! as String)],
        versions: versions,
        tombstones: [for (final Map<String, Object?> t in tombstones) t['key']! as String],
        rowSince: [for (final Map<String, Object?> r in rows) r[c.changed] as int? ?? 0],
        rowKeys: rowKeys,
        rowEarlierKeys: rowEarlierKeys,
        deletedIdempotencyKeys: [for (final Map<String, Object?> t in tombstones) deleteKey(t)],
        deletedVersions: [for (int i = 0; i < tombstones.length; i++) hasServerVersion ? _dartVersion(bases[i].version) : null],
        deletedEarlierKeys: [for (int i = 0; i < tombstones.length; i++) hasServerVersion ? [for (final String k in bases[i].keys) if (k != deleteKey(tombstones[i])) k] : const []],
        tombstoneSince: [for (final Map<String, Object?> t in tombstones) t['deleted_at'] as int? ?? 0],
        account: account,
        fileRows: [...fileRows.values],
        last: last,
      );
    },
  );

  /// Before [batch] is sent: its rows the server did not know (`synced_version` 0) count as known from now on
  /// (`synced_version` -2, -3 from the second time on, still pending), since the server may store them even when its answer is lost, fails or is
  /// cancelled: a later permanent delete then leaves a tombstone (a deletion of a key the server lacks is harmless).
  @internal
  Future<void> markSent(FluentSyncBatch<T> batch) {
    final List<Object> ids = [for (final (Object id, int _) in batch.versions) id];
    if (ids.isEmpty && batch.tombstones.isEmpty) return Future<void>.value();
    return _run<void>(
      FluentDbAction.relationWrite,
      data: () => _write('Sync', (txn) async {
        final String synced = _syncColumns!.synced.quotedIdentifier;
        if (ids.isNotEmpty) {
          await _forKeyChunks(ids, (keys) {
            final FluentFilter where = keys.and(FluentFilter('$synced IN (0, -2)'));
            return txn.rawUpdate('UPDATE ${tableName.quotedIdentifier} SET $synced = CASE $synced WHEN 0 THEN -2 ELSE -3 END WHERE ${where.whereClause}', _sqlArgs(where.whereArgs));
          });
        }
        await _recordAttempt(txn, batch);
        if (hasServerVersion) await _keepTries(txn, batch);
      }),
    );
  }

  /// The server applied nothing of [batch] (it was too large for one call): what [markSent] said is taken back, so a row it
  /// never had counts as new again.
  @internal
  Future<void> markUnsent(FluentSyncBatch<T> batch) async {
    await recordPushFailed(batch, null);
    final List<Object> ids = [for (final (Object id, int _) in batch.versions) id];
    if (ids.isEmpty) return;
    final String synced = _syncColumns!.synced.quotedIdentifier;
    await _run<void>(
      FluentDbAction.relationWrite,
      data: () => _write('Sync', (txn) => _forKeyChunks(ids, (keys) {
        final FluentFilter where = keys.and(FluentFilter('$synced = -2'));
        return txn.rawUpdate('UPDATE ${tableName.quotedIdentifier} SET $synced = 0 WHERE ${where.whereClause}', _sqlArgs(where.whereArgs));
      })),
    );
  }

  /// After a successful push: marks the sent versions synced (rows changed meanwhile stay pending; the [rejected] keys are
  /// marked refused, with [reasons] in their outbox record, unless they changed meanwhile) and drops the sent tombstones. Rows deleted for good while the push ran get a tombstone with the server
  /// key of [updated] (the server's answer) or of the pushed model, so the next push deletes them on the server too.
  /// Returns the number of rows marked.
  @internal
  Future<int> markPushed(FluentSyncBatch<T> batch, {List<Object> rejected = const [], Map<Object, String> reasons = const {}, List<T> updated = const []}) => _run<int>(
    FluentDbAction.relationWrite,
    data: () => _write('Sync', (txn) async {
      final ({String version, String synced, String changed, String mark}) c = _syncColumns!;
      final Set<String> refused = {for (final Object id in rejected) _keyText(id)};
      final Batch writes = txn.batch();
      final List<Object> sent = [];
      final List<int> sentVersions = [];
      if (refused.isNotEmpty) {
        // Refused at the first try: the server certainly lacks the row, so deleting it later tells nobody. A row edited
        // while the push ran is a new change: it goes again.
        final Batch marks = txn.batch();
        final int now = FluentClock.millis;
        final String synced = c.synced.quotedIdentifier, changed = c.changed.quotedIdentifier;
        for (final (Object id, int version) in batch.versions) {
          if (!refused.contains(_keyText(id))) continue;
          final FluentFilter where = keyFilter(id);
          marks.rawUpdate(
            'UPDATE ${tableName.quotedIdentifier} SET $synced = CASE $synced WHEN -2 THEN 0 ELSE $synced END, $changed = CASE ${c.version.quotedIdentifier} WHEN ? THEN ? ELSE $changed END WHERE ${where.whereClause}',
            [version, -now, ...?_sqlArgs(where.whereArgs)],
          );
        }
        await marks.commit(noResult: true);
      }
      for (final (Object id, int version) in batch.versions) {
        if (refused.contains(_keyText(id))) continue;
        sentVersions.add(version);
        final FluentFilter where = keyFilter(id).and(FluentFilter('${c.version.quotedIdentifier} = ?', [version]));
        writes.rawUpdate('UPDATE ${tableName.quotedIdentifier} SET ${c.synced.quotedIdentifier} = ? WHERE ${where.whereClause}', [version, ...?_sqlArgs(where.whereArgs)]);
        sent.add(id);
      }
      for (final String key in batch.tombstones) {
        writes.delete(_tombstoneTable, where: 'tbl = ? AND key = ?', whereArgs: [tableName, key]);
      }
      final List<Object?> results = await writes.commit();
      // A `watchRemote` answer asked for before the server heard of these deletions still has the rows.
      if (batch.tombstones.isNotEmpty) await _FetchLog.note(txn, this, [for (final String key in batch.tombstones) _decodeKey(key)]);
      int marked = 0;
      final List<Object> unmarked = [];
      final List<Object> settled = [];
      for (int i = 0; i < sent.length; i++) {
        final int n = results[i] as int? ?? 0;
        marked += n;
        (n == 0 ? unmarked : settled).add(sent[i]);
      }
      if (_keepsServer) await _dropServerRows(txn, [for (final Object id in settled) FluentSyncCore._encodeKey(_storedId(id)!)]);
      if (unmarked.isNotEmpty) {
        // A row edited while the push ran stays pending: its oldest unsent change is that edit, so its window starts
        // now (keeping the pushed change's time would fire the route's `maxWait` at once).
        final Batch again = txn.batch();
        final int now = FluentClock.millis;
        for (int i = 0; i < sent.length; i++) {
          if ((results[i] as int? ?? 0) > 0) continue;
          final FluentFilter where = keyFilter(sent[i]).and(FluentFilter('${c.version.quotedIdentifier} > ?', [sentVersions[i]]));
          again.rawUpdate('UPDATE ${tableName.quotedIdentifier} SET ${c.changed.quotedIdentifier} = ? WHERE ${where.whereClause}', [now, ...?_sqlArgs(where.whereArgs)]);
        }
        await again.commit(noResult: true);
        if (_keepsServer) {
          final Set<String> edited = {for (final Object id in unmarked) _keyText(id)};
          await _keepAnswered(txn, [for (final T m in [...batch.changed, ...batch.deleted]) if (edited.contains(_keyText(m.primaryKeyValue as Object))) _prepareSqlJson(m)]);
        }
        await _tombstonesOfGone(txn, unmarked, [...updated, ...batch.changed, ...batch.deleted], batch.rowKeys);
      }
      // The server took the rows: one it had deleted (a worker kept that deletion) exists there again.
      await _dropDeferred(txn, const [], [for (final T m in batch.changed) if (!refused.contains(_keyText((m.primaryKeyValue as Object?) ?? ''))) m]);
      await _recordPushed(txn, batch, refused, {for (final MapEntry<Object, String> e in reasons.entries) _keyText(e.key): e.value});
      if (hasServerVersion) {
        await _keepOutcome(txn, batch, refused);
        await _forgetVersions(txn, [for (final T m in batch.deleted) if (!refused.contains(_keyText(m.primaryKeyValue as Object))) m.primaryKeyValue as Object]);
      }
      return marked;
    }),
  );

  /// Number of local changes waiting to be pushed (changed / trashed rows and tombstones), without the refused ones.
  @internal
  Future<int> pendingSyncCount({FluentFilter? where}) => _run<int>(
    FluentDbAction.relationRead,
    data: () async {
      final FluentFilter pending = _resolveRelated(_scoped(where, _pending));
      await _flushValueLists();
      final int rows = Sqflite.firstIntValue(await executor.rawQuery('SELECT COUNT(*) FROM ${tableName.quotedIdentifier} WHERE ${pending.whereClause}', _sqlArgs(pending.whereArgs))) ?? 0;
      await _ensureSyncTablesForRead();
      final int tombstones = Sqflite.firstIntValue(await executor.rawQuery('SELECT COUNT(*) FROM $_tombstoneTable WHERE tbl = ?', [tableName])) ?? 0;
      return rows + tombstones;
    },
  );

  /// The time of the last successful pull (the `since` of the next one), or `null`.
  @internal
  Future<DateTime?> lastPull() async => (await pullState()).since;

  /// The time of the last successful pull and, when a later one broke off, where it goes on ([applyPull]'s
  /// `rememberCursor`).
  @internal
  Future<FluentPullState> pullState() => _run<FluentPullState>(
    FluentDbAction.relationRead,
    committedOnly: true,
    data: () async {
      await _ensureSyncTablesForRead();
      final List<Map<String, Object?>> rows = await executor.query(_syncStateTable, where: 'tbl = ?', whereArgs: [tableName], limit: 1 + _cursorUpgrades); // one row at most
      final Map<String, Object?> row = rows.firstOrNull ?? const {};
      DateTime? time(String column) => switch (row[column]) {
        final int at => DateTime.fromMillisecondsSinceEpoch(at),
        _ => null,
      };
      final Object? cursor = row['cursor'];
      return (since: time('last_pull'), cursor: cursor is String ? jsonDecode(cursor) : null, page: row['cursor_page'] as int? ?? 0, started: time('cursor_time'), loadedAt: time('loaded_at'), serverTime: time('server_time'));
    },
  );

  /// Local models of [items] that have changes not pushed yet (matched by the server key), by item index, with their
  /// key and the `sync_version` that was read (a merge of them is written only while the row still has it).
  @internal
  Future<Map<int, ({T model, Object id, int version})>> unpushedCounterparts(List<T> items) => _run<Map<int, ({T model, Object id, int version})>>(
    FluentDbAction.relationRead,
    committedOnly: true, // a merge of a local row that rolls back later would be written as a local change
    data: () async {
      final List<String> match = _serverKey;
      final String versionColumn = _syncColumns!.version;
      final List<Map<String, dynamic>> rows = await _prepareSqlJsons(items);
      // Rows in the trash whose deletion is not pushed yet are not merged: like a permanent delete, the local deletion
      // wins over a server row (applyPull skips them as busy), unless the server wins.
      final String? deleted = _softDeleteColumn;
      final FluentFilter scope = deleted == null ? _unsynced : _unsynced.and(FluentFilter.isNull(deleted.quotedIdentifier));
      final Map<String, Object?> found = await _existingByMatch(executor, match, [for (final Map<String, dynamic> r in rows) if (match.every((c) => r[c] != null)) r], scope: scope);
      if (found.isEmpty) return <int, ({T model, Object id, int version})>{};
      // The local rows in a few queries (not one per item).
      final List<Object> ids = found.values.whereType<Object>().toList();
      final Map<String, T> local = {};
      final Map<String, int> versions = {};
      final Map<String, Object> dartIds = {};
      final int step = keysPerChunk(_maxParamsPerChunk);
      for (int i = 0; i < ids.length; i += step) {
        final FluentFilter keys = _keysFilterOf(ids.sublist(i, math.min(i + step, ids.length)), stored: true); // found holds stored keys
        final List<Map<String, dynamic>> hits = await _wholeRows(executor, keys);
        for (final Map<String, dynamic> hit in hits) {
          versions[_keyText(idFromRow(hit)!)] = hit[versionColumn] as int;
          dartIds[_keyText(idFromRow(hit)!)] = _dartIdOf(hit)!;
        }
        final List<T> hitModels = await _assembleRows(hits, FluentTask(action: FluentDbAction.find, table: tableName, dbName: dbName));
        for (int k = 0; k < hitModels.length; k++) {
          local[_keyText(idFromRow(hits[k])!)] = hitModels[k]; // models and rows are aligned
        }
      }
      final Map<int, ({T model, Object id, int version})> result = {};
      for (int i = 0; i < rows.length; i++) {
        if (!match.every((c) => rows[i][c] != null)) continue;
        final Object? id = found[_valuesKey(match, [for (final String c in match) rows[i][c]])];
        if (id == null) continue;
        final T? model = local[_keyText(id)];
        final int? version = versions[_keyText(id)];
        if (model != null && version != null) result[i] = (model: model, id: dartIds[_keyText(id)] ?? id, version: version);
      }
      return result;
    },
  );

  /// Applies a pull in one transaction: server rows are stored as synced, except rows with a local change made
  /// meanwhile (the local change wins, unless [serverWins]); [resolved] (merged by the conflict policy) are saved as
  /// local changes to push, unless their local row changed again (or went away) while the merge ran — then the
  /// newer local row wins; remote deletions (server keys) follow [remoteDeletes].
  ///
  /// Rows are matched by the server key, or by the primary key with [byKey] (the server's answer to a push). The
  /// answer to a push only updates rows that still exist; a row with a local change made meanwhile, or in the trash,
  /// only takes the server key columns (the change stays pending, the next push carries the key).
  /// With [rememberAs], that time becomes the `since` of the next pull; with [rememberCursor] (a page that is not the
  /// last one) the next pull goes on there. [deletes]: what happens to the deletions of [pull].
  ///
  /// [stillHeld] `false` (another executor synced the table while the call ran): a pull stores nothing; of the answer to a
  /// push only the server key columns are stored (nobody sends them again), its other values may be old.
  ///
  /// [prepared]: the rows of [remote] when the caller prepared them already (same order).
  ///
  /// [mergeFields]: rows with a local change take the fields only the server changed ([FluentConflictPolicy.mergeFields]).
  /// [serverTime]: the server's time of a complete pull ([rememberAs]); [liveAt]: of live data, which is remembered by row.
  /// [endsFullLoad]: the last page of a load that began with [FluentFullLoad.beginFullLoad]; the rows it did not bring count as
  /// deleted by the server.
  /// [based]: the policy of the caller decided about the local changes these rows meet (or they answer a push), so what stays is
  /// based on the server's version now ([FluentRowVersions]). `merged`: a callback merged them, only what it returned counts;
  /// `conflict`: [pull] is what the server answered to refused changes: what stays is sent again as another change, and what the
  /// server's version replaces is settled.
  @internal
  Future<FluentPullStats> applyPull(
    FluentPullResult<T> pull, {
    required List<T> remote,
    List<({T model, Object id, int version})> resolved = const [],
    bool byKey = false,
    bool serverWins = false,
    FluentRemoteDeleteBehavior remoteDeletes = FluentRemoteDeleteBehavior.auto,
    FluentRelationSyncMode? relationSync,
    DateTime? rememberAs,
    ({String cursor, int page, DateTime started})? rememberCursor,
    List<Object> serverHas = const [],
    FluentPullDeletes deletes = FluentPullDeletes.apply,
    Future<bool> Function(DatabaseExecutor ex)? stillHeld,
    List<Map<String, dynamic>>? prepared,
    ({bool serverWins})? mergeFields,
    DateTime? serverTime,
    DateTime? liveAt,
    bool endsFullLoad = false,
    ({bool merged, bool conflict})? based,
  }) => _run<FluentPullStats>(
    FluentDbAction.relationWrite,
    data: () async {
      // The server rows are prepared before the transaction opens (sliced across frames for a long pull): the write
      // lock is held only while the statements run. The models do not change inside it, so the rows stay valid.
      final List<Map<String, dynamic>> rows = prepared ?? await _prepareSqlJsons(remote);
      final bool versioned = based != null && hasServerVersion;
      final List<Map<String, dynamic>> all = based != null && pull.items.length > remote.length ? await _prepareSqlJsons(pull.items) : rows;
      return _write('Pull', (txn) async {
        final bool held = stillHeld == null || await stillHeld(txn);
        if (!held && !byKey) return (pulled: 0, conflicts: 0, remoteDeleted: 0);
        final List<String> match = byKey ? keyColumnNames.toList() : _serverKey;
        final List<String>? conflictOn = setEquals(match.toSet(), keyColumnNames.toSet()) ? null : match;
        // Rows that got a local change since the conflicts were checked: the local change wins.
        Set<int> busy = serverWins ? const <int>{} : await _busyRows(txn, match, rows);
        if (!held) {
          await _storeServerKeys(txn, rows, busy, {for (int i = 0; i < rows.length; i++) if (!busy.contains(i)) i});
          return (pulled: 0, conflicts: 0, remoteDeleted: 0);
        }
        // The server has the rows whose local change wins ([serverHas]: Dart keys; busy rows: by match): known from now
        // on, so deleting one later tells the server (it would keep its row otherwise, and never send it again).
        final String syncedColumn = _syncColumns!.synced.quotedIdentifier;
        final FluentFilter unknown = FluentFilter('$syncedColumn IN (0, -2, -3)');
        Future<int> markKnown(FluentFilter keys) {
          final FluentFilter where = keys.and(unknown);
          return txn.rawUpdate('UPDATE ${tableName.quotedIdentifier} SET $syncedColumn = -1 WHERE ${where.whereClause}', _sqlArgs(where.whereArgs));
        }

        if (serverHas.isNotEmpty) await _forKeyChunks(serverHas, markKnown);
        if (busy.isNotEmpty) {
          final List<Object> busyIds = (await _existingByMatch(txn, match, [for (final int i in busy) rows[i]], scope: unknown)).values.whereType<Object>().toList();
          if (busyIds.isNotEmpty) await _forKeyChunks(busyIds, markKnown, stored: true);
        }
        final int conflicts = busy.length;
        if (busy.isNotEmpty && _keepsServer && (byKey || mergeFields != null)) {
          // The answer to a push is merged too (a row edited meanwhile takes what the server made of the sent values); the
          // edit is newer than the answer, so it wins the fields both changed.
          final _FieldMerge merged = await _mergeFields(txn, match, remote, rows, busy, serverWinsFields: !byKey && mergeFields!.serverWins);
          busy = busy.difference(merged.taken);
          if (merged.written > 0) FluentLog.debug('${merged.written} changed row(s) of "$tableName" took fields the server changed', tag: 'sync:$tableName');
        }
        if (liveAt != null) await _rememberLive(txn, rows, pull.deletedKeys, liveAt);
        // Rows deleted locally whose deletion is not pushed yet (a pull only; the answer to a push never inserts): the
        // local deletion is the newer change and wins, unless the server wins (then the tombstone is dropped).
        final Set<int> tombstoned = byKey ? const <int>{} : await _tombstonedRows(txn, rows);
        final Set<int> deletedLocally = serverWins ? const <int>{} : tombstoned;
        // The answer to a push for rows in the trash: writing it would bring them back.
        final Set<int> trashed = {};
        if (byKey && _softDeleteColumn != null) {
          final List<int> keyed = [for (int i = 0; i < rows.length; i++) if (!busy.contains(i) && idFromRow(rows[i]) != null) i];
          final Set<String> inTrash = keyed.isEmpty ? const {} : await _trashedKeys(txn, [for (final int i in keyed) idFromRow(rows[i])!]);
          trashed.addAll([for (final int i in keyed) if (inTrash.contains(_valuesKey(keyColumnNames.toList(), [for (final String c in keyColumnNames) rows[i][c]]))) i]);
        }
        final List<int> stored = [for (int i = 0; i < remote.length; i++) if (!busy.contains(i) && !trashed.contains(i) && !deletedLocally.contains(i)) i];
        final List<T> incoming = [for (final int i in stored) remote[i]];
        if (byKey) await _storeServerKeys(txn, rows, busy, trashed);
        // A server row stored over a row in the local trash (its deletion was pushed already, or the server wins over a
        // deletion not pushed yet) brings it back, synced: the row writer alone would update it inside the trash.
        if (!byKey && _softDeleteColumn != null && incoming.isNotEmpty) {
          final List<Map<String, dynamic>> keyed = [
            for (int i = 0; i < remote.length; i++)
              if (!busy.contains(i) && !deletedLocally.contains(i) && match.every((c) => rows[i][c] != null)) rows[i],
          ];
          final Map<String, Object> inTrash = keyed.isEmpty ? const {} : await _trashedMatches(txn, match, keyed, live: conflictOn != null);
          if (inTrash.isNotEmpty) await _forKeyChunks(inTrash.values.toList(), (keys) => _restoreWhere(txn, keys, synced: true), stored: true);
        }

        // [prepared]: the rows of [items] when they were prepared already (the server rows), else prepared here.
        Future<void> store(List<T> items, {required bool synced, List<Map<String, dynamic>>? prepared}) async {
          if (items.isEmpty) return;
          // The answer to a push never inserts: a row deleted while the push ran stays deleted.
          final FluentSaveStrategy strategy = byKey ? FluentSaveStrategy.updateOnly : FluentSaveStrategy.upsert;
          final FluentTask task = FluentTask(action: FluentDbAction.save, table: tableName, dbName: dbName, helper: TableHelper(syncWrite: synced, syncMode: relationSync));
          if (_links.isNotEmpty) {
            await _saveGraph(txn, items, task, FluentRelationSaveContext(keepMissingOverride: _keepMissingOverride(task)), strategy: strategy, conflictOn: synced ? conflictOn : null);
            if (synced) await _keepServerTimes(txn, items);
          } else {
            final List<_WrittenRow> written = await _writeRows(txn, prepared ?? await _prepareSqlJsons(items), strategy, conflictOn: synced ? conflictOn : null, synced: synced);
            await _injectKeys(items, written);
            if (synced) await _keepServerTimes(txn, items);
            FluentEngine.touch(this, FluentDbAction.save, items);
          }
        }

        await store(incoming, synced: true, prepared: [for (final int i in stored) rows[i]]);
        if (serverWins && tombstoned.isNotEmpty) await _dropTombstones(txn, rows, tombstoned);
        final List<T> merges = await _unchangedMerges(txn, resolved);
        await store(merges, synced: false);
        final bool conflict = based?.conflict ?? false;
        if (based != null && !byKey && !conflict && !serverWins) {
          if (conflicts > 0 || all.length > rows.length || pull.deletedKeys.isNotEmpty) await _renewKept(txn, match, conflicts > 0 || all.length > rows.length ? all : const [], pull.deletedKeys);
          if (deletedLocally.isNotEmpty) await _renewTombstones(txn, [for (final int i in deletedLocally) _encodeKey(_serverKeyOf(rows[i])!)]);
        }
        if (versioned) {
          final Set<T> written = Set.identity()..addAll(merges);
          final Set<String>? only = based.merged ? {for (final ({T model, Object id, int version}) r in resolved) if (written.contains(r.model)) _keyText(_storedId(r.id)!)} : null;
          await _takeServerVersions(txn, match, all, renew: conflict, all: byKey, only: only);
          if (deletedLocally.isNotEmpty) await _takeDeletedVersions(txn, rows, deletedLocally, renew: conflict);
          if (!serverWins && pull.deletedKeys.isNotEmpty) await _dropServerVersions(txn, pull.deletedKeys, renew: conflict);
        }

        // The server has these rows (also the ones whose local change won): a deletion of them it sent before is over.
        await _dropDeferred(txn, rows, pull.items.length > remote.length ? pull.items : const []);
        List<Object> deletedKeys = pull.deletedKeys;
        // Also the ones with no local row: a `watchRemote` answer asked for earlier may still bring them.
        if (remoteDeletes != FluentRemoteDeleteBehavior.keep) await _FetchLog.note(txn, this, deletedKeys);
        if (deletedKeys.isNotEmpty && deletes != FluentPullDeletes.apply) {
          await _ensureSyncTablesOnce(txn);
          if (deletes == FluentPullDeletes.deferred) {
            // Only the ones that still wait: a pull may have brought a row back since the keys were read.
            deletedKeys = [for (final String text in await _takeDeferred(txn, deletedKeys.map(_encodeKey))) _decodeKey(text)];
          } else {
            final Batch kept = txn.batch();
            for (final Object key in deletedKeys) {
              kept.rawInsert('INSERT OR IGNORE INTO $_deferredTable (tbl, key) VALUES (?, ?)', [tableName, _encodeKey(key)]);
            }
            await kept.commit(noResult: true);
            deletedKeys = const [];
          }
        }

        List<Object> unseen = endsFullLoad && remoteDeletes != FluentRemoteDeleteBehavior.keep ? await _neverSeen(txn) : const []; // stored keys
        if (unseen.isNotEmpty && deletes == FluentPullDeletes.defer) {
          final Batch kept = txn.batch();
          await _forKeyChunks(unseen, (keys) async {
            for (final Map<String, Object?> r in await txn.query(tableName.quotedIdentifier, columns: _serverKey.quotedAll, where: keys.whereClause, whereArgs: _sqlArgs(keys.whereArgs))) {
              kept.rawInsert('INSERT OR IGNORE INTO $_deferredTable (tbl, key) VALUES (?, ?)', [tableName, _encodeKey(_serverKeyOf(r)!)]);
            }
            return 0;
          }, stored: true);
          await kept.commit(noResult: true);
          unseen = const [];
        }

        int deleted = 0;
        if ((deletedKeys.isNotEmpty || unseen.isNotEmpty) && remoteDeletes != FluentRemoteDeleteBehavior.keep) {
          final List<Object> safe = [...unseen]; // stored keys
          await _forServerKeyChunks(deletedKeys, (keys) async {
            // A local change not pushed yet wins, unless the server wins.
            safe.addAll(await _keysWhere(txn, serverWins ? keys : keys.and(_negate(_unsynced))));
          });
          final bool soft = _softDeleteColumn != null;
          if (remoteDeletes == FluentRemoteDeleteBehavior.soft && !soft) {
            FluentLog.issue(
              FluentIssueKind.remoteDeleteKept,
              'The server deleted ${safe.length} row(s) of "$tableName", but $modelType has no soft delete; they are kept.',
              table: tableName,
              tag: '$tableName:sync',
              hint: 'Add `with FluentSoftDeletable` to the model, or pull with remoteDeletes: FluentRemoteDeleteBehavior.auto / hard.',
            );
          } else if (safe.isNotEmpty) {
            final bool useSoft = soft && remoteDeletes != FluentRemoteDeleteBehavior.hard;
            final Object stamp = _softDeleteStamp();
            deleted = await _forKeyChunks(safe, (keys) => useSoft ? _softDeleteWhere(txn, keys, stamp, synced: true) : _hardDeleteWhere(txn, keys, synced: true), stored: true);
            if (useSoft) await _forgetVersions(txn, safe, stored: true);
            if (useSoft && serverWins) {
              // Rows already in the trash whose deletion was not pushed yet: the server deleted them too, nothing to send.
              final FluentFilter trashedUnsent = FluentFilter.isNotNull(_softDeleteColumn.quotedIdentifier).and(_unsynced);
              await _forKeyChunks(safe, (keys) => _setRows(txn, const {}, keys.and(trashedUnsent), synced: true), stored: true);
            }
          }
        }

        if (conflict && serverWins && pull.deletedKeys.isNotEmpty) {
          // Rows that stay though the server has them no more (`remoteDeletes`, a worker): their change is dropped all the same.
          await _forServerKeyChunks(pull.deletedKeys, (keys) async {
            _touched(FluentDbAction.update, await _setRows(txn, {if (_serverVersion case final String version) version: null}, keys.and(_unsynced), synced: true));
          });
        }
        if (endsFullLoad) await _endFullLoad(txn);
        if (rememberAs != null) {
          final bool stamped = await _hasStateColumn(txn, 'loaded_at');
          final bool timed = serverTime != null && await _hasStateColumn(txn, 'server_time');
          await txn.insert(_syncStateTable, {
            'tbl': tableName,
            'last_pull': rememberAs.millisecondsSinceEpoch,
            if (stamped) 'loaded_at': FluentClock.millis,
            if (timed) 'server_time': serverTime.millisecondsSinceEpoch,
          }, conflictAlgorithm: ConflictAlgorithm.replace); // and no cursor
          if (serverTime != null) await _forgetLive(txn, serverTime);
          if (_keepsServer) await _sweepServerRows(txn);
        } else if (rememberCursor != null) {
          await _storeCursor(txn, rememberCursor);
        }
        if (deletedLocally.isNotEmpty) {
          FluentLog.debug('${deletedLocally.length} server row(s) of "$tableName" were not stored: deleted locally, the deletion is not pushed yet', tag: 'sync:$tableName');
        }
        return (pulled: incoming.length, conflicts: conflicts + deletedLocally.length, remoteDeleted: deleted);
      });
    },
  );

  /// Removes rows of [where] locally only (a cache reset): no tombstones, and rows with local changes not pushed yet
  /// are kept. The next pull asks for everything again and `maxAge` counts from nothing: the removed rows would not
  /// come back otherwise. Returns the number of removed rows.
  @internal
  Future<int> clearLocally(FluentFilter where) => _run<int>(
    FluentDbAction.relationWrite,
    data: () => _write('Clear cache', (txn) => _FetchLog.forgetting(txn, dbName, () async {
      final FluentFilter scope = _resolveRelated(_keepBusyRows(where));
      await _flushValueLists(txn);
      final int removed = await _hardDeleteWhere(txn, scope, synced: true);
      await _forgetFetchState(txn);
      return removed;
    })),
  );

  /// Replaces the rows of [where] with [items] in one transaction (a cache refresh): rows with local changes not
  /// sent yet stay (and keep them: fetched rows for them are skipped, like in a pull), no tombstones are written, the
  /// new rows are stored as synced. Rows are matched by the server key. [ready]: the prepared rows of [items], when the
  /// caller has them.
  @internal
  Future<void> replaceLocally(FluentFilter where, List<T> items, {FluentRelationSyncMode? relationSync, List<Map<String, dynamic>>? ready}) => _run<void>(
    FluentDbAction.relationWrite,
    data: () async {
      // Prepared before the transaction opens (sliced across frames for a long list), and once: the busy-row checks
      // and the row writer use the same rows. A graph save without sync columns needs none (it prepares per level).
      final List<Map<String, dynamic>> prepared = ready ?? (_syncColumns != null || _links.isEmpty ? await _prepareSqlJsons(items) : const []);
      return _write('Replace cache', (txn) async {
        final FluentFilter scope = _resolveRelated(_keepBusyRows(where));
        await _flushValueLists(txn);
        await _hardDeleteWhere(txn, scope, synced: true);
        if (items.isEmpty) return;
        final List<String>? conflictOn = setEquals(_serverKey.toSet(), keyColumnNames.toSet()) ? null : _serverKey;
        List<T> fresh = items;
        List<Map<String, dynamic>> freshRows = prepared;
        if (_syncColumns != null) {
          // Also rows deleted locally whose deletion is not pushed yet: they must not come back.
          final Set<int> changed = await _busyRows(txn, _serverKey, prepared);
          final Set<int> busy = {...changed, ...await _tombstonedRows(txn, prepared)};
          if (changed.isNotEmpty) {
            // The server has these rows: known from now on, so deleting one later tells the server.
            final String synced = _syncColumns!.synced.quotedIdentifier;
            final FluentFilter unknown = FluentFilter('$synced IN (0, -2, -3)');
            final List<Object> ids = (await _existingByMatch(txn, _serverKey, [for (final int i in changed) prepared[i]], scope: unknown)).values.whereType<Object>().toList();
            await _forKeyChunks(ids, (keys) {
              final FluentFilter where = keys.and(unknown);
              return txn.rawUpdate('UPDATE ${tableName.quotedIdentifier} SET $synced = -1 WHERE ${where.whereClause}', _sqlArgs(where.whereArgs));
            }, stored: true);
          }
          if (busy.isNotEmpty) {
            fresh = [for (int i = 0; i < items.length; i++) if (!busy.contains(i)) items[i]];
            freshRows = [for (int i = 0; i < items.length; i++) if (!busy.contains(i)) prepared[i]];
            FluentLog.debug('${busy.length} fetched row(s) of "$tableName" kept their local version (changes not sent yet)', tag: 'sync:$tableName');
          }
          if (fresh.isEmpty) return;
        }
        final FluentTask task = FluentTask(action: FluentDbAction.save, table: tableName, dbName: dbName, helper: TableHelper(syncWrite: true, syncMode: relationSync));
        if (_links.isNotEmpty) {
          await _saveGraph(txn, fresh, task, FluentRelationSaveContext(keepMissingOverride: _keepMissingOverride(task)), conflictOn: conflictOn);
          await _keepServerTimes(txn, fresh);
        } else {
          await _injectKeys(fresh, await _writeRows(txn, freshRows, FluentSaveStrategy.upsert, conflictOn: conflictOn, synced: true));
          await _keepServerTimes(txn, fresh);
          FluentEngine.touch(this, FluentDbAction.save, fresh);
        }
      });
    },
  );

  static FluentFilter _negate(FluentFilter f) => FluentFilter('NOT (${f.whereClause})', f.whereArgs);
}
