// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../../fluent_provider.dart';

/// How [link] stores its data, kept in the owner's schema snapshot ([FluentTableSnapshot.relations]) to notice when a
/// relation changes its kind between app versions: `link|<table>|<owner columns>|<target columns>`,
/// `owned|<child table>|<reference columns>`, `ref|<reference columns>`, `poly|<type column>|<reference columns>`
/// (a `oneOf` or an owned list through one) or `through|<link model table>`.
String _storageOf(FluentRelationLink link) => link.isThrough
    ? 'through|${link.linkTable}'
    : link.isPolymorphic
    ? 'poly|${link.typeColumn}|${link.foreignKeys.join(',')}'
    : switch (link.type) {
  FluentRelationType.manyToMany => 'link|${link.linkTable}|${link.linkOwnerColumns.join(',')}|${link.linkTargetColumns.join(',')}',
  FluentRelationType.many || FluentRelationType.oneOwned => 'owned|${link.target.tableName}|${link.foreignKeys.join(',')}',
  _ => 'ref|${link.foreignKeys.join(',')}',
};

/// Keeps relation data when a relation changes how it is stored (e.g. `auto` decided `manyToMany` before and `many`
/// now, because the other side got a back-reference). Runs in the schema transaction, [before] holds the snapshots
/// of the last start:
///
/// * `beforeTables: true` (before the tables are synchronized, while the old reference column still exists):
///   a list owned through a reference column became many-to-many → the references are copied into the link table.
/// * `beforeTables: false` (after, when the new reference column exists): many-to-many became an owned list →
///   the links are copied into the reference column, unless a child is linked to several owners (then nothing moves
///   and a warning says why). A reference (`one`) and an owned child (`oneOwned` / `many`) swapped the table that
///   stores the key → the keys are copied to the other table (from the old column, or its archive), unless a row is
///   referenced several times (both sides of a one-to-one pair describe one move, made once). Link tables no
///   relation uses any more are reported (`unusedLinkTable`, kept with their data).
///
/// Every move is reported (`relationDataMoved`) and recorded in [changes]; composite keys move column by column (the
/// columns pair up by position). A child shared by several owners is never moved. Any other change of storage leaves the data where it was and is reported
/// (`relationChanged`).
Future<void> fluentMigrateRelations(
  Transaction txn,
  Iterable<FluentProvider> providers,
  Map<String, FluentTableSnapshot> before, {
  required bool beforeTables,
  List<FluentSchemaChange>? changes,
}) async {
  // `<table>.<column>` written in this pass: the two sides of a one-to-one pair describe the same move.
  final Set<String> movedInto = {};
  for (final FluentProvider p in providers) {
    final Map<String, String> previous = before[p.tableName]?.relations ?? const {};
    if (previous.isEmpty) continue;
    for (final FluentRelationLink link in p._links) {
      if (link.isThrough) continue; // the link model's own table
      final String? stored = previous[link.name];
      if (stored == null || stored == _storageOf(link)) continue;
      final List<String> old = stored.split('|');
      final String was = old.first;
      final int? moved;
      if (link.isManyToMany && was == 'owned') {
        if (!beforeTables) continue;
        moved = await p._ownedToLinks(txn, link, childTable: old[1], references: old[2].split(','));
      } else if (link.isOwned && was == 'link') {
        if (beforeTables) continue;
        moved = await p._linksToOwned(txn, link, linkTable: old[1], ownerColumns: old[2].split(','), targetColumns: old[3].split(','));
      } else if (link.isOwned && !link.isPolymorphic && was == 'ref') {
        if (beforeTables || !movedInto.add('${link.target.tableName}.${link.foreignKeys.join(',')}')) continue;
        moved = await p._referenceToOwned(txn, link, references: old[1].split(','));
      } else if (link.isReference && was == 'owned') {
        if (beforeTables || !movedInto.add('${p.tableName}.${link.foreignKeys.join(',')}')) continue;
        moved = await p._ownedToReference(txn, link, childTable: old[1], references: old[2].split(','));
      } else {
        // Same link table (synchronized in place) or the same polymorphic columns: the data stays usable.
        final bool kept = (was == 'link' && link.isManyToMany && old[1] == link.linkTable) || (was == 'poly' && link.isPolymorphic && old[1] == link.typeColumn);
        if (!beforeTables && !kept) p._notMoved(link, 'it was stored as "$stored" and is "${_storageOf(link)}" now');
        continue;
      }
      if (moved != null) {
        changes?.add(
          FluentSchemaChange(kind: FluentSchemaChangeKind.moveRelationData, table: p.tableName, subject: link.name, description: 'copied $moved link(s) of "${link.name}" to its new storage (${link.type.name})'),
        );
      }
    }
  }
  if (beforeTables) return;

  final Set<String> used = {
    for (final FluentProvider p in providers)
      for (final FluentRelationLink l in p._links) if (l.isManyToMany) l.linkTable!,
  };
  final Set<String> reported = {};
  for (final FluentProvider p in providers) {
    for (final MapEntry<String, String> r in (before[p.tableName]?.relations ?? const <String, String>{}).entries) {
      final List<String> old = r.value.split('|');
      if (old.first != 'link' || used.contains(old[1]) || !reported.add(old[1])) continue;
      if (!await _tableExists(txn, old[1])) continue;
      final int rows = Sqflite.firstIntValue(await txn.rawQuery('SELECT COUNT(*) FROM ${old[1].quotedIdentifier}')) ?? 0;
      FluentLog.issue(
        FluentIssueKind.unusedLinkTable,
        'The link table "${old[1]}" of "${p.tableName}.${r.key}" is no longer used by any relation; it is kept with its $rows link(s).',
        table: p.tableName,
        database: p.dbName,
        subject: old[1],
        tag: '${p.tableName}:relations',
        hint: 'Drop it with a migration step once you no longer need the links.',
        code: "FluentDbMigration(id: 'drop_${old[1]}', rawSql: ['DROP TABLE IF EXISTS ${old[1]}']),",
      );
    }
  }
}

