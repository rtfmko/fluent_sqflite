// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../../fluent_provider.dart';

// Owns applying the structure of an existing table: renames, data risks, archiving and in-place alters.

extension _FluentSchemaApply<T extends FluentStorable> on FluentProvider<T> {
  Future<void> _applyStructure(
    Transaction txn,
    _DesiredSchema desired,
    List<_DiskColumn> disk,
    FluentTableSnapshot snapshot,
    FluentSchemaSyncContext ctx,
    List<FluentSchemaChange> changes, {
    required Set<String> stepDrops,
  }) async {
    final Map<String, _DiskColumn> live = {for (final _DiskColumn d in disk) if (!d.name.startsWith(_archivePrefix)) d.name: d};
    final Set<String> archivesOnDisk = {for (final _DiskColumn d in disk) if (d.name.startsWith(_archivePrefix)) d.name};
    final int nextRevision = snapshot.revision + 1;
    // Archives on disk the snapshot does not know (lost or older snapshot): adopted, so a rebuild carries them over
    // instead of dropping them; their retention starts now.
    final Set<String> knownArchives = {for (final FluentArchivedColumn a in snapshot.archived) a.archivedAs};
    for (final _DiskColumn d in disk) {
      if (!d.name.startsWith(_archivePrefix) || knownArchives.contains(d.name)) continue;
      final RegExpMatch? m = _archiveName.firstMatch(d.name);
      snapshot.archived.add(
        FluentArchivedColumn(
          original: m?.group(1) ?? d.name.substring(_archivePrefix.length),
          archivedAs: d.name,
          type: d.type,
          revision: int.tryParse(m?.group(2) ?? '') ?? 0,
          removedAt: ctx.now,
        ),
      );
      FluentLog.debug('Archived column "${d.name}" of "$tableName" was not in the snapshot; adopted', tag: '$tableName:schema');
    }

    // Renames (oldName maps live columns only). A live column renamed away frees its name: a column of the model under
    // that name is a new (empty) column, and may itself be renamed from another live column (chains), so the renames
    // are collected until nothing changes. Their order is the order they must run in (a name is freed before it is taken).
    final _RenamePlan plan = _renames(desired, live, snapshot);
    final Map<String, String> renames = plan.renames;
    final Set<String> displaced = plan.displaced;
    final Set<String> renamedFrom = renames.values.toSet();
    // Exchanges already applied stay recorded (while the model still declares them): both names are live columns afterwards.
    snapshot.swaps
      ..removeWhere((name, old) => !desired.columns.any((c) => c.name == name && c.oldName == old))
      ..addAll(plan.swaps);
    // A live column that is neither renamed away nor still in the model under its name.
    bool isLive(String name) => live.containsKey(name) && !renamedFrom.contains(name);
    ctx.otherUnit = await _refuseOtherUnit(
      txn,
      {for (final FluentDbColumn c in desired.columns) if (renames[c.name] ?? (isLive(c.name) ? c.name : null) case final String source) c.name: source},
      snapshot,
      hasMetadata: live.containsKey(_metadataColumn),
    );
    for (final FluentDbColumn c in desired.columns) {
      final String? old = c.oldName;
      if (old == null || renames.containsKey(c.name) || isLive(c.name) || live.containsKey(old)) continue;
      if (snapshot.archived.any((a) => a.original == old)) {
        FluentLog.issue(
          FluentIssueKind.schemaFallback,
          'Column "${c.name}" of "$tableName" declares oldName "$old", but "$old" is archived; "${c.name}" starts empty.',
          table: tableName,
          tag: '$tableName:schema',
          hint: 'To bring the archived data into "${c.name}", add FluentDbMigration(id: "restore_$old", restoreColumns: {"$old": "${c.name}"}).',
        );
      }
    }

    final List<FluentDbColumn> added = [for (final FluentDbColumn c in desired.columns) if (!isLive(c.name) && !renames.containsKey(c.name)) c];
    final List<String> removed = [for (final String name in live.keys) if ((!desired.definitions.containsKey(name) && !renamedFrom.contains(name)) || displaced.contains(name)) name];
    // A column a pending step drops stays in the table (under its own name) while the step runs, so its rawSql /
    // onMigrate can still read it; the step drops it right after (see _applySteps). A column a rename takes the name
    // of cannot stay: it is archived first.
    final List<String> keptForSteps = [for (final String name in removed) if (stepDrops.contains(name) && !displaced.contains(name)) name];
    removed.removeWhere(keptForSteps.contains);

    // Changed definitions (pending NOT NULL columns stay "unchanged" while they still contain NULLs).
    final List<String> changed = [];
    bool enforcePending = false;
    for (final FluentDbColumn c in desired.columns) {
      final String? source = renames[c.name] ?? (isLive(c.name) ? c.name : null);
      if (source == null) continue;
      final String? applied = snapshot.columns[source];
      final String wanted = desired.definitions[c.name]!;
      if (applied != null && _definitionBody(applied) == _definitionBody(wanted)) continue;
      // A pending column compares without its DEFAULT: one added since is no other change, the rebuild fills the NULLs.
      if (snapshot.pendingNotNull.contains(c.name) && applied != null && _withoutDefault(_definitionBody(applied)) == _withoutDefault(_definitionBody(_nullableDefinition(c)))) {
        if (c.defaultValue == null && c.backfill == null && await _hasNulls(txn, source)) continue;
        enforcePending = true;
      }
      changed.add(c.name);
    }
    snapshot.pendingNotNull.removeWhere((name) => !desired.definitions.containsKey(name));

    bool? hasRowsCache;
    Future<bool> hasRows() async => hasRowsCache ??= await _hasRows(txn);
    await _reportDataRisks(desired, snapshot, ctx, renames: renames, added: added, removed: [for (final String r in removed) if (!displaced.contains(r)) r], changed: changed, stepDrops: stepDrops, hasRows: hasRows);

    final bool keyChanged = !listEquals(snapshot.key, desired.key);
    final bool checksChanged = !listEquals(snapshot.checks, desired.checks);
    final bool rowIdChanged = snapshot.withoutRowId != desired.withoutRowId;
    final Duration? retention = ctx.archiveRetention;
    final List<FluentArchivedColumn> expired = [
      if (retention != null)
        for (final FluentArchivedColumn a in snapshot.archived) if (ctx.now.difference(a.removedAt) > retention) a,
    ];

    // A rename onto the name of a kept archived column is refused: a rebuild would copy the archive over the renamed
    // values and lose them (RENAME COLUMN refuses it by itself, but SQLite before 3.25 has none).
    for (final FluentArchivedColumn a in snapshot.archived) {
      final String? from = renames[a.archivedAs];
      if (from == null || !archivesOnDisk.contains(a.archivedAs) || expired.contains(a)) continue;
      throw FluentArgumentException(
        'oldName',
        'Column "${a.archivedAs}" of "$tableName" cannot be renamed from "$from": an archived column has that name.',
        hint: 'Give the column another name; names starting with "$_archivePrefix" are the library\'s archives.',
      );
    }

    if (renames.isNotEmpty && live.containsKey(_metadataColumn)) await _renameInMetadata(txn, renames, away: displaced);

    bool addNeedsRebuild = false;
    for (final FluentDbColumn c in added) {
      if (c.effectivePrimaryKey || c.effectiveUnique || c.hasExpressionDefault) addNeedsRebuild = true;
      if (c.effectiveNotNull && !c.effectiveDefault && (!await hasRows() || c.backfill != null)) addNeedsRebuild = true; // with rows, a backfill fills them in the rebuild
    }

    // Removed columns and expired archives in place (RENAME / DROP COLUMN) when nothing else needs a rebuild.
    final bool otherRebuild = changed.isNotEmpty || keyChanged || checksChanged || rowIdChanged || addNeedsRebuild || (renames.isNotEmpty && !ctx.supportsRenameColumn);
    if (!otherRebuild) {
      final _DiskTable onDisk = removed.isEmpty ? _DiskTable({}, [], withoutRowId: false) : await _diskTable(txn);
      for (final String name in [...removed]) {
        if (await _removeInPlace(txn, name, live[name]!, onDisk, snapshot, ctx, changes, revision: nextRevision, drop: ctx.removal == FluentColumnRemoval.drop, replacedFrom: displaced.contains(name) ? renames[name] : null)) {
          removed.remove(name);
          // A later column may still need the rebuild: it must carry this archive over.
          archivesOnDisk.addAll([for (final FluentArchivedColumn a in snapshot.archived) a.archivedAs]);
        }
      }
      for (final FluentArchivedColumn a in [...expired]) {
        if (!archivesOnDisk.contains(a.archivedAs)) continue;
        if (ctx.supportsDropColumn && await _alterInPlace(txn, 'ALTER TABLE ${tableName.quotedIdentifier} DROP COLUMN ${a.archivedAs.quotedIdentifier}')) {
          expired.remove(a);
          snapshot.archived.remove(a);
          archivesOnDisk.remove(a.archivedAs);
          changes.add(_change(FluentSchemaChangeKind.purgeArchive, 'purged archived column "${a.archivedAs}" (older than ${retention!.inDays} days)', subject: a.archivedAs));
        }
      }
    }

    final bool rebuild = otherRebuild || removed.isNotEmpty || expired.isNotEmpty;

    if (!rebuild) {
      final Set<String> inCycle = {for (final List<String> cycle in plan.cycles) ...cycle};
      for (final MapEntry<String, String> r in renames.entries) {
        if (inCycle.contains(r.key)) continue;
        await txn.execute('ALTER TABLE ${tableName.quotedIdentifier} RENAME COLUMN ${r.value.quotedIdentifier} TO ${r.key.quotedIdentifier}');
        snapshot.columns.remove(r.value);
        snapshot.columns[r.key] = desired.definitions[r.key]!;
        changes.add(_change(FluentSchemaChangeKind.renameColumn, 'renamed column "${r.value}" to "${r.key}"', subject: r.key));
      }
      // Names that are exchanged go through a temporary name: the first one is parked, the others move into the freed
      // names in turn, and the parked one ends in the last.
      for (final List<String> cycle in plan.cycles) {
        const String parked = '__fluent_swap_tmp';
        final String first = cycle.first;
        await txn.execute('ALTER TABLE ${tableName.quotedIdentifier} RENAME COLUMN ${first.quotedIdentifier} TO ${parked.quotedIdentifier}');
        for (final String name in cycle) {
          final String from = renames[name]! == first ? parked : renames[name]!;
          await txn.execute('ALTER TABLE ${tableName.quotedIdentifier} RENAME COLUMN ${from.quotedIdentifier} TO ${name.quotedIdentifier}');
        }
        cycle.forEach(snapshot.columns.remove);
        for (final String name in cycle) {
          snapshot.columns[name] = desired.definitions[name]!;
          changes.add(_change(FluentSchemaChangeKind.renameColumn, 'renamed column "${renames[name]}" to "$name" (names exchanged)', subject: name));
        }
      }
      for (final FluentDbColumn c in added) {
        final bool pending = c.effectiveNotNull && !c.effectiveDefault;
        final String definition = pending ? _nullableDefinition(c) : desired.definitions[c.name]!;
        await txn.execute('ALTER TABLE ${tableName.quotedIdentifier} ADD COLUMN $definition');
        snapshot.columns[c.name] = definition;
        if (pending) {
          snapshot.pendingNotNull.add(c.name);
          _warnPendingNotNull(c);
          changes.add(_change(FluentSchemaChangeKind.addColumn, 'added column "${c.name}" (NOT NULL pending: existing rows have no value)', subject: c.name));
        } else {
          changes.add(_change(FluentSchemaChangeKind.addColumn, 'added column "${c.name}"', subject: c.name));
        }
      }
      await _syncIndexes(txn, desired, snapshot, changes, rebuilt: false);
      return;
    }

    // Rebuild: target columns + where their data comes from.
    final Map<String, String> target = {};
    final Map<String, String> copyFrom = {};
    final Map<String, String> fills = {}; // column → SQL literal of its backfill, for rows that have no value
    final Set<String> pending = {};
    for (final FluentDbColumn c in desired.columns) {
      final String? source = renames[c.name] ?? (isLive(c.name) ? c.name : null);
      String definition = desired.definitions[c.name]!;
      if (ctx.otherUnit.containsKey(c.name) && c.effectiveNotNull && !c.effectivePrimaryKey && await _hasNulls(txn, source!)) {
        // A default or backfill has the unit of the model, the stored times still wait for their step: a column cannot
        // hold both, so the rows are filled after the step (_fillAfterConversion) and NOT NULL is enforced at the next start.
        definition = _nullableDefinition(c);
        pending.add(c.name);
      } else if (c.effectiveNotNull && !c.effectiveDefault && !c.effectivePrimaryKey) {
        final bool missingValues = source == null ? await hasRows() : await _hasNulls(txn, source);
        if (missingValues && c.backfill != null && !c.hasExpressionDefault) {
          fills[c.name] = fluentSqlLiteral(c.backfill, enumsAsNames: _tableConfig.storeEnumsAsNames);
        } else if (missingValues) {
          definition = _nullableDefinition(c);
          pending.add(c.name);
          _warnPendingNotNull(c);
        }
      }
      target[c.name] = definition;
      if (source != null) copyFrom[c.name] = source;
      if (fills.containsKey(c.name)) copyFrom[c.name] = source ?? c.name; // a new column: the fill is its only source
    }

    final Set<String> expiredNames = {for (final FluentArchivedColumn a in expired) a.archivedAs};
    final List<FluentArchivedColumn> archives = [
      for (final FluentArchivedColumn a in snapshot.archived)
        if (!expiredNames.contains(a.archivedAs) && archivesOnDisk.contains(a.archivedAs)) a,
    ];
    for (final FluentArchivedColumn a in archives) {
      target[a.archivedAs] = '${a.archivedAs.quotedIdentifier} ${a.type}';
      copyFrom[a.archivedAs] = a.archivedAs;
    }
    for (final String name in keptForSteps) {
      target[name] = snapshot.columns[name] ?? '${name.quotedIdentifier} ${live[name]!.type}';
      copyFrom[name] = name;
    }
    for (final String name in removed) {
      if (ctx.removal == FluentColumnRemoval.drop) {
        changes.add(_change(FluentSchemaChangeKind.dropColumn, 'dropped column "$name" with its data', subject: name));
        continue;
      }
      final String archivedAs = '$_archivePrefix${name}_r$nextRevision';
      target[archivedAs] = '${archivedAs.quotedIdentifier} ${live[name]!.type}';
      copyFrom[archivedAs] = name;
      archives.add(FluentArchivedColumn(original: name, archivedAs: archivedAs, type: live[name]!.type, revision: nextRevision, removedAt: ctx.now));
      changes.add(_change(FluentSchemaChangeKind.archiveColumn, 'archived column "$name" as "$archivedAs"', subject: name));
      _reportArchived(name, archivedAs, replacedFrom: displaced.contains(name) ? renames[name] : null);
    }
    for (final FluentArchivedColumn a in expired) {
      changes.add(_change(FluentSchemaChangeKind.purgeArchive, 'purged archived column "${a.archivedAs}" (older than ${ctx.archiveRetention!.inDays} days)', subject: a.archivedAs));
    }
    for (final MapEntry<String, String> r in renames.entries) {
      changes.add(_change(FluentSchemaChangeKind.renameColumn, 'renamed column "${r.value}" to "${r.key}"', subject: r.key));
    }
    for (final FluentDbColumn c in added) {
      final String? filled = fills[c.name];
      changes.add(_change(FluentSchemaChangeKind.addColumn, 'added column "${c.name}"${pending.contains(c.name) ? ' (NOT NULL pending)' : filled != null ? ' (NOT NULL, existing rows get $filled)' : ''}', subject: c.name));
    }
    for (final String name in changed) {
      changes.add(_change(FluentSchemaChangeKind.changeColumn, enforcePending && snapshot.pendingNotNull.contains(name) ? 'enforced NOT NULL on "$name"' : 'changed definition of "$name"', subject: name));
    }
    if (keyChanged) changes.add(_change(FluentSchemaChangeKind.primaryKey, 'primary key ${snapshot.key} → ${desired.key}'));
    if (checksChanged) changes.add(_change(FluentSchemaChangeKind.constraints, 'table CHECK constraints changed'));
    if (rowIdChanged) changes.add(_change(FluentSchemaChangeKind.constraints, desired.withoutRowId ? 'converted to WITHOUT ROWID' : 'converted to a rowid table'));

    await _rebuild(txn, target, copyFrom, desired, managedIndexes: snapshot.indexes.keys.toSet(), revision: nextRevision, changes: changes, fills: fills, sourceExists: {for (final MapEntry<String, String> e in copyFrom.entries) if (isLive(e.value)) e.key});
    changes.add(_change(FluentSchemaChangeKind.rebuildTable, 'rebuilt table'));

    snapshot.columns
      ..clear()
      ..addAll({for (final FluentDbColumn c in desired.columns) c.name: target[c.name]!, for (final String name in keptForSteps) name: target[name]!});
    snapshot.key
      ..clear()
      ..addAll(desired.key);
    snapshot.checks
      ..clear()
      ..addAll(desired.checks);
    snapshot.withoutRowId = desired.withoutRowId;
    snapshot.archived
      ..clear()
      ..addAll(archives);
    snapshot.pendingNotNull
      ..clear()
      ..addAll(pending);

    await _syncIndexes(txn, desired, snapshot, changes, rebuilt: true);
  }

