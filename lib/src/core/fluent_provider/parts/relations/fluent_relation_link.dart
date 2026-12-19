// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../../fluent_provider.dart';

// Owns `FluentRelationLink` (one resolved relation) and the helpers for key tuples, filters and column names.

/// A declared [FluentRelation] after initialization: which provider it points to, which type it resolved to
/// and which columns / link table actually store it.
///
/// Built once per `FluentDb.init` by [buildFluentRelationGraph]; the user's declaration is never mutated.
class FluentRelationLink {
  FluentRelationLink._({
    required this.relation,
    required this.type,
    required this.owner,
    required this.target,
    required this.onDelete,
    this.foreignKeys = const [],
    this.referencedColumns = const [],
    this.linkTable,
    this.linkOwnerColumns = const [],
    this.linkTargetColumns = const [],
    this.decidedBy,
    this.linkModel,
    this.typeColumn,
    this.typeValue,
    this.targets = const {},
    this.targetColumns = const {},
    this.found = false,
    this.via,
    this.oneToOne = false,
  });

  /// The user's declaration.
  final FluentRelation relation;

  /// The resolved type (never [FluentRelationType.auto]).
  final FluentRelationType type;

  /// Provider that declares the relation.
  final FluentProvider owner;

  /// Provider of the related model.
  final FluentProvider target;

  /// Reference columns: on [owner] for [FluentRelationType.one], on [target] for owned children,
  /// empty for [FluentRelationType.manyToMany]. Several columns for a composite key.
  final List<String> foreignKeys;

  /// The key columns [foreignKeys] point to, in the same order (target key for `one`, owner key for owned).
  final List<String> referencedColumns;

  /// Delete rule of the reference column (or of both link table columns).
  final FluentOnDelete onDelete;

  /// Link table of a many-to-many relation.
  final String? linkTable;

  /// Link table columns pointing to the key of [owner].
  final List<String> linkOwnerColumns;

  /// Link table columns pointing to the key of [target].
  final List<String> linkTargetColumns;

  /// The reference column (columns joined with ", " for a composite key), `null` for many-to-many.
  String? get foreignKey => foreignKeys.isEmpty ? null : foreignKeys.join(', ');

  /// The link table column(s) pointing to [owner].
  String? get linkOwnerColumn => linkOwnerColumns.isEmpty ? null : linkOwnerColumns.join(', ');

  /// The link table column(s) pointing to [target].
  String? get linkTargetColumn => linkTargetColumns.isEmpty ? null : linkTargetColumns.join(', ');

  /// Reference column values for the key [id] of the referenced row (plain value or [FluentKey]).
  ///
  /// A `oneOf` reference has no single referenced table (its columns depend on the chosen type): use [columnsFor]
  /// with the table's own key. Calling this on one throws a [FluentRelationException].
  Map<String, Object?> referenceValues(Object? id) {
    if (type == FluentRelationType.oneOf) {
      throw FluentRelationException(
        '"$name" of ${owner.modelType} is a oneOf reference: its columns depend on the referenced table, so one key cannot fill them.',
        hint: 'Read the columns of one table with columnsFor(tableName) and the key of that table\'s model.',
      );
    }
    return {..._zipKey(foreignKeys, referencedColumns, id), if (typeValue != null) typeColumn!: typeValue};
  }

  /// Link table owner column values for the owner key [id].
  Map<String, Object?> linkOwnerValues(Object? id) => _zipKey(linkOwnerColumns, owner.keyColumnNames.toList(), id);

  /// Link table target column values for the target key [id].
  Map<String, Object?> linkTargetValues(Object? id) => _zipKey(linkTargetColumns, target.keyColumnNames.toList(), id);

  /// For `auto` relations: why this type was chosen.
  final String? decidedBy;

  /// For [FluentRelation.through]: the provider of the link model; its table is [linkTable].
  final FluentProvider? linkModel;