/// Before the schema of a database is compared: `auto` one-to-one pairs keep the table that stored their key on the
/// last start (see [FluentRelationLink.oneToOne]). When the graph built at init chose the other side (e.g. because an
/// unrelated relation was added), it is built again with the stored relation storage, so no key moves and no
/// reference is lost. Called through [FluentRelationSchema.keepOneToOneSides].
Future<void> _keepOneToOneSides(DatabaseExecutor db, Iterable<FluentProvider> providers) async {
  final List<FluentRelationLink> pairs = [
    for (final FluentProvider p in providers)
      for (final FluentRelationLink l in p._links) if (l.oneToOne) l,
  ];
  if (pairs.isEmpty || !await _tableExists(db, fluentSchemaTable)) return;
  final Map<String, Map<String, String>> stored = {
    for (final FluentTableSnapshot s in await readFluentSchemaSnapshots(db)) if (s.relations.isNotEmpty) s.table: Map<String, String>.of(s.relations),
  };
  // A 1.x database keeps them under the 1.x table name until the start renames it.
  for (final FluentProvider p in providers) {
    final String? old = _legacyNames[p]?.table;
    if (old != null && !stored.containsKey(p.tableName) && stored[old] != null) stored[p.tableName] = stored[old]!;
  }
  final bool switched = pairs.any((l) {
    final String? was = stored[l.owner.tableName]?[l.name];
    return was != null && was.split('|').first != _storageOf(l).split('|').first && !(l.decidedBy?.endsWith(_keptAsStored) ?? false);
  });
  final void Function(Map<String, Map<String, String>>)? rebuild = _graphRebuild[pairs.first.owner];
  if (!switched || rebuild == null) return;
  rebuild(stored);
  for (final FluentProvider p in providers) {
    p.refreshSchema();
  }
}

Future<bool> _tableExists(DatabaseExecutor executor, String table) async =>
    (await executor.rawQuery("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?", [table])).isNotEmpty;

Future<Set<String>> _columnsOnDisk(DatabaseExecutor executor, String table) async => {
  for (final Map<String, Object?> r in await executor.rawQuery('PRAGMA table_info(${table.quotedIdentifier})')) r['name']! as String,
};