  /// Moves the type tags and value notes of renamed columns ([renames]: new name → old name) to the new names in the
  /// metadata of every row; those of the columns [away] (their names are taken by a renamed one) are parked under a key no
  /// column has. Two passes through temporary keys, so chains and exchanged names never meet; one statement per name.
  Future<void> _renameInMetadata(Transaction txn, Map<String, String> renames, {required Set<String> away}) async {
    final Set<String> moved = {};
    for (final String old in {...renames.values, ...away}) {
      if (await _moveInMetadata(txn, old, _parkedKey(old)) > 0) moved.add(old);
    }
    for (final MapEntry<String, String> r in renames.entries) {
      if (moved.contains(r.value)) await _moveInMetadata(txn, _parkedKey(r.value), r.key);
    }
  }

  /// The metadata key that keeps the tags of the column [name] while another column has its name.
  static String _parkedKey(String name) => '__fluent_renamed_$name';

  /// Moves the type tag and the value note of the column [from] to [to] in the metadata of the rows that have one and
  /// match [where]; returns their number.
  Future<int> _moveInMetadata(Transaction txn, String from, String to, {String? where}) {
    final String meta = _metadataColumn.quotedIdentifier;
    // A key inside the JSON text is recognized by what stands before it (`{` or `,`) and the colon after it: tags and
    // notes hold no quotes, and a quote inside a column name is escaped.
    String sql = meta;
    final List<Object?> args = [];
    for (final String Function(String) key in [(c) => c, FluentTypeCodecs.noteKey]) {
      for (final String before in ['{', ',']) {
        sql = 'replace($sql, ?, ?)';
        args.addAll(['$before${jsonEncode(key(from))}:', '$before${jsonEncode(key(to))}:']);
      }
    }
    return txn.rawUpdate(
      'UPDATE ${tableName.quotedIdentifier} SET $meta = $sql WHERE (instr($meta, ?) > 0 OR instr($meta, ?) > 0)${where == null ? '' : ' AND ($where)'}',
      [...args, '${jsonEncode(from)}:', '${jsonEncode(FluentTypeCodecs.noteKey(from))}:'],
    );
  }

