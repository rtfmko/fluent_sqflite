// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../fluent_provider.dart';

// Owns deletion: soft delete, restore, hard delete and the cascades through relations.

extension _FluentCrudDelete<T extends FluentStorable> on FluentProvider<T> {
  // ---------------------------------------------------------------------------
  // Soft delete, restore, hard delete
  // ---------------------------------------------------------------------------

  /// The value written to the soft-delete column: epoch milliseconds in every table, whatever its `dateTimeFormat`
  /// (the column is INTEGER). Filters and cursors on the column pass milliseconds too (`_filterValue`,
  /// `_storedValue`), and the cascade writes the owner's stamp into child tables with other date formats unchanged.
  ///
  /// Stamps are strictly increasing within the process: restore brings back the children deleted *together* with
  /// an owner by matching its stamp, so two deletes in the same millisecond must not share one.
  int _softDeleteStamp() {
    _lastSoftDeleteStamp = math.max(FluentClock.now().millisecondsSinceEpoch, _lastSoftDeleteStamp + 1);
    return _lastSoftDeleteStamp;
  }

  /// Owned relations whose children are soft-deleted / restored together with this table's rows.
  Iterable<FluentRelationLink> get _softCascadeLinks => _links.where((l) => l.isOwned && identical(l.owner, this) && l.target._softDeleteColumn != null);

  /// Soft-deletes the not yet deleted rows matching [where]; owned soft-deletable children get the same [stamp].
  Future<int> _softDeleteWhere(DatabaseExecutor ex, FluentFilter where, Object stamp, {bool synced = false}) async {
    if (!synced && _eventCaptures[this] != null && (_captureDepth[this] ?? 0) == 0) return _capturing(ex, where, () => _softDeleteWhere(ex, where, stamp));
    final String column = _softDeleteColumn!;
    _mayHaveTrash = true; // saves look for their keys in the trash from now on
    final FluentFilter alive = where.and(FluentFilter.isNull(column.quotedIdentifier));
    final List<FluentRelationLink> cascade = _softCascadeLinks.toList();
    if (cascade.isEmpty) return _touched(FluentDbAction.delete, await _setRows(ex, {column: stamp}, alive, synced: synced));

    final List<Object> ids = await _keysWhere(ex, alive);
    if (ids.isEmpty) return 0;
    final int count = _touched(FluentDbAction.delete, await _forKeyChunks(ids, (keys) => _setRows(ex, {column: stamp}, keys, synced: synced), stored: true)); // ids come from rows
    for (final FluentRelationLink link in cascade) {
      await _forOwnerChunks(link, ids, (owners) => link.target._softDeleteWhere(ex, owners, stamp, synced: synced));
    }
    return count;
  }

  /// Restores the soft-deleted rows matching [where] (only those deleted at [stamp], when given) and the owned
  /// children that were deleted together with them.
  Future<int> _restoreWhere(DatabaseExecutor ex, FluentFilter where, {Object? stamp, bool synced = false}) async {
    if (!synced && _eventCaptures[this] != null && (_captureDepth[this] ?? 0) == 0) return _capturing(ex, where, () => _restoreWhere(ex, where, stamp: stamp));
    final String column = _softDeleteColumn!;
    FluentFilter deleted = where.and(stamp == null ? FluentFilter.isNotNull(column.quotedIdentifier) : FluentFilter('${column.quotedIdentifier} = ?', [stamp]));
    // A row whose owner is still in the trash stays there: restoring it alone would make a visible orphan.
    final FluentFilter? ownerDeleted = stamp == null ? _ownerInTrash() : null;
    if (ownerDeleted != null) {
      final FluentFilter orphans = deleted.and(ownerDeleted);
      final int skipped =
          Sqflite.firstIntValue(await ex.rawQuery('SELECT COUNT(*) FROM ${tableName.quotedIdentifier} WHERE ${orphans.whereClause}', _sqlArgs(orphans.whereArgs))) ?? 0;
      if (skipped > 0) {
        FluentLog.issue(
          FluentIssueKind.trashStays,
          '$skipped row(s) of "$tableName" stay in the trash: their owner is deleted.',
          table: tableName,
          tag: '$tableName:restore',
          hint: 'Restore the owner instead: it brings back the children deleted together with it.',
        );
      }
      deleted = deleted.and(FluentFilter('NOT (${ownerDeleted.whereClause})', ownerDeleted.whereArgs));
    }
    final List<FluentRelationLink> cascade = _softCascadeLinks.toList();
    if (cascade.isEmpty) return _touched(FluentDbAction.restore, await _setRows(ex, {column: null}, deleted, synced: synced));

    final List<Map<String, Object?>> rows = await ex.query(tableName.quotedIdentifier, columns: [...keyColumnNames, column].quotedAll, where: deleted.whereClause, whereArgs: _sqlArgs(deleted.whereArgs));
    if (rows.isEmpty) return 0;
    final Map<Object, List<Object>> ownersByStamp = {};
    for (final Map<String, Object?> r in rows) {
      ownersByStamp.putIfAbsent(r[column]!, () => []).add(idFromRow(r)!);
    }
    final List<Object> ids = [for (final List<Object> owners in ownersByStamp.values) ...owners];
    final int count = _touched(FluentDbAction.restore, await _forKeyChunks(ids, (keys) => _setRows(ex, {column: null}, keys, synced: synced), stored: true));
    for (final FluentRelationLink link in cascade) {
      for (final MapEntry<Object, List<Object>> e in ownersByStamp.entries) {
        await _forOwnerChunks(link, e.value, (owners) => link.target._restoreWhere(ex, owners, stamp: e.key, synced: synced));
      }
    }
    return count;
  }