/// The column holding the data of [column] of [table]: the column itself, or its newest archive
/// (`__fluent_removed_<column>_r<revision>`) once the model no longer has it; `null` when neither exists.
Future<String?> _sourceColumn(DatabaseExecutor executor, String table, String column) async {
  final Set<String> columns = await _columnsOnDisk(executor, table);
  if (columns.contains(column)) return column;
  String? newest;
  int revision = -1;
  for (final String c in columns) {
    final RegExpMatch? m = _archiveName.firstMatch(c);
    if (m == null || m.group(1) != column || int.parse(m.group(2)!) <= revision) continue;
    revision = int.parse(m.group(2)!);
    newest = c;
  }
  return newest;
}

/// Moving relation data between the ways it is stored (see [fluentMigrateRelations]).
extension _FluentRelationMigration<T extends FluentStorable> on FluentProvider<T> {
  /// Reports (`relationChanged`) that [link] changed its storage but its data stayed where it was ([why]).
  void _notMoved(FluentRelationLink link, String why) {
    FluentLog.issue(
      FluentIssueKind.relationChanged,
      '"$tableName.${link.name}" changed how it is stored ($why); the existing data was not moved.',
      table: tableName,
      database: dbName,
      subject: link.name,
      tag: '$tableName:relations',
      hint: 'Move the data with a migration step, or keep the earlier storage by declaring the relation as it was '
          '(kind, foreignKey, linkTable). Removed reference columns are archived, so the old values are still there.',
    );
  }

  /// A reference of this table (`<this>.<columns>` → target key) became an owned child (`<target>.<fk>` → this key):
  /// the number of keys copied, `null` when nothing could be moved. The columns pair up by position (composite keys).
  Future<int?> _referenceToOwned(Transaction txn, FluentRelationLink link, {required List<String> references}) async {
    if (!_movable(link, references, targetKey: link.target.keyColumnNames.length)) return null;
    final List<String> from = [];
    for (final String column in references) {
      final String? source = await _sourceColumn(txn, tableName, column);
      if (source == null) {
        _notMoved(link, 'the old column "$tableName.$column" is gone');
        return null;
      }
      from.add(source);
    }
    final String me = tableName.quotedIdentifier;
    final int shared = Sqflite.firstIntValue(await txn.rawQuery('SELECT COUNT(*) FROM (SELECT 1 FROM $me WHERE ${_notNull(from)} GROUP BY ${_list(from)} HAVING COUNT(*) > 1)')) ?? 0;
    if (shared > 0) {
      _notMoved(link, '$shared ${link.target.modelType} row(s) are referenced by several $modelType rows, but a child has one owner');
      return null;
    }
    final String child = link.target.tableName.quotedIdentifier;
    final List<String> childKey = link.target.keyColumnNames.toList();
    final List<String> fk = link.foreignKeys;
    final List<String> myKey = keyColumnNames.toList();
    final String match = _eq('o', from, child, childKey);
    await txn.execute(
      'UPDATE $child SET ${[for (int i = 0; i < fk.length; i++) '${fk[i].quotedIdentifier} = (SELECT o.${myKey[i].quotedIdentifier} FROM $me o WHERE $match)'].join(', ')} '
      'WHERE ${_allNull(fk)} AND EXISTS (SELECT 1 FROM $me o WHERE $match AND ${_notNull(from, 'o')})',
    );
    final int moved = Sqflite.firstIntValue(await txn.rawQuery('SELECT changes()')) ?? 0;
    FluentLog.issue(
      FluentIssueKind.relationDataMoved,
      '"$tableName.${link.name}" is stored in "${link.target.tableName}.${fk.join(', ')}" now; $moved key(s) were copied from '
          '"$tableName.${from.join(', ')}".',
      table: tableName,
      database: dbName,
      subject: link.name,
      tag: '$tableName:relations',
      hint: 'Nothing was lost. If $modelType should keep the key, declare the relation as one.',
      code: "FluentRelation.one<$modelType, ${link.target.modelType}>('${link.name}', (m) => m.${link.name}, foreignKey: '${references.join(',')}'),",
    );
    return moved;
  }

