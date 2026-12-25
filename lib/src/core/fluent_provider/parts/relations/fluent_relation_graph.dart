// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../../fluent_provider.dart';

/// One validated declaration while the graph is being built.
class _Declaration {
  _Declaration(this.owner, this.relation, this.target) : type = relation.type, shapeIsList = _shape(relation, owner);

  final FluentProvider owner;
  final FluentRelation relation;
  final FluentProvider target;

  /// Declared type, replaced by the resolved one for `auto`.
  FluentRelationType type;

  /// List (`true`), single (`false`) or unknown (`null`), from the select function.
  final bool? shapeIsList;

  /// Reference column found by `auto` (e.g. an existing `person_id`), if any.
  String? foreignKey;

  /// Why `auto` chose [type].
  String? decidedBy;

  /// Delete rule chosen by `auto` (the declaration's own `onDelete` wins).
  FluentOnDelete? onDelete;

  /// Found in `buildJson` instead of declared.
  bool found = false;

  /// For [FluentRelation.through]: the provider of the link model.
  FluentProvider? linkModel;

  /// For [FluentRelation.oneOf]: table name → provider of every type the reference may point to.
  Map<String, FluentProvider> targets = const {};

  /// For an owned list found automatically: the `oneOf` relation of the target that points back.
  String? via;

  /// Decided by `auto` as one side of a one-to-one pair.
  bool oneToOne = false;

  bool get isAuto => relation.type == FluentRelationType.auto;

  /// Whether this side holds a list (resolved type, or the shape for unresolved autos).
  bool? get holdsList => isAuto && type == FluentRelationType.auto ? shapeIsList : type.isList;

  static bool? _shape(FluentRelation relation, FluentProvider owner) {
    final bool? byType = relation.selectsList;
    if (byType != null) return byType;
    try {
      final Object? sample = relation.selectFrom(owner.modelSample);
      if (sample is Iterable) return true;
      if (sample is FluentStorable) return false;
    } catch (_) {
      // The sample cannot answer; the shape stays unknown.
    }
    return null;
  }
}

/// Resolves the declared relations of all [providers] of one database into [FluentRelationLink]s.
///
/// 1. **Collect:** every declaration is validated (problems → warning with a hint, the relation is skipped).
/// 2. **Decide:** `auto` relations are resolved with the full picture of the database
///    (see [FluentRelationType.auto]); [autoFallback] is used for lists without any signal.
/// 3. **Build:** reference columns, link tables and delete rules (one rule per shared reference column, see
///    [_resolveSharedDeleteRules]), then `through` links; the tree is written to the debug log. The `autoRelations`
///    hint is not published here but by [FluentRelationSchema.keepOneToOneSides], once the final graph is known.
///
/// [storedRelations] (table → relation name → storage, as kept in [FluentTableSnapshot.relations]) keeps the side
/// that stores the key of an `auto` one-to-one pair as it was stored before
/// (see [FluentRelationSchema.keepOneToOneSides]).
void buildFluentRelationGraph(
  Iterable<FluentProvider> providers, {
  required bool foreignKeysEnabled,
  FluentRelationType autoFallback = FluentRelationType.manyToMany,
  bool indexReferences = true,
  bool autoRelations = true,
  Map<String, Map<String, String>> storedRelations = const {},
}) {
  final List<FluentProvider> all = providers.toList(growable: false);
  void build() => _buildFluentRelationGraph(
    all,
    foreignKeysEnabled: foreignKeysEnabled,
    autoFallback: autoFallback,
    indexReferences: indexReferences,
    autoRelations: autoRelations,
    storedRelations: storedRelations,
  );
  // The same graph with the 1.x naming rule tells which tables / columns a 1.x database stored under other names.
  final Map<FluentProvider, _FluentGraphShape>? legacy = _legacyGraph(all, build);
  build();
  _recordLegacyNames(all, legacy);
}

