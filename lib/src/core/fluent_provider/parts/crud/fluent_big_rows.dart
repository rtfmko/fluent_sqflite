// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../../fluent_provider.dart';

/// A `CursorWindow` overflow made up for tests ([FluentProviderInternals.cursorWindowBytes]): desktop SQLite has no
/// window, so a read over the simulated size throws what Android throws.
class _SimulatedWindowError extends DatabaseException {
  _SimulatedWindowError(int bytes, int limit) : super('Row too big to fit into CursorWindow: $bytes bytes, window $limit bytes (simulated)');

  @override
  int? getResultCode() => null;

  @override
  Object? get result => null;
}

/// Reads of rows that do not fit into Android's 2 MB `CursorWindow` (`rowTooBig`).
///
/// A read of whole rows that fails with `rowTooBig` is run again in two steps: the same query selecting only the key
/// columns (same filter, order, limit and offset, so the rows come in the same order), then each row by its key: its
/// small columns in one query and each big text / blob column in chunks of [FluentProviderInternals.chunkBytes] bytes
/// (`SUBSTR`; text is cut by characters, at a quarter of that count, so a chunk stays under the limit even when every
/// character takes four bytes). The chunks of a row are read one after the other on the same connection; outside a
/// transaction the row is read again when the database changed meanwhile (`PRAGMA data_version`), so a value is never
/// torn between two versions. Reads that cannot be repeated by key (a raw query, a search, a projection) keep the typed
/// `rowTooBig` error with its hint.
///
/// A table that is known to hold big values can skip the failing first attempt: with `bigValueBytes` set
/// (`FluentTableConfig` ?? `FluentDbConfig` ?? `FluentConfig`) a read of whole rows goes by key at once and only the
/// text / blob values over that size are cut into chunks. Default `null`: the whole row first.
extension _FluentBigRows<T extends FluentStorable> on FluentProvider<T> {
  /// Whether [e] is the error of a row that does not fit into the window.
  static bool isRowTooBig(Object e) {
    if (e is! DatabaseException) return false;
    final String text = e.toString();
    return text.contains('Row too big to fit into CursorWindow') || text.contains('SQLiteBlobTooBigException');
  }

  /// The size from which a value is read in chunks at once (table ?? database ?? global `bigValueBytes`); `null`: try
  /// the whole row first. A value under 1 is refused with a `configFallback` warning and counts as `null`. Read on
  /// every call, so `FluentDb.configure` takes effect at once.
  int? get _bigValueBytes {
    final int? bytes = _tableConfig.bigValueBytes ?? FluentEngine().dbConfig(dbName)?.bigValueBytes ?? FluentEngine().config.bigValueBytes;
    if (bytes == null || bytes >= 1) return bytes;
    FluentLog.issue(
      FluentIssueKind.configFallback,
      'bigValueBytes of "$tableName" is $bytes; a value cannot be big from under 1 byte, so the whole row is read first (the default).',
      table: tableName,
      subject: 'bigValueBytes',
      tag: 'FluentProvider:config',
      hint: 'Set bigValueBytes to a size in bytes (for example 1024 * 1024), or leave it null.',
    );
    return null;
  }

  /// How often the same row is read again when the database changed while its chunks were read.
  static const int _chunkAttempts = 3;

  /// The rows of a read ([_readPagedRows]); a read of whole rows ([fullRows]) that is too big for the window is
  /// repeated by key when [keyRows] (the same query selecting only the key columns) is given.
  Future<List<Map<String, dynamic>>> _readRows({
    required Future<List<Map<String, dynamic>>> Function() all,
    required Future<QueryCursor> Function(int pageRows) paged,
    int? limit,
    bool fullRows = true,
    Future<List<Map<String, dynamic>>> Function()? keyRows,
  }) async {
    final int? bigFrom = fullRows && keyRows != null ? _bigValueBytes : null;
    if (bigFrom != null) return _readByKeys(keyRows!, null, bigFrom); // known big values: no failing first attempt
    try {
      final List<Map<String, dynamic>> rows = await _readPagedRows(all: all, paged: paged, limit: limit, fullRows: fullRows);
      _simulateWindow(rows);
      return rows;
    } on DatabaseException catch (e) {
      if (!isRowTooBig(e) || !fullRows || keyRows == null) rethrow;
      return _readByKeys(keyRows, e, null);
    }
  }

  /// Throws the window error of Android when [FluentProviderInternals.cursorWindowBytes] is set and a row of [rows] is
  /// bigger; returns [rows] otherwise.
  List<Map<String, dynamic>> _simulateWindow(List<Map<String, dynamic>> rows) {
    final int? limit = FluentProviderInternals.cursorWindowBytes;
    if (limit == null) return rows;
    for (final Map<String, dynamic> row in rows) {
      int bytes = 0;
      for (final Object? v in row.values) {
        bytes += switch (v) {
          final String s => utf8.encode(s).length,
          final Uint8List b => b.length,
          _ => 8,
        };
      }
      if (bytes > limit) throw _SimulatedWindowError(bytes, limit);
    }
    return rows;
  }

