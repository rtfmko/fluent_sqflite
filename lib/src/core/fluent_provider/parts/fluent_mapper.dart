// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

// ignore_for_file: avoid_redundant_argument_values

part of '../fluent_provider.dart';

/// Model → row serialization: stores Dart values, drops relation fields and leaves the library columns (soft delete,
/// timestamps, sync versions) to the row writer.
extension _FluentMapper<T extends FluentStorable> on FluentProvider<T> {
  /// [_prepareSqlJson] of every item of [items]. A long list is prepared in slices of one frame budget with a pause for
  /// the event loop between them (like [_mapRows] on the way back): 100 000 models were one 800 ms block of the UI
  /// isolate (`buildJson`, the codecs and the checks of each row). A short list pays one clock read per row and never
  /// pauses.
  Future<List<Map<String, dynamic>>> _prepareSqlJsons(List<T> items) async {
    final _FluentSlicer slicer = _FluentSlicer(_globalConfig, items.length);
    final List<Map<String, dynamic>> rows = [];
    for (final T item in items) {
      rows.add(_prepareSqlJson(item));
      await slicer.tick();
    }
    return rows;
  }

  /// The row of [item]: `buildJson()` plus the values the library keeps for it (generated key, reference columns),
  /// only table columns, relation fields left out, each value stored by its converter or the built-in codec. Type tags
  /// the column kind does not cover go to `_fs_metadata` (cleared otherwise); the expiry is set from `timeToLive`.
  Map<String, dynamic> _prepareSqlJson(T item) {
    // A copy: buildJson may return a const or unmodifiable map. Values the library keeps for the instance (generated
    // key, reference columns without a model field) are added to it.
    // buildJson always wins (the user may change a key after the first save); the library's values only fill what
    // buildJson leaves null or does not return. `primaryKeyValue` and `key` follow the same rule.
    final Map<String, dynamic> rawJson = {...item.buildJson()};
    for (final MapEntry<String, dynamic> kept in item.metadata.entries) {
      if (rawJson[kept.key] == null) rawJson[kept.key] = kept.value;
    }
    for (final String k in keyColumnNames) {
      if (rawJson.containsKey(k)) rawJson[k] = item.keyValueOf(k, rawJson[k]); // a key replaced by a conflictOn match
    }

    final Set<String> relKeys = relationKeys;
    final Set<String> validColumns = tableColumns;
    final Map<String, dynamic> finalSqlJson = {};
    Map<String, String>? typeMetadata;

    for (final MapEntry<String, dynamic> entry in rawJson.entries) {
      final String key = entry.key;
      final dynamic value = entry.value;

      // Relation values are saved through their own tables, never as columns.
      if (relKeys.contains(key)) continue;

      if (!validColumns.contains(key)) {
        continue;
      }

      final FluentConverter<Object?, Object?>? converter = _converters[key];
      if (converter != null) {
        final ({Object? value, String? note}) stored = FluentSqlSanitizer.converted(_convert(key, value, converter, toSql: true), _tableConfig);
        FluentSqlSanitizer.checkStored(stored.value, _numericColumns[key], tableName: tableName, key: key);
        finalSqlJson[key] = stored.value;
        if (stored.note case final String note) FluentTypeCodecs.addNote(typeMetadata ??= {}, key, note);
        continue;
      }

      final ({dynamic value, String? metaType, String? note}) result = FluentSqlSanitizer.sanitize(value: value, config: _tableConfig, tableName: tableName, key: key);
      FluentSqlSanitizer.checkStored(result.value, _numericColumns[key], tableName: tableName, key: key);
      finalSqlJson[key] = result.value;

      // The column kind already tells how to read the value back: no per-row metadata needed.
      if (result.metaType != null && result.metaType != _valueKinds[key]?.tag) {
        typeMetadata ??= {};
        typeMetadata[key] = result.metaType!;
      }
      if (result.note case final String note) FluentTypeCodecs.addNote(typeMetadata ??= {}, key, note);
    }

    const String metaColumn = _metadataColumn;
    if (typeMetadata != null && typeMetadata.isNotEmpty) {
      finalSqlJson[metaColumn] = jsonEncode(typeMetadata);
    } else if (validColumns.contains(metaColumn)) {
      finalSqlJson[metaColumn] = null; // clear stale metadata of an updated row
    }

    // The soft-delete state is never written by a save: only delete / restore change it.
    if (item is FluentSoftDeletable) finalSqlJson.remove((item as FluentSoftDeletable).softDeleteColumn);
    // Sync versions are kept by the row writer.
    final ({String version, String synced, String changed, String mark})? sync = _syncColumns;
    if (sync != null) {
      finalSqlJson
        ..remove(sync.version)
        ..remove(sync.synced)
        ..remove(sync.changed)
        ..remove(sync.mark);
    }
    // Creation / modification times are set by the row writer.
    final ({String created, String updated})? times = _timestampColumns;
    if (times != null) {
      finalSqlJson
        ..remove(times.created)
        ..remove(times.updated);
    }

    final Duration? timeToLive = item.timeToLive;

    final int? expiry = timeToLive == null ? null : FluentClock.now().add(timeToLive).millisecondsSinceEpoch;
    if (expiry != null) {
      finalSqlJson[_expiryColumn] = expiry;
      _mayExpire = true;
    }

    FluentSqlSanitizer.checkRow(finalSqlJson, tableName);
    return finalSqlJson;
  }

