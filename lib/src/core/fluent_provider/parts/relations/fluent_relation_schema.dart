// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../../fluent_provider.dart';

// Owns the database side of relations: relation columns, link tables and the clean-up of orphans.

/// Schema side of relations: reference columns, link tables and orphan clean-up.
extension FluentRelationSchema<T extends FluentStorable> on FluentProvider<T> {
  /// Before the schema of [providers] (one database) is compared with [db]: `auto` one-to-one pairs keep the table
  /// that stored their key on the last start (see [FluentRelationLink.oneToOne]).
  /// Then reports the relation decisions (`autoRelations` hint) of the final graph.
  static Future<void> keepOneToOneSides(DatabaseExecutor db, Iterable<FluentProvider> providers) async {
    await _keepOneToOneSides(db, providers);
    final void Function()? report = providers.map((p) => _pendingDecisions[p]).nonNulls.firstOrNull;
    for (final FluentProvider p in providers) {
      _pendingDecisions[p] = null;
    }
    report?.call();
  }

  /// Names of the declared relations (never stored as columns).
  Set<String> get _relationNames {
    // Asked for every saved row: built once per relation graph (the graph build fills [_links] in place).
    final Set<String>? cached = _linkNames;
    if (cached != null && identical(_linkNamesOf, _links) && _linkNamesCount == _links.length) return cached;
    _linkNamesOf = _links;
    _linkNamesCount = _links.length;
    return _linkNames = Set.unmodifiable({for (final FluentRelationLink l in _links) l.name});
  }

