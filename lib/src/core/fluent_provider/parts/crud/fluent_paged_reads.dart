// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../../fluent_provider.dart';

/// What the provider knows about the size of its rows, for paged reads (see [_FluentPagedReads]).
class _FluentRowSizes {
  /// About the average bytes of a row; `null` until known.
  int? average;

  /// The biggest row seen, in bytes; `null` until known.
  int? largest;

  /// Whether the table was sampled (once; an empty table or a failed sample is not sampled again: writes and reads
  /// teach the sizes then).
  bool sampled = false;

  bool get known => average != null && largest != null;
}

/// Reads that may return many rows, fetched in pages on phones.
///
/// sqflite on Android sends a whole query result as one platform-channel message, built in the Java heap (about
/// 256 MB for an app); a result of about 100 MB kills the app, and nothing reaches Dart. On a phone
/// ([FluentProviderInternals.pagedReadsOn]) a read without a small `limit` goes through a cursor instead: each page
/// is its own message of about [FluentProviderInternals.pageBytes]. The page size in rows follows the table's rows:
/// learned from a sample of 16 rows on the first big read, from every paged read and from every write. Reads that fit
/// the first page cost one message, as before; the result is the same list in the same order.
extension _FluentPagedReads<T extends FluentStorable> on FluentProvider<T> {
  /// A limit up to this needs no page size: such a read is one message whatever its rows (16 rows of 2 MB at most).
  static const int _smallLimit = 16;

  /// Page sizes in rows stay within these bounds.
  static const int _minPageRows = 4;
  static const int _maxPageRows = 1000;

  /// No page should come near this, also when its rows are all as big as the biggest row seen.
  static const int _pageHardBytes = 32 << 20;

  /// The rows of a read: [all] in one message, or [paged] through a cursor of the page size it is given.
  /// [fullRows]: the read returns whole rows of this table (its sizes then teach the page size).
  Future<List<Map<String, dynamic>>> _readPagedRows({
    required Future<List<Map<String, dynamic>>> Function() all,
    required Future<QueryCursor> Function(int pageRows) paged,
    int? limit,
    bool fullRows = true,
  }) async {
    if (!FluentProviderInternals.pagedReadsOn || (limit != null && limit >= 0 && limit <= _smallLimit)) return all();
    final int page = await _pageRows();
    if (limit != null && limit >= 0 && limit <= page) return all();
    final QueryCursor cursor = await paged(page);
    final List<Map<String, dynamic>> rows = [];
    try {
      while (await cursor.moveNext()) {
        rows.add(cursor.current);
      }
    } finally {
      await cursor.close();
    }
    if (fullRows) _learnRowSizes(rows, whole: true);
    return rows;
  }

  /// The rows per page: about [FluentProviderInternals.pageBytes] of average rows, and never so many that rows as big
  /// as the biggest seen would pass [_pageHardBytes].
  Future<int> _pageRows() async {
    if (!_rowSizes.known && !_rowSizes.sampled) {
      _rowSizes.sampled = true;
      await _sampleRowSizes();
    }
    final int average = math.max(_rowSizes.average ?? 64 << 10, 1);
    final int largest = math.max(_rowSizes.largest ?? 2 << 20, average);
    final int rows = math.min(FluentProviderInternals.pageBytes ~/ average, _pageHardBytes ~/ largest);
    return rows.clamp(_minPageRows, _maxPageRows);
  }

  /// Measures 16 rows of the table (their stored bytes, in SQLite: no row crosses the platform channel). A failure
  /// leaves the sizes unknown: the pages are then sized for rows of up to 2 MB.
  Future<void> _sampleRowSizes() async {
    final Iterable<String> columns = tableColumns;
    if (columns.isEmpty) return;
    final String size = [for (final String c in columns) 'IFNULL(LENGTH(CAST(${c.quotedIdentifier} AS BLOB)), 0)'].join(' + ');
    try {
      final List<Map<String, Object?>> rows = await executor.rawQuery('SELECT $size AS n FROM ${tableName.quotedIdentifier} LIMIT $_smallLimit');
      if (rows.isEmpty) return; // an empty table teaches nothing; its writes will
      final List<int> sizes = [for (final Map<String, Object?> r in rows) (r['n'] as num?)?.toInt() ?? 0];
      _rowSizes
        ..average = sizes.reduce((a, b) => a + b) ~/ sizes.length
        ..largest = sizes.reduce(math.max);
    } catch (e) {
      FluentLog.debug('Row sizes could not be sampled; big reads use small pages', tag: '$tableName:read', context: {'error': FluentLog.redact('$e')});
    }
  }

  /// Rows measured per call at most (evenly spread over [rows]).
  static const int _measuredRows = 256;

  /// Learns from [rows] (stored values; up to [_measuredRows] of them, evenly spread). [whole]: whole rows of a read:
  /// the average follows the read, the biggest row seen shrinks by a quarter at most per read (a filtered read of
  /// small rows says nothing about the rest of the table). Written rows only make the sizes bigger.
  void _learnRowSizes(List<Map<String, Object?>> rows, {required bool whole}) {
    if (rows.isEmpty) return;
    int total = 0;
    int largest = 0;
    final int step = rows.length <= _measuredRows ? 1 : rows.length ~/ _measuredRows;
    int measured = 0;
    for (int i = 0; i < rows.length; i += step) {
      final Map<String, Object?> row = rows[i];
      measured++;
      int bytes = 0;
      for (final Object? v in row.values) {
        bytes += switch (v) {
          final String s => s.length,
          final Uint8List b => b.length,
          null => 1,
          _ => 8,
        };
      }
      total += bytes;
      if (bytes > largest) largest = bytes;
    }
    final int average = total ~/ measured;
    final _FluentRowSizes sizes = _rowSizes;
    if (whole && rows.length >= _smallLimit) {
      sizes
        ..average = average
        ..largest = math.max(largest, (sizes.largest ?? 0) * 3 ~/ 4);
    } else {
      sizes
        ..average = sizes.average == null ? average : math.max(sizes.average!, (sizes.average! * 3 + average) ~/ 4)
        ..largest = math.max(sizes.largest ?? 0, largest);
    }
  }
}
