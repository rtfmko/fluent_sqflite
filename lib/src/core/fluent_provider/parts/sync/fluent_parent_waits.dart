// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../../fluent_provider.dart';

// Owns what may not go to the server yet, or not at all: rows and entries whose parent row the server does not have,
// and the entries of a row that was created and deleted before the server heard of it.

/// The parents an event entry waits for: the creation of the row [row_key] of `tbl` by the event route `route`, or
/// (route '') the row itself, sent by a state route.
const String _waitsTable = '__fluent_outbox_waits';

/// Providers a state route pushes: their new rows reach the server by themselves, so their children wait for them.
final Expando<bool> _pushedByRoute = Expando('fluentPushedByRoute');

/// Providers whose route says `waitForParents: false`: their rows wait for no parent and hold no child.
final Expando<bool> _outOfWaits = Expando('fluentOutOfWaits');

/// A parent an entry waits for (one line of [_waitsTable]).
typedef _ParentWait = ({String table, String route, String rowKey});

/// Where the parent of a row of this table is found: [columns] of this table hold [parentColumns] of [parent] (only in
/// rows where [typeColumn] is [typeValue], for a polymorphic reference).
typedef _ParentRef = ({FluentProvider parent, List<String> columns, List<String> parentColumns, String? typeColumn, Object? typeValue});

/// The waiting entries of one life of a row the server never got: [ids] go away, [refused] ones stay listed as discarded.
class _UnsentLife {
  _UnsentLife(this.routes, this.ids, this.refused);

  final Set<String> routes;
  final List<int> ids;
  final List<int> refused;

  void drop(Batch writes) {
    for (final int id in ids) {
      writes.rawDelete('DELETE FROM $_outboxTable WHERE id = ?', [id]);
    }
    for (final int id in refused) {
      writes.rawUpdate("UPDATE $_outboxTable SET status = 'discarded' WHERE id = ?", [id]);
    }
  }
}

/// SQL on the outbox: the entry of the alias [entry] waits for a parent the server does not have.
@internal
String fluentEntryWaits(String entry) =>
    "EXISTS (SELECT 1 FROM $_waitsTable w WHERE w.entry_id = $entry.id AND (w.route = '' OR EXISTS (SELECT 1 FROM $_outboxTable pa WHERE pa.kind = 'event' "
    "AND pa.tbl = w.tbl AND pa.route = w.route AND pa.row_key = w.row_key AND pa.op = 'insert' AND pa.status IN ('pending', 'sending', 'failed', 'dead'))))";

/// Which rows and entries wait for a parent.
extension FluentParentWaits<T extends FluentStorable> on FluentProvider<T> {
  /// Says whether a state route pushes this table, and its `waitForParents` ([waits]; the sync engine).
  @internal
  void setPushedByRoute(bool pushed, {bool waits = true}) {
    _pushedByRoute[this] = pushed && waits ? true : null;
    _outOfWaits[this] = waits ? null : true;
  }

  /// The references of this table to rows of other tables (and its own), each once.
  List<_ParentRef> get _parentRefs {
    final List<_ParentRef> refs = [];
    void add(FluentProvider parent, List<String> columns, List<String> parentColumns, [String? typeColumn, Object? typeValue]) {
      if (columns.isEmpty || columns.length != parentColumns.length) return;
      if (refs.any((r) => identical(r.parent, parent) && listEquals(r.columns, columns))) return;
      refs.add((parent: parent, columns: columns, parentColumns: parentColumns, typeColumn: typeColumn, typeValue: typeValue));
    }

    for (final FluentRelationLink l in _links) {
      if (l.isReference) add(l.target, l.foreignKeys, l.referencedColumns);
      if (l.type != FluentRelationType.oneOf) continue;
      l.targets.forEach((table, target) => add(target, l.columnsFor(table), target.keyColumnNames.toList(), l.typeColumn, table));
    }
    for (final FluentRelationLink l in _incomingLinks) {
      if (l.isOwned) add(l.owner, l.foreignKeys, l.referencedColumns, l.typeValue == null ? null : l.typeColumn, l.typeValue);
    }
    return refs;
  }

