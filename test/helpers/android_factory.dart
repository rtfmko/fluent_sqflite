// ignore_for_file: implementation_imports, depend_on_referenced_packages
import 'dart:io';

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
        Future<Object?> call0() => (inner as SqfliteInvokeHandler).invokeMethod<Object?>(method, arguments);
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