  /// An owned child (`<child>.<columns>` → this key) became a reference of this table (`<this>.<fk>` → child key):
  /// the number of keys copied, `null` when nothing could be moved.
  Future<int?> _ownedToReference(Transaction txn, FluentRelationLink link, {required String childTable, required List<String> references}) async {
    if (!_movable(link, references, targetKey: keyColumnNames.length)) return null;
    if (childTable != link.target.tableName) {
      _notMoved(link, 'it was stored in "$childTable"');
      return null;
    }
    final List<String> from = [];
    for (final String column in references) {
      final String? source = await _sourceColumn(txn, childTable, column);
      if (source == null) {
        _notMoved(link, 'the old column "$childTable.$column" is gone');
        return null;
      }
      from.add(source);
    }
    final String child = childTable.quotedIdentifier;
    final int shared = Sqflite.firstIntValue(await txn.rawQuery('SELECT COUNT(*) FROM (SELECT 1 FROM $child WHERE ${_notNull(from)} GROUP BY ${_list(from)} HAVING COUNT(*) > 1)')) ?? 0;
    if (shared > 0) {
      _notMoved(link, '$shared $modelType row(s) own several ${link.target.modelType} rows, but a reference holds one');
      return null;
    }
    final String me = tableName.quotedIdentifier;
    final List<String> key = keyColumnNames.toList();
    final List<String> childKey = link.target.keyColumnNames.toList();
    final List<String> fk = link.foreignKeys;
    final String match = _eq('c', from, me, key);
    await txn.execute(
      'UPDATE $me SET ${[for (int i = 0; i < fk.length; i++) '${fk[i].quotedIdentifier} = (SELECT c.${childKey[i].quotedIdentifier} FROM $child c WHERE $match)'].join(', ')} '
      'WHERE ${_allNull(fk)} AND EXISTS (SELECT 1 FROM $child c WHERE $match AND ${_notNull(from, 'c')})',
    );
    final int moved = Sqflite.firstIntValue(await txn.rawQuery('SELECT changes()')) ?? 0;
    FluentLog.issue(
      FluentIssueKind.relationDataMoved,
      '"$tableName.${link.name}" is stored in "$tableName.${fk.join(', ')}" now; $moved key(s) were copied from "$childTable.${from.join(', ')}".',
      table: tableName,
      database: dbName,
      subject: link.name,
      tag: '$tableName:relations',
      hint: 'Nothing was lost. If ${link.target.modelType} should keep the key, declare the relation as oneOwned.',
      code: "FluentRelation.oneOwned<$modelType, ${link.target.modelType}>('${link.name}', (m) => m.${link.name}, foreignKey: '${references.join(',')}'),",
    );
    return moved;
  }

  /// Whether [columns] (the old storage) match the keys they point to: one column per key column. [targetKey] is the
  /// number of key columns of the table the columns point to. Reported (`relationChanged`) when they do not.
  bool _movable(FluentRelationLink link, List<String> columns, {required int targetKey}) {
    if (columns.length == targetKey) return true;
    FluentLog.issue(
      FluentIssueKind.relationChanged,
      '"$tableName.${link.name}" changed how it is stored, but the old storage has ${columns.length} column(s) for a key of $targetKey; the existing data was not moved.',
      table: tableName,
      database: dbName,
      subject: link.name,
      tag: '$tableName:relations',
      hint: 'Move the data with a migration step, or keep the earlier kind of relation by declaring it.',
    );
    return false;
  }