  /// Whether a row of this table can have its parent row in [other].
  @internal
  bool hasParentIn(FluentProvider other) => _parentRefs.any((r) => identical(r.parent, other));

  /// Whether the rows of this table hang below rows of [other] (directly or through other tables), and never the other way.
  @internal
  bool isBelow(FluentProvider other) => !identical(other, this) && _pointsTo(other) && !other._pointsTo(this);

  /// Whether a row of this table can point (through other rows) to a row of [other].
  bool _pointsTo(FluentProvider other, [Set<FluentProvider>? seen]) {
    final Set<FluentProvider> visited = seen ?? {};
    return visited.add(this) && _parentRefs.any((r) => identical(r.parent, other) || r.parent._pointsTo(other, visited));
  }

  /// SQL: the server never took the row of [alias] (0: never sent; -2, -3: sent, no answer that it is stored).
  String _unaccepted(String alias) {
    final ({String version, String synced, String changed, String mark}) c = _syncColumns!;
    final String synced = '$alias.${c.synced.quotedIdentifier}';
    return '$synced IN (0, -2, -3) AND $alias.${c.version.quotedIdentifier} > $synced';
  }

  /// SQL: the row of [outer] (a table name or alias of this table) has to wait, since the server does not have its
  /// parent; `null` when no parent table syncs its rows.
  ///
  /// A parent a state route pushes is waited for until the server took it. Without such a route nobody knows when it
  /// goes, so only a refused one (or one that waits for a refused one itself) holds its children. The same where the
  /// tables point to each other (or a table to itself): waiting for a row that is only on its way could wait in a circle.
  String? _waitsForParent(String outer, [Set<FluentProvider> path = const {}, List<int>? counter]) {
    if (_outOfWaits[this] ?? false) return null;
    final List<int> n = counter ?? [0];
    final List<String> parts = [];
    for (final _ParentRef r in _parentRefs) {
      final FluentProvider p = r.parent;
      if (p._syncColumns == null || path.contains(p) || (_outOfWaits[p] ?? false)) continue;
      String join(String child, String parent) => [
        for (int i = 0; i < r.columns.length; i++) '$parent.${r.parentColumns[i].quotedIdentifier} = $child.${r.columns[i].quotedIdentifier}',
        if (r.typeColumn != null) '$child.${r.typeColumn!.quotedIdentifier} = ${fluentSqlLiteral(r.typeValue)}',
      ].join(' AND ');
      final String table = p.tableName.quotedIdentifier;
      final String alias = '"__p${n[0]++}"';
      final String refused = '$alias.${p._syncColumns!.changed.quotedIdentifier} < 0';
      if (identical(p, this)) {
        // Up the tree while the server lacks the parents: a refused one anywhere above holds the row.
        final List<String> columns = [...r.columns, ?r.typeColumn];
        final String up = '"__u${n[0]++}"';
        String values(String of) => [for (final String c in columns) '$of.${c.quotedIdentifier}'].join(', ');
        parts.add(
          'EXISTS (WITH RECURSIVE $up(${columns.quotedAll.join(', ')}) AS (SELECT ${values(outer)} '
          'UNION SELECT ${values(alias)} FROM $up JOIN $table AS $alias ON ${join(up, alias)} WHERE ${_unaccepted(alias)}) '
          'SELECT 1 FROM $up JOIN $table AS $alias ON ${join(up, alias)} WHERE ${_unaccepted(alias)} AND $refused)',
        );
        continue;
      }
      final String condition;
      if (p._pointsTo(this)) {
        condition = refused;
      } else if (_pushedByRoute[p] ?? false) {
        condition = '1';
      } else {
        final String? above = p._waitsForParent(alias, {...path, this}, n);
        condition = above == null ? refused : '($refused OR $above)';
      }
      parts.add('EXISTS (SELECT 1 FROM $table AS $alias WHERE ${join(outer, alias)} AND ${p._unaccepted(alias)}${condition == '1' ? '' : ' AND $condition'})');
    }
    return parts.isEmpty ? null : '(${parts.join(' OR ')})';
  }