  /// Gives the restored column [to] the type tags and value notes its archived values (original name [original]) still
  /// have, in the rows the archive fills ([restored], SQL). A row saved since the column was archived has none any more.
  Future<void> _restoreInMetadata(Transaction txn, String original, String to, {required bool originalIsLive, required String restored}) async {
    if (original == to) return; // still under their name
    // What the overwritten value of the target left goes under a key no column has.
    await _moveInMetadata(txn, to, '__fluent_replaced_$to', where: restored);
    // The original name was taken by a renamed column: its tags were parked then. Else they are under the name itself,
    // but where the model has that column again, a row with a value in it has the tags of that value.
    if (await _moveInMetadata(txn, _parkedKey(original), to, where: restored) > 0) return;
    await _moveInMetadata(txn, original, to, where: originalIsLive ? '$restored AND ${original.quotedIdentifier} IS NULL' : restored);
  }

  /// The renames of this sync (new name → live column it is renamed from), in the order they must run.
  ///
  /// A column with `oldName` is renamed from that live column when its own name is free. A live column renamed away
  /// frees its name, so `full` (oldName `name`) plus a new `name` renames `name` to `full` and adds `name` empty;
  /// chains (`b` from `a`, `c` from `b`) run `b → c` before `a → b`. A live column claimed by two columns goes to the
  /// first one; the other starts empty (reported).
  ///
  /// Two cases need more: a live column holding the new name while `oldName` leaves the model (`x` with oldName `y`,
  /// both exist, `y` is gone from the model) is *displaced* (archived like a removed column, then the rename runs);
  /// columns that exchange their names (`a` from `b`, `b` from `a`) form a cycle that runs through a temporary name,
  /// once (recorded in [FluentTableSnapshot.swaps]).
  _RenamePlan _renames(_DesiredSchema desired, Map<String, _DiskColumn> live, FluentTableSnapshot snapshot) {
    final Map<String, String> renames = {};
    final Set<String> claimed = {};
    final Set<String> reported = {};
    bool progress = true;
    while (progress) {
      progress = false;
      for (final FluentDbColumn c in desired.columns) {
        final String? old = c.oldName;
        if (old == null || old == c.name || renames.containsKey(c.name) || !live.containsKey(old)) continue;
        // Its own name is a live column that stays: decided below (the usual state after a rename has no live "old").
        if (live.containsKey(c.name) && !claimed.contains(c.name)) continue;
        if (claimed.contains(old)) {
          if (reported.add(c.name)) _reportDoubleClaim(c.name, old, renames);
          continue;
        }
        renames[c.name] = old;
        claimed.add(old);
        progress = true;
      }
    }

    // The name is held by a live column that stays: when "old" leaves the model, the holder is archived and "old" moves in.
    final Set<String> displaced = {};
    final Map<String, String> blocked = {};
    for (final FluentDbColumn c in desired.columns) {
      final String? old = c.oldName;
      if (old == null || old == c.name || renames.containsKey(c.name) || !live.containsKey(old) || !live.containsKey(c.name) || claimed.contains(c.name)) continue;
      if (claimed.contains(old)) {
        if (reported.add(c.name)) _reportDoubleClaim(c.name, old, renames);
      } else if (!desired.definitions.containsKey(old)) {
        renames[c.name] = old;
        claimed.add(old);
        displaced.add(c.name);
      } else {
        blocked[c.name] = old;
      }
    }

    // Both names stay in the model: only a cycle of such renames (an exchange) is a real one; a lone "x from y" next to
    // a column y that stays is a rename that ran already (or never meant). Applied exchanges are in the snapshot.
    final List<List<String>> cycles = [];
    final Map<String, String> swaps = {};
    final Set<String> inCycle = {};
    for (final String start in blocked.keys) {
      if (inCycle.contains(start)) continue;
      final List<String> path = [start];
      String? next = blocked[start];
      while (next != null && next != start && !path.contains(next)) {
        path.add(next);
        next = blocked[next];
      }
      if (next != start) continue;
      if (path.every((n) => snapshot.swaps[n] == blocked[n])) continue;
      cycles.add(path);
      inCycle.addAll(path);
    }
    for (final List<String> cycle in cycles) {
      for (final String name in cycle) {
        renames[name] = blocked[name]!;
        swaps[name] = blocked[name]!;
      }
    }
    return _RenamePlan(renames, displaced, cycles, swaps);
  }

