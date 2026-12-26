// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../../fluent_provider.dart';

// Owns loading a table anew after the server said "start over" (`FluentPullResult.startOver`): which rows the server has
// not sent yet, and removing the ones it never sent once the last page is stored.
//
// The marks live in the rows (`sync_mark`), so nothing has to be kept next to them: every write of a row, by the app or by
// an answer of the server, takes the mark away, a row written anew never has it. A load that breaks off leaves its marks,
// and the next pull goes on with them.

/// The `sync_mark` of a synced row a full load has not received yet. The marks of local changes are never negative.
const int _unseenMark = -1;

/// Loading a table anew (by the library).
extension FluentFullLoad<T extends FluentStorable> on FluentProvider<T> {
  FluentFilter get _unseen => FluentFilter('${_syncColumns!.mark.quotedIdentifier} = $_unseenMark');

  /// Whether a full load of this table began and did not reach its last page.
  @internal
  Future<bool> fullLoadOpen() => _run<bool>(
    FluentDbAction.relationRead,
    committedOnly: true,
    data: () async => (await executor.rawQuery('SELECT 1 FROM ${tableName.quotedIdentifier} WHERE ${_unseen.whereClause} LIMIT 1')).isNotEmpty,
  );

  /// Before the first page of a full load is asked for: the next pull has no `since` and no cursor until the load is
  /// complete, and every row the server knows as it is counts as not received yet. Rows with an unsent (or refused) change
  /// and rows without a server key are none of them. These changes count as other ones from now on (new idempotency keys): the
  /// server may have applied one, lost it again and not say so.
  @internal
  Future<void> beginFullLoad({Future<bool> Function(DatabaseExecutor ex)? stillHeld}) => _run<void>(
    FluentDbAction.relationWrite,
    data: () => _write('Pull', (txn) async {
      if (stillHeld != null && !await stillHeld(txn)) return;
      final String cursor = await _hasStateColumn(txn, 'cursor_time') ? ', cursor = NULL, cursor_page = NULL, cursor_time = NULL' : '';
      await txn.rawUpdate('UPDATE $_syncStateTable SET last_pull = NULL$cursor WHERE tbl = ?', [tableName]);
      final FluentFilter known = [
        for (final String c in _serverKey) FluentFilter.isNotNull(c.quotedIdentifier),
      ].fold(FluentSyncCore._negate(_unsynced), (all, one) => all.and(one));
      await _setUnseen(txn, '$_unseenMark', known);
      await _setUnseen(txn, 'random() & ${_FluentCrudHelper._markMask}', _unsynced);
      await _renewTombstones(txn);
    }),
  );

  /// The rows a full load did not bring (stored keys). Not the ones whose removal would take unsent changes of other
  /// tables with it.
  Future<List<Object>> _neverSeen(DatabaseExecutor ex) => _keysWhere(ex, _keepBusyRows(_unseen));

  /// The load is complete: rows that stay in spite of it lose their mark.
  Future<void> _endFullLoad(DatabaseExecutor ex) => _setUnseen(ex, 'NULL', _unseen);

  /// The marks are no change of the rows: a `watchRemote` answer that is on its way may still be stored over them.
  Future<void> _setUnseen(DatabaseExecutor ex, String mark, FluentFilter where) => _FetchLog.unnoticed(ex, dbName, () async {
    await ex.rawUpdate('UPDATE ${tableName.quotedIdentifier} SET ${_syncColumns!.mark.quotedIdentifier} = $mark WHERE ${where.whereClause}', _sqlArgs(where.whereArgs));
  });
}