  /// The parents (by [now]'s keys) whose creation is not on the server yet: what a new entry of each row waits for.
  /// One indexed query per parent table with routes; nothing for a table without parents.
  Future<Map<String, List<_ParentWait>>> _unsentParents(DatabaseExecutor ex, List<FluentEventCapture> captures, Map<String, Map<String, Object?>> old, Map<String, Map<String, Object?>> now) async {
    if (now.isEmpty || !captures.any((c) => c.waitsForParents)) return const {};
    final Map<String, List<_ParentWait>> waits = {};
    for (final _ParentRef r in _parentRefs) {
      final FluentProvider p = r.parent;
      final List<String> routes = [for (final FluentEventCapture c in p._captures ?? const <FluentEventCapture>[]) if (c.waitsForParents && c.route.isNotEmpty) c.route];
      final bool state = _pushedByRoute[p] ?? false;
      final List<String> parentKeys = p.keyColumnNames.toList();
      if ((routes.isEmpty && !state) || !setEquals(r.parentColumns.toSet(), parentKeys.toSet())) continue;
      final Map<String, List<String>> children = {}; // parent key text -> keys of its rows here
      final Map<String, Object> stored = {};
      now.forEach((k, row) {
        if (r.typeColumn != null && row[r.typeColumn] != r.typeValue) return;
        final Map<String, Object?> key = {for (int i = 0; i < r.columns.length; i++) r.parentColumns[i]: row[r.columns[i]]};
        if (key.values.contains(null)) return;
        final Object? id = p._dartIdOf(key);
        if (id == null) return;
        final String text = FluentSyncCore._encodeKey(id);
        (children[text] ??= []).add(k);
        stored[text] = p.idFromRow(key)!;
      });
      if (children.isEmpty) continue;
      void wait(String parentKey, String route) {
        for (final String k in children[parentKey] ?? const <String>[]) {
          if (identical(p, this) && FluentSyncCore._encodeKey(_dartIdOf(now[k]!)!) == parentKey) continue; // its own parent
          (waits[k] ??= []).add((table: p.tableName, route: route, rowKey: parentKey));
        }
      }

      if (identical(p, this) && routes.isNotEmpty) {
        // Parents written by the same call: their entries are not stored yet. Not where the rows point in a circle.
        final Map<String, String> above = {for (final MapEntry<String, List<String>> e in children.entries) for (final String k in e.value) FluentSyncCore._encodeKey(_dartIdOf(now[k]!)!): e.key};
        for (final MapEntry<String, Map<String, Object?>> e in now.entries) {
          if (old.containsKey(e.key)) continue;
          final String key = FluentSyncCore._encodeKey(_dartIdOf(e.value)!);
          final Set<String> up = {};
          for (String? k = key; k != null && up.add(k); k = above[k]) {}
          if (children[key]?.any((c) => up.contains(FluentSyncCore._encodeKey(_dartIdOf(now[c]!)!))) ?? true) continue;
          for (final String route in routes) {
            wait(key, route);
          }
        }
      }
      if (routes.isNotEmpty) {
        final List<String> keys = children.keys.toList();
        final int step = _maxParamsPerChunk - 1 - routes.length;
        for (int i = 0; i < keys.length; i += step) {
          final List<String> chunk = keys.sublist(i, math.min(i + step, keys.length));
          final List<Map<String, Object?>> found = await ex.rawQuery(
            "SELECT DISTINCT row_key, route FROM $_outboxTable WHERE kind = 'event' AND tbl = ? AND route IN (${List.filled(routes.length, '?').join(', ')}) "
            "AND row_key IN (${List.filled(chunk.length, '?').join(', ')}) AND op = 'insert' AND status IN ('pending', 'sending', 'failed', 'dead')",
            [p.tableName, ...routes, ...chunk],
          );
          for (final Map<String, Object?> f in found) {
            if (await _waitsInCircle(ex, p, f['row_key']! as String, [for (final String k in children[f['row_key']] ?? const <String>[]) FluentSyncCore._encodeKey(_dartIdOf(now[k]!)!)])) continue;
            wait(f['row_key']! as String, f['route']! as String);
          }
        }
      }
      if (state) {
        for (final String key in await p._unacceptedOf(ex, stored)) {
          wait(key, '');
        }
      }
    }
    return waits;
  }

