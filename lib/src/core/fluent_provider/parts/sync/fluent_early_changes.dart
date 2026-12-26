// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../../fluent_provider.dart';

// Owns the changes made while no auto sync runs (before `FluentDb.autoSync`, after `stop`): which tables record them,
// and turning them into entries of the event routes once the routes are known.

/// The tables (of this database) that had event routes when auto sync ran last: they record from `init` on.
const String _eventTables = '__fluent_event_tables';

/// Whether a provider records its changes while it has no event routes.
final Expando<bool> _queuesEarly = Expando('fluentQueuesEarly');

/// Changes written before the event routes are known.
///
/// Such a change is one outbox record of status `early`, without a route: the row before and after the write. The
/// first auto sync that knows the routes asks each `when` about them, in their order and with their time, as if the
/// routes had been there ([adopt]). Nothing sends or lists an `early` record, but it counts as unsent.
@internal
class FluentEarlyChanges {
  FluentEarlyChanges._();

  /// The capture of a table without routes yet ([_captureChanges] knows it by identity).
  static final List<FluentEventCapture> _captures = List.unmodifiable([FluentEventCapture('', (_, _) => true)]);

  /// Sets which of [providers] record from now on (a database was opened): the ones [FluentTableConfig.queueBeforeSync]
  /// says, else the ones the last auto sync had event routes for. [names]: the tables of the file (nothing is read from a
  /// file auto sync never used).
  static Future<void> open(DatabaseExecutor db, Iterable<FluentProvider> providers, {required Set<String> names}) async {
    final Set<Object?> tables = names.contains(_eventTables) ? {for (final Map<String, Object?> r in await db.rawQuery('SELECT tbl FROM $_eventTables')) r['tbl']} : const {};
    for (final FluentProvider p in providers) {
      _set(p, p._tableConfig.queueBeforeSync ?? tables.contains(p.tableName));
    }
    if (tables.isEmpty || !names.contains(_outboxTable)) return;
    final List<String> off = [for (final FluentProvider p in providers) if (p._tableConfig.queueBeforeSync == false && tables.contains(p.tableName)) p.tableName];
    for (final String table in off) {
      await db.rawDelete("DELETE FROM $_outboxTable WHERE kind = 'event' AND tbl = ? AND route = ''", [table]);
    }
    for (final FluentProvider p in providers) {
      if (!(_queuesEarly[p] ?? false)) continue;
      final Map<String, Object?> r = (await db.rawQuery("SELECT COUNT(*) AS n, MIN(created_at) AS o FROM $_outboxTable WHERE kind = 'event' AND tbl = ? AND route = ''", [p.tableName])).first;
      final int? oldest = r['o'] as int?;
      if (oldest == null || FluentClock.millis - oldest < const Duration(days: 30).inMilliseconds) continue;
      FluentLog.issue(
        FluentIssueKind.configFallback,
        '${r['n']} change(s) of "${p.tableName}" wait for an auto sync since more than 30 days.',
        table: p.tableName,
        database: p.dbName,
        subject: 'queueBeforeSync',
        tag: 'sync:auto',
        hint: 'Start FluentDb.autoSync (they are sent then), or set FluentTableConfig(queueBeforeSync: false) on the model when the app does not sync this table any more: they are dropped then.',
      );
    }
  }

  static void _set(FluentProvider p, bool early) {
    _queuesEarly[p] = early;
    // The routes of a running auto sync stay (tables added to an open database).
    if (_eventCaptures[p] == null || identical(_eventCaptures[p], _captures)) p.setEventCaptures(const []);
  }

  /// In one write transaction of a database: its event routes ([routes], by provider) capture from now on, and what was
  /// recorded before becomes their entries. [providers]: every table of the database; the records of a table without
  /// an event route are dropped (no route would have taken them). [remember] (the app): the tables of [routes] record
  /// from the next `init` on. When the transaction fails, everything is as it was.
  static Future<void> adopt(DatabaseExecutor ex, Map<FluentProvider, List<FluentEventCapture>> routes, Iterable<FluentProvider> providers, {required bool remember}) async {
    final Map<FluentProvider, (List<FluentEventCapture>?, bool?)> was = {for (final FluentProvider p in providers) p: (_eventCaptures[p], _queuesEarly[p])};
    void undo() {
      was.forEach((p, state) {
        _eventCaptures[p] = state.$1;
        _queuesEarly[p] = state.$2;
      });
    }

    try {
      for (final FluentProvider p in providers) {
        final List<FluentEventCapture>? captures = routes[p];
        if (remember) _queuesEarly[p] = p._tableConfig.queueBeforeSync ?? captures != null;
        _eventCaptures[p] = captures == null ? null : List.unmodifiable(captures);
      }
      if (remember) await _remember(ex, [for (final FluentProvider p in routes.keys) p.tableName]);
      // A worker drops nothing: its setup may leave routes out.
      await convert(ex, remember ? providers : routes.keys);
    } catch (_) {
      undo();
      rethrow;
    }
    if (providers.isNotEmpty) FluentTransactionScope.whenRolledBack(providers.first.dbName, undo);
  }