void _buildFluentRelationGraph(
  List<FluentProvider> all, {
  required bool foreignKeysEnabled,
  required FluentRelationType autoFallback,
  required bool indexReferences,
  required bool autoRelations,
  required Map<String, Map<String, String>> storedRelations,
}) {
  void rebuild(Map<String, Map<String, String>> stored) => buildFluentRelationGraph(
    all,
    foreignKeysEnabled: foreignKeysEnabled,
    autoFallback: autoFallback,
    indexReferences: indexReferences,
    autoRelations: autoRelations,
    storedRelations: stored,
  );
  final Map<Type, List<FluentProvider>> byModel = {};
  for (final FluentProvider p in all) {
    byModel.putIfAbsent(p.modelType, () => []).add(p);
  }

  for (final FluentProvider p in all) {
    p._links = <FluentRelationLink>[];
    p._incomingLinks = <FluentRelationLink>[];
    p._foreignKeysEnforced = foreignKeysEnabled;
    p._indexReferences = p._tableConfig.indexReferences ?? indexReferences;
    p._relationPeers = const [];
    _graphRebuild[p] = rebuild;
  }

  void skip(FluentProvider owner, FluentRelation r, String why, String hint) {
    FluentLog.issue(FluentIssueKind.relationDeclaration, 'Relation "${r.name}" of "${owner.tableName}" skipped: $why', table: owner.tableName, tag: 'FluentRelations', hint: hint);
  }

  // ---- 1. Collect -------------------------------------------------------------------------------------
  final List<_Declaration> declarations = [];
  for (final FluentProvider owner in all) {
    final FluentStorable sample = owner.modelSample;
    final Set<String> names = {};

    for (final FluentRelation r in sample is FluentRelations ? sample.relations : const <FluentRelation>[]) {
      final String example = 'FluentRelation.${r.type.name}<${owner.modelType}, Post>("${r.name}", ...)';

      if (r.name.trim().isEmpty) {
        skip(owner, r, 'the name is empty.', 'Give every relation a name, e.g. $example.');
        continue;
      }
      if (!names.add(r.name)) {
        skip(owner, r, 'the name is used twice.', 'Every relation of ${owner.modelType} needs a unique name, e.g. "author" and "editor".');
        continue;
      }
      if (r.parentType != owner.modelType && r.parentType != FluentStorable) {
        skip(owner, r, 'it is declared for ${r.parentType}, not for ${owner.modelType}.', 'Declare it as FluentRelation<${owner.modelType}, ${r.childType}>.');
        continue;
      }
      if (r.type == FluentRelationType.oneOf) {
        final _Declaration? d = _oneOfDeclaration(owner, r, byModel, skip);
        if (d != null) declarations.add(d);
        continue;
      }
      if (r.childType == FluentStorable || r.childType == dynamic) {
        skip(owner, r, 'the related model type is unknown.', 'Pass both generic types: $example.');
        continue;
      }
      final List<FluentProvider> targets = byModel[r.childType] ?? const [];
      if (targets.isEmpty) {
        _refuseOtherSpace(owner, r, r.childType);
        skip(owner, r, 'no provider for ${r.childType} in this database.', 'Add the provider of ${r.childType} to the same FluentGroup as ${owner.runtimeType}.');
        continue;
      }
      if (targets.length > 1) {
        skip(
          owner,
          r,
          '${r.childType} is stored in several tables (${targets.map((p) => p.tableName).join(', ')}), the relation cannot choose one.',
          'Give each table its own model type (e.g. class ArchivedNote extends Note), so the relation names exactly one table.',
        );
        continue;
      }
      final FluentProvider target = targets.single;
      final _Declaration d = _Declaration(owner, r, target);
      if (r.linkModel != null) {
        final List<FluentProvider> vias = byModel[r.linkModel] ?? const [];
        if (vias.length != 1) {
          if (vias.isEmpty) _refuseOtherSpace(owner, r, r.linkModel!);
          skip(
            owner,
            r,
            vias.isEmpty ? 'no provider for the link model ${r.linkModel} in this database.' : 'the link model ${r.linkModel} is stored in several tables.',
            vias.isEmpty ? 'Add the provider of ${r.linkModel} to the same FluentGroup as ${owner.runtimeType}.' : 'Give each table its own model type.',
          );
          continue;
        }
        d.linkModel = vias.single;
      }
      if (!d.isAuto && d.shapeIsList != null && d.shapeIsList != r.type.isList) {
        FluentLog.issue(
          FluentIssueKind.relationDeclaration,
          'Relation "${r.name}" of "${owner.tableName}" is declared as ${r.type.name}, but its select returns ${d.shapeIsList! ? 'a list' : 'a single model'}.',
          table: owner.tableName,
          tag: 'FluentRelations',
          hint: d.shapeIsList!
              ? 'For a list use FluentRelation.many / manyToMany (or auto).'
              : 'For a single model use FluentRelation.one / oneOwned (or auto).',
        );
      }
      declarations.add(d);
    }

    _findRelations(owner, sample, names, all, declarations, add: owner._tableConfig.autoRelations ?? autoRelations);
  }

  // ---- 2. Decide auto relations ------------------------------------------------------------------------
  final Map<FluentProvider, Set<String>> columnsCache = Map.identity();
  Set<String> columnsOf(FluentProvider p) => columnsCache[p] ??= {for (final FluentDbColumn c in p.modelSample.tableSchema) c.name};

  for (final _Declaration d in declarations) {
    if (d.isAuto) _decideAuto(d, declarations, columnsOf, autoFallback, storedRelations);
  }

  // ---- 3. Build links -----------------------------------------------------------------------------------
  for (final _Declaration d in declarations) {
    if (d.linkModel != null) continue; // after the links of the link models (see _throughLink)
    final FluentProvider owner = d.owner;
    final FluentProvider target = d.target;
    final FluentRelation r = d.relation;

    final List<String> ownerKeys = [for (final FluentDbColumn c in owner.modelSample.primaryKeys) c.name];
    final List<String> targetKeys = [for (final FluentDbColumn c in target.modelSample.primaryKeys) c.name];

    final FluentRelationLink link;
    final String? via = r.via ?? d.via;
    if (d.type == FluentRelationType.oneOf) {
      final Map<String, List<String>> columns = {for (final MapEntry<String, FluentProvider> t in d.targets.entries) t.key: _oneOfColumns(r.name, t.value)};
      link = FluentRelationLink._(
        relation: r,
        type: FluentRelationType.oneOf,
        owner: owner,
        target: target,
        targets: d.targets,
        targetColumns: columns,
        typeColumn: '${FluentUtils.toSnakeCase(r.name)}_type',
        foreignKeys: {for (final List<String> c in columns.values) ...c}.toList(),
        onDelete: r.onDelete ?? FluentOnDelete.setNull,
      );
      owner._links.add(link);
      continue;
    }
    if (via != null && (d.type == FluentRelationType.many || d.type == FluentRelationType.oneOwned)) {
      final _Declaration? back = declarations.where((b) => identical(b.owner, target) && b.relation.type == FluentRelationType.oneOf && b.relation.name == via).firstOrNull;
      if (back == null || !back.targets.values.any((p) => identical(p, owner))) {
        FluentLog.issue(
          FluentIssueKind.relationDeclaration,
          'Relation "${r.name}" of "${owner.tableName}" skipped: ${back == null ? '${target.modelType} has no oneOf relation "$via"' : '${target.modelType}.$via cannot point to ${owner.modelType}'}.',
          table: owner.tableName,
          database: owner.dbName,
          subject: r.name,
          tag: 'FluentRelations',
          hint: back == null
              ? "Declare it in ${target.modelType}: FluentRelation.oneOf<${target.modelType}>('$via', (m) => m.$via, types: [${owner.modelType}, ...])."
              : 'Add ${owner.modelType} to the types of ${target.modelType}.$via.',
        );
        continue;
      }
      link = FluentRelationLink._(
        relation: r,
        type: d.type,
        owner: owner,
        target: target,
        typeColumn: '${FluentUtils.toSnakeCase(via)}_type',
        typeValue: owner.tableName,
        foreignKeys: _oneOfColumns(via, owner),
        referencedColumns: ownerKeys,
        onDelete: r.onDelete ?? d.onDelete ?? FluentOnDelete.cascade,
        decidedBy: d.decidedBy,
        found: d.found,
        via: via,
      );
      owner._links.add(link);
      target._incomingLinks.add(link);
      continue;
    }
    switch (d.type) {
      case FluentRelationType.oneOf:
        continue; // built above
      case FluentRelationType.one:
        link = FluentRelationLink._(
          relation: r,
          type: d.type,
          owner: owner,
          target: target,
          foreignKeys: _referenceColumnNames(r.name, targetKeys, explicit: r.foreignKey ?? d.foreignKey),
          referencedColumns: targetKeys,
          onDelete: r.onDelete ?? FluentOnDelete.setNull,
          decidedBy: d.decidedBy,
          found: d.found,
          oneToOne: d.oneToOne,
        );

      case FluentRelationType.oneOwned:
      case FluentRelationType.many:
        final String? explicit = r.foreignKey ?? d.foreignKey;
        List<String>? fks = explicit != null && ownerKeys.length == 1 ? [explicit] : null;
        if (fks == null) {
          // Reuse the columns of a matching back-reference: Comment.article (one) ↔ Article.comments (many).
          final List<_Declaration> backRefs = [
            for (final _Declaration b in declarations)
              if (identical(b.owner, target) && identical(b.target, owner) && b.type == FluentRelationType.one && !identical(b, d)) b,
          ];
          final List<String> ownerNamed = _ownerNamedColumns(owner, ownerKeys);
          List<String> columnsOf(_Declaration b) => _referenceColumnNames(b.relation.name, ownerKeys, explicit: b.relation.foreignKey ?? b.foreignKey);
          final _Declaration? named = backRefs.where((b) => listEquals(columnsOf(b), ownerNamed)).firstOrNull;
          if (backRefs.length == 1) {
            fks = columnsOf(backRefs.first);
          } else if (named != null) {
            // Comment.article + Comment.featured + Article.comments: the reference named like the owner is the other
            // end of the list (they share the column); the other references are not ambiguous.
            fks = ownerNamed;
          } else if (backRefs.length > 1) {
            final List<String> options = [for (final _Declaration b in backRefs) _referenceColumnNames(b.relation.name, ownerKeys, explicit: b.relation.foreignKey ?? b.foreignKey).join(', ')];
            FluentLog.issue(
              FluentIssueKind.relationDeclaration,
              '"${owner.tableName}.${r.name}": ${target.modelType} references ${owner.modelType} ${backRefs.length} times '
                  '(${backRefs.map((b) => b.relation.name).join(', ')}), and none is named like the owner, so the list cannot tell which one it follows; '
                  'it uses its own column ${ownerNamed.join(', ')}.',
              table: owner.tableName,
              database: owner.dbName,
              subject: r.name,
              tag: 'FluentRelations',
              hint: 'Name the column the list follows with foreignKey.',
              code: "FluentRelation.many<${owner.modelType}, ${target.modelType}>('${r.name}', (m) => m.${r.name}, foreignKey: '${options.first}'),",
            );
          }
        }
        fks ??= _ownerNamedColumns(owner, ownerKeys);

        // Two owned lists sharing columns by accident (an explicit foreignKey is a deliberate choice, e.g. a filtered view).
        final List<String> current = fks;
        final bool clash = r.foreignKey == null && owner._links.any((l) => l.isOwned && identical(l.target, target) && listEquals(l.foreignKeys, current));
        if (clash) {
          final List<String> fallback = [for (final String c in current) '${FluentUtils.toSnakeCase(r.name)}_$c'];
          FluentLog.issue(
            FluentIssueKind.relationDeclaration,
            'Relation "${r.name}" of "${owner.tableName}" would share column(s) ${target.tableName}.${current.join(', ')} with another list; '
                'it uses ${fallback.join(', ')} instead.',
            table: owner.tableName,
            subject: r.name,
            tag: 'FluentRelations',
            hint: 'Set foreignKey explicitly when one model owns several lists of the same type, e.g. foreignKey: "${FluentUtils.toSnakeCase(r.name)}_id".',
          );
          fks = fallback;
        }
        link = FluentRelationLink._(
          relation: r,
          type: d.type,
          owner: owner,
          target: target,
          foreignKeys: fks,
          referencedColumns: ownerKeys,
          onDelete: r.onDelete ?? d.onDelete ?? FluentOnDelete.cascade,
          decidedBy: d.decidedBy,
          found: d.found,
          oneToOne: d.oneToOne,
        );

      case FluentRelationType.manyToMany:
      case FluentRelationType.auto:
        final bool self = identical(owner, target);
        final bool siblings = declarations.where((x) => identical(x.owner, owner) && identical(x.target, target) && x.type == FluentRelationType.manyToMany).length > 1;
        final List<String> tables = [owner.tableName, target.tableName]..sort();
        final String table = r.linkTable ?? (self || siblings ? '${owner.tableName}_${FluentUtils.toSnakeCase(r.name)}' : '${tables[0]}_${tables[1]}');
        List<String> linkColumns(Type model, List<String> keys, String? explicit) {
          if (keys.length == 1) return [explicit ?? _fluentModelKey(model)];
          final String prefix = _fluentModelKey(model).replaceAll(RegExp(r'_id$'), '');
          return [for (final String k in keys) '${prefix}_$k'];
        }

        final List<String> ownerColumns = linkColumns(owner.modelType, ownerKeys, r.linkParentKey);
        List<String> targetColumns = linkColumns(target.modelType, targetKeys, r.linkChildKey);
        if (targetColumns.any(ownerColumns.contains)) targetColumns = [for (final String c in targetColumns) 'related_$c'];
        link = FluentRelationLink._(
          relation: r,
          type: FluentRelationType.manyToMany,
          owner: owner,
          target: target,
          onDelete: FluentOnDelete.cascade,
          linkTable: table,
          linkOwnerColumns: ownerColumns,
          linkTargetColumns: targetColumns,
          decidedBy: d.decidedBy,
          found: d.found,
        );
    }

    owner._links.add(link);
    if (link.isOwned) target._incomingLinks.add(link);
    if (link.isOwned && owner._softDeleteColumn != null && target._softDeleteColumn == null) {
      FluentLog.issue(
        FluentIssueKind.relationSoftDelete,
        '"${owner.tableName}.${link.name}": ${owner.modelType} is soft-deletable but ${target.modelType} is not; '
        'children of an owner in the trash stay visible.',
        table: owner.tableName,
        tag: '${owner.tableName}:relations',
        hint: 'Add `with FluentSoftDeletable` to ${target.modelType}: its rows then go to the trash and come back together with the owner.',
      );
    }
  }

  final List<(String, FluentRelationLink)> shared = _resolveSharedDeleteRules(all);

  for (final _Declaration d in declarations) {
    final FluentRelationLink? link = d.linkModel == null ? null : _throughLink(d);
    if (link != null) d.owner._links.add(link);
  }

  final List<FluentProvider> peers = [for (final FluentProvider p in all) if (p._links.isNotEmpty || p._incomingLinks.isNotEmpty) p];
  for (final FluentProvider p in all) {
    p._relationPeers = peers;
  }

  if (!foreignKeysEnabled && all.any((p) => p._links.isNotEmpty)) {
    FluentLog.issue(
      FluentIssueKind.foreignKeysOff,
      'Foreign keys are disabled, so deleting a row will not remove its owned children automatically.',
      tag: 'FluentRelations',
      hint: 'Keep FluentDbConfig(enableForeignKeys: true) when you use relations. Orphans are still cleaned at start-up.',
    );
  }

  for (final FluentProvider p in all) {
    if (p._links.isEmpty) continue;
    FluentLog.debug('Relations of "${p.tableName}":\n  ${p._links.map((l) => l.describe()).join('\n  ')}', tag: 'FluentRelations');
  }
  // Reported once the stored relation storage is known (a pair may still keep its stored side, see
  // [FluentRelationSchema.keepOneToOneSides]): the hint then shows the final decisions only.
  void report() => _reportDecided(all, shared);
  for (final FluentProvider p in all) {
    _pendingDecisions[p] = report;
  }
}