  /// Whether the parent row [parentKey] of [parent] waits (through its parents) for one of the rows [mine] of this table: an
  /// entry of them that waited for it would never go.
  Future<bool> _waitsInCircle(DatabaseExecutor ex, FluentProvider parent, String parentKey, List<String> mine) async {
    if (!identical(parent, this) && !parent._pointsTo(this)) return false;
    // From the rows [mine] to everything that waits for them.
    final Set<(String, String)> seen = {for (final String k in mine) (tableName, k)};
    final List<(String, String)> open = [...seen];
    while (open.isNotEmpty) {
      final (String table, String key) = open.removeLast();
      for (final Map<String, Object?> r in await ex.rawQuery(
        'SELECT DISTINCT o.tbl, o.row_key FROM $_waitsTable w JOIN $_outboxTable o ON o.id = w.entry_id '
        "WHERE w.tbl = ? AND w.row_key = ? AND o.status IN ('pending', 'sending', 'failed', 'dead')",
        [table, key],
      )) {
        final (String, String) next = (r['tbl']! as String, r['row_key']! as String);
        if (next == (parent.tableName, parentKey)) return true;
        if (seen.add(next)) open.add(next);
      }
    }
    return false;
  }

  /// The keys of [stored] (key text → stored key) whose row the server never took.
  Future<Set<String>> _unacceptedOf(DatabaseExecutor ex, Map<String, Object> stored) async {
    final Set<String> found = {};
    final String table = tableName.quotedIdentifier;
    await _forKeyChunks(stored.values.toList(), (keys) async {
      for (final Map<String, Object?> r in await ex.rawQuery('SELECT ${keyColumnNames.quotedAll.join(', ')} FROM $table WHERE (${keys.whereClause}) AND ${_unaccepted(table)}', _sqlArgs(keys.whereArgs))) {
        found.add(FluentSyncCore._encodeKey(_dartIdOf(r)!));
      }
      return 0;
    }, stored: true);
    return found;
  }

  /// Ends the waits of entries for rows of this table (sent by a state route) that the server has now, or that are gone.
  @internal
  Future<void> releaseChildEntries() => bookkeeping((ex) async {
    final List<String> keys = [for (final Map<String, Object?> r in await ex.rawQuery("SELECT DISTINCT row_key FROM $_waitsTable WHERE tbl = ? AND route = ''", [tableName])) r['row_key']! as String];
    if (keys.isEmpty) return;
    final Set<String> still = await _unacceptedOf(ex, {for (final String k in keys) k: _storedId(_decodeKey(k))!});
    final Batch done = ex.batch();
    for (final String k in keys) {
      if (!still.contains(k)) done.rawDelete("DELETE FROM $_waitsTable WHERE tbl = ? AND route = '' AND row_key = ?", [tableName, k]);
    }
    await done.commit(noResult: true);
  }, write: true);