  /// The rows of [keyRows] (the keys, in the order of the original read) read one by one; [original] is the window
  /// error that made the read go this way (`null` when `bigValueBytes` chose it), values over [bigFrom] bytes (default
  /// [FluentProviderInternals.chunkBytes]) are read in chunks.
  Future<List<Map<String, dynamic>>> _readByKeys(Future<List<Map<String, dynamic>>> Function() keyRows, DatabaseException? original, int? bigFrom) async {
    final List<Map<String, dynamic>> keys = await keyRows();
    final List<Map<String, dynamic>> rows = [];
    for (final Map<String, dynamic> keyRow in keys) {
      final FluentKey? key = keyFromRow(keyRow);
      if (key == null) {
        // a row without a key cannot be found again
        throw original ?? FluentQueryException('reading "$tableName" in chunks failed: a row has no key', code: FluentErrorCode.rowTooBig, hint: 'Give the table a primary key, or leave bigValueBytes unset for it.');
      }
      final Map<String, dynamic>? row = await _readRowInChunks(_keyFilterOf(key, stored: true), bigFrom);
      if (row != null) rows.add(row); // deleted since the key was read: it is not there any more
    }
    FluentProviderInternals.chunkedRows += rows.length;
    return rows;
  }

  /// The row matching [where] with its big columns read in chunks; `null` when there is no such row.
  Future<Map<String, dynamic>?> _readRowInChunks(FluentFilter where, int? bigFrom) async {
    final DatabaseExecutor ex = executor;
    final bool inTransaction = FluentTransactionScope.of(dbName) != null;
    for (int attempt = 0; attempt < _chunkAttempts; attempt++) {
      final int? before = inTransaction ? null : await _dataVersion(ex);
      final Map<String, dynamic>? row = await _chunkedRow(ex, where, bigFrom);
      if (row == null || inTransaction || before == await _dataVersion(ex)) return row;
    }
    throw FluentQueryException(
      'reading a big row of "$tableName" in chunks failed: the database changed during every one of $_chunkAttempts attempts',
      code: FluentErrorCode.rowTooBig,
      hint: 'The row is too big for one read on Android and was being written while it was read in chunks. Read it again, or keep large data in a file and store its path.',
    );
  }

  Future<int?> _dataVersion(DatabaseExecutor ex) async => Sqflite.firstIntValue(await ex.rawQuery('PRAGMA data_version'));

  /// One reading of the row: sizes first (numbers only), then the small columns, then the chunks of the big ones.
  Future<Map<String, dynamic>?> _chunkedRow(DatabaseExecutor ex, FluentFilter where, int? bigFrom) async {
    final List<String> columns = tableColumns.toList();
    final int chunk = FluentProviderInternals.chunkBytes;
    final int threshold = bigFrom ?? chunk; // a value up to this size is read with the small columns
    final String probe = [
      for (int i = 0; i < columns.length; i++) 'TYPEOF(${columns[i].quotedIdentifier}) AS t$i, LENGTH(CAST(${columns[i].quotedIdentifier} AS BLOB)) AS b$i, LENGTH(${columns[i].quotedIdentifier}) AS l$i',
    ].join(', ');
    final List<Map<String, dynamic>> sizes = await ex.rawQuery('SELECT $probe FROM ${tableName.quotedIdentifier} WHERE ${where.whereClause} LIMIT 1', _sqlArgs(where.whereArgs));
    if (sizes.isEmpty) return null;
    final Map<String, dynamic> size = sizes.first;
    final List<int> big = [
      for (int i = 0; i < columns.length; i++)
        if ((size['t$i'] == 'text' || size['t$i'] == 'blob') && ((size['b$i'] as int?) ?? 0) > threshold) i,
    ];
    final List<String> small = [for (int i = 0; i < columns.length; i++) if (!big.contains(i)) columns[i]];
    final Map<String, dynamic> row = {};
    if (small.isNotEmpty) {
      final List<Map<String, dynamic>> rows = _simulateWindow(await ex.query(tableName.quotedIdentifier, columns: small.quotedAll, where: where.whereClause, whereArgs: _sqlArgs(where.whereArgs), limit: 1));
      if (rows.isEmpty) return null;
      row.addAll(rows.first);
    }
    for (final int i in big) {
      final Object? value = await _readChunks(ex, columns[i], where, isText: size['t$i'] == 'text', length: size['l$i'] as int, chunk: chunk);
      if (value == null) return null;
      row[columns[i]] = value;
    }
    return row;
  }

  /// One text / blob column in chunks: [length] is its character count (text) or byte count (blob).
  Future<Object?> _readChunks(DatabaseExecutor ex, String column, FluentFilter where, {required bool isText, required int length, required int chunk}) async {
    final int step = isText ? math.max(chunk ~/ 4, 1) : chunk; // SUBSTR cuts text by characters, up to four bytes each
    final StringBuffer text = StringBuffer();
    final BytesBuilder bytes = BytesBuilder(copy: false);
    final String sql = 'SELECT SUBSTR(${column.quotedIdentifier}, ?, $step) AS v FROM ${tableName.quotedIdentifier} WHERE ${where.whereClause} LIMIT 1';
    for (int start = 1; start <= length; start += step) {
      final List<Map<String, dynamic>> rows = _simulateWindow(await ex.rawQuery(sql, [start, ...?_sqlArgs(where.whereArgs)]));
      if (rows.isEmpty) return null;
      final Object? part = rows.first['v'];
      if (part is String) {
        text.write(part);
      } else if (part is Uint8List) {
        bytes.add(part);
      } else {
        return null; // the value changed its type meanwhile: the caller reads the row again
      }
    }
    return isText ? text.toString() : bytes.takeBytes();
  }
}