/// One delete rule per reference column: a `one` back-reference and an owned list over the same column
/// (`Category.parent` ↔ `Category.children`, both `categories.parent_id`) are one SQL `REFERENCES`, so both links get
/// the same [FluentRelationLink.onDelete] — the library's own cascades (orphan clean-up with foreign keys off,
/// tombstones, change events) then do what SQLite does.
///
/// An explicitly declared `onDelete` wins (the reference's, when both declare one). Otherwise the reference's rule
/// (`setNull`: a reference never deletes data), except when the reference is named like the owner of the list
/// (`Comment.article` + `Article.comments`, both `article_id`): the two are one relation seen from both ends and the
/// children are owned, so the list's rule (`cascade`) applies. Returns, for every column whose declarations disagreed, a note and
/// the link whose declaration states the rule (for the hint of [_reportDecided]).
List<(String, FluentRelationLink)> _resolveSharedDeleteRules(List<FluentProvider> all) {
  final List<(String, FluentRelationLink)> notes = [];
  final Map<String, List<FluentRelationLink>> byColumns = {};
  for (final FluentProvider p in all) {
    for (final FluentRelationLink l in p._links) {
      if (l.isPolymorphic || !(l.isReference || l.isOwned)) continue;
      // The table that holds the column, the column(s), and the table they point to.
      final (FluentProvider holder, FluentProvider referenced) = l.isReference ? (l.owner, l.target) : (l.target, l.owner);
      byColumns.putIfAbsent('${holder.tableName}|${l.foreignKeys.join(',')}|${referenced.tableName}', () => []).add(l);
    }
  }
  for (final List<FluentRelationLink> group in byColumns.values) {
    if (group.length < 2 || group.every((l) => l.onDelete == group.first.onDelete)) continue;
    final List<FluentRelationLink> explicit = [for (final FluentRelationLink l in group) if (l.relation.onDelete != null) l];
    final FluentRelationLink? reference = group.where((l) => l.isReference).firstOrNull;
    final FluentRelationLink? owned = group.where((l) => l.isOwned).firstOrNull;
    // The reference is named like the owner of the list: one relation, the owned side states the rule.
    final bool sameRelation = reference != null && owned != null && reference.relation.foreignKey == null && listEquals(reference.foreignKeys, _ownerNamedColumns(owned.owner, owned.referencedColumns));
    final FluentRelationLink decides = explicit.isNotEmpty ? (explicit.where((l) => l.isReference).firstOrNull ?? explicit.first) : (sameRelation ? owned : (reference ?? group.first));
    final FluentOnDelete rule = decides.onDelete;
    for (final FluentRelationLink l in group) {
      if (l.onDelete == rule) continue;
      final FluentRelationLink resolved = l._withOnDelete(rule);
      l.owner._links[l.owner._links.indexOf(l)] = resolved;
      if (l.isOwned) {
        final int i = l.target._incomingLinks.indexOf(l);
        if (i >= 0) l.target._incomingLinks[i] = resolved;
      }
    }
    final FluentProvider holder = decides.isReference ? decides.owner : decides.target;
    final String columns = '${holder.tableName}.${decides.foreignKeys.join(', ')}';
    final List<String> names = [for (final FluentRelationLink l in group) '${l.owner.modelType}.${l.name} (${l.onDelete.name})'];
    final FluentRelationLink other = group.firstWhere((l) => !identical(l, decides));
    notes.add((
      '${names.join(' and ')} share the reference $columns: on delete ${rule.name} applies to both '
          '(${decides.relation.onDelete != null ? 'declared by ${decides.owner.modelType}.${decides.name}' : "the reference's rule"}).',
      other._withOnDelete(rule),
    ));
  }
  return notes;
}