  /// See `FluentSyncable.rejectedChanges`.
  @internal
  Future<List<FluentRejectedChange<T>>> refusedChanges() => _run<List<FluentRejectedChange<T>>>(
    FluentDbAction.relationRead,
    data: () async {
      final ({String version, String synced, String changed, String mark}) c = _syncColumns!;
      final List<Map<String, Object?>> rows = await _wholeRows(executor, _refusedRows);
      if (rows.isEmpty) return <FluentRejectedChange<T>>[];
      final Map<String, String?> reasons = {
        for (final Map<String, Object?> r in await executor.rawQuery("SELECT row_key, last_error FROM $_outboxTable WHERE tbl = ? AND kind = 'row' AND kind <> 'event' AND status = 'dead'", [tableName]))
          r['row_key']! as String: r['last_error'] as String?,
      };
      final List<T> models = await _assembleRows([for (final Map<String, Object?> r in rows) Map<String, dynamic>.of(r)], FluentTask(action: FluentDbAction.find, table: tableName, dbName: dbName));
      return [
        for (int i = 0; i < rows.length; i++)
          FluentRejectedChange<T>(
            model: models[i],
            reason: reasons[FluentSyncCore._encodeKey(_dartIdOf(rows[i])!)] ?? 'rejected by the server',
            rejectedAt: DateTime.fromMillisecondsSinceEpoch(-(rows[i][c.changed]! as int)),
            isNew: const {0, -2, -3}.contains(rows[i][c.synced]),
          ),
      ];
    },
  );

  /// See `FluentSyncable.retryRejected`.
  @internal
  Future<int> sendRefusedAgain(List<Object>? keys) => _run<int>(
    FluentDbAction.relationWrite,
    data: () => _write('Sync', (txn) async {
      final String changed = _syncColumns!.changed.quotedIdentifier;
      Future<int> again(FluentFilter where) =>
          txn.rawUpdate('UPDATE ${tableName.quotedIdentifier} SET $changed = -$changed WHERE ${where.whereClause}', _sqlArgs(where.whereArgs));
      final int n = keys == null ? await again(_refusedRows) : await _forKeyChunks(keys, (f) => again(f.and(_refusedRows)));
      if (n > 0) {
        await _announceUnsent();
        FluentEngine.touch(this, FluentDbAction.update);
      }
      return n;
    }),
  );

  /// See `FluentSyncable.dropRejected`: the refused row counts as synced, or is deleted when the server never had it
  /// (unless [keepNew]).
  @internal
  Future<bool> forgetRefused(Object key, {required bool keepNew}) => _run<bool>(
    FluentDbAction.relationWrite,
    data: () => _write('Sync', (txn) async {
      final ({String version, String synced, String changed, String mark}) c = _syncColumns!;
      final FluentFilter where = keyFilter(key).and(_refusedRows);
      final List<Map<String, Object?>> found = await txn.query(tableName.quotedIdentifier, columns: [c.synced.quotedIdentifier], where: where.whereClause, whereArgs: _sqlArgs(where.whereArgs));
      if (found.isEmpty) return false;
      if (!keepNew && const {0, -2, -3}.contains(found.first[c.synced])) {
        await _hardDeleteWhere(txn, where);
      } else {
        await txn.rawUpdate(
          'UPDATE ${tableName.quotedIdentifier} SET ${c.synced.quotedIdentifier} = ${c.version.quotedIdentifier}, ${c.changed.quotedIdentifier} = 0 WHERE ${where.whereClause}',
          _sqlArgs(where.whereArgs),
        );
        FluentEngine.touch(this, FluentDbAction.update);
      }
      await _ensureOutboxOnce(txn);
      await txn.rawUpdate(
        "UPDATE $_outboxTable SET status = 'discarded' WHERE tbl = ? AND kind = 'row' AND kind <> 'event' AND row_key = ? AND route = 'state' AND status = 'dead'",
        [tableName, FluentSyncCore._encodeKey(key)],
      );
      return true;
    }),
  );