  /// A filter [value] stored like [column] stores it on save: the column's converter (also the enum converter of
  /// `enumValues`), epoch milliseconds for the library's time columns (timestamps, soft delete, expiry), else the
  /// built-in codec with this table's settings. A value that is not the converter's Dart type (already in its stored
  /// form, e.g. `'paid'` or `2` for an enum) is used as it is; a value of its Dart type the converter fails on throws
  /// a [FluentArgumentException]. [column] `null` (unknown, an expression): the codec.
  Object? _filterValue(Object? value, String? column) {
    if (value == null) return null;
    if (column != null) {
      final FluentConverter<Object?, Object?>? converter = _converters[column];
      if (converter != null) {
        // A value that is not the converter's Dart type is in its stored form already (`'paid'` for an enum).
        if (!converter.acceptsValue(value)) return FluentSqlSanitizer.sanitizeValueOnly(value, _tableConfig);
        final Object? stored;
        try {
          stored = converter.encode(value);
        } catch (e, s) {
          // Filtering with the unconverted value would silently match the wrong rows.
          throw FluentLog.raise(
            FluentArgumentException(
              'where',
              'the filter value for "$tableName.$column" could not be converted by ${converter.runtimeType}: ${FluentLog.redact('$e')}',
              hint: 'Pass a value the converter takes, or the stored form of the value itself.',
              cause: e,
              stackTrace: s,
            ),
            tag: '$tableName:filter',
          );
        }
        return FluentSqlSanitizer.sanitizeValueOnly(stored, _tableConfig); // escapes a NUL like the write does
      }
      if (value is DateTime && _isTimeColumn(column)) return value.millisecondsSinceEpoch;
    }
    return FluentSqlSanitizer.sanitizeValueOnly(value, _tableConfig);
  }

  /// Whether [column] is written by the library as epoch milliseconds (timestamps, soft-delete stamp, expiry).
  bool _isTimeColumn(String column) {
    final ({String created, String updated})? times = _timestampColumns;
    return column == _expiryColumn || column == _softDeleteColumn || (times != null && (column == times.created || column == times.updated));
  }
}

/// Gives the event loop a turn after every frame budget of work on a list of [rows] or more than `sliceAfterRows`
/// (the same rule as the sliced mapping of a read): a short list pays nothing, [tick] returns at once.
class _FluentSlicer {
  /// [budgetFactor] stretches the budget: the plain loops of a save (match keys, lookup result, keys handed back) pause
  /// after 3 budgets (12 ms of a 16 ms frame) because each pause costs about a frame of wall time on a phone.
  _FluentSlicer(FluentConfig config, int rows, {int budgetFactor = 1})
    : _sliced = budgetFactor > 0 && config.sliceAfterRows > 0 && rows >= config.sliceAfterRows,
      _budget = FluentTuner().frameBudget(config).inMicroseconds * budgetFactor;

  final bool _sliced;
  final int _budget;
  final Stopwatch _work = Stopwatch()..start();
  int _sliceStart = 0;

  /// Call after each unit of work: pauses for a frame when the slice used its budget.
  Future<void> tick() async {
    if (!_sliced || _work.elapsedMicroseconds - _sliceStart < _budget) return;
    _work.stop();
    FluentProviderInternals.slicerPauses++;
    final Stopwatch paused = Stopwatch()..start();
    await Future<void>.delayed(Duration.zero); // let the UI render a frame
    FluentProviderInternals.slicerPausedMicros += paused.elapsedMicroseconds;
    _work.start();
    _sliceStart = _work.elapsedMicroseconds;
  }
}