/// Reference columns of the `oneOf` relation [name] for the referenced [target]: `<name>_id` for a key of one column,
/// `<name>_<key column>` for each column of a composite key.
List<String> _oneOfColumns(String name, FluentProvider target) {
  final String prefix = FluentUtils.toSnakeCase(name);
  final List<String> keys = target.keyColumnNames.toList();
  return keys.length == 1 ? ['${prefix}_id'] : [for (final String k in keys) '${prefix}_$k'];
}

/// Fails when [target], a model [relation] of [owner] needs and its database does not store, belongs to another space: a
/// reference cannot leave the database, and skipping the relation would hide that it never works.
void _refuseOtherSpace(FluentProvider owner, FluentRelation relation, Type target) {
  final FluentSpace? other = FluentDbInternals.otherSpaceOf(target, owner.dbNameOrNull ?? '');
  if (other == null) return;
  throw FluentRelationException(
    'Relation "${relation.name}" of "${owner.tableName}" points to $target, which is stored in ${other.name.isEmpty ? 'the databases of the app' : 'the space "${other.name}"'}; a relation cannot leave its database.',
    hint: 'Store the id of the $target as a plain column of ${owner.modelType} and read the model with its own call.',
  );
}

/// Validates a [FluentRelation.oneOf] declaration: every type needs exactly one provider.
_Declaration? _oneOfDeclaration(FluentProvider owner, FluentRelation r, Map<Type, List<FluentProvider>> byModel, void Function(FluentProvider, FluentRelation, String, String) skip) {
  if (r.types.isEmpty) {
    skip(owner, r, 'it has no types.', "List the models it may point to: FluentRelation.oneOf<${owner.modelType}>('${r.name}', ..., types: [Post, Photo]).");
    return null;
  }
  final Map<String, FluentProvider> targets = {};
  for (final Type t in r.types) {
    final List<FluentProvider> providers = byModel[t] ?? const [];
    if (providers.length != 1) {
      if (providers.isEmpty) _refuseOtherSpace(owner, r, t);
      skip(
        owner,
        r,
        providers.isEmpty ? 'no provider for $t in this database.' : '$t is stored in several tables.',
        providers.isEmpty ? 'Add the provider of $t to the same FluentGroup, or remove $t from types.' : 'Give each table its own model type.',
      );
      return null;
    }
    targets[providers.single.tableName] = providers.single;
  }
  return _Declaration(owner, r, targets.values.first)..targets = targets;
}