  /// Drops the records of refusals and dropped changes older than [before] (epoch ms), but keeps the ones whose row is
  /// still refused.
  @internal
  Future<void> purgeRefusedRecords(int before) => bookkeeping((ex) async {
    await ex.rawDelete("DELETE FROM $_outboxTable WHERE tbl = ? AND kind = 'row' AND status = 'discarded' AND last_attempt_at < ?", [tableName, before]);
    final List<Map<String, Object?>> old = await ex.rawQuery("SELECT id, row_key FROM $_outboxTable WHERE tbl = ? AND kind = 'row' AND status = 'dead' AND last_attempt_at < ?", [tableName, before]);
    if (old.isEmpty) return;
    final Set<String> refused = {
      for (final Map<String, Object?> r in await ex.query(tableName.quotedIdentifier, columns: keyColumnNames.quotedAll, where: _refusedRows.whereClause)) FluentSyncCore._encodeKey(_dartIdOf(r)!),
    };
    final Batch gone = ex.batch();
    for (final Map<String, Object?> r in old) {
      if (!refused.contains(r['row_key'])) gone.rawDelete('DELETE FROM $_outboxTable WHERE id = ?', [r['id']]);
    }
    await gone.commit(noResult: true);
  }, write: true);

  /// For rows deleted now ([rowKeys]): the entries of those the server never heard of, by row and by the routes that
  /// describe the row together (joined by `after`). A life is unheard when it starts with an `insert` entry and every try
  /// of its entries got a clear no.
  Future<Map<String, List<_UnsentLife>>> _unsentLives(DatabaseExecutor ex, List<FluentEventCapture> captures, List<String> rowKeys) async {
    final List<FluentEventCapture> candidates = [for (final FluentEventCapture c in captures) if (c.collapse) c];
    if (rowKeys.isEmpty || candidates.isEmpty) return const {};
    final List<Set<String>> groups = [];
    for (final FluentEventCapture c in candidates) {
      final Set<String> joined = {c.route, for (final String a in c.after) if (candidates.any((o) => o.route == a)) a};
      groups
        ..removeWhere((g) {
          if (!g.any(joined.contains)) return false;
          joined.addAll(g);
          return true;
        })
        ..add(joined);
    }
    final Map<String, List<Map<String, Object?>>> byRow = {};
    final int step = _maxParamsPerChunk - 1 - candidates.length;
    for (int i = 0; i < rowKeys.length; i += step) {
      final List<String> chunk = rowKeys.sublist(i, math.min(i + step, rowKeys.length));
      for (final Map<String, Object?> r in await ex.rawQuery(
        "SELECT id, row_key, route, op, status, version FROM $_outboxTable WHERE kind = 'event' AND tbl = ? AND route IN (${List.filled(candidates.length, '?').join(', ')}) "
        "AND row_key IN (${List.filled(chunk.length, '?').join(', ')}) AND status <> 'discarded' ORDER BY id",
        [tableName, for (final FluentEventCapture c in candidates) c.route, ...chunk],
      )) {
        (byRow[r['row_key']! as String] ??= []).add(r);
      }
    }
    final Map<String, List<_UnsentLife>> lives = {};
    byRow.forEach((rowKey, entries) {
      for (final Set<String> group in groups) {
        List<Map<String, Object?>>? life; // null: no creation seen, or the server has or may have the row
        final Set<Object?> created = {}; // routes that got the creation of this life (one write makes one entry per route)
        for (final Map<String, Object?> e in entries) {
          if (!group.contains(e['route'])) continue;
          if (e['op'] == 'delete') {
            life = null;
            created.clear();
            continue;
          }
          if (e['op'] == 'insert') {
            if (created.contains(e['route'])) created.clear(); // created again
            if (created.isEmpty) life = [];
            created.add(e['route']);
          }
          if (e['status'] == 'sent' || e['status'] == 'sending' || e['version'] != null) life = null;
          life?.add(e);
        }
        if (life == null) continue;
        (lives[rowKey] ??= []).add(_UnsentLife(group, [for (final Map<String, Object?> e in life) if (e['status'] != 'dead') e['id']! as int], [for (final Map<String, Object?> e in life) if (e['status'] == 'dead') e['id']! as int]));
      }
    });
    return lives;
  }
}