  void _reportDoubleClaim(String name, String old, Map<String, String> renames) {
    FluentLog.issue(
      FluentIssueKind.schemaFallback,
      'Column "$name" of "$tableName" declares oldName "$old", but "${renames.entries.firstWhere((e) => e.value == old).key}" is renamed from "$old" already; "$name" starts empty.',
      table: tableName,
      database: dbName,
      subject: name,
      tag: '$tableName:schema',
      hint: 'Only one column can take over "$old": remove oldName from the other one (copy the values with a migration step if both need them).',
    );
  }

  /// Warns about changes that keep the data but probably not as meant: a changed column type, a column that looks
  /// renamed without `oldName`, and a column back in the model whose old values are archived.
  Future<void> _reportDataRisks(
    _DesiredSchema desired,
    FluentTableSnapshot snapshot,
    FluentSchemaSyncContext ctx, {
    required Map<String, String> renames,
    required List<FluentDbColumn> added,
    required List<String> removed,
    required List<String> changed,
    required Set<String> stepDrops,
    required Future<bool> Function() hasRows,
  }) async {
    final Set<String> restoring = {
      for (final FluentDbMigration step in modelSample.migrations)
        if (step.label != null && !snapshot.steps.containsKey(step.label)) ...step.restoreColumns.values,
    };

    for (final String name in changed) {
      final String? applied = snapshot.columns[renames[name] ?? name];
      if (applied == null) continue;
      final String from = _declaredType(applied);
      final String to = _declaredType(desired.definitions[name]!);
      if (_affinity(from) == _affinity(to) || !await hasRows()) continue;
      FluentLog.issue(
        FluentIssueKind.columnTypeChanged,
        'Column "$name" of "$tableName" changes from $from to $to; the existing values are copied as they are.',
        details: 'SQLite converts the values that fit the new type (e.g. the text "12" to the number 12); the others stay as they were, '
            'and the model may not be able to read them.',
        table: tableName,
        database: dbName,
        subject: name,
        tag: '$tableName:schema',
        hint: 'Convert the values with a step, or revert the type if the change was a mistake.',
        code: "FluentDbMigration(id: '${name}_to_${to.toLowerCase()}', rawSql: ['UPDATE $tableName SET $name = CAST($name AS $to)']),",
      );
    }

    final List<String> lost = [for (final String r in removed) if (!stepDrops.contains(r)) r];
    // Keys and the library's own columns (expiry, trash, times, metadata) are never the new name of a user column.
    final Set<String> library = {
      _expiryColumn,
      '_fs_metadata',
      ?_softDeleteColumn,
      if (_timestampColumns case (:final String created, :final String updated)) ...[created, updated],
    };
    final List<FluentDbColumn> candidates = [for (final FluentDbColumn c in added) if (!c.isPrimaryKey && !desired.key.contains(c.name) && !library.contains(c.name)) c];
    if (lost.isNotEmpty && candidates.isNotEmpty && await hasRows()) {
      for (final String old in lost) {
        final String? oldType = snapshot.columns[old];
        if (oldType == null) continue;
        final List<FluentDbColumn> sameType = [for (final FluentDbColumn c in candidates) if (_affinity(_declaredType(desired.definitions[c.name]!)) == _affinity(_declaredType(oldType))) c];
        if (sameType.length != 1 || restoring.contains(sameType.single.name)) continue;
        final String now = sameType.single.name;
        final bool dropped = ctx.removal == FluentColumnRemoval.drop;
        FluentLog.issue(
          FluentIssueKind.possibleRename,
          'Column "$old" of "$tableName" was removed and "$now" of the same type added; if it is a rename, the values of "$old" '
              '${dropped ? 'were dropped' : 'were archived'} and "$now" starts empty.',
          table: tableName,
          database: dbName,
          subject: now,
          tag: '$tableName:schema',
          hint: dropped
              ? 'Rename columns with oldName on the new column; the values of "$old" are gone (removedColumns: drop).'
              : 'Bring the values back once with restoreColumns, and rename with oldName next time.',
          code: dropped ? "FluentDbColumn(name: '$now', oldName: '$old', ...)" : "FluentDbMigration(id: 'restore_$old', restoreColumns: {'$old': '$now'}),",
        );
      }
    }

    for (final FluentDbColumn c in added) {
      if (restoring.contains(c.name)) continue;
      final FluentArchivedColumn? archive = snapshot.archived.where((a) => a.original == c.name).fold<FluentArchivedColumn?>(null, (best, a) => best == null || a.revision > best.revision ? a : best);
      if (archive == null || _affinity(archive.type) != _affinity(_declaredType(desired.definitions[c.name]!))) continue;
      FluentLog.issue(
        FluentIssueKind.columnRestorable,
        'Column "${c.name}" of "$tableName" is back in the model and starts empty; its earlier values are archived in "${archive.archivedAs}".',
        details: 'The library does not bring them back by itself: a column with the same name may mean something else now.',
        table: tableName,
        database: dbName,
        subject: c.name,
        tag: '$tableName:schema',
        hint: 'If it is the same data, restore it once with a migration step.',
        code: "FluentDbMigration(id: 'restore_${c.name}', restoreColumns: {'${c.name}': '${c.name}'}),",
      );
    }
  }

