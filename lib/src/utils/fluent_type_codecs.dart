part of '../core/fluent_sqflite_internal.dart';

/// One built-in conversion between a Dart type SQLite cannot store and the stored value.
///
/// [tag] is what `_fs_metadata` and [FluentValueKind.tag] record, so stored rows keep reading back after upgrades;
/// [decode] is lenient and idempotent (a value that already has its Dart type, or text written by raw SQL, works).
/// [lost] says what [encode] drops of a value (`null`: nothing), so the sanitizer can report it.
class _FluentCodec {
  const _FluentCodec(this.tag, this.accepts, this.encode, this.decode, {this.lost});

  final String tag;
  final bool Function(Object value) accepts;
  final Object Function(Object value, FluentTableConfig config) encode;
  final Object Function(Object stored) decode;
  final String? Function(Object value, FluentTableConfig config)? lost;
}

/// The built-in conversions, in the order they are tried when writing: one table for writing (`sanitize`) and reading
/// (`restore`). Columns with a [FluentConverter] (explicit, or an enum with `enumValues`) bypass it.
// ignore: avoid_classes_with_only_static_members
abstract final class FluentTypeCodecs {
  static final List<_FluentCodec> _codecs = [
    _FluentCodec('bool', (v) => v is bool, (v, _) => (v as bool) ? 1 : 0, (s) {
      if (s is num) return s != 0;
      if (s is String) return s == '1' || s.toLowerCase() == 'true';
      return s;
    }),
    _FluentCodec(
      'datetime_utc',
      (v) => v is DateTime && v.isUtc,
      _storedTime,
      (s) => _dateTime(s, utc: true),
      lost: _lostMicroseconds,
    ),
    _FluentCodec(
      'datetime',
      (v) => v is DateTime,
      _storedTime,
      (s) => _dateTime(s, utc: false),
      lost: _lostMicroseconds,
    ),
    _FluentCodec('duration', (v) => v is Duration, (v, _) => (v as Duration).inMicroseconds, (s) => s is int ? Duration(microseconds: s) : s),
    _FluentCodec('bigint', (v) => v is BigInt, (v, _) => v.toString(), (s) => s is BigInt ? s : (BigInt.tryParse(s.toString()) ?? s)),
    // A RegExp with the default flags is stored as its pattern (the only form before 2.0, still read); any other flag
    // makes it a JSON list [pattern, caseSensitive, multiLine, unicode, dotAll] under its own tag.
    _FluentCodec('regexp', (v) => v is RegExp && v.isCaseSensitive && !v.isMultiLine && !v.isUnicode && !v.isDotAll, (v, _) => (v as RegExp).pattern, (s) => s is RegExp ? s : RegExp(s.toString())),
    _FluentCodec(
      'regexp_flags',
      (v) => v is RegExp,
      (v, _) {
        final RegExp r = v as RegExp;
        return jsonEncode([r.pattern, r.isCaseSensitive, r.isMultiLine, r.isUnicode, r.isDotAll]);
      },
      (s) {
        if (s is RegExp) return s;
        final List<dynamic> parts = jsonDecode(s.toString()) as List<dynamic>;
        return RegExp(parts[0] as String, caseSensitive: parts[1] as bool, multiLine: parts[2] as bool, unicode: parts[3] as bool, dotAll: parts[4] as bool);
      },
    ),
    _FluentCodec('uri', (v) => v is Uri, (v, _) => v.toString(), (s) => s is Uri ? s : (Uri.tryParse(s.toString()) ?? s)),
    _FluentCodec('color', (v) => v is Color, (v, _) => (v as Color).toARGB32(), (s) => s is int ? Color(s) : s),
    _FluentCodec('locale', (v) => v is Locale, (v, _) => (v as Locale).toLanguageTag(), (s) {
      if (s is! String) return s;
      // language[-Script][-REGION]: `zh-Hant-TW` keeps its script and region.
      final List<String> parts = s.split(RegExp('[-_]'));
      String? script;
      String? country;
      for (final String part in parts.skip(1)) {
        if (script == null && country == null && part.length == 4) {
          script = part;
        } else if (country == null && (part.length == 2 || part.length == 3)) {
          country = part;
        }
      }
      return Locale.fromSubtags(languageCode: parts[0], scriptCode: script, countryCode: country);
    }),
    _FluentCodec('timeofday', (v) => v is TimeOfDay, (v, _) {
      final TimeOfDay t = v as TimeOfDay;
      return '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
    }, (s) {
      if (s is! String) return s;
      final List<String> parts = s.split(':');
      return parts.length == 2 ? TimeOfDay(hour: int.tryParse(parts[0]) ?? 0, minute: int.tryParse(parts[1]) ?? 0) : s;
    }),
    _FluentCodec('json', (v) => v is Map || v is List, (v, _) => jsonEncode(v), (s) {
      if (s is! String) return s;
      try {
        return jsonDecode(s) as Object;
      } catch (_) {
        return s;
      }
    }),
    _FluentCodec('enum', (v) => v is Enum, (v, c) => c.storeEnumsAsNames ? (v as Enum).name : (v as Enum).index, (s) => s),
  ];

