// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../fluent_provider.dart';

// Owns what a one-object table (FluentSingle) adds: the index that refuses a second row, and pointing the stored row
// at the model being saved, so the row writer then writes it like any other row.

/// Name prefix of the unique index that keeps a [FluentSingle] table at one row.
const String _singleIndexPrefix = '__fluent_single_';

extension _FluentSingleRows<T extends FluentStorable> on FluentProvider<T> {
  /// Writes only the last of [rows] (the others are `skipped`), after pointing the stored row at it.
  Future<List<_WrittenRow>> _writeSingle(DatabaseExecutor ex, List<Map<String, dynamic>> rows, FluentSaveStrategy strategy, {List<String>? conflictOn, required bool synced}) async {
    if (rows.length > 1 && rows.any((r) => !mapEquals(r, rows.last))) {
      FluentLog.issue(
        FluentIssueKind.singleExtraModels,
        '"$tableName" holds one object (FluentSingle); of ${rows.length} models saved at once only the last one was written.',
        database: dbName,
        table: tableName,
        tag: '$tableName:save',
        hint: 'Save one model, or remove "with FluentSingle" from $runtimeType to keep them all.',
      );
    }
    final Map<String, dynamic> row = rows.last;
    final List<_WrittenRow> written = await _alignSingle(ex, row, strategy, conflictOn: conflictOn, synced: synced)
        ? await _writeRows(ex, [row], strategy, synced: synced, single: true)
        : const [(FluentRowOutcome.skipped, null)];
    return [for (int i = 1; i < rows.length; i++) (FluentRowOutcome.skipped, null), ...written];
  }

  /// Fills the key of [row] from the stored row where it has none (with [conflictOn]: always, the stored key is kept)
  /// and, when the model has another key, changes the key of the stored row in place. `false`: the save is skipped.
  Future<bool> _alignSingle(DatabaseExecutor ex, Map<String, dynamic> row, FluentSaveStrategy strategy, {List<String>? conflictOn, required bool synced}) async {
    final List<String> keys = keyColumnNames.toList();
    final ({String version, String synced, String changed, String mark})? sync = _syncColumns;
    final String? deleted = _softDeleteColumn;
    final String expiry = _expiryColumn.quotedIdentifier;
    // Only the columns needed here: the object may be bigger than one Android cursor window.
    final List<Map<String, Object?>> found = await ex.query(
      tableName.quotedIdentifier,
      columns: [
        ...<String>{...keys, ..._serverKey, ?deleted, if (sync != null) ...[sync.version, sync.synced]}.map((c) => c.quotedIdentifier),
        if (tableColumns.contains(_expiryColumn)) '($expiry IS NOT NULL AND $expiry <= ${_FluentCrudHelper._sqlNow}) AS __fluent_expired',
      ],
      limit: 1,
    );
    if (found.isEmpty) return true;
    final Map<String, Object?> stored = found.first;
    for (final String c in keys) {
      if (conflictOn != null || row[c] == null) row[c] = stored[c];
    }
    bool differs(List<String> columns) => columns.any((c) => row[c] != null && _valuesKey([c], [row[c]]) != _valuesKey([c], [stored[c]]));
    final bool keyChanges = differs(keys);
    // Which object is meant: the server's key for pulled rows, else the columns the caller matches by.
    final bool another = differs(synced ? _serverKey : (conflictOn ?? keys));
    if (!keyChanges && !another) return true;
    final bool trashed = deleted != null && stored[deleted] != null;
    if (another) {
      if (synced) {
        // A local change that was not pushed yet is never overwritten by the server.
        if (sync != null && (stored[sync.version]! as int) > (stored[sync.synced]! as int)) {
          FluentLog.debug('Server object not stored: the local one has a change not pushed yet', tag: '$tableName:sync');
          return false;
        }
      } else if (strategy == FluentSaveStrategy.updateOnly || strategy == FluentSaveStrategy.patch) {
        return false;
      } else if (strategy == FluentSaveStrategy.insertOnly && !trashed && stored['__fluent_expired'] != 1) {
        return false;
      }
    }
    if (keyChanges) await _changeSingleKey(ex, row, stored);
    // Another object starts its own life: the row keeps nothing of the one before, its created-at time neither. A local
    // `conflictOn` keeps the stored key, so it writes the same object.
    if (_timestampColumns case final times? when another && (synced || keyChanges)) row[times.created] = _FluentCrudHelper._now();
    // Nor the server's version of the one before (a local save does not write that column).
    if (_serverVersion case final String version when another && !synced) {
      final FluentFilter where = _keyFilterOf(idFromRow(row)!, stored: true);
      await ex.rawUpdate('UPDATE ${tableName.quotedIdentifier} SET ${version.quotedIdentifier} = NULL WHERE ${where.whereClause}', _sqlArgs(where.whereArgs));
    }
    // A new object from the server is live, whatever happened to the one before it.
    if (synced && another && trashed) await _restoreWhere(ex, _keyFilterOf(idFromRow(row)!, stored: true), synced: true);
    return true;
  }