  /// Adds reference columns of [_links] (`one`) and [_incomingLinks] (owned children) to [finalMap].
  ///
  /// A simple key gets a column-level `REFERENCES`; a composite key gets one column per key part plus a
  /// table-level `FOREIGN KEY (...)` constraint (collected in [_relationConstraints]) and an index.
  void _addRelationColumns(Map<String, FluentDbColumn> finalMap) {
    final List<String> constraints = [];
    final List<FluentIndex> indexes = [];
    // The 1.x name of a library column (renamed by the schema sync), unless the model has a column of that name.
    final Map<String, String> legacyColumns = _legacyNames[this]?.columns ?? const {};
    String? legacy(String column) => switch (legacyColumns[column]) {
      final String old when !finalMap.containsKey(old) => old,
      _ => null,
    };

    void addReference(List<String> columns, FluentProvider referenced, List<String> referencedColumns, FluentOnDelete onDelete) {
      final List<FluentDbColumn> referencedKeys = referenced.modelSample.primaryKeys;
      FluentDbDataType typeOf(String key) {
        final FluentDbColumn c = referencedKeys.firstWhere((k) => k.name == key, orElse: () => referencedKeys.first);
        return c.type == FluentDbDataType.custom ? FluentDbDataType.text : c.type;
      }

      if (columns.length == 1) {
        final String column = columns.first;
        final String fkSql = 'REFERENCES ${referenced.tableName.quotedIdentifier}(${referencedColumns.first.quotedIdentifier}) ON DELETE ${onDelete.sql}';
        final FluentDbColumn? existing = finalMap[column];
        if (existing == null) {
          finalMap[column] = FluentDbColumn(name: column, type: typeOf(referencedColumns.first), customSql: fkSql, indexed: _indexReferences, oldName: legacy(column));
          return;
        }
        if (existing.isPrimaryKey) {
          // A key column (one-to-one on the shared key) keeps its definition; the reference goes into a table-level
          // FOREIGN KEY, so SQLite still runs the declared delete rule.
          final String clause = 'FOREIGN KEY (${column.quotedIdentifier}) $fkSql';
          if (!constraints.contains(clause)) constraints.add(clause);
          return;
        }
        final String? userSql = existing.customSql?.trim();
        if (userSql != null && userSql.toUpperCase().contains('REFERENCES')) {
          // The app's own REFERENCES wins; SQLite follows its delete rule, not the declared one.
          final String own = RegExp(r'ON\s+DELETE\s+(SET\s+NULL|SET\s+DEFAULT|CASCADE|RESTRICT|NO\s+ACTION)', caseSensitive: false).firstMatch(userSql)?.group(1)?.toUpperCase().replaceAll(RegExp(r'\s+'), ' ') ?? 'NO ACTION';
          if (own != onDelete.sql.toUpperCase()) {
            FluentLog.issue(
              FluentIssueKind.relationDeclaration,
              'Column "$tableName.$column" has its own REFERENCES with ON DELETE $own; the relation declares ON DELETE ${onDelete.sql}, which SQLite does not apply.',
              table: tableName,
              database: dbName,
              subject: column,
              tag: '$tableName:relations',
              hint: 'Remove REFERENCES from the customSql of "$column" (the relation writes it), or declare the same rule: onDelete matching ON DELETE $own.',
            );
          }
          return;
        }
        finalMap[column] = existing.copyWith(customSql: userSql == null || userSql.isEmpty ? fkSql : '$userSql $fkSql', indexed: existing.indexed || _indexReferences);
        return;
      }

      for (int i = 0; i < columns.length; i++) {
        finalMap.putIfAbsent(columns[i], () => FluentDbColumn(name: columns[i], type: typeOf(referencedColumns[i]), oldName: legacy(columns[i])));
      }
      final String clause =
          'FOREIGN KEY (${columns.map((c) => c.quotedIdentifier).join(', ')}) '
          'REFERENCES ${referenced.tableName.quotedIdentifier}(${referencedColumns.map((c) => c.quotedIdentifier).join(', ')}) ON DELETE ${onDelete.sql}';
      if (!constraints.contains(clause)) constraints.add(clause);
      final String indexName = 'idx_${tableName}_${columns.join('_')}';
      if (_indexReferences && !indexes.any((x) => x.nameFor(tableName) == indexName)) indexes.add(FluentIndex(columns, name: indexName));
    }

    for (final FluentRelationLink link in _links) {
      if (link.isReference) addReference(link.foreignKeys, link.target, link.referencedColumns, link.onDelete);
      if (link.type == FluentRelationType.oneOf) {
        // No REFERENCES: the row may point to any of the tables (the library keeps the references valid).
        final Map<String, Set<FluentDbDataType>> typesOf = {};
        for (final MapEntry<String, FluentProvider> t in link.targets.entries) {
          final List<FluentDbColumn> keys = t.value.modelSample.primaryKeys;
          final List<String> columns = link.columnsFor(t.key);
          for (int i = 0; i < columns.length; i++) {
            (typesOf[columns[i]] ??= {}).add(keys[i].type == FluentDbDataType.custom ? FluentDbDataType.text : keys[i].type);
          }
        }
        finalMap.putIfAbsent(link.typeColumn!, () => FluentDbColumn.text(link.typeColumn!).copyWith(oldName: legacy(link.typeColumn!)));
        for (final MapEntry<String, Set<FluentDbDataType>> c in typesOf.entries) {
          // Mixed key types: no declared type, so every key keeps its own type.
          finalMap.putIfAbsent(c.key, () => c.value.length == 1 ? FluentDbColumn(name: c.key, type: c.value.single, oldName: legacy(c.key)) : FluentDbColumn(name: c.key, type: FluentDbDataType.custom, customSql: '', oldName: legacy(c.key)));
        }
        for (final List<String> columns in {for (final List<String> c in link.targetColumns.values) c.join('\u0001'): c}.values) {
          final String indexName = 'idx_${tableName}_${link.typeColumn}_${columns.join('_')}';
          if (_indexReferences && !indexes.any((x) => x.nameFor(tableName) == indexName)) indexes.add(FluentIndex([link.typeColumn!, ...columns], name: indexName));
        }
      }
    }
    for (final FluentRelationLink link in _incomingLinks) {
      if (!link.isPolymorphic) addReference(link.foreignKeys, link.owner, link.referencedColumns, link.onDelete);
    }
    _relationConstraints = constraints;
    _relationIndexes = indexes;
  }

  /// Creates the link tables of many-to-many relations declared by this provider, and brings an existing one to the
  /// current shape (key type or columns changed) without losing its links.
  Future<void> syncLinkTables(DatabaseExecutor executor, {List<FluentSchemaChange>? changes}) async {
    for (final FluentRelationLink link in _links) {
      if (!link.isManyToMany || link.isThrough) continue;
      final String table = link.linkTable!;
      final Map<String, String> wanted = _linkColumns(link);
      final Map<String, String> existing = {
        for (final Map<String, Object?> r in await executor.rawQuery('PRAGMA table_info(${table.quotedIdentifier})'))
          r['name']! as String: ((r['type'] as String?) ?? '').toUpperCase(),
      };
      if (existing.isNotEmpty && !mapEquals(existing, wanted)) {
        await _rebuildLinkTable(executor, link, existing.keys.where(wanted.containsKey).toList());
        changes?.add(FluentSchemaChange(kind: FluentSchemaChangeKind.linkTable, table: table, subject: link.name, description: 'rebuilt link table of "$tableName.${link.name}" for its new shape'));
      } else {
        await _executeLogged(executor, _linkTableSql(link, table));
        if (existing.isEmpty) {
          changes?.add(FluentSchemaChange(kind: FluentSchemaChangeKind.linkTable, table: table, subject: link.name, description: 'created link table of "$tableName.${link.name}"'));
        }
      }
      await _executeLogged(executor, _linkIndexSql(link));
    }
  }