  /// Archives or drops the removed column [name] with one `ALTER TABLE` instead of a rebuild; `false` when SQLite
  /// cannot (old version, the column is a key, NOT NULL without default, CHECK, indexed, ...) and a rebuild is needed.
  Future<bool> _removeInPlace(
    Transaction txn,
    String name,
    _DiskColumn disk,
    _DiskTable onDisk,
    FluentTableSnapshot snapshot,
    FluentSchemaSyncContext ctx,
    List<FluentSchemaChange> changes, {
    required int revision,
    required bool drop,
    String? replacedFrom,
  }) async {
    final String table = tableName.quotedIdentifier;
    if (drop) {
      if (!ctx.supportsDropColumn || !await _alterInPlace(txn, 'ALTER TABLE $table DROP COLUMN ${name.quotedIdentifier}')) return false;
      snapshot.columns.remove(name);
      changes.add(_change(FluentSchemaChangeKind.dropColumn, 'dropped column "$name" with its data', subject: name));
      return true;
    }
    // The renamed column keeps its definition, so only a plain one may stay: rows written without it must still be
    // accepted, and a REFERENCES ... ON DELETE CASCADE / SET NULL would keep deleting rows or clearing the archive.
    // Decided from the table as it is on disk (a snapshot of an adopted table may not know every rule).
    final String body = _definitionBody(onDisk.columns[name] ?? snapshot.columns[name] ?? '').toUpperCase();
    final RegExp mentions = RegExp('(^|[^A-Za-z0-9_])"?${RegExp.escape(name)}"?([^A-Za-z0-9_]|\$)', caseSensitive: false);
    final bool keepsRules =
        disk.pk > 0 ||
        (disk.notNull && disk.defaultValue == null) ||
        body.contains('PRIMARY KEY') ||
        body.contains('CHECK') ||
        body.contains('REFERENCES') ||
        body.contains('UNIQUE') ||
        (body.contains('NOT NULL') && !body.contains('DEFAULT')) ||
        onDisk.constraints.any(mentions.hasMatch);
    if (!ctx.supportsRenameColumn || keepsRules) return false;
    final String archivedAs = '$_archivePrefix${name}_r$revision';
    if (!await _alterInPlace(txn, 'ALTER TABLE $table RENAME COLUMN ${name.quotedIdentifier} TO ${archivedAs.quotedIdentifier}')) return false;
    snapshot.columns.remove(name);
    snapshot.archived.add(FluentArchivedColumn(original: name, archivedAs: archivedAs, type: disk.type, revision: revision, removedAt: ctx.now));
    changes.add(_change(FluentSchemaChangeKind.archiveColumn, 'archived column "$name" as "$archivedAs"', subject: name));
    _reportArchived(name, archivedAs, replacedFrom: replacedFrom);
    return true;
  }