  /// For [FluentRelationType.oneOf] and the owned lists that point back through one: the column holding the table of
  /// the referenced model (`target_type`). [foreignKeys] holds the key column (`target_id`).
  final String? typeColumn;

  /// For an owned list through a `oneOf` reference: the value of [typeColumn] that means the owner's table.
  final String? typeValue;

  /// For [FluentRelationType.oneOf]: the value of [typeColumn] (the table name) → the provider of that table.
  final Map<String, FluentProvider> targets;

  /// For [FluentRelationType.oneOf]: the value of [typeColumn] → the reference columns of that table's key, in key
  /// order (`target_id`, or `target_user_id`, `target_day` for a composite key). [foreignKeys] holds them all.
  final Map<String, List<String>> targetColumns;

  /// Whether the relation was found in `buildJson` instead of declared (its value is read from `buildJson`).
  final bool found;

  /// For an owned list through a `oneOf`: the name of that `oneOf` relation of [target].
  final String? via;

  /// Whether `auto` decided this side of a one-to-one pair (both models hold a single model of the other): which
  /// table stores the key stays as it was stored before (see [FluentRelationSchema.keepOneToOneSides]).
  final bool oneToOne;

  /// For [FluentRelationType.oneOf]: the reference columns used for the referenced [table].
  List<String> columnsFor(String table) => targetColumns[table] ?? const [];

  /// Whether the reference is polymorphic (a `oneOf`, or an owned list through one): checked by the library, not by
  /// SQLite.
  bool get isPolymorphic => typeColumn != null;

  /// The owned list through a `oneOf`: only children whose [typeColumn] names the owner's table.
  FluentFilter get typeFilter => typeValue == null ? FluentFilter.empty : FluentFilter.eq(typeColumn!.quotedIdentifier, typeValue);

  /// [typeFilter] as SQL on the alias [alias] (`AND c."target_type" = 'posts'`), empty for other links.
  String typeCondition(String alias) => typeValue == null ? '' : ' AND $alias.${typeColumn!.quotedIdentifier} = ${fluentSqlLiteral(typeValue)}';

  /// Whether the links are rows of a model of their own ([FluentRelation.through]): read-only through this relation.
  bool get isThrough => linkModel != null;

  /// The link table as a SQL `FROM` source: the table, or for [isThrough] only its visible rows (not in the trash,
  /// not expired).
  String get linkSource {
    final String table = linkTable!.quotedIdentifier;
    final FluentProvider? model = linkModel;
    if (model == null) return table;
    final FluentFilter visible = model._visibility(deletedOnly: false, includeDeleted: relation.includeDeleted);
    if (visible.whereArgs.isNotEmpty) return table;
    // Only the key columns, also without a visibility rule: the link model's own columns (a role, expiry, timestamps)
    // would clash with the target's in joins and in the relation's where / orderBy.
    final String columns = [...linkOwnerColumns, ...linkTargetColumns].map((c) => c.quotedIdentifier).join(', ');
    return '(SELECT $columns FROM $table${visible.whereClause.isEmpty ? '' : ' WHERE ${visible.whereClause}'})';
  }

  /// Relation name.
  String get name => relation.name;

  /// Whether the relation holds a list.
  bool get isList => type.isList;

  /// Whether the reference column lives on the owner table.
  bool get isReference => type == FluentRelationType.one;

  /// Whether the related rows are owned children (reference column on the target table).
  bool get isOwned => type == FluentRelationType.many || type == FluentRelationType.oneOwned;

  /// Whether the relation uses a link table.
  bool get isManyToMany => type == FluentRelationType.manyToMany;