  Future<void> _executeLogged(DatabaseExecutor executor, String sql) async {
    FluentLog.sql(sql, tag: '$tableName:relations');
    await executor.execute(sql);
  }

  /// Copies the links into the new shape of the link table. When the new shape cannot take every old link (no column
  /// in common, a new key column without values, rows the new types reject) the old table is kept aside under a free
  /// `__fluent_old_<table>` name (never dropped) and a `relationChanged` issue says how to bring the links back.
  Future<void> _rebuildLinkTable(DatabaseExecutor executor, FluentRelationLink link, List<String> common) async {
    final String table = link.linkTable!;
    final bool covers = common.isNotEmpty && _linkColumns(link).keys.every(common.contains);
    final String temp = '__fluent_tmp_$table';
    await executor.execute('DROP TABLE IF EXISTS ${temp.quotedIdentifier}');
    await _executeLogged(executor, _linkTableSql(link, temp));
    int lost = 0;
    if (covers) {
      final String columns = common.map((c) => c.quotedIdentifier).join(', ');
      final int before = Sqflite.firstIntValue(await executor.rawQuery('SELECT COUNT(*) FROM ${table.quotedIdentifier}')) ?? 0;
      // Duplicates of the new key collapse; rows the new types reject stay in the old table (kept aside below).
      await executor.execute('INSERT OR IGNORE INTO ${temp.quotedIdentifier} ($columns) SELECT $columns FROM ${table.quotedIdentifier}');
      final int distinct = Sqflite.firstIntValue(await executor.rawQuery('SELECT COUNT(*) FROM (SELECT DISTINCT $columns FROM ${table.quotedIdentifier})')) ?? 0;
      final int copied = Sqflite.firstIntValue(await executor.rawQuery('SELECT COUNT(*) FROM ${temp.quotedIdentifier}')) ?? 0;
      lost = distinct - copied;
      if (lost <= 0) {
        await executor.execute('DROP TABLE ${table.quotedIdentifier}');
        await executor.execute('ALTER TABLE ${temp.quotedIdentifier} RENAME TO ${table.quotedIdentifier}');
        FluentLog.info('Link table "$table" of "$tableName.${link.name}" rebuilt for its new shape', tag: '$tableName:relations', context: {'links': before, 'kept': copied});
        return;
      }
    }
    // Keep every old link: the old table moves aside (a free name, earlier asides stay), the new one takes its place.
    String aside = '__fluent_old_$table';
    for (int n = 2; Sqflite.firstIntValue(await executor.rawQuery('SELECT COUNT(*) FROM sqlite_master WHERE name = ?', [aside]))! > 0; n++) {
      aside = '__fluent_old_${table}_$n';
    }
    await executor.execute('ALTER TABLE ${table.quotedIdentifier} RENAME TO ${aside.quotedIdentifier}');
    await executor.execute('ALTER TABLE ${temp.quotedIdentifier} RENAME TO ${table.quotedIdentifier}');
    FluentLog.issue(
      FluentIssueKind.relationChanged,
      covers
          ? 'The link table "$table" of "$tableName.${link.name}" was rebuilt for its new shape; $lost links did not fit it '
                'and all old links were kept in "$aside".'
          : 'The link table "$table" of "$tableName.${link.name}" has key columns the old links have no values for; '
                'the old links were kept in "$aside".',
      table: tableName,
      database: dbName,
      subject: link.name,
      tag: '$tableName:relations',
      hint: 'Copy them into "$table" with a migration step if they are still valid, then drop "$aside".',
      code: "FluentDbMigration(id: 'links_$table', rawSql: ['INSERT OR IGNORE INTO $table (...) SELECT ... FROM $aside', 'DROP TABLE $aside']),",
    );
  }

