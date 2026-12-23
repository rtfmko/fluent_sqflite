part of '../core/fluent_sqflite_internal.dart';

/// Dart values → SQLite values for columns without a converter, through the built-in codecs ([FluentTypeCodecs])
/// with the table's [FluentTableConfig]. Type special cases belong in the codecs, never here.
mixin FluentSqlSanitizer {
  /// The stored form of [value] with [config] and its type tag (`metaType`, `null` for plain `String` / `num` /
  /// `Uint8List` values and `null`), which the row writer puts into `_fs_metadata` when the column kind does not
  /// tell it. An unsupported type throws a [FluentArgumentException] ([FluentErrorCode.unsupportedValue]) naming
  /// [key] (else [tableName]). A `NaN` throws the same exception: SQLite stores it as `NULL`, which would silently
  /// lose the value (infinite doubles are stored as they are). A stored form that drops part of the value (the
  /// microseconds of a `DateTime` in the timestamp format) is written and reported once per column
  /// ([FluentIssueKind.precisionLost]). Query arguments ([sanitizeValueOnly]) are not checked.
  static ({dynamic value, String? metaType}) sanitize({required dynamic value, required FluentTableConfig config, String? tableName, String? key, bool allowNaN = false}) {
    if (value == null) return (value: null, metaType: null);
    if (!allowNaN && value is double && value.isNaN) {
      throw _unsupported(key ?? tableName ?? 'unknown', value, 'SQLite cannot store NaN (it would become NULL)',
        'Store null for "no value", or a finite number. If NaN is a real state of the field, keep it in a separate bool column or attach a FluentConverter that encodes it.',
      );
    }

    final ({Object value, String? tag, String? lost})? encoded;
    try {
      encoded = FluentTypeCodecs.encode(value as Object, config);
    } on JsonUnsupportedObjectError {
      throw _unsupported(key ?? tableName ?? 'unknown', value, 'the collection contains values JSON cannot encode (e.g. DateTime or a model)',
        'Convert them in buildJson (e.g. date.toIso8601String()), or attach a FluentJsonConverter with your own encoding.',
      );
    }
    if (encoded == null) {
      throw _unsupported(key ?? tableName ?? 'unknown', value, 'SQLite cannot store a ${value.runtimeType}',
        'Return a supported value from buildJson, or attach a FluentConverter to this column (FluentDbColumn.converted). '
        'A relation must be declared as a FluentRelation.',
      );
    }
    if (encoded.lost != null && !allowNaN) _reportLost(encoded.lost!, tableName, key, value);
    return (value: encoded.value, metaType: encoded.tag);
  }

  static final RegExp _decimalText = RegExp(r'^[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?$');
  static final RegExp _integerText = RegExp(r'^[+-]?\d+$');

  /// The last check before a value (already in its stored form: after the codec or the column's converter) is written:
  /// the one place for what SQLite would silently change. Refused with a [FluentArgumentException]
  /// ([FluentErrorCode.unsupportedValue]) and a hint, nothing is written:
  /// - text that is no number (or an integer beyond 64 bits, which SQLite turns into a rounded double) in an
  ///   INTEGER / REAL column ([type]; numeric text that converts without loss stays allowed);
  /// - text with a lone UTF-16 surrogate (UTF-8 would replace it with U+FFFD).
  /// Cheap: only text is looked at, the numeric rule only for numeric columns.
  static void checkStored(Object? stored, FluentDbDataType? type, {String? tableName, required String key}) {
    if (stored is Uint8List) {
      if (stored.length > largeValueBytes) _reportLarge(stored.length, tableName, key);
      return;
    }
    if (stored is! String) return;
    if (stored.length > largeValueBytes) {
      _reportLarge(stored.length, tableName, key); // UTF-8 has at least one byte per UTF-16 unit: no need to count
    } else if (stored.length * 3 > largeValueBytes) {
      final int bytes = _utf8Length(stored);
      if (bytes > largeValueBytes) _reportLarge(bytes, tableName, key);
    }
    if (nulCutsText && stored.contains('\u0000')) _reportNul(tableName, key);
    if (_hasLoneSurrogate(stored)) {
      throw _unsupported(key, stored, 'the text contains a lone UTF-16 surrogate, which UTF-8 storage would silently replace with U+FFFD${tableName == null ? '' : ' (table "$tableName")'}',
        'Remove or replace the broken character before saving or store the value as a Uint8List / with a FluentConverter that encodes it.',
      );
    }
    if (type != FluentDbDataType.integer && type != FluentDbDataType.real) return;
    final String text = stored.trim();
    final bool fits = _decimalText.hasMatch(text) && (!_integerText.hasMatch(text) || int.tryParse(text) != null);
    if (fits) return;
    throw _unsupported(key, stored, 'a text value cannot be stored in the ${type == FluentDbDataType.integer ? 'INTEGER' : 'REAL'} column without SQLite changing it (not a number, or an integer beyond 64 bits)${tableName == null ? '' : ' (table "$tableName")'}',
      'Save a number, or declare the column as TEXT (or a BigInt / FluentConverter column with a TEXT type) when it holds text or integers beyond 64 bits.',
    );
  }

  /// The stored size (bytes) above which a saved value, or a whole saved row, is reported
  /// ([FluentIssueKind.largeValue]): Android reads rows through a 2 MB `CursorWindow`, and a row this big comes close
  /// to it (the library then reads it back in chunks, which costs more).
  static const int largeValueBytes = 1024 * 1024;

  /// Reports once per table that the values of one saved [row] together come close to the Android window
  /// ([largeValueBytes]), when no single value was reported already. Cheap: only text and bytes are measured, and
  /// only text over 256 characters is counted in UTF-8 bytes.
  static void checkRow(Map<String, Object?> row, String? tableName) {
    // First pass, O(columns): a text takes between 1 and 3 bytes per UTF-16 unit (a surrogate pair: 2 units, 4 bytes),
    // so when even the upper bound stays under the limit no byte count is needed (the usual row).
    int upper = 0;
    for (final Object? v in row.values) {
      upper += switch (v) {
        final Uint8List b => b.length,
        final String s => s.length * 3,
        _ => 0,
      };
    }
    if (upper <= largeValueBytes) return;
    int total = 0;
    int largest = 0;
    for (final Object? v in row.values) {
      final int size = switch (v) {
        final Uint8List b => b.length,
        final String s => s.length > 256 ? (s.length > largeValueBytes ? s.length : _utf8Length(s)) : s.length, // short text: its length is close enough
        _ => 0,
      };
      total += size;
      if (size > largest) largest = size;
    }
    if (total > largeValueBytes && largest <= largeValueBytes) _reportLarge(total, tableName, '*', row: true);
  }

  /// The UTF-8 size of [text] without encoding it (only called for long text).
  static int _utf8Length(String text) {
    int bytes = 0;
    final int n = text.length;
    for (int i = 0; i < n; i++) {
      final int c = text.codeUnitAt(i);
      if (c < 0x80) {
        bytes++;
      } else if (c < 0x800) {
        bytes += 2;
      } else if (c >= 0xD800 && c <= 0xDBFF && i + 1 < n && (text.codeUnitAt(i + 1) & 0xFC00) == 0xDC00) {
        bytes += 4;
        i++;
      } else {
        bytes += 3;
      }
    }
    return bytes;
  }

  /// Reports once per column that a value of [bytes] was saved: readable here, maybe not on Android.
  static void _reportLarge(int bytes, String? tableName, String key, {bool row = false}) {
    final String size = (bytes / (1024 * 1024)).toStringAsFixed(1);
    FluentLog.issue(
      FluentIssueKind.largeValue,
      '${row ? 'A row' : 'A value of "$key"'}${tableName == null ? '' : ' in "$tableName"'} is $size MB: '
      'Android reads rows through a 2 MB CursorWindow, so a row this big is read back in chunks there (slower, one extra read per chunk).',
      table: tableName,
      subject: key,
      tag: 'FluentSqlSanitizer',
      hint: 'Keep large data (images, files, big JSON) in a file and store its path in the column, or split it over several rows. '
          'Reads through find / findById / findMaps still work; a raw query, a search or an aggregate over such a row can fail with rowTooBig.',
    );
  }

  static bool _hasLoneSurrogate(String text) {
    final int n = text.length;
    for (int i = 0; i < n; i++) {
      final int c = text.codeUnitAt(i);
      if (c < 0xD800 || c > 0xDFFF) continue;
      if (c <= 0xDBFF && i + 1 < n && (text.codeUnitAt(i + 1) & 0xFC00) == 0xDC00) {
        i++;
        continue;
      }
      return true;
    }
    return false;
  }

  /// Whether the platform's sqflite cuts a text at an embedded NUL when it is written (iOS and macOS, which share
  /// `sqflite_darwin`: `'a\u0000b'` is stored as `'a'`); `null` (default): true on iOS / macOS while the sqflite plugin
  /// is the database factory (`sqflite_common_ffi`, used by desktop tests, keeps the NUL). Tests set it.
  static bool? nulCuts;

  /// [nulCuts] resolved: the checked default is the platform and the factory in use.
  static bool get nulCutsText => nulCuts ?? ((Platform.isIOS || Platform.isMacOS) && (databaseFactoryOrNull == null || identical(databaseFactoryOrNull, databaseFactorySqflitePlugin)));

  /// Reports once per column that a saved text holds a NUL, which this platform cuts off (the rest of the text is lost).
  static void _reportNul(String? tableName, String key) {
    FluentLog.issue(
      FluentIssueKind.precisionLost,
      'A text of "$key"${tableName == null ? '' : ' in "$tableName"'} holds a NUL character (\\u0000): sqflite on iOS / macOS stores the text only up to it, the rest is lost.',
      table: tableName,
      subject: '$key:nul',
      tag: 'FluentSqlSanitizer',
      hint: 'Remove the NUL before saving (value.replaceAll("\\u0000", "")) or store the value as a Uint8List / with a FluentConverter that encodes it.',
    );
  }

  /// Reports once per column that the stored form of [value] drops its [lost] part.
  static void _reportLost(String lost, String? tableName, String? key, Object? value) {
    final String column = key ?? 'unknown';
    if (lost == FluentTypeCodecs.ambiguousHour) {
      FluentLog.issue(
        FluentIssueKind.precisionLost,
        'A local DateTime of "$column"${tableName == null ? '' : ' in "$tableName"'} lies in the hour repeated when the clocks go back; '
        'ISO text of a local time has no offset, so it reads back one hour earlier (the first of the two instants with that wall-clock time).',
        table: tableName,
        subject: '$column:hour',
        tag: 'FluentSqlSanitizer',
        hint: 'Save UTC values (value.toUtc(), read back as UTC) or store the column as a timestamp, which keeps the instant: '
            'FluentTableConfig(dateTimeFormat: FluentDateTimeFormat.timestamp). The wall-clock time itself was saved.',
        code: '@override\nFluentTableConfig get tableConfig => const FluentTableConfig(dateTimeFormat: FluentDateTimeFormat.timestamp);',
      );
      return;
    }
    FluentLog.issue(
      FluentIssueKind.precisionLost,
      'The ${value.runtimeType} values of "$column"${tableName == null ? '' : ' in "$tableName"'} lose their $lost: the timestamp format keeps milliseconds.',
      table: tableName,
      subject: column,
      tag: 'FluentSqlSanitizer',
      hint: 'Keep microseconds with FluentTableConfig(dateTimeFormat: FluentDateTimeFormat.iso8601) (stored as ISO text) '
          'or a FluentConverter on the column; or round the value to milliseconds before saving.',
      code: '@override\nFluentTableConfig get tableConfig => const FluentTableConfig(dateTimeFormat: FluentDateTimeFormat.iso8601);',
    );
  }

  static FluentArgumentException _unsupported(String key, Object? value, String why, String hint) => FluentLog.raise(
    FluentArgumentException(
      'value of "$key"',
      '$why${FluentLog.showSqlArguments ? ' (value: $value)' : ''}.',
      code: FluentErrorCode.unsupportedValue,
      hint: hint,
    ),
    tag: 'FluentSqlSanitizer',
  );

  /// Only the stored value of [sanitize] (query arguments need no type tag).
  static dynamic sanitizeValueOnly(dynamic value, FluentTableConfig config) => sanitize(value: value, config: config, tableName: 'query_builder', allowNaN: true).value;
}
