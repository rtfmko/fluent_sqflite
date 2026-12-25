// Android's CursorWindow on the desktop: every read that returns a row over the limit fails like on Android 9 and later,
// whoever sends it (`FluentProviderInternals.cursorWindowBytes` makes only the reads fail that know how to go on).
// ignore_for_file: implementation_imports, depend_on_referenced_packages
import 'dart:convert';
import 'dart:typed_data';

import 'package:fluent_sqflite/src/internal.dart' show FluentSqlSanitizer;
import 'package:flutter/services.dart' show PlatformException;
import 'package:sqflite_common/src/exception.dart' show SqfliteDatabaseException;
import 'package:sqflite_common/src/mixin/import_mixin.dart' show SqfliteInvokeHandler, buildDatabaseFactory;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// A global [databaseFactory] whose reads fail for rows over [limit] bytes.
class SmallWindow {
  SmallWindow._(this._previous, this.limit);

  final DatabaseFactory _previous;
  final bool? _nulCuts = FluentSqlSanitizer.nulCuts;

  /// The window in bytes; `null` lets every row through (the checks of a test).
  int? limit;

  /// How many reads failed.
  int failed = 0;

  /// Every statement read or written, oldest first.
  final List<String> statements = [];

  /// Installs the window (call before opening the databases).
  static Future<SmallWindow> install(int limit) async {
    final DatabaseFactory inner = databaseFactory;
    final SmallWindow window = SmallWindow._(inner, limit);
    final DatabaseFactory small = buildDatabaseFactory(
      tag: 'small-window',
      invokeMethod: (String method, [Object? arguments]) async {
        final String sql = arguments is Map ? '${arguments['sql']}' : '';
        window.statements.add(sql);
        final Object? result;
        try {
          result = await (inner as SqfliteInvokeHandler).invokeMethod<Object?>(method, arguments);
        } on PlatformException catch (e) {
          // A device: a row over the real window. sqflite's own factory makes the same exception of it.
          if (e.code != 'sqlite_error') rethrow;
          throw SqfliteDatabaseException(e.message, e.details);
        }
        final int? most = window.limit;
        if (most == null || (method != 'query' && method != 'queryCursorNext') || result is! Map) return result;
        for (final Object? row in (result['rows'] as List<Object?>?) ?? const <Object?>[]) {
          final int bytes = (row! as List<Object?>).fold(0, (n, v) => n + (v is String ? utf8.encode(v).length : v is Uint8List ? v.length : 8));
          if (bytes > most) {
            window.failed++;
            throw SqfliteDatabaseException('Row too big to fit into CursorWindow requiredPos=0, totalRows=1 ($bytes bytes) in "$sql"', null);
          }
        }
        return result;
      },
    );
    // The library knows a platform that cuts texts at a NUL (iOS) by sqflite's own factory: tell it for the wrapper.
    if (FluentSqlSanitizer.nulCutsText) FluentSqlSanitizer.nulCuts = true;
    await small.setDatabasesPath(await inner.getDatabasesPath());
    databaseFactoryOrNull = small;
    return window;
  }

  /// Puts the factory from before back.
  void uninstall() {
    databaseFactoryOrNull = _previous;
    FluentSqlSanitizer.nulCuts = _nulCuts;
  }
}