/// Resolves a [FluentRelation.through] declaration with the `one` relations of its link model, or reports why not.
FluentRelationLink? _throughLink(_Declaration d) {
  final FluentRelation r = d.relation;
  final FluentProvider via = d.linkModel!;
  FluentRelationLink? side(FluentProvider to, String? name, String role) {
    final List<FluentRelationLink> candidates = [
      for (final FluentRelationLink l in via._links)
        if (l.isReference && identical(l.target, to) && (name == null || l.name == name)) l,
    ];
    if (candidates.length == 1) return candidates.single;
    FluentLog.issue(
      FluentIssueKind.relationDeclaration,
      'Relation "${r.name}" of "${d.owner.tableName}" skipped: ${via.modelType} has ${candidates.isEmpty ? 'no' : '${candidates.length}'} '
          '${name == null ? '' : '"$name" '}relation(s) of kind one to ${to.modelType}.',
      table: d.owner.tableName,
      database: d.owner.dbName,
      subject: r.name,
      tag: 'FluentRelations',
      hint: candidates.isEmpty
          ? 'Give ${via.modelType} a field holding the ${to.modelType} (or FluentRelation.one<${via.modelType}, ${to.modelType}>).'
          : 'Name the one to use with $role: ${candidates.map((l) => '"${l.name}"').join(' or ')}.',
    );
    return null;
  }

  final bool self = identical(d.owner, d.target);
  if (self && (r.parentVia == null || r.childVia == null)) {
    // Both sides of the link model point at the same table: only the names tell which side is which.
    FluentLog.issue(
      FluentIssueKind.relationDeclaration,
      'Relation "${r.name}" of "${d.owner.tableName}" skipped: it links ${d.owner.modelType} to itself through ${via.modelType}, '
          'so it needs parentVia and childVia (the relations of ${via.modelType} pointing at the owner and at the related row).',
      table: d.owner.tableName,
      database: d.owner.dbName,
      subject: r.name,
      tag: 'FluentRelations',
      hint: 'Name both sides of the link model, e.g. '
          "FluentRelation.through<${d.owner.modelType}, ${via.modelType}, ${d.owner.modelType}>('${r.name}', ..., parentVia: 'follower', childVia: 'followed').",
    );
    return null;
  }
  final FluentRelationLink? parent = side(d.owner, r.parentVia, 'parentVia');
  final FluentRelationLink? child = parent == null ? null : side(d.target, r.childVia, 'childVia');
  if (parent == null || child == null) return null;
  return FluentRelationLink._(
    relation: r,
    type: FluentRelationType.manyToMany,
    owner: d.owner,
    target: d.target,
    onDelete: FluentOnDelete.cascade,
    linkTable: via.tableName,
    linkOwnerColumns: parent.foreignKeys,
    linkTargetColumns: child.foreignKeys,
    linkModel: via,
  );
}