  static final Map<String, _FluentCodec> _byTag = {for (final _FluentCodec c in _codecs) c.tag: c};

  /// The stored form of the `DateTime` [value] in the table's format.
  static Object _storedTime(Object value, FluentTableConfig config) {
    final DateTime time = value as DateTime;
    return switch (config.dateTimeFormat) {
      FluentDateTimeFormat.timestamp => time.millisecondsSinceEpoch,
      FluentDateTimeFormat.timestampMicros => time.microsecondsSinceEpoch,
      FluentDateTimeFormat.iso8601 => fluentIsoText(time),
    };
  }

  /// The timestamp format keeps milliseconds: the microseconds of [value] are dropped.
  static String? _lostMicroseconds(Object value, FluentTableConfig config) =>
      config.dateTimeFormat == FluentDateTimeFormat.timestamp && (value as DateTime).microsecond != 0 ? 'microseconds' : null;

  // Texts with a NUL, for a platform that cuts a text at the first one. The escaped form tells so itself (it ends with
  // [_escapedEnd]), so it reads back whole wherever the bare value is seen: keys, references, groups, renamed columns.

  /// The private-use character that starts an escape in an escaped text.
  static const String _escape = '\uE000';

  /// The end of an escaped text.
  static const String _escapedEnd = '\uE000\uE001';

  static final RegExp _escapes = RegExp('$_escape([0e])');

  /// [text] without NUL characters, for [unescapeNul]; a text without one stays as it is (so does an escaped text).
  static String escapeNul(String text) =>
      text.contains('\u0000') ? '${text.replaceAll(_escape, '${_escape}e').replaceAll('\u0000', '${_escape}0')}$_escapedEnd' : text;

  /// The stored [value] with an escaped text ([escapeNul]) as it was saved; anything else is returned as it is. Runs for
  /// every value read: other texts cost one look at their last character.
  static Object unescapeNul(Object value) {
    if (value is! String || value.isEmpty || value.codeUnitAt(value.length - 1) != 0xE001) return value;
    if (!value.endsWith(_escapedEnd) || !value.contains('${_escape}0')) return value;
    return value.substring(0, value.length - _escapedEnd.length).replaceAllMapped(_escapes, (m) => m[1] == '0' ? '\u0000' : _escape);
  }

  // Value notes: what the stored form cannot hold goes into `_fs_metadata` of the row, under [noteKey] of its column.
  // Only rows that would lose something get one. Versions that do not know notes skip them and read the value as before.

  /// Starts the key of a note. A NUL: SQLite allows it in no column name, so a note never takes the key of a column's
  /// type tag. In the JSON text it is written as an escape.
  static const String _notePrefix = '\u0000';

  /// The metadata key of a note about the time in [column], which has a type tag beside it.
  static String noteKey(String column) => '$_notePrefix$column';

  /// Puts [note] of [column] into [tags]. The one of `-0.0` takes the key of the type tag, which a number never has: an
  /// older version that updates the column then clears it (nothing else tells a new `0.0` from the `-0.0` of the note).
  static void addNote(Map<String, String> tags, String column, String note) => tags[note == _negZero ? column : noteKey(column)] = note;

  /// Whether the metadata entry [key]: [value] is a note, not a type tag.
  static bool isNote(String key, String value) => value == _negZero || key.startsWith(_notePrefix);

  /// The column a metadata key (a type tag or a note) belongs to.
  static String columnOfKey(String key) => key.startsWith(_notePrefix) ? key.substring(1) : key;

  /// `-0.0`: SQLite before 3.55 stores it as `0.0` in a REAL column.
  static const String _negZero = 'negzero';

  /// Prefix of the note of a local time stored as ISO text that means the second pass of a repeated hour:
  /// `late:<microseconds since the epoch of the first pass>` (what the text parses to).
  static const String _late = 'late:';

  /// The note of a value written as [stored], or `null` when nothing is lost. [original] is the value before the codec (of
  /// a converter column: the stored value itself).
  static String? noteOf(Object stored, Object original, FluentTableConfig config) {
    if (stored is double) return stored == 0 && stored.isNegative ? _negZero : null;
    if (original is! DateTime || original.isUtc || config.dateTimeFormat != FluentDateTimeFormat.iso8601) return null;
    // What the text parses to: the first instant with this wall-clock time.
    final DateTime first = DateTime(original.year, original.month, original.day, original.hour, original.minute, original.second, original.millisecond, original.microsecond);
    return first != original && _laterTwin(first) == original ? '$_late${first.microsecondsSinceEpoch}' : null;
  }