  /// Column name → declared type of the link table of [link].
  Map<String, String> _linkColumns(FluentRelationLink link) {
    String typeOf(FluentDbColumn key) => key.type == FluentDbDataType.custom ? 'TEXT' : key.type.sql;
    final List<FluentDbColumn> ownerKeys = modelSample.primaryKeys;
    final List<FluentDbColumn> targetKeys = link.target.modelSample.primaryKeys;
    return {
      for (int i = 0; i < link.linkOwnerColumns.length; i++) link.linkOwnerColumns[i]: typeOf(ownerKeys[i]),
      for (int i = 0; i < link.linkTargetColumns.length; i++) link.linkTargetColumns[i]: typeOf(targetKeys[i]),
    };
  }

  /// `CREATE TABLE IF NOT EXISTS` of the link table of [link], named [name].
  String _linkTableSql(FluentRelationLink link, String name) {
    // SQLite wants every column definition before the table constraints.
    final List<String> parts = [];
    final List<String> constraints = [];
    void side(List<String> columns, FluentProvider referenced) {
      final List<FluentDbColumn> keys = referenced.modelSample.primaryKeys;
      for (int i = 0; i < columns.length; i++) {
        final FluentDbColumn key = keys[i];
        parts.add('${columns[i].quotedIdentifier} ${key.type == FluentDbDataType.custom ? 'TEXT' : key.type.sql} NOT NULL');
      }
      constraints.add(
        'FOREIGN KEY (${columns.map((c) => c.quotedIdentifier).join(', ')}) REFERENCES ${referenced.tableName.quotedIdentifier}'
        '(${keys.map((k) => k.name.quotedIdentifier).join(', ')}) ON DELETE CASCADE',
      );
    }

    side(link.linkOwnerColumns, this);
    side(link.linkTargetColumns, link.target);
    parts
      ..add('PRIMARY KEY (${[...link.linkOwnerColumns, ...link.linkTargetColumns].map((c) => c.quotedIdentifier).join(', ')})')
      ..addAll(constraints);
    return 'CREATE TABLE IF NOT EXISTS ${name.quotedIdentifier} (\n  ${parts.join(',\n  ')}\n);';
  }

  String _linkIndexSql(FluentRelationLink link) {
    final String table = link.linkTable!.quotedIdentifier;
    final String targetIndex = 'idx_${link.linkTable}_${link.linkTargetColumns.join('_')}'.quotedIdentifier;
    return _indexReferences
        ? 'CREATE INDEX IF NOT EXISTS $targetIndex ON $table (${link.linkTargetColumns.map((c) => c.quotedIdentifier).join(', ')});'
        : 'DROP INDEX IF EXISTS $targetIndex;';
  }

  /// The statements that create the link tables of this provider and their indexes (part of the schema fingerprint).
  List<String> _linkTableStatements() => [
    for (final FluentRelationLink link in _links)
      if (link.isManyToMany && !link.isThrough) ...[_linkTableSql(link, link.linkTable!), _linkIndexSql(link)],
  ];

  /// After rows of this table were hard-deleted: fixes dangling references in related tables when
  /// SQLite does not enforce foreign keys (with enforcement the database does it by itself).
  Future<void> _cleanupAfterDelete(DatabaseExecutor executor) async {
    if (_foreignKeysEnforced || _relationPeers.isEmpty) return;
    // Only references to this table can have become dangling: the peers check those links, not all of theirs.
    for (final FluentProvider peer in _relationPeers) {
      await peer.cleanupOrphans(executor, pointingTo: this);
    }
  }