  /// Rows of this table owned (through an owned relation) by a row that is in the trash, or `null` when no owner of
  /// this table is soft-deletable.
  FluentFilter? _ownerInTrash() {
    final List<String> conditions = [
      for (final FluentRelationLink link in _incomingLinks)
        if (link.owner._softDeleteColumn != null)
          'EXISTS (SELECT 1 FROM ${link.owner.tableName.quotedIdentifier} o WHERE '
              '${[for (int k = 0; k < link.foreignKeys.length; k++) 'o.${link.referencedColumns[k].quotedIdentifier} = ${tableName.quotedIdentifier}.${link.foreignKeys[k].quotedIdentifier}'].join(' AND ')}'
              '${link.typeCondition(tableName.quotedIdentifier)} AND o.${link.owner._softDeleteColumn!.quotedIdentifier} IS NOT NULL)',
    ];
    return conditions.isEmpty ? null : FluentFilter(conditions.join(' OR '));
  }

  /// Runs [action] with filters matching the children of [owners] (their stored keys) through [link], chunked.
  Future<void> _forOwnerChunks(FluentRelationLink link, List<Object> owners, Future<int> Function(FluentFilter children) action) async {
    final int step = math.max(1, _maxParamsPerChunk ~/ link.foreignKeys.length);
    for (int i = 0; i < owners.length; i += step) {
      await action(_tupleFilter(link.foreignKeys, link.referencedColumns, owners.sublist(i, math.min(i + step, owners.length)), stored: true).and(link.typeFilter));
    }
  }

  /// Permanently deletes the rows matching [where]; related rows follow the foreign key rules.
  ///
  /// What SQLite's `ON DELETE CASCADE` removes without passing through a provider is prepared first, for the rows
  /// of [where] and every cascaded descendant: sync tombstones and event-route entries (unless [synced]) and the
  /// polymorphic clean-up.
  Future<int> _hardDeleteWhere(DatabaseExecutor ex, FluentFilter where, {bool synced = false}) async {
    if (!synced && _eventCaptures[this] != null && (_captureDepth[this] ?? 0) == 0) return _capturing(ex, where, () => _hardDeleteWhere(ex, where), deletes: true);
    // Sync: the server learns about the deletion with the next push — also of owned children the cascade removes.
    if (!synced) await _writeTombstones(ex, where);
    if (_keepsServer) await _dropServerRows(ex, [for (final Object id in await _keysWhere(ex, where)) FluentSyncCore._encodeKey(id)]);
    await _polymorphicCascade(ex, where, synced: synced);
    await _prepareCascade(ex, where, synced: synced, visited: {});
    final int count = await ex.delete(tableName.quotedIdentifier, where: _FluentCrudHelper._clause(where), whereArgs: _args(where));
    if (count > 0) {
      await _cleanupAfterDelete(ex);
      _touched(FluentDbAction.hardDelete, count);
      for (final (FluentProvider provider, FluentDbAction action) in _hardDeleteRipple) {
        FluentEngine.touch(provider, action);
      }
    }
    return count;
  }