  /// The number of links copied, `null` when nothing could be moved.
  Future<int?> _ownedToLinks(Transaction txn, FluentRelationLink link, {required String childTable, required List<String> references}) async {
    if (childTable != link.target.tableName) {
      _notMoved(link, 'it was stored in "$childTable"');
      return null;
    }
    if (!_movable(link, references, targetKey: keyColumnNames.length)) return null;
    final Set<String> onDisk = await _columnsOnDisk(txn, childTable);
    for (final String reference in references) {
      if (!onDisk.contains(reference)) {
        _notMoved(link, 'the old column "$childTable.$reference" is gone');
        return null;
      }
    }
    await _executeLogged(txn, _linkTableSql(link, link.linkTable!));
    final String child = childTable.quotedIdentifier;
    final List<String> key = link.target.keyColumnNames.toList();
    await txn.execute(
      'INSERT OR IGNORE INTO ${link.linkTable!.quotedIdentifier} (${_list([...link.linkOwnerColumns, ...link.linkTargetColumns])}) '
      'SELECT ${_list([...references, ...key])} FROM $child WHERE ${_notNull(references)}',
    );
    final int moved = Sqflite.firstIntValue(await txn.rawQuery('SELECT changes()')) ?? 0;
    FluentLog.issue(
      FluentIssueKind.relationDataMoved,
      '"$tableName.${link.name}" is many-to-many now; $moved link(s) were copied from "$childTable.${references.join(', ')}" into "${link.linkTable}".',
      table: tableName,
      database: dbName,
      subject: link.name,
      tag: '$tableName:relations',
      hint: 'Nothing was lost. If the relation should stay a list owned by $modelType, declare it as many.',
      code: "FluentRelation.many<$modelType, ${link.target.modelType}>('${link.name}', (m) => m.${link.name}),",
    );
    return moved;
  }

  /// The number of links copied, `null` when nothing could be moved. The old link table must match the keys it is
  /// copied into: one owner column per key column of this table, one target column per key column of the child, each
  /// with the type affinity of its key column (a key that changed type, e.g. INTEGER ids to TEXT uuids, would fill
  /// references that point nowhere). Any mismatch is reported (`relationChanged`) and nothing moves.
  Future<int?> _linksToOwned(Transaction txn, FluentRelationLink link, {required String linkTable, required List<String> ownerColumns, required List<String> targetColumns}) async {
    final List<FluentDbColumn> ownerKey = primaryKeyColumns;
    final List<FluentDbColumn> childKey = link.target.primaryKeyColumns;
    if (ownerColumns.length != ownerKey.length || targetColumns.length != childKey.length) {
      _notMoved(
        link,
        'the old link table "$linkTable" has ${ownerColumns.length} owner and ${targetColumns.length} target column(s) for keys of '
        '${ownerKey.length} and ${childKey.length} column(s)',
      );
      return null;
    }
    if (!await _tableExists(txn, linkTable)) {
      _notMoved(link, 'the old link table "$linkTable" is gone');
      return null;
    }
    final Map<String, String> declared = {
      for (final Map<String, Object?> c in await txn.rawQuery('PRAGMA table_info(${linkTable.quotedIdentifier})')) c['name']! as String: '${c['type'] ?? ''}',
    };
    final List<(String, FluentDbColumn)> pairs = [
      for (int i = 0; i < ownerColumns.length; i++) (ownerColumns[i], ownerKey[i]),
      for (int i = 0; i < targetColumns.length; i++) (targetColumns[i], childKey[i]),
    ];
    for (final (String column, FluentDbColumn key) in pairs) {
      final String? type = declared[column];
      if (type == null) {
        _notMoved(link, 'the old column "$linkTable.$column" is gone');
        return null;
      }
      final String expected = key.type == FluentDbDataType.custom ? 'TEXT' : key.type.sql;
      if (_declaredAffinity(type) != _declaredAffinity(expected)) {
        _notMoved(link, 'the old column "$linkTable.$column" is $type, but the key "${key.name}" it is copied for is $expected');
        return null;
      }
    }
    final String links = linkTable.quotedIdentifier;
    final int shared = Sqflite.firstIntValue(await txn.rawQuery('SELECT COUNT(*) FROM (SELECT 1 FROM $links GROUP BY ${_list(targetColumns)} HAVING COUNT(*) > 1)')) ?? 0;
    if (shared > 0) {
      FluentLog.issue(
        FluentIssueKind.relationChanged,
        '"$tableName.${link.name}" is a list owned by $modelType now, but $shared ${link.target.modelType} row(s) are linked to several owners; '
            'nothing was moved, the links stay in "$linkTable".',
        table: tableName,
        database: dbName,
        subject: link.name,
        tag: '$tableName:relations',
        hint: 'Keep the relation many-to-many by declaring it, or move the links yourself with a migration step.',
        code: "FluentRelation.manyToMany<$modelType, ${link.target.modelType}>('${link.name}', (m) => m.${link.name}, linkTable: '$linkTable'),",
      );
      return null;
    }
    final String child = link.target.tableName.quotedIdentifier;
    final List<String> key = link.target.keyColumnNames.toList();
    final List<String> fk = link.foreignKeys;
    final String match = _eq('l', targetColumns, child, key);
    // A child may already hold a reference that disagrees with the link table. Moving it would silently move the child
    // between owners, so the existing reference is kept (the fill below only touches NULL references) and the
    // conflicts are reported; the link table keeps the other owner, as nothing is deleted.
    final int conflicts = Sqflite.firstIntValue(
          await txn.rawQuery(
            'SELECT COUNT(*) FROM $child WHERE ${_notNull(fk, child)} AND EXISTS (SELECT 1 FROM $links l WHERE $match AND NOT (${_eq('l', ownerColumns, child, fk)}))',
          ),
        ) ??
        0;
    if (conflicts > 0) {
      FluentLog.issue(
        FluentIssueKind.relationChanged,
        '"$tableName.${link.name}" is a list owned by $modelType now, but $conflicts ${link.target.modelType} row(s) already point to another owner in '
            '"${link.target.tableName}.${fk.join(', ')}" than "$linkTable" says; their reference was kept.',
        table: tableName,
        database: dbName,
        subject: link.name,
        tag: '$tableName:relations',
        hint: 'Check these rows: "$linkTable" is kept with the other owner. Set "${link.target.tableName}.${fk.join(', ')}" yourself in a migration step to choose.',
      );
    }
    await txn.execute(
      'UPDATE $child SET ${[for (int i = 0; i < fk.length; i++) '${fk[i].quotedIdentifier} = (SELECT l.${ownerColumns[i].quotedIdentifier} FROM $links l WHERE $match)'].join(', ')} '
      'WHERE ${_allNull(fk, child)} AND EXISTS (SELECT 1 FROM $links l WHERE $match)',
    );
    final int moved = Sqflite.firstIntValue(await txn.rawQuery('SELECT changes()')) ?? 0;
    FluentLog.issue(
      FluentIssueKind.relationDataMoved,
      '"$tableName.${link.name}" is a list owned by $modelType now; $moved link(s) were copied from "$linkTable" into '
          '"${link.target.tableName}.${fk.join(', ')}".',
      table: tableName,
      database: dbName,
      subject: link.name,
      tag: '$tableName:relations',
      hint: 'Nothing was lost: "$linkTable" is kept. If the relation should stay many-to-many, declare it.',
      code: "FluentRelation.manyToMany<$modelType, ${link.target.modelType}>('${link.name}', (m) => m.${link.name}),",
    );
    return moved;
  }
}