/// Adds the fields of [owner]'s `buildJson` that hold models of another provider (and are not declared) as `auto`
/// relations. Fields holding models no provider stores are reported: they would never be saved. Without [add]
/// (`autoRelations: false`) such fields are only reported: they are neither columns nor relations.
void _findRelations(FluentProvider owner, FluentStorable sample, Set<String> names, List<FluentProvider> all, List<_Declaration> declarations, {required bool add}) {
  final Map<String, dynamic> json;
  try {
    json = sample.buildJson();
  } catch (e, s) {
    FluentLog.issue(
      FluentIssueKind.relationDeclaration,
      'Fields of "${owner.tableName}" holding other models are not detected: buildJson of its modelSample threw.',
      table: owner.tableName,
      database: owner.dbName,
      tag: 'FluentRelations',
      error: e,
      stackTrace: s,
      hint: 'Make buildJson work for modelSample (give required fields sample values), or declare the relations with FluentRelations.',
    );
    return;
  }
  for (final MapEntry<String, dynamic> field in json.entries) {
    final Object? value = field.value;
    final bool list = value is Iterable<FluentStorable>;
    if (names.contains(field.key) || (!list && value is! FluentStorable)) continue;
    if (!add) {
      FluentLog.issue(
        FluentIssueKind.relationDeclaration,
        'Field "${field.key}" of "${owner.tableName}" holds ${value.runtimeType}, but autoRelations is off and no relation is declared for it; it is not saved.',
        table: owner.tableName,
        database: owner.dbName,
        subject: field.key,
        tag: 'FluentRelations',
        hint: 'Declare the relation (with FluentRelations), turn autoRelations on for this table, or leave the field out of buildJson.',
      );
      continue;
    }

    final List<FluentProvider> matches = [for (final FluentProvider p in all) if (p._stores(value, list: list)) p];
    // The most specific model wins (class SpecialPost extends Post): the one every other match also accepts.
    final List<FluentProvider> targets = [
      for (final FluentProvider p in matches)
        if (matches.every((o) => o._stores(p.modelSample, list: false))) p,
    ];
    if (targets.length != 1) {
      FluentLog.issue(
        FluentIssueKind.relationDeclaration,
        targets.isEmpty
            ? 'Field "${field.key}" of "${owner.tableName}" holds ${value.runtimeType}, but no provider of this database stores that model; it is not saved.'
            : 'Field "${field.key}" of "${owner.tableName}" holds ${value.runtimeType}, which is stored in several tables '
                  '(${targets.map((p) => p.tableName).join(', ')}); it is not saved.',
        table: owner.tableName,
        database: owner.dbName,
        subject: field.key,
        tag: 'FluentRelations',
        hint: targets.isEmpty
            ? 'Add the provider of that model to the same FluentGroup, or leave the field out of buildJson.'
            : 'Give each table its own model type (class ArchivedPost extends Post), or declare the relation with the type of the table.',
      );
      continue;
    }
    names.add(field.key);
    declarations.add(_Declaration(owner, targets.single._foundRelation(field.key), targets.single)..found = true);
  }
}

/// One hint per database: the relations decided automatically, with the declarations that fix them, and the
/// reference columns two relations share with one delete rule ([shared], see [_resolveSharedDeleteRules]).
void _reportDecided(List<FluentProvider> all, List<(String, FluentRelationLink)> shared) {
  final List<FluentRelationLink> decided = [
    for (final FluentProvider p in all)
      for (final FluentRelationLink l in p._links) if (l.decidedBy != null) l,
  ];
  if (decided.isEmpty && shared.isEmpty) return;
  final List<FluentRelationLink> stating = [
    for (final (String _, FluentRelationLink l) in shared) if (!decided.any((d) => identical(d.owner, l.owner) && d.name == l.name)) l,
  ];
  String declarationOf(FluentRelationLink l) => _declarationOf(shared.where((x) => identical(x.$2.owner, l.owner) && x.$2.name == l.name).firstOrNull?.$2 ?? l);
  final String declarations = [
    for (final FluentProvider p in all)
      if (decided.any((l) => identical(l.owner, p))) ...[
        '// ${p.modelType}${p.modelSample is FluentRelations ? '' : ' (add: with FluentRelations)'}',
        '@override',
        'List<FluentRelation> get relations => [',
        for (final FluentRelationLink l in decided)
          if (identical(l.owner, p)) '  ${declarationOf(l)},',
        '];',
      ],
    if (stating.isNotEmpty) '// The delete rule of shared reference columns, stated explicitly:',
    for (final FluentRelationLink l in stating) '${declarationOf(l)}, // in ${l.owner.modelType}.relations',
  ].join('\n');
  final int kept = decided.where((l) => l.decidedBy!.endsWith(_keptAsStored)).length;
  final String sharing = shared.isEmpty ? '' : '${shared.length} reference column(s) shared by two relations use one delete rule';
  FluentLog.issue(
    FluentIssueKind.autoRelations,
    decided.isEmpty
        ? '$sharing in "${all.first.dbName}".'
        : '${decided.length} relation(s) of "${all.first.dbName}" were decided automatically${kept == 0 ? '' : ' ($kept kept as stored)'}'
              '${sharing.isEmpty ? '' : '; $sharing'}.',
    details: [for (final FluentRelationLink l in decided) '${l.owner.modelType}.${l.describe()}', for (final (String note, FluentRelationLink _) in shared) note].join('\n'),
    database: all.first.dbName,
    tag: 'FluentRelations',
    hint: decided.isEmpty
        ? "Declare onDelete on one of the two relations to choose the rule (both follow it); a declared rule wins over the reference's."
        : 'Check that each one means what you want; declare it to fix it (a declaration always wins), or turn the '
              "search off with autoRelations: false.${shared.isEmpty ? '' : " A shared reference column has one delete rule: a declared onDelete wins, otherwise the reference's."}",
    code: declarations,
  );
}