  /// Tables whose rows SQLite deletes together with rows of this one (`ON DELETE CASCADE`): owned children (not the
  /// polymorphic ones, which are deleted through their provider, see [_polymorphicCascade]) and rows whose `one`
  /// reference to this table cascades. Each edge: the child, its reference columns and the columns of this table
  /// they point to.
  List<(FluentProvider, List<String>, List<String>)> get _cascadeEdges => [
    for (final FluentRelationLink l in _links)
      if (l.isOwned && !l.isPolymorphic && identical(l.owner, this) && l.onDelete == FluentOnDelete.cascade) (l.target, l.foreignKeys, l.referencedColumns),
    for (final FluentProvider peer in _relationPeers)
      for (final FluentRelationLink l in peer._links)
        if (l.isReference && identical(l.target, this) && l.onDelete == FluentOnDelete.cascade) (peer, l.foreignKeys, l.referencedColumns),
  ];

  /// `oneOf` references of other tables that can point to this table.
  List<(FluentProvider, FluentRelationLink)> get _oneOfPointing => [
    for (final FluentProvider peer in _relationPeers)
      for (final FluentRelationLink l in peer._links)
        if (l.type == FluentRelationType.oneOf && l.targets.containsKey(tableName) && identical(l.targets[tableName], this)) (peer, l),
  ];

  /// Whether this table or a table the cascade reaches from it satisfies [need].
  bool _cascadeReaches(bool Function(FluentProvider p) need, Set<FluentProvider> visited) {
    if (!visited.add(this)) return false;
    if (need(this)) return true;
    return _cascadeEdges.any((e) => e.$1._cascadeReaches(need, visited));
  }

  /// Before the rows of [where] are deleted: for the descendants the cascade will remove, writes their tombstones
  /// (unless [synced]) and runs their polymorphic clean-up. Descendants are found level by level from the key values
  /// of their owners (chunked, no correlated sub-queries), so any depth, composite keys and filters qualified with the
  /// table name work. [visited] holds the rows already handled per table (self-references, cycles).
  Future<void> _prepareCascade(DatabaseExecutor ex, FluentFilter where, {required bool synced, required Map<FluentProvider, Set<String>> visited}) async {
    bool need(FluentProvider p) => (!synced && (p._syncColumns != null || _eventCaptures[p] != null)) || p._oneOfPointing.isNotEmpty;
    final List<(FluentProvider, List<String>, List<String>)> edges = [for (final e in _cascadeEdges) if (e.$1._cascadeReaches(need, {})) e];
    if (edges.isEmpty) return;
    final List<String> columns = {...keyColumnNames, for (final e in edges) ...e.$3}.toList();
    final List<Map<String, Object?>> rows = await ex.query(tableName.quotedIdentifier, columns: columns.quotedAll, where: _FluentCrudHelper._clause(where), whereArgs: _args(where));
    final Set<String> seen = visited.putIfAbsent(this, () => {});
    final List<Map<String, Object?>> fresh = [for (final Map<String, Object?> r in rows) if (seen.add(_tupleKey(idFromRow(r)))) r];
    if (fresh.isEmpty) return;
    for (final (FluentProvider child, List<String> references, List<String> referenced) in edges) {
      final Map<String, Object> owners = {
        for (final Map<String, Object?> r in fresh)
          if (_rowTuple(r, referenced, referenced) case final Object v) _tupleKey(v): v,
      };
      final List<Object> values = owners.values.toList();
      final int step = math.max(1, _maxParamsPerChunk ~/ references.length);
      for (int i = 0; i < values.length; i += step) {
        final FluentFilter children = _tupleFilter(references, referenced, values.sublist(i, math.min(i + step, values.length)), stored: true);
        if (!synced) {
          await child._writeTombstones(ex, children);
          await child._captureCascaded(ex, children); // event routes of the child see the deletion too
        }
        await child._polymorphicCascade(ex, children, synced: synced);
        await child._prepareCascade(ex, children, synced: synced, visited: visited);
      }
    }
  }

