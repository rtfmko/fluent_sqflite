// ignore_for_file: implementation_imports, depend_on_referenced_packages
import 'dart:convert';
import 'dart:typed_data';

import 'package:fluent_sqflite/src/internal.dart' show FluentSilentWindow;
import 'package:sqflite_common/src/factory.dart' show SqfliteDatabaseFactory;
import 'package:sqflite_common/src/mixin/import_mixin.dart' show SqfliteInvokeHandler, buildDatabaseFactory;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Reads like sqflite on Android 7.0 to 8.1: a row over [windowBytes] comes back as `NULL`s in every column, the key
/// included, without an error (seen on emulators of API 24, 26 and 27; API 28 throws). Covers queries, cursor pages and
/// the queries of a batch, and counts the statements that read.
///
/// ```dart
/// final window = await SilentWindowFactory.install(windowBytes: 60 * 1024); // before the databases open
/// ...
/// window.uninstall();
/// ```
class SilentWindowFactory {
  SilentWindowFactory._(this._previous, this.windowBytes);

  final DatabaseFactory _previous;

  /// The size of the window in bytes.
  int windowBytes;

  /// How many rows were lost.
  int lost = 0;

  /// Called after each `query` ran, before its result is delivered: what `execute` runs on the same native connection
  /// falls between a read and its check.
  Future<void> Function(String sql, Future<void> Function(String sql) execute)? afterRead;

  /// The SQL of every read, oldest first.
  final List<String> reads = [];

  static int _bytes(Object? v) => switch (v) {
    final String s => utf8.encode(s).length,
    final Uint8List b => b.length,
    _ => 8,
  };

  Object? _through(Object? result) {
    if (result is! Map || result['rows'] is! List) return result;
    return {
      ...result,
      'rows': [for (final Object? row in result['rows'] as List) _row(row! as List)],
    };
  }

  List<Object?> _row(List<Object?> row) {
    if (row.fold<int>(0, (int a, Object? v) => a + _bytes(v)) <= windowBytes) return row;
    lost++;
    return List<Object?>.filled(row.length, null);
  }

  /// Routes the global [databaseFactory] through the window; connections opened from now on check their reads, as on
  /// those versions of Android, unless [checked] is `false`.
  static Future<SilentWindowFactory> install({required int windowBytes, bool checked = true}) async {
    final DatabaseFactory inner = databaseFactory;
    final SilentWindowFactory window = SilentWindowFactory._(inner, windowBytes);
    final DatabaseFactory wrapped = buildDatabaseFactory(
      tag: 'silent_window',
      invokeMethod: (String method, [Object? arguments]) async {
        Future<Object?> send() => (inner as SqfliteInvokeHandler).invokeMethod<Object?>(method, arguments);
        // On a phone the plugin's errors arrive raw; the factory's own wrapper makes them DatabaseExceptions.
        final Object? result = await (inner is SqfliteDatabaseFactory ? inner.wrapDatabaseException<Object?>(send) : send());
        if (method == 'query') {
          final String sql = (arguments! as Map)['sql'] as String;
          window.reads.add(sql);
          await window.afterRead?.call(sql, (String write) => (inner as SqfliteInvokeHandler).invokeMethod<Object?>('execute', {'id': (arguments as Map)['id'], 'sql': write}));
        }
        if (method == 'query' || method == 'queryCursorNext') return window._through(result);
        if (method == 'batch' && result is List) {
          return [
            for (final Object? r in result) r is Map && r['result'] is Map ? {...r, 'result': window._through(r['result'])} : r,
          ];
        }
        return result;
      },
    );
    await wrapped.setDatabasesPath(await inner.getDatabasesPath());
    databaseFactoryOrNull = wrapped;
    FluentSilentWindow.override = checked;
    return window;
  }

  /// Restores the previous factory (after the databases are closed).
  void uninstall() {
    databaseFactoryOrNull = _previous;
    FluentSilentWindow.override = null;
  }
}