/// The declaration that reproduces [link] exactly: the same columns / link table, delete rule and `via`.
String _declarationOf(FluentRelationLink link) {
  final List<String> options = [
    if (link.via != null) "via: '${link.via}'"
    else if ((link.isReference || link.isOwned) && link.foreignKeys.length == 1) "foreignKey: '${link.foreignKeys.single}'",
    if (link.isManyToMany) "linkTable: '${link.linkTable}'",
    if (link.isManyToMany && link.linkOwnerColumns.length == 1) "linkParentKey: '${link.linkOwnerColumns.single}'",
    if (link.isManyToMany && link.linkTargetColumns.length == 1) "linkChildKey: '${link.linkTargetColumns.single}'",
    if (!link.isManyToMany && link.onDelete != (link.isReference ? FluentOnDelete.setNull : FluentOnDelete.cascade)) 'onDelete: FluentOnDelete.${link.onDelete.name}',
  ];
  return "FluentRelation.${link.type.name}<${link.owner.modelType}, ${link.target.modelType}>('${link.name}', (m) => m.${link.name}"
      '${options.isEmpty ? '' : ', ${options.join(', ')}'})';
}

/// Resolves one `auto` declaration from the full picture of the database (strongest signal first).
void _decideAuto(_Declaration d, List<_Declaration> all, Set<String> Function(FluentProvider) columnsOf, FluentRelationType listFallback, Map<String, Map<String, String>> stored) {
  final FluentProvider owner = d.owner;
  final FluentProvider target = d.target;
  final FluentRelation r = d.relation;
  final String ownerKey = _fluentModelKey(owner.modelType);
  final String byName = '${FluentUtils.toSnakeCase(r.name)}_id';
  final String byType = _fluentModelKey(target.modelType);

  final List<_Declaration> backs = [
    for (final _Declaration b in all)
      if (identical(b.owner, target) && identical(b.target, owner) && !identical(b, d) && b.relation.type != FluentRelationType.oneOf) b,
  ];
  final List<_Declaration> explicitBacks = backs.where((b) => !b.isAuto).toList();
  final List<_Declaration> autoBacks = backs.where((b) => b.isAuto).toList();

  void decide(FluentRelationType type, String why, {String? foreignKey}) {
    d.type = type;
    d.decidedBy = why;
    d.foreignKey = foreignKey;
  }

  FluentRelationType? preferIf(bool list) {
    final FluentRelationType? prefer = r.prefer;
    if (prefer == null || prefer == FluentRelationType.auto) return null;
    if (prefer.isList == list) return prefer;
    FluentLog.issue(
      FluentIssueKind.relationDeclaration,
      'prefer: ${prefer.name} of "${r.name}" in "${owner.tableName}" ignored: select returns ${list ? 'a list' : 'a single model'}.',
      table: owner.tableName,
      tag: 'FluentRelations',
      hint: list ? 'Use prefer: many or manyToMany for lists.' : 'Use prefer: one or oneOwned for single models.',
    );
    return null;
  }

  bool? isList = d.shapeIsList;
  if (isList == null) {
    // Shape unknown (e.g. select returns dynamic): let the columns tell, otherwise the fallback.
    if (columnsOf(owner).contains(byName) || columnsOf(owner).contains(byType)) {
      isList = false;
    } else if (columnsOf(target).contains(ownerKey)) {
      isList = true;
    } else {
      final FluentRelationType chosen = (r.prefer != null && r.prefer != FluentRelationType.auto) ? r.prefer! : listFallback;
      decide(chosen, 'select type unknown, no column signal → ${chosen.name}');
      FluentLog.issue(
        FluentIssueKind.relationDeclaration,
        'auto relation "${r.name}" of "${owner.tableName}": cannot tell if select returns a list or a single model; using ${chosen.name}.',
        table: owner.tableName,
        tag: 'FluentRelations',
        hint: 'Give the field a concrete type (List<${target.modelType}>? or ${target.modelType}?) or declare the relation type explicitly.',
      );
      return;
    }
  }

  if (isList) {
    // The target points back with a polymorphic reference that may hold this model: an owned list through it.
    final _Declaration? poly = all.where((b) => identical(b.owner, target) && b.relation.type == FluentRelationType.oneOf && b.targets.values.any((p) => identical(p, owner))).firstOrNull;
    if (poly != null) {
      d.via = poly.relation.name;
      return decide(FluentRelationType.many, '${target.modelType}.${poly.relation.name} can point to ${owner.modelType}');
    }
    final _Declaration? explicitOne = explicitBacks.where((b) => b.type == FluentRelationType.one).firstOrNull;
    if (explicitOne != null) return decide(FluentRelationType.many, '${target.modelType} declares one "${explicitOne.relation.name}" back');
    final _Declaration? explicitList = explicitBacks.where((b) => b.type.isList).firstOrNull;
    if (explicitList != null) return decide(FluentRelationType.manyToMany, '${target.modelType} declares list "${explicitList.relation.name}" back');
    if (autoBacks.any((b) => b.shapeIsList == true)) return decide(FluentRelationType.manyToMany, 'both sides list each other');
    final _Declaration? autoSingle = autoBacks.where((b) => b.shapeIsList == false).firstOrNull;
    if (autoSingle != null) return decide(FluentRelationType.many, '${target.modelType}.${autoSingle.relation.name} points back');

    // A column of the target pointing at this owner is the stronger signal: each owner keeps its own children (comments
    // of posts and of photos), even when another model lists the same type.
    if (columnsOf(target).contains(ownerKey)) return decide(FluentRelationType.many, '${target.tableName} has column "$ownerKey"');

    final List<String> otherOwners = {
      for (final _Declaration x in all)
        if (identical(x.target, target) && !identical(x.owner, owner) && (x.holdsList ?? false)) x.owner.modelType.toString(),
    }.toList();
    if (otherOwners.isNotEmpty) return decide(FluentRelationType.manyToMany, '${target.modelType} is also listed by ${otherOwners.join(', ')} (shared)');

    final FluentRelationType chosen = preferIf(true) ?? (listFallback.isList ? listFallback : FluentRelationType.manyToMany);
    return decide(chosen, 'no signal → ${r.prefer != null ? 'prefer' : 'fallback'} ${chosen.name}');
  }

  // Single model.
  final _Declaration? explicitListBack = explicitBacks.where((b) => b.type.isList).firstOrNull;
  if (explicitListBack != null) return decide(FluentRelationType.one, '${target.modelType} declares list "${explicitListBack.relation.name}" back');
  final _Declaration? explicitOneBack = explicitBacks.where((b) => b.type == FluentRelationType.one).firstOrNull;
  if (explicitOneBack != null) return decide(FluentRelationType.oneOwned, '${target.modelType}.${explicitOneBack.relation.name} references ${owner.modelType}');
  if (autoBacks.any((b) => b.shapeIsList == true)) return decide(FluentRelationType.one, '${target.modelType} lists ${owner.modelType}');

  // One-to-one: both sides hold a single model of the other. Exactly one table stores the key.
  final _Declaration? pair = identical(owner, target) ? null : autoBacks.where((b) => b.shapeIsList == false).firstOrNull;
  if (pair != null) {
    final String column = '${FluentUtils.toSnakeCase(r.name)}_id';
    d.oneToOne = true;
    final (bool storesKey, bool kept) = _storesPairKey(d, pair, all, columnsOf, stored);
    final String why = kept ? ' $_keptAsStored' : '';
    if (storesKey) {
      return decide(FluentRelationType.one, 'one-to-one with ${target.modelType}.${pair.relation.name}; "${owner.tableName}" stores the key$why', foreignKey: columnsOf(owner).contains(column) ? column : null);
    }
    d.onDelete = FluentOnDelete.setNull; // a guess never deletes data
    return decide(FluentRelationType.oneOwned, 'one-to-one with ${target.modelType}.${pair.relation.name}; "${target.tableName}" stores the key$why');
  }

  if (columnsOf(owner).contains(byName)) return decide(FluentRelationType.one, '${owner.tableName} has column "$byName"', foreignKey: byName);
  if (columnsOf(owner).contains(byType)) return decide(FluentRelationType.one, '${owner.tableName} has column "$byType"', foreignKey: byType);
  if (columnsOf(target).contains(ownerKey) && !identical(owner, target)) return decide(FluentRelationType.oneOwned, '${target.tableName} has column "$ownerKey"');

  final FluentRelationType chosen = preferIf(false) ?? FluentRelationType.one;
  decide(chosen, 'no signal → ${r.prefer != null ? 'prefer' : 'default'} ${chosen.name} (a reference never deletes data)');
}