  /// Removes references that point to rows which no longer exist (a safety net for databases
  /// with foreign keys disabled, or rows written before the constraints existed).
  ///
  /// Only truly dangling references are touched: owned children of a missing owner are deleted
  /// (or their reference cleared for `setNull`), references to a missing model are cleared, and
  /// link rows to missing rows are removed. Rows that are simply not referenced are never deleted.
  /// References to rows the schema sync moved to a quarantine table (`__fluent_rejected_<table>_r<n>`) are kept and
  /// reported (`danglingReferences`): they are valid again once those rows are moved back.
  ///
  /// With [pointingTo] only the links to that table are checked (after rows of it were deleted).
  Future<void> cleanupOrphans(DatabaseExecutor executor, {FluentProvider? pointingTo}) async {
    bool concerns(FluentProvider other) => pointingTo == null || identical(other, pointingTo);
    final String me = tableName.quotedIdentifier;

    Future<void> run(String sql) async {
      FluentLog.sql(sql, tag: '$tableName:cleanupOrphans');
      final int count = await executor.rawUpdate(sql);
      if (count > 0) {
        FluentLog.debug('Dangling references fixed', tag: '$tableName:cleanupOrphans', context: {'rows': count, 'sql': sql});
      }
    }

    String matches(String alias, List<String> keys, String table, List<String> columns) =>
        [for (int i = 0; i < columns.length; i++) '$alias.${keys[i].quotedIdentifier} = $table.${columns[i].quotedIdentifier}'].join(' AND ');

    // Quarantine tables of the database (rows a new CHECK / UNIQUE rejected at a start), read once per call.
    List<String>? rejectedTables;
    final Map<String, Set<String>> rejectedColumns = {};
    // The quarantine tables of [referenced] that hold every column of [keys].
    Future<List<String>> quarantinesOf(FluentProvider referenced, List<String> keys) async {
      rejectedTables ??= [
        for (final Map<String, Object?> r in await executor.rawQuery("SELECT name FROM sqlite_master WHERE type = 'table' AND substr(name, 1, 18) = '__fluent_rejected_'"))
          r['name']! as String,
      ];
      final RegExp own = RegExp('^${RegExp.escape('__fluent_rejected_${referenced.tableName}_r')}\\d+(?:_\\d+)?\$');
      final List<String> result = [];
      for (final String q in rejectedTables!.where(own.hasMatch)) {
        final Set<String> columns = rejectedColumns[q] ??= {
          for (final Map<String, Object?> r in await executor.rawQuery('PRAGMA table_info(${q.quotedIdentifier})')) r['name']! as String,
        };
        if (keys.every(columns.contains)) result.add(q);
      }
      return result;
    }

    // Rows of this table whose [columns] point to a [referenced] row that is gone; rows pointing to a quarantined row
    // are left out and reported.
    Future<String> missing(List<String> columns, FluentProvider referenced, List<String> keys, {String? only}) async {
      final String gone = '${only == null ? '' : '$only AND '}${columns.first.quotedIdentifier} IS NOT NULL AND NOT EXISTS (SELECT 1 FROM ${referenced.tableName.quotedIdentifier} r WHERE ${matches('r', keys, me, columns)})';
      final List<String> quarantines = await quarantinesOf(referenced, keys);
      if (quarantines.isEmpty) return gone;
      final String inQuarantine = quarantines.map((q) => 'EXISTS (SELECT 1 FROM ${q.quotedIdentifier} q WHERE ${matches('q', keys, me, columns)})').join(' OR ');
      final int kept = Sqflite.firstIntValue(await executor.rawQuery('SELECT COUNT(*) FROM $me WHERE $gone AND ($inQuarantine)')) ?? 0;
      if (kept > 0) {
        FluentLog.issue(
          FluentIssueKind.danglingReferences,
          '$kept row(s) of "$tableName" reference "${referenced.tableName}" rows that a schema change moved to ${quarantines.map((q) => '"$q"').join(', ')}; they were kept (nothing deleted or cleared).',
          table: tableName,
          database: dbName,
          subject: referenced.tableName,
          tag: '$tableName:cleanupOrphans',
          hint: 'Move the quarantined rows back into "${referenced.tableName}" (fix them and copy them with a migration step: see the rowsQuarantined warning); '
              'the references are valid again. When you drop the quarantine table instead, the next clean-up removes these rows or clears their references.',
        );
      }
      return '$gone AND NOT ($inQuarantine)';
    }

    String clear(List<String> columns) => columns.map((c) => '${c.quotedIdentifier} = NULL').join(', ');

    // RESTRICT means "never remove or change this row because of the reference": dangling rows of such a link are left
    // alone and reported (they exist because foreign keys were off or the data came from outside).
    Future<bool> restricted(FluentRelationLink link, String where) async {
      if (link.onDelete != FluentOnDelete.restrict) return false;
      final int count = Sqflite.firstIntValue(await executor.rawQuery('SELECT COUNT(*) FROM $me WHERE $where')) ?? 0;
      if (count > 0) {
        FluentLog.issue(
          FluentIssueKind.danglingReferences,
          '$count row(s) of "$tableName" reference ${link.isReference ? link.target.tableName : link.owner.tableName} rows that do not exist ("${link.name}" is RESTRICT, so they were left alone).',
          table: tableName,
          database: dbName,
          subject: link.name,
          tag: '$tableName:cleanupOrphans',
          hint: 'Fix the rows yourself, or change the rule: FluentRelation(... onDelete: FluentOnDelete.setNull) clears the reference, '
              'FluentOnDelete.cascade deletes the rows.',
        );
      }
      return true;
    }

    try {
      // Owned children stored in this table whose owner is gone.
      for (final FluentRelationLink link in _incomingLinks) {
        if (link.isPolymorphic || !concerns(link.owner)) continue; // polymorphic: with the oneOf reference below
        final String where = await missing(link.foreignKeys, link.owner, link.referencedColumns);
        if (await restricted(link, where)) continue;
        await run(link.onDelete == FluentOnDelete.cascade ? 'DELETE FROM $me WHERE $where' : 'UPDATE $me SET ${clear(link.foreignKeys)} WHERE $where');
      }
      for (final FluentRelationLink link in _links) {
        if (link.type == FluentRelationType.oneOf) {
          // Polymorphic references to a model that is gone (cleared, or deleted when that side owns the rows).
          for (final MapEntry<String, FluentProvider> t in link.targets.entries) {
            if (!concerns(t.value)) continue;
            final bool owned = t.value._links.any((l) => l.isPolymorphic && identical(l.target, this) && l.typeColumn == link.typeColumn && l.onDelete == FluentOnDelete.cascade);
            final String where = await missing(link.columnsFor(t.key), t.value, t.value.keyColumnNames.toList(), only: '${link.typeColumn!.quotedIdentifier} = ${fluentSqlLiteral(t.key)}');
            if (!owned && await restricted(link, where)) continue;
            await run(owned || link.onDelete == FluentOnDelete.cascade ? 'DELETE FROM $me WHERE $where' : 'UPDATE $me SET ${clear([link.typeColumn!, ...link.foreignKeys])} WHERE $where');
          }
        } else if (link.isReference) {
          if (!concerns(link.target)) continue;
          // References from this table to a model that is gone.
          final String where = await missing(link.foreignKeys, link.target, link.referencedColumns);
          if (await restricted(link, where)) continue;
          await run(link.onDelete == FluentOnDelete.cascade ? 'DELETE FROM $me WHERE $where' : 'UPDATE $me SET ${clear(link.foreignKeys)} WHERE $where');
        } else if (link.isManyToMany && !link.isThrough) {
          if (pointingTo != null && !identical(pointingTo, this) && !identical(link.target, pointingTo)) continue;
          // (Rows of a link model are cleaned by that model's own relations.)
          final String table = link.linkTable!.quotedIdentifier;
          // Link rows to a quarantined owner or target stay (see above).
          String keptIn(List<String> quarantines, List<String> keys, List<String> columns) =>
              quarantines.isEmpty ? '' : ' AND NOT (${quarantines.map((q) => 'EXISTS (SELECT 1 FROM ${q.quotedIdentifier} q WHERE ${matches('q', keys, table, columns)})').join(' OR ')})';
          final List<String> ownerKeys = keyColumnNames.toList();
          final List<String> targetKeys = link.target.keyColumnNames.toList();
          final String ownerGone = 'NOT EXISTS (SELECT 1 FROM $me o WHERE ${matches('o', ownerKeys, table, link.linkOwnerColumns)})${keptIn(await quarantinesOf(this, ownerKeys), ownerKeys, link.linkOwnerColumns)}';
          final String targetGone =
              'NOT EXISTS (SELECT 1 FROM ${link.target.tableName.quotedIdentifier} t WHERE ${matches('t', targetKeys, table, link.linkTargetColumns)})${keptIn(await quarantinesOf(link.target, targetKeys), targetKeys, link.linkTargetColumns)}';
          await run('DELETE FROM $table WHERE ($ownerGone) OR ($targetGone)');
        }
      }
    } on DatabaseException catch (e, st) {
      // Logged by the maintenance that runs it.
      throw FluentSchemaException(
        'Cleaning dangling relation references of "$tableName" failed',
        modelName: modelType.toString(),
        hint: 'The data itself is unchanged. Check that the relation columns exist (restart applies pending schema changes).',
        cause: e,
        stackTrace: st,
      );
    }
  }
}