  /// What SQLite cannot do for polymorphic references (`oneOf`), before rows of [where] are deleted for good: rows
  /// pointing to them are deleted (the owner declares the list with `via:`, or `onDelete: cascade`) or cleared.
  Future<void> _polymorphicCascade(DatabaseExecutor ex, FluentFilter where, {required bool synced}) async {
    final List<(FluentProvider, FluentRelationLink)> pointing = _oneOfPointing;
    if (pointing.isEmpty) return;
    final List<String> keys = keyColumnNames.toList();
    List<Object>? ids; // only for composite keys: single keys are matched with a sub-query, nothing is loaded
    for (final (FluentProvider child, FluentRelationLink ref) in pointing) {
      final FluentRelationLink? owned = _links.where((l) => l.isPolymorphic && identical(l.target, child) && l.typeColumn == ref.typeColumn).firstOrNull;
      final bool delete = (owned?.onDelete ?? ref.onDelete) == FluentOnDelete.cascade;
      final List<String> columns = ref.columnsFor(tableName);
      final FluentFilter ofThisTable = FluentFilter.eq(ref.typeColumn!.quotedIdentifier, tableName);

      Future<void> apply(FluentFilter children) async {
        if (delete) {
          await child._removeChildrenForGood(ex, children, synced: synced);
        } else if (await child._setRows(ex, {ref.typeColumn!: null, for (final String c in ref.foreignKeys) c: null}, children, synced: synced) > 0) {
          FluentEngine.touch(child, FluentDbAction.update);
        }
      }

      if (columns.length == 1) {
        final String rows = where.whereClause.trim().isEmpty ? '' : ' WHERE ${where.whereClause}';
        // The sub-query filters this table: its values are stored with this table's settings here, not the child's.
        await apply(FluentFilter('${columns.single.quotedIdentifier} IN (SELECT ${keys.single.quotedIdentifier} FROM ${tableName.quotedIdentifier}$rows)', _sqlArgs(where.whereArgs) ?? const []).and(ofThisTable));
        continue;
      }
      final List<Object> all = ids ??= await _keysWhere(ex, where);
      final int step = math.max(1, (_maxParamsPerChunk - 1) ~/ columns.length);
      for (int i = 0; i < all.length; i += step) {
        await apply(_tupleFilter(columns, keys, all.sublist(i, math.min(i + step, all.length)), stored: true).and(ofThisTable));
      }
    }
  }

  /// Deletes owned children for good together with their owner (even soft-deletable ones: the owner is gone).
  Future<int> _removeChildrenForGood(DatabaseExecutor ex, FluentFilter where, {required bool synced}) => _hardDeleteWhere(ex, where, synced: synced);

  /// Reports a change of this table to the running task (see `FluentEngine.touch`) when [count] rows changed.
  int _touched(FluentDbAction action, int count) {
    if (count > 0) FluentEngine.touch(this, action);
    return count;
  }

  /// Tables a hard delete of this table changes through the foreign key rules: owned children (recursively) are
  /// deleted, references (`one`) are cleared, link rows of many-to-many relations are removed.
  Set<(FluentProvider, FluentDbAction)> get _hardDeleteRipple {
    final Set<(FluentProvider, FluentDbAction)> ripple = {};
    void visit(FluentProvider p) {
      for (final FluentRelationLink link in p._links) {
        if (link.isOwned && identical(link.owner, p) && ripple.add((link.target, FluentDbAction.hardDelete))) visit(link.target);
        if (link.isManyToMany) ripple.add((link.target, FluentDbAction.update));
      }
      for (final FluentProvider peer in p._relationPeers) {
        for (final FluentRelationLink link in peer._links) {
          if (identical(link.target, p) && (link.type == FluentRelationType.one || link.isManyToMany)) ripple.add((peer, FluentDbAction.update));
        }
      }
    }

    visit(this);
    return ripple;
  }

  /// Soft-deleted rows deleted more than [olderThan] ago ([Duration.zero]: all of them).
  ///
  /// Stamps are epoch milliseconds (see `_softDeleteStamp`); ISO text written by older versions is converted at the
  /// start (`_adoptMillisStamps`), so the text branch only serves text a raw statement wrote later (compared with the
  /// library's six-digit ISO form, `fluentIsoText`).
  FluentFilter _deletedBefore(Duration olderThan) {
    final String column = _softDeleteColumn!;
    FluentFilter deleted = FluentFilter.isNotNull(column.quotedIdentifier);
    // Sync: a deletion the server has not received yet stays in the trash until it is pushed; a row the server never heard of
    // (synced_version 0) has nothing to push.
    final ({String version, String synced, String changed, String mark})? sync = _syncColumns;
    if (sync != null) deleted = deleted.and(FluentFilter('${sync.version.quotedIdentifier} <= ${sync.synced.quotedIdentifier} OR ${sync.synced.quotedIdentifier} = 0'));
    if (olderThan <= Duration.zero) return deleted;
    final DateTime now = FluentClock.now();
    // A period reaching before the earliest DateTime (e.g. "keep forever" as a huge Duration) matches no row.
    if (olderThan.inMilliseconds > now.millisecondsSinceEpoch + 8640000000000000) return deleted.and(const FluentFilter('0 = 1'));
    final DateTime cutoff = now.subtract(olderThan);
    final String c = column.quotedIdentifier;
    return deleted.and(
      FluentFilter("(typeof($c) IN ('integer', 'real') AND $c < ?) OR (typeof($c) = 'text' AND $c < ?)", [cutoff.millisecondsSinceEpoch, fluentIsoText(cutoff)]),
    );
  }
}