  /// One-line description for the debug relation tree.
  String describe() {
    final String how = switch (type) {
      FluentRelationType.one => '$name → ${target.tableName} (${owner.tableName}.$foreignKey, on delete ${onDelete.name})',
      FluentRelationType.oneOwned => '$name ← ${target.tableName}.$foreignKey${_typeNote()} (one owned, on delete ${onDelete.name})',
      FluentRelationType.many => '$name ← ${target.tableName}.$foreignKey${_typeNote()} (list, on delete ${onDelete.name})',
      FluentRelationType.oneOf => '$name → one of ${targets.keys.join(' | ')} (${owner.tableName}.$typeColumn, $foreignKey, on delete ${onDelete.name})',
      FluentRelationType.manyToMany => '$name ↔ ${target.tableName} ${isThrough ? 'through ${linkModel!.modelType}' : 'via'} $linkTable($linkOwnerColumn, $linkTargetColumn)',
      FluentRelationType.auto => '$name (unresolved)',
    };
    return decidedBy == null ? how : '$how  [auto: $decidedBy]';
  }

  String _typeNote() => typeValue == null ? '' : ' where $typeColumn = $typeValue';

  /// This link with the delete rule [rule] (see [_resolveSharedDeleteRules]).
  FluentRelationLink _withOnDelete(FluentOnDelete rule) => FluentRelationLink._(
    relation: relation,
    type: type,
    owner: owner,
    target: target,
    onDelete: rule,
    foreignKeys: foreignKeys,
    referencedColumns: referencedColumns,
    linkTable: linkTable,
    linkOwnerColumns: linkOwnerColumns,
    linkTargetColumns: linkTargetColumns,
    decidedBy: decidedBy,
    linkModel: linkModel,
    typeColumn: typeColumn,
    typeValue: typeValue,
    targets: targets,
    targetColumns: targetColumns,
    found: found,
    via: via,
    oneToOne: oneToOne,
  );

  @override
  String toString() => 'FluentRelationLink(${owner.tableName}.${describe()})';
}

/// [columns] → the part of [id] for the key column at the same place of [keyColumns]. `null` clears every column; a
/// plain value for a composite key is refused (it would fill one column and leave the others NULL).
Map<String, Object?> _zipKey(List<String> columns, List<String> keyColumns, Object? id) {
  if (columns.length == 1) return {columns.first: id is FluentKey ? id[keyColumns.first] : id};
  if (id != null && id is! FluentKey) throw _compositeKeyNeeded(keyColumns, id);
  return {for (int i = 0; i < columns.length; i++) columns[i]: id is FluentKey ? id[keyColumns[i]] : null};
}

FluentArgumentException _compositeKeyNeeded(List<String> keyColumns, Object id) => FluentArgumentException(
  'id',
  'the key ($id) refers to a table with the composite key (${keyColumns.join(', ')}); a single value cannot fill it.',
  hint: 'Pass a FluentKey: FluentKey({${keyColumns.map((k) => "'$k': ...").join(', ')}}), or the model\'s own .key.',
);

/// The values of [columns] in [row] as a key: the plain value for one column, a [FluentKey] otherwise
/// (keyed by [keyColumns], so it compares equal to the referenced row's own key). `null` when any part is missing.
Object? _rowTuple(Map<String, dynamic> row, List<String> columns, List<String> keyColumns) {
  if (columns.length == 1) return row[columns.first];
  final Map<String, Object?> values = {};
  for (int i = 0; i < columns.length; i++) {
    final Object? v = row[columns[i]];
    if (v == null) return null;
    values[keyColumns[i]] = v;
  }
  return FluentKey(values);
}

/// A stable map key for a plain id or a [FluentKey]: the values in key column order joined by `\u0001` (the relation
/// reader builds the same text from link rows).
String _tupleKey(Object? id) => id is FluentKey ? id.values.values.map((v) => '$v').join('\u0001') : '$id';

/// `"column" = value` on a value that is already stored (read from a row, or converted with `_storedId`): no converter
/// of the column is applied again. `null` gives `IS NULL`.
FluentFilter _storedEq(String column, Object? value) => value == null ? FluentFilter.isNull(column.quotedIdentifier) : FluentFilter('${column.quotedIdentifier} = ?', [value]);

/// `"column" IN (...)` on values that are already stored (see [_storedEq]).
FluentFilter _storedIn(String column, List<Object> values) => values.isEmpty ? const FluentFilter('1 = 0') : FluentFilter('${column.quotedIdentifier} IN (${List.filled(values.length, '?').join(', ')})', values);