  /// Gives the stored row the key of [row], unless other rows reference it; its unsent outbox entries follow.
  Future<void> _changeSingleKey(DatabaseExecutor ex, Map<String, dynamic> row, Map<String, Object?> stored) async {
    final List<String> keys = keyColumnNames.toList();
    final List<Object?> old = [for (final String c in keys) stored[c]];
    for (final _MoveRef ref in FluentAccountMove._refsOf(FluentDbInternals.providersOf(dbName))) {
      if (ref.target != tableName) continue;
      final List<Map<String, Object?>> used = await ex.query(
        ref.holder.quotedIdentifier,
        columns: ['1'],
        where: [for (final String c in ref.columns) '${c.quotedIdentifier} = ?', if (ref.typeColumn != null) '${ref.typeColumn!.quotedIdentifier} = ?'].join(' AND '),
        whereArgs: [...old, ?ref.typeValue],
        limit: 1,
      );
      if (used.isEmpty) continue;
      throw FluentLog.raise(
        FluentConstraintException(
          'The object of "$tableName" (FluentSingle) cannot be replaced by one with another key: rows of "${ref.holder}" reference it.',
          code: FluentErrorCode.foreignKeyViolation,
          hint: 'If the new object belongs to another user, give each user an own database with accounts (FluentDb.signIn). Otherwise re-link '
              'or delete those rows first (also the ones in the trash), or save the object with its stored key.',
        ),
        tag: '$tableName:save',
      );
    }
    final FluentFilter where = _equalsAll({for (final String c in keys) c: stored[c]}, stored: true);
    await ex.update(tableName.quotedIdentifier, {for (final String c in keys) c: row[c]}.quotedKeys, where: where.whereClause, whereArgs: _sqlArgs(where.whereArgs));
    if (_syncColumns != null || _eventCaptures[this] != null) {
      final String from = FluentSyncCore._encodeKey(_dartIdOf(stored)!);
      await ex.rawUpdate('UPDATE $_outboxTable SET row_key = ? WHERE tbl = ? AND row_key = ?', [FluentSyncCore._encodeKey(_dartIdOf(row)!), tableName, from]);
    }
    // The full-text triggers watch the text columns only: a new key that is the rowid leaves the index behind.
    if (_ftsModule != null && _rowidIsKey) await _rebuildFullTextOf(this);
  }

  /// Creates the unique index of a [FluentSingle] table, or drops it when the provider lost the mixin. Several rows
  /// stop the start: none is deleted.
  Future<void> _syncSingleIndex(Transaction txn, List<FluentSchemaChange> changes) async {
    final List<String> existing = [
      for (final Map<String, Object?> r in await txn.rawQuery("SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = ?", [tableName]))
        if ((r['name']! as String).startsWith(_singleIndexPrefix)) r['name']! as String,
    ];
    if (!_single) {
      for (final String name in existing) {
        await txn.execute('DROP INDEX ${name.quotedIdentifier}');
        changes.add(_change(FluentSchemaChangeKind.dropIndex, 'dropped the one-object index "$name"', subject: name));
      }
      return;
    }
    if (existing.isNotEmpty) return;
    if ((await txn.rawQuery('SELECT 1 FROM ${tableName.quotedIdentifier} LIMIT 2')).length > 1) {
      throw FluentSchemaException(
        '"$tableName" is declared FluentSingle but holds several rows; nothing was changed.',
        modelName: tableName,
        code: FluentErrorCode.migrationRefused,
        hint: 'Keep one row: add a migration step that deletes the others (rawSql), or remove "with FluentSingle" from $runtimeType.',
      );
    }
    final String name = '$_singleIndexPrefix$tableName';
    await txn.execute('CREATE UNIQUE INDEX ${name.quotedIdentifier} ON ${tableName.quotedIdentifier} ((0))');
    changes.add(_change(FluentSchemaChangeKind.createIndex, 'created the one-object index "$name"', subject: name));
  }
}