  /// Runs one `ALTER TABLE`; `false` when SQLite refuses it (the statement changes nothing then).
  Future<bool> _alterInPlace(Transaction txn, String sql) async {
    try {
      FluentLog.sql(sql, tag: '$tableName:schema');
      await txn.execute(sql);
      return true;
    } on DatabaseException catch (e) {
      FluentLog.debug('In-place change of "$tableName" not possible, the table is rebuilt instead: $e', tag: '$tableName:schema');
      return false;
    }
  }

  void _reportArchived(String name, String archivedAs, {String? replacedFrom}) {
    FluentLog.issue(
      FluentIssueKind.columnArchived,
      replacedFrom == null
          ? 'Column "$name" of "$tableName" is no longer in the model; its data is kept in "$archivedAs".'
          : 'Column "$name" of "$tableName" is replaced by the column renamed from "$replacedFrom" (oldName); its previous data is kept in "$archivedAs".',
      table: tableName,
      database: dbName,
      subject: name,
      tag: '$tableName:schema',
      hint: 'It is purged after the archive retention period. To delete it now use FluentDbMigration(id: "drop_$name", dropColumns: ["$name"]); '
          'to bring it back use restoreColumns: {"$name": "<column>"}.',
    );
  }

  void _warnPendingNotNull(FluentDbColumn c) {
    FluentLog.issue(
      FluentIssueKind.columnKeptNullable,
      'Column "${c.name}" of "$tableName" is NOT NULL without a default, but existing rows have no value; it stays nullable for now.',
      table: tableName,
      tag: '$tableName:schema',
      hint: 'Give it a backfill (the value old rows get while the table is rebuilt with NOT NULL) or a defaultValue, or fill the column (e.g. FluentDbMigration rawSql: UPDATE ... SET ${c.name} = ...). '
          'NOT NULL is enforced automatically on a later start once no row is NULL.',
    );
  }
}