  /// Whether changes of [providers] are recorded and wait for their routes.
  static Future<bool> any(DatabaseExecutor ex, Iterable<FluentProvider> providers) async {
    for (final FluentProvider p in providers) {
      if ((await ex.rawQuery("SELECT 1 FROM $_outboxTable WHERE kind = 'event' AND tbl = ? AND route = '' LIMIT 1", [p.tableName])).isNotEmpty) return true;
    }
    return false;
  }

  /// Turns the recorded changes of [providers] into entries of the routes set now ([adopt]).
  static Future<void> convert(DatabaseExecutor ex, Iterable<FluentProvider> providers) async {
    final Map<String, FluentProvider> byTable = {for (final FluentProvider p in providers) p.tableName: p};
    final List<int> ids = [];
    for (final String table in byTable.keys) {
      ids.addAll([for (final Map<String, Object?> r in await ex.rawQuery("SELECT id FROM $_outboxTable WHERE kind = 'event' AND tbl = ? AND route = ''", [table])) r['id']! as int]);
    }
    if (ids.isEmpty) return;
    ids.sort(); // the order the changes were made in, over all tables
    const int page = 100;
    for (int i = 0; i < ids.length; i += page) {
      final List<int> chunk = ids.sublist(i, math.min(i + page, ids.length));
      final String marks = List.filled(chunk.length, '?').join(', ');
      for (final Map<String, Object?> r in await FluentOutboxCore.outboxRows(ex, 'WHERE id IN ($marks) ORDER BY id', chunk)) {
        await byTable[r['tbl']]!._adoptEarly(ex, r);
      }
      await ex.rawDelete('DELETE FROM $_outboxTable WHERE id IN ($marks)', chunk);
    }
    FluentLog.debug('${ids.length} change(s) made before auto sync started are in the queue', tag: 'sync:auto');
  }

  static Future<void> _remember(DatabaseExecutor ex, List<String> tables) async {
    await ex.execute('CREATE TABLE IF NOT EXISTS $_eventTables (tbl TEXT PRIMARY KEY)');
    final Set<Object?> known = {for (final Map<String, Object?> r in await ex.rawQuery('SELECT tbl FROM $_eventTables')) r['tbl']};
    if (setEquals(known, tables.toSet())) return;
    await ex.delete(_eventTables);
    for (final String t in tables) {
      await ex.insert(_eventTables, {'tbl': t});
    }
  }

  /// The two rows of a stored `early` record.
  static ({Map<String, Object?>? old, Map<String, Object?>? now}) rowsOf(String payload) {
    final Map<String, dynamic> both = jsonDecode(payload) as Map<String, dynamic>;
    Map<String, Object?>? row(String name) => both[name] == null ? null : _decodeStoredRow(both[name] as String);
    return (old: row('old'), now: row('now'));
  }

  /// The payload of an `early` record.
  static String payloadOf(Map<String, Object?>? old, Map<String, Object?>? now) =>
      jsonEncode({if (old != null) 'old': _encodeStoredRow(old), if (now != null) 'now': _encodeStoredRow(now)});
}

extension _FluentEarlyRows<T extends FluentStorable> on FluentProvider<T> {
  /// Records the changes of [keys] ([old] → [now]) for the routes that are not known yet.
  Future<void> _recordEarly(DatabaseExecutor ex, List<String> keys, Map<String, Map<String, Object?>> old, Map<String, Map<String, Object?>> now) async {
    await _ensureOutboxOnce(ex);
    final Batch writes = ex.batch();
    final int at = FluentClock.millis;
    for (final String k in keys) {
      final Map<String, Object?>? was = old[k], row = now[k];
      if (was != null && row != null && FluentOutboxCore._sameRow(was, row)) continue;
      writes.rawInsert(
        "INSERT INTO $_outboxTable (tbl, kind, row_key, route, status, attempts, created_at, payload, op) VALUES (?, 'event', ?, '', 'early', 0, ?, ?, ?)",
        [tableName, FluentSyncCore._encodeKey(_dartIdOf(row ?? was!)!), at, FluentEarlyChanges.payloadOf(was, row), row == null ? 'delete' : (was == null ? 'insert' : 'update')],
      );
    }
    await writes.commit(noResult: true);
  }

  /// Hands one `early` record to the routes of this table.
  Future<void> _adoptEarly(DatabaseExecutor ex, Map<String, Object?> record) async {
    final List<FluentEventCapture>? captures = _captures;
    if (captures == null) return;
    final ({Map<String, Object?>? old, Map<String, Object?>? now}) rows = FluentEarlyChanges.rowsOf(record['payload']! as String);
    final Map<String, Object?>? old = rows.old, now = rows.now;
    await _captureChanges(
      ex,
      captures,
      [?old],
      [?now],
      oldKey: old != null && now != null ? _keyText(idFromRow(now)!) : null, // a FluentSingle may have changed its key
      madeAt: record['created_at'] as int?,
    );
  }
}