/// The type affinity SQLite gives a column declared as [type] (the rules of "Determination Of Column Affinity").
String _declaredAffinity(String type) {
  final String t = type.toUpperCase();
  if (t.contains('INT')) return 'INTEGER';
  if (t.contains('CHAR') || t.contains('CLOB') || t.contains('TEXT')) return 'TEXT';
  if (t.isEmpty || t.contains('BLOB')) return 'BLOB';
  if (t.contains('REAL') || t.contains('FLOA') || t.contains('DOUB')) return 'REAL';
  return 'NUMERIC';
}

/// `"a", "b"` of [columns].
String _list(List<String> columns) => columns.map((c) => c.quotedIdentifier).join(', ');

/// Every column of [columns] is set (a reference with a NULL part points nowhere).
String _notNull(List<String> columns, [String? alias]) => columns.map((c) => '${alias == null ? '' : '$alias.'}${c.quotedIdentifier} IS NOT NULL').join(' AND ');

/// Every column of [columns] is NULL: a reference nobody set yet (the only one a move may fill).
String _allNull(List<String> columns, [String? alias]) => columns.map((c) => '${alias == null ? '' : '$alias.'}${c.quotedIdentifier} IS NULL').join(' AND ');

/// `a.x = b.y AND …` of the columns paired by position.
String _eq(String a, List<String> aColumns, String b, List<String> bColumns) => [for (int i = 0; i < aColumns.length; i++) '$a.${aColumns[i].quotedIdentifier} = $b.${bColumns[i].quotedIdentifier}'].join(' AND ');