/// `"column" IN (...)` on Dart values the column converts (like [FluentFilter.inList], but always bound arguments:
/// internal key lists are chunked by their callers, never moved to a temporary table).
FluentFilter _dartIn(String column, List<Object> values) => values.isEmpty
    ? const FluentFilter('1 = 0')
    : FluentFilter('${column.quotedIdentifier} IN (${List.filled(values.length, '?').join(', ')})', FluentFilterArgs(values, List<String?>.filled(values.length, column)));

/// A filter matching rows whose [columns] equal one of [ids] (plain values or [FluentKey]s keyed by [keyColumns]).
/// `null` ids match nothing (a missing key refers to no row) and are left out. [stored]: the values are SQLite values
/// (read from rows, or from reference columns) and are used as they are; otherwise they are Dart values that the
/// columns convert like on save.
FluentFilter _tupleFilter(List<String> columns, List<String> keyColumns, List<Object?> ids, {bool stored = false}) {
  if (columns.length == 1) {
    final List<Object> values = [for (final Object? id in ids) if ((id is FluentKey ? id[keyColumns.first] : id) case final Object v) v];
    if (values.isEmpty) return const FluentFilter('1 = 0');
    return stored ? _storedIn(columns.first, values) : _dartIn(columns.first, values);
  }
  final List<FluentKey> keys = [
    for (final Object? id in ids)
      if (id is FluentKey) id else if (id != null) throw _compositeKeyNeeded(keyColumns, id),
  ];
  if (keys.isEmpty) return const FluentFilter('1 = 0');
  // One flat `(a = ? AND b = ?) OR ...`, like `keysFilter`: nesting `and` / `or` per key deepens the parentheses with every
  // key, and Android's SQLite parser overflows its stack ("parser stack overflow") at a few hundred keys.
  final List<String> parts = [];
  final List<Object?> values = [];
  final List<String?> valueColumns = [];
  for (final FluentKey id in keys) {
    final List<String> terms = [];
    for (int i = 0; i < columns.length; i++) {
      final Object? value = id[keyColumns[i]];
      if (value == null) {
        terms.add('${columns[i].quotedIdentifier} IS NULL');
      } else {
        terms.add('${columns[i].quotedIdentifier} = ?');
        values.add(value);
        valueColumns.add(stored ? null : columns[i]);
      }
    }
    parts.add('(${terms.join(' AND ')})');
  }
  return FluentFilter(parts.join(' OR '), FluentFilterArgs(values, valueColumns));
}

/// Reference column names for a relation [name] pointing to [keyColumns]: `<name>_id` for a simple key,
/// `<name>_<key column>` for a composite key. An explicit / detected single column wins for simple keys.
List<String> _referenceColumnNames(String name, List<String> keyColumns, {String? explicit}) {
  if (keyColumns.length == 1) return [explicit ?? '${FluentUtils.toSnakeCase(name)}_id'];
  return [for (final String k in keyColumns) '${FluentUtils.toSnakeCase(name)}_$k'];
}

/// The default reference columns of an owned list, named like its owner (`Article` → `article_id`).
List<String> _ownerNamedColumns(FluentProvider owner, List<String> ownerKeys) {
  if (ownerKeys.length == 1) return [_fluentModelKey(owner.modelType)];
  final String prefix = _fluentModelKey(owner.modelType).replaceAll(RegExp(r'_id$'), '');
  return [for (final String k in ownerKeys) '${prefix}_$k'];
}

/// `Person` → `person_id`, `ArticleModel` → `article_id`.
String _fluentModelKey(Type type) {
  String name = type.toString();
  final int generic = name.indexOf('<');
  if (generic > 0) name = name.substring(0, generic);
  if (name.endsWith('Model') && name.length > 5) name = name.substring(0, name.length - 5);
  return '${FluentUtils.toSnakeCase(name)}_id';
}
