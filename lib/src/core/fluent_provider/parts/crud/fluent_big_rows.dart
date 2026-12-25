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
/// A read of whole rows that fails with `rowTooBig` is run again by key: the same query selecting only the key columns
/// (same filter, order, limit and offset, so the rows come in the same order; extra columns of that query, such as the
/// owner of a linked relation row, are added to each row), then the rows by key, [_maxParamsPerChunk] keys at a time.
/// Per chunk of keys one statement measures every value (numbers only), the rows without big values come in one `IN`
/// query, the rows with big values in one `IN` query per set of big columns (the other columns), and each big text /
/// blob value in pieces of [FluentProviderInternals.chunkBytes] bytes (`SUBSTR` of the value as a BLOB: SQLite's
/// text functions stop at a NUL character, so a text is measured, cut and put together as bytes too).
///
/// Which values are big: those over the threshold (`bigValueBytes`, or the chunk size after a failed read), then the
/// biggest other text / blob values of the row until the rest fits [_smallBytes]: many medium values are no row too
/// big either, and a huge `bigValueBytes` cannot make a value too big for the window "small". Key columns are never cut
/// (rows are found by them).
///
/// No value is torn between two versions: outside a transaction each chunk of keys is read again when the database
/// changed while it was read ([_changeMark]: `PRAGMA data_version` for commits of other connections, `total_changes()`
/// for those of the same connection, which `data_version` does not show); a row that changed under the reader (gone
/// between the measuring and the reading, a value of another type) is read again too, never left out. After
/// [_chunkAttempts] readings the read fails with a typed `rowTooBig` error. Reads that cannot be repeated by key (a raw
/// query, a search, an aggregate) keep the typed `rowTooBig` error with its hint.
///
/// A projection (`findMaps(columns:)`, `pluck`) is repeated by key the same way, measuring and reading only its columns.
///
/// Android before 9 gives no error for such a row but `NULL`s in every column; the connection turns that into the same
/// error ([FluentSilentWindow]).
///
/// A table that is known to hold big values can skip the failing first attempt: with `bigValueBytes` set
/// (`FluentTableConfig` ?? `FluentDbConfig` ?? `FluentConfig`) a read of whole rows goes by key at once and only the
/// text / blob values over that size (or too big together) are cut into chunks. Default `null`: the whole row first.
/// A projection is always tried first: most leave the big column out.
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
    final int? bytes = _tableConfig.bigValueBytes ?? FluentEngine().dbConfig(dbName)?.bigValueBytes ?? _globalConfig.bigValueBytes;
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

  /// How often a chunk of keys is read again when the database changed while it was read.
  static const int _chunkAttempts = 3;

  /// The bytes the values of a row read in one piece may take together (two chunks: 1 MB by default, half the window).
  static int get _smallBytes => 2 * FluentProviderInternals.chunkBytes;

  /// The rows of a read ([_readPagedRows]); a read of whole rows that is too big for the window is repeated by key when
  /// [keyRows] (the same query selecting the key columns, and the extra columns of [all] if any) is given. [projection]:
  /// the table's columns the read selects (`null`: all of them).
  Future<List<Map<String, dynamic>>> _readRows({
    required Future<List<Map<String, dynamic>>> Function() all,
    required Future<QueryCursor> Function(int pageRows) paged,
    int? limit,
    bool fullRows = true,
    Future<List<Map<String, dynamic>>> Function()? keyRows,
    List<String>? projection,
  }) async {
    final int? bigFrom = keyRows != null && projection == null ? _bigValueBytes : null;
    if (bigFrom != null) return _readByKeys(keyRows!, null, bigFrom); // known big values: no failing first attempt
    try {
      final List<Map<String, dynamic>> rows = await _readPagedRows(all: all, paged: paged, limit: limit, fullRows: fullRows);
      _simulateWindow(rows);
      return rows;
    } on DatabaseException catch (e) {
      if (!isRowTooBig(e)) rethrow;
      if (keyRows != null) return _readByKeys(keyRows, e, null, projection);
      // Android before 9 finds a lost row by a count, a statement of its own: a write between the read and the count
      // that fills a `NULL` looks the same. Such a read is run once more before it fails.
      if (e is! FluentRowLostError) rethrow;
      return _readPagedRows(all: all, paged: paged, limit: limit, fullRows: fullRows);
    }
  }

  /// The stored rows matching [where], whole, for the library's own reads (a push, the rows around a captured write):
  /// like a read of the app, rows too big for the window are read by key and in chunks. [ex] is the executor of the
  /// running task ([executor]: inside a write its transaction, which the reads by key use too).
  Future<List<Map<String, Object?>>> _wholeRows(DatabaseExecutor ex, FluentFilter where, {int? limit}) {
    final String? condition = where.whereClause.isEmpty ? null : where.whereClause;
    Future<List<Map<String, dynamic>>> rows([List<String>? columns]) => ex.query(tableName.quotedIdentifier, columns: columns, where: condition, whereArgs: _args(where), limit: limit);
    return _wholeOrByKeys(() => rows(), keyRows: () => rows(keyColumnNames.quotedAll));
  }

  Future<List<Map<String, Object?>>> _wholeOrByKeys(Future<List<Map<String, dynamic>>> Function() all, {required Future<List<Map<String, dynamic>>> Function() keyRows}) async {
    final int? bigFrom = _bigValueBytes;
    if (bigFrom != null) return _readByKeys(keyRows, null, bigFrom);
    try {
      return _simulateWindow(await all());
    } on DatabaseException catch (e) {
      if (!isRowTooBig(e)) rethrow;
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

  /// The rows of [keyRows] (the keys, in the order of the original read) read by key; [original] is the window error
  /// that made the read go this way (`null` when `bigValueBytes` chose it), [bigFrom] the threshold of big values
  /// (default [FluentProviderInternals.chunkBytes]). Columns of a key row that are no key columns are added to its row.
  /// A key that appears more than once is read once. The rows of a [projection] have its columns only, in its order.
  Future<List<Map<String, dynamic>>> _readByKeys(Future<List<Map<String, dynamic>>> Function() keyRows, DatabaseException? original, int? bigFrom, [List<String>? projection]) async {
    final List<Map<String, dynamic>> keyed = await keyRows();
    final List<String> keyColumns = keyColumnNames.toList();
    final Map<String, FluentKey> keys = {}; // distinct keys by their match text, in order
    final List<String> order = [];
    for (final Map<String, dynamic> keyRow in keyed) {
      final FluentKey? key = keyFromRow(keyRow);
      if (key == null) {
        // a row without a key cannot be found again
        throw original ?? FluentQueryException('reading "$tableName" in chunks failed: a row has no key', code: FluentErrorCode.rowTooBig, hint: 'Give the table a primary key, or leave bigValueBytes unset for it.');
      }
      final String match = _rowMatch(keyRow, keyColumns);
      keys.putIfAbsent(match, () => key);
      order.add(match);
    }
    final List<String> columns = projection == null ? tableColumns.toList() : {...keyColumns, ...projection}.toList();
    final Map<String, Map<String, dynamic>> found = {};
    final List<String> distinct = keys.keys.toList();
    final int step = keysPerChunk(_maxParamsPerChunk);
    for (int i = 0; i < distinct.length; i += step) {
      final List<FluentKey> part = [for (final String m in distinct.sublist(i, math.min(i + step, distinct.length))) keys[m]!];
      found.addAll(await _readKeyChunk(part, keyColumns, columns, bigFrom));
    }
    final List<Map<String, dynamic>> rows = [];
    final Set<String> used = {};
    for (int r = 0; r < keyed.length; r++) {
      final Map<String, dynamic>? row = found[order[r]];
      if (row == null) continue; // deleted since the keys were read: it is not there any more
      if (projection != null) {
        rows.add({for (final String c in projection) c: row[c]});
        continue;
      }
      final Map<String, dynamic> extras = {for (final MapEntry<String, dynamic> e in keyed[r].entries) if (!keyColumnNames.contains(e.key)) e.key: e.value};
      // the same row twice (a linked row of two owners) gets its own map each time
      rows.add(extras.isEmpty && used.add(order[r]) ? row : {...row, ...extras});
    }
    FluentProviderInternals.chunkedRows += rows.length;
    return rows;
  }

  /// The match text of the stored key values of [row] (key row, size row and data row of one row give the same).
  String _rowMatch(Map<String, dynamic> row, List<String> keyColumns) => _valuesKey(keyColumns, [for (final String c in keyColumns) row[c]]);

  /// The rows of [keys] by match text, read again (up to [_chunkAttempts] times) while the database changes under them.
  Future<Map<String, Map<String, dynamic>>> _readKeyChunk(List<FluentKey> keys, List<String> keyColumns, List<String> columns, int? bigFrom) async {
    final DatabaseExecutor ex = executor;
    final FluentFilter where = _keysFilterOf(keys, stored: true);
    for (int attempt = 0; attempt < _chunkAttempts; attempt++) {
      final String? before = await _changeMark(ex);
      final Map<String, Map<String, dynamic>>? rows = await _readKeyChunkOnce(ex, where, keyColumns, columns, bigFrom);
      if (rows != null && before == await _changeMark(ex)) return rows;
    }
    throw FluentQueryException(
      'reading big rows of "$tableName" in chunks failed: the rows changed during every one of $_chunkAttempts attempts',
      code: FluentErrorCode.rowTooBig,
      hint: 'The rows are too big for one read on Android and were being written while they were read in chunks. Read them again, or keep large data in a file and store its path.',
    );
  }

  /// A mark that moves whenever the database may have changed: `PRAGMA data_version` (commits of other connections) and,
  /// on the main connection, `total_changes()` (changes of this connection, which `data_version` does not show).
  /// `null` inside a transaction: its calls run one after the other and other connections cannot commit meanwhile.
  Future<String?> _changeMark(DatabaseExecutor ex) async {
    if (FluentTransactionScope.of(dbName) != null) return null;
    final int? version = Sqflite.firstIntValue(await ex.rawQuery('PRAGMA data_version'));
    if (FluentReadScope.of(dbName) != null) return '$version'; // a pooled read-only connection changes nothing itself
    final int? own = Sqflite.firstIntValue(await ex.rawQuery('SELECT total_changes()'));
    return '$version:$own';
  }

  /// One reading of [columns] (the key among them) of the rows matching [where] (a chunk of keys): sizes first, then the rows without big values in one
  /// query, the others by set of big columns, then the chunks of each big value. `null`: a row changed under the reader
  /// (the caller reads the chunk again).
  Future<Map<String, Map<String, dynamic>>?> _readKeyChunkOnce(DatabaseExecutor ex, FluentFilter where, List<String> keyColumns, List<String> columns, int? bigFrom) async {
    final int chunk = FluentProviderInternals.chunkBytes;
    final String probe = [
      for (final String k in keyColumns) k.quotedIdentifier,
      for (int i = 0; i < columns.length; i++)
        'TYPEOF(${columns[i].quotedIdentifier}) AS "__fluent_t$i", LENGTH(CAST(${columns[i].quotedIdentifier} AS BLOB)) AS "__fluent_b$i"',
      "CAST('a' AS BLOB) AS __fluent_a", // the text encoding of the file, see _decodeText
    ].join(', ');
    final List<Map<String, dynamic>> sizes = await ex.rawQuery('SELECT $probe FROM ${tableName.quotedIdentifier} WHERE ${where.whereClause}', _sqlArgs(where.whereArgs));
    // The rows grouped by their set of big columns: each group is one query of its other columns.
    final Map<String, ({Set<int> big, List<FluentKey> keys})> groups = {};
    final Map<String, ({Set<int> big, Map<String, dynamic> size})> plans = {};
    for (final Map<String, dynamic> size in sizes) {
      final Set<int> big = _bigColumns(size, columns, bigFrom ?? chunk, _smallBytes);
      final ({Set<int> big, List<FluentKey> keys}) group = groups.putIfAbsent((big.toList()..sort()).join(','), () => (big: big, keys: []));
      group.keys.add(keyFromRow(size)!);
      plans[_rowMatch(size, keyColumns)] = (big: group.big, size: size); // the group's set: one instance per group
    }
    final Map<String, Map<String, dynamic>> rows = {};
    for (final ({Set<int> big, List<FluentKey> keys}) group in groups.values) {
      final List<String> small = [for (int i = 0; i < columns.length; i++) if (!group.big.contains(i)) columns[i]]; // key columns at least
      final FluentFilter keys = _keysFilterOf(group.keys, stored: true);
      final List<Map<String, dynamic>> got = _simulateWindow(
        await _readPagedRows(
          all: () => ex.query(tableName.quotedIdentifier, columns: small.quotedAll, where: keys.whereClause, whereArgs: _sqlArgs(keys.whereArgs)),
          paged: (int page) => ex.queryCursor(tableName.quotedIdentifier, columns: small.quotedAll, where: keys.whereClause, whereArgs: _sqlArgs(keys.whereArgs), bufferSize: page),
          limit: group.keys.length,
          fullRows: false,
        ),
      );
      if (got.length != group.keys.length) return null; // a row went away since it was measured
      for (final Map<String, dynamic> row in got) {
        final String match = _rowMatch(row, keyColumns);
        if (!identical(plans[match]?.big, group.big)) return null;
        rows[match] = group.big.isEmpty ? row : Map<String, dynamic>.of(row);
      }
    }
    for (final MapEntry<String, ({Set<int> big, Map<String, dynamic> size})> plan in plans.entries) {
      if (plan.value.big.isEmpty) continue;
      final Map<String, dynamic> size = plan.value.size;
      final FluentFilter one = _keyFilterOf(keyFromRow(size), stored: true);
      final Map<String, dynamic> row = rows[plan.key]!;
      for (final int i in plan.value.big) {
        final Uint8List? value = await _readChunks(ex, columns[i], one, length: size['__fluent_b$i'] as int, chunk: chunk, type: size['__fluent_t$i']! as String);
        if (value == null) return null;
        row[columns[i]] = size['__fluent_t$i'] == 'text' ? _decodeText(value, size['__fluent_a'] as Uint8List) : value;
      }
    }
    return rows;
  }

  /// The columns of one measured row ([size]) read in chunks: text / blob values over [threshold] bytes, then the
  /// biggest other text / blob values until the rest takes at most [budget] bytes. Key columns are never chunked.
  Set<int> _bigColumns(Map<String, dynamic> size, List<String> columns, int threshold, int budget) {
    int bytesOf(int i) => (size['__fluent_b$i'] as int?) ?? 0;
    final Set<int> big = {};
    final List<int> others = [];
    int small = 0;
    for (int i = 0; i < columns.length; i++) {
      final Object? type = size['__fluent_t$i'];
      final bool cuttable = (type == 'text' || type == 'blob') && !keyColumnNames.contains(columns[i]);
      if (cuttable && bytesOf(i) > threshold) {
        big.add(i);
      } else {
        small += bytesOf(i);
        if (cuttable) others.add(i);
      }
    }
    others.sort((a, b) => bytesOf(b).compareTo(bytesOf(a)));
    for (final int i in others) {
      if (small <= budget) break;
      big.add(i);
      small -= bytesOf(i);
    }
    return big;
  }

  /// The [length] bytes of one text / blob column of the row matching [where], read in chunks; `null` when the row
  /// changed meanwhile (gone, or its value is no longer of [type]): the caller reads it again.
  Future<Uint8List?> _readChunks(DatabaseExecutor ex, String column, FluentFilter where, {required int length, required int chunk, required String type}) async {
    final BytesBuilder bytes = BytesBuilder(copy: false);
    final String name = column.quotedIdentifier;
    final String sql = 'SELECT SUBSTR(CAST($name AS BLOB), ?, $chunk) AS v, TYPEOF($name) AS t FROM ${tableName.quotedIdentifier} WHERE ${where.whereClause} LIMIT 1';
    for (int start = 1; start <= length; start += chunk) {
      final List<Map<String, dynamic>> rows = _simulateWindow(await ex.rawQuery(sql, [start, ...?_sqlArgs(where.whereArgs)]));
      if (rows.isEmpty || rows.first['t'] != type) return null;
      final Object? part = rows.first['v'];
      if (part is! Uint8List) return null; // shorter than it was measured
      bytes.add(part);
    }
    return bytes.takeBytes();
  }

  /// The text stored as [bytes]. [sample] is the letter `a` in the encoding of the file: one byte in UTF-8 (what sqflite
  /// creates), two in a UTF-16 file another app made. A malformed text gives replacement characters, never an error.
  static String _decodeText(Uint8List bytes, Uint8List sample) {
    if (sample.length == 1) return utf8.decode(bytes, allowMalformed: true);
    final ByteData data = ByteData.sublistView(bytes);
    final Endian endian = sample.first == 0 ? Endian.big : Endian.little;
    return String.fromCharCodes([for (int i = 0; i + 1 < bytes.length; i += 2) data.getUint16(i, endian)]);
  }
}
