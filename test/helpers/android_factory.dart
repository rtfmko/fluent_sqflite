// ignore_for_file: implementation_imports, depend_on_referenced_packages
import 'dart:io';
import 'dart:typed_data';

import 'package:sqflite_common/src/factory.dart' show SqfliteDatabaseFactory;
import 'package:sqflite_common/src/mixin/import_mixin.dart' show SqfliteInvokeHandler, buildDatabaseFactory;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Acts like sqflite on Android, which opens read-write files with Android's default `DatabaseErrorHandler`: a file
/// SQLite reports as corrupt or not a database is deleted, and a new empty database is opened in its place. The
/// desktop SQLite only fails, so code that must keep a damaged file safe on a phone is tested through this.
///
/// ```dart
/// final android = await AndroidLikeDatabaseFactory.install(); // before FluentDb.init
/// ...
/// android.uninstall();
/// ```
class AndroidLikeDatabaseFactory {
  AndroidLikeDatabaseFactory._(this._previous);

  final DatabaseFactory _previous;

  /// The files the "platform" deleted.
  final List<String> deleted = [];

  /// The size of every read message (a query result or one cursor page), in bytes, oldest first.
  final List<int> reads = [];

  /// The largest read message so far, in bytes (0 before the first read).
  int get largestRead => reads.fold(0, (int a, int b) => a > b ? a : b);

  /// Read messages that asked for a cursor (`cursorPageSize`), with the page size asked for.
  final List<int> cursorPages = [];

  /// About the bytes a value takes in a message: text by its length, bytes by theirs, numbers 8.
  static int _bytes(Object? v) => switch (v) {
    null => 1,
    final String s => s.length,
    final Uint8List b => b.length,
    final List<Object?> l => l.fold(0, (int a, Object? e) => a + _bytes(e)),
    final Map<Object?, Object?> m => m.values.fold(0, (int a, Object? e) => a + _bytes(e)),
    _ => 8,
  };

  static const List<int> _header = [83, 81, 76, 105, 116, 101, 32, 102, 111, 114, 109, 97, 116, 32, 51, 0]; // "SQLite format 3\0"

  static bool _damaged(String path) {
    final File f = File(path);
    if (!f.existsSync() || f.lengthSync() == 0) return false;
    final RandomAccessFile r = f.openSync();
    try {
      final List<int> head = r.readSync(_header.length);
      if (head.length < _header.length) return true;
      for (int i = 0; i < _header.length; i++) {
        if (head[i] != _header[i]) return true;
      }
      return false;
    } finally {
      r.closeSync();
    }
  }

  /// Routes the global [databaseFactory] through the Android behaviour (call before opening the databases).
  static Future<AndroidLikeDatabaseFactory> install() async {
    final DatabaseFactory inner = databaseFactory;
    final AndroidLikeDatabaseFactory android = AndroidLikeDatabaseFactory._(inner);
    final DatabaseFactory wrapped = buildDatabaseFactory(
      tag: 'android_like',
      invokeMethod: (String method, [Object? arguments]) {
        if (method == 'openDatabase' && arguments is Map && arguments['readOnly'] != true) {
          final Object? path = arguments['path'];
          if (path is String && path != inMemoryDatabasePath && _damaged(path)) {
            for (final String p in [path, '$path-journal', '$path-wal', '$path-shm']) {
              if (File(p).existsSync()) File(p).deleteSync();
            }
            android.deleted.add(path);
          }
        }
        if (method == 'query' && arguments is Map && arguments['cursorPageSize'] is int) android.cursorPages.add(arguments['cursorPageSize'] as int);
        Future<Object?> call0() async {
          final Object? result = await (inner as SqfliteInvokeHandler).invokeMethod<Object?>(method, arguments);
          if (method == 'query' || method == 'queryCursorNext') android.reads.add(_bytes(result));
          return result;
        }

        return inner is SqfliteDatabaseFactory ? inner.wrapDatabaseException<Object?>(call0) : call0();
      },
    );
    await wrapped.setDatabasesPath(await inner.getDatabasesPath());
    databaseFactoryOrNull = wrapped;
    return android;
  }

  /// Restores the previous factory.
  void uninstall() => databaseFactoryOrNull = _previous;
}