/// Marks a one-to-one decision that kept the side stored before (in [FluentRelationLink.decidedBy]).
const String _keptAsStored = '(as stored)';

/// For a one-to-one pair of `auto` relations: whether [d]'s table stores the key (the same answer from both sides),
/// and whether that is the side [stored] before.
///
/// The table whose model declares the column; otherwise the side that stored the key before (so adding an unrelated
/// relation never moves the key, which would lose the references); otherwise, for a new pair, the model fewer
/// relations point to (`Profile` rather than `User`); otherwise the first table name.
(bool, bool) _storesPairKey(_Declaration d, _Declaration pair, List<_Declaration> all, Set<String> Function(FluentProvider) columnsOf, Map<String, Map<String, String>> stored) {
  bool hasColumn(_Declaration x) => columnsOf(x.owner).contains('${FluentUtils.toSnakeCase(x.relation.name)}_id');
  if (hasColumn(d) != hasColumn(pair)) return (hasColumn(d), false);
  // 'ref|…' on a side: that side's table stored the key; 'owned|…': the other side's table did.
  bool? storedOn(_Declaration x) => switch (stored[x.owner.tableName]?[x.relation.name]?.split('|').first) {
    'ref' => true,
    'owned' => false,
    _ => null,
  };
  final bool? pairBefore = storedOn(pair);
  final bool? before = storedOn(d) ?? (pairBefore == null ? null : !pairBefore);
  if (before != null) return (before, true);
  int pointedTo(FluentProvider p) => all.where((x) => identical(x.target, p)).length;
  final int mine = pointedTo(d.owner);
  final int theirs = pointedTo(pair.owner);
  if (mine != theirs) return (mine < theirs, false);
  return (d.owner.tableName.compareTo(pair.owner.tableName) < 0, false);
}

/// How to build the relation graph of a provider's database again with the stored relation storage, set by
/// [buildFluentRelationGraph] (used by `_keepOneToOneSides`).
final Expando<void Function(Map<String, Map<String, String>> stored)> _graphRebuild = Expando('fluentRelationGraph');

/// The decision report of the last [buildFluentRelationGraph] of a database, kept on each of its providers (published once by
/// [FluentRelationSchema.keepOneToOneSides]).
final Expando<void Function()> _pendingDecisions = Expando('fluentRelationDecisions');