  /// The stored value of a column with the [note] applied that concerns the SQLite value itself (before the codec or
  /// converter reads it). A value changed since (raw SQL) is returned as it is.
  static Object restoreStored(String note, Object stored) => note == _negZero && stored is double && stored == 0 ? -0.0 : stored;

  /// The decoded value of a column with the [note] applied that concerns the Dart value (the instant of a time). The
  /// note names the value it was made for: a later raw write makes it stale.
  static Object restoreDecoded(String note, Object value) {
    if (value is! DateTime || !note.startsWith(_late)) return value;
    return int.tryParse(note.substring(_late.length)) == value.microsecondsSinceEpoch ? _laterTwin(value) ?? value : value;
  }

  /// The later instant with the same local wall-clock time as [first] (the second pass of a repeated hour), or `null`.
  /// Clocks go back by 30 minutes (Lord Howe Island), one hour, or two hours (Antarctica/Troll).
  static DateTime? _laterTwin(DateTime first) {
    for (final int minutes in const [30, 60, 120]) {
      final DateTime later = first.add(Duration(minutes: minutes));
      if (later.hour == first.hour && later.minute == first.minute && later.day == first.day) return later;
    }
    return null;
  }

  /// Whether [text] is ISO-8601 text with a three-digit fraction (`...:00.123Z`): the form earlier versions wrote.
  /// Mixed with the six-digit form of [fluentIsoText] in one column, it sorts and compares wrongly within one millisecond.
  static bool isShortIso(String text) => _shortIso.hasMatch(text);

  static final RegExp _shortIso = RegExp(r'^[+-]?\d{4,6}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}(?:Z|[+-]\d\d:?\d\d)?$');

  /// A stored time: a number in the unit of its column ([micros]: microseconds, else milliseconds, whose fraction holds
  /// the microseconds of a column that left the `timestampMicros` format), else ISO text.
  static Object _dateTime(Object s, {required bool utc, bool micros = false}) {
    if (s is DateTime) return s;
    final String text = s is num ? '' : s.toString();
    final num? number = s is num ? s : (int.tryParse(text) ?? double.tryParse(text));
    if (number != null && (s is num || number.isFinite)) {
      if (micros) return DateTime.fromMicrosecondsSinceEpoch(number.toInt(), isUtc: utc);
      if (number is int || number == number.truncateToDouble()) return DateTime.fromMillisecondsSinceEpoch(number.toInt(), isUtc: utc);
      return DateTime.fromMicrosecondsSinceEpoch((number * 1000).round(), isUtc: utc);
    }
    final DateTime? parsed = DateTime.tryParse(text);
    return parsed == null ? s : (utc ? parsed.toUtc() : parsed);
  }

  /// The stored value of [value], its type tag (`null` for plain SQLite values) and what the stored form drops of it
  /// ([lost], e.g. `'microseconds'`; `null`: nothing), or `null` for a type no codec takes. A collection JSON cannot
  /// encode throws a `JsonUnsupportedObjectError` (the sanitizer reports both).
  static ({Object value, String? tag, String? lost})? encode(Object value, FluentTableConfig config) {
    if (value is String || value is num || value is Uint8List) return (value: value, tag: null, lost: null);
    for (final _FluentCodec c in _codecs) {
      if (c.accepts(value)) return (value: c.encode(value, config), tag: c.tag, lost: c.lost?.call(value, config));
    }
    return null;
  }

  /// Whether [tag] marks a `DateTime`.
  static bool isTime(String tag) => tag == 'datetime' || tag == 'datetime_utc';

  /// Whether [tag] is one a stored row may carry (a codec tag or `enum`).
  static bool knows(String tag) => tag == 'enum' || _byTag.containsKey(tag);

  /// [stored] read back as the Dart type of [tag]; [stored] itself when the tag is unknown or nothing applies.
  /// Enums need their [enumValues] (`FluentStorable.enumValues`). Stored text that cannot become the type (a RegExp
  /// that does not compile, a time outside the DateTime range) throws; the row mapping turns that into a
  /// [FluentSchemaException] naming the table and column. [micros]: a number of the column is a time in microseconds.
  static Object? decode(String tag, Object stored, {List<Enum>? enumValues, bool micros = false}) {
    if (micros && isTime(tag)) return _dateTime(stored, utc: tag == 'datetime_utc', micros: true);
    if (tag == 'enum') return enumValues == null ? stored : (FluentEnumConverter.lookup(enumValues, stored) ?? stored);
    return _byTag[tag]?.decode(stored) ?? stored;
  }
}
