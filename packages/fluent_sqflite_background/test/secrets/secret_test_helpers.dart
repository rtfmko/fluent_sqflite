// Shared helpers of the secrets tests: a provider that counts its calls and can fail, values as text, and the
// connections to one store file (the app and background tasks).

import 'dart:convert';
import 'dart:typed_data';

import 'package:fluent_sqflite_background/fluent_sqflite_background.dart';
import 'package:fluent_sqflite_background/src/secrets/fluent_secret_crypto.dart';
import 'package:fluent_sqflite_background/src/secrets/fluent_secret_store_core.dart';
import 'package:sqflite/sqflite.dart';
// ignore: implementation_imports
import 'package:sqflite_common/src/mixin/import_mixin.dart' show SqfliteInvokeHandler, buildDatabaseFactory;

/// Counts the calls of a provider; [failWith] makes every unwrap fail, [failTimes] only the next ones.
class CountingProvider extends FluentKeyProvider {
  CountingProvider(this.inner);

  final FluentKeyProvider inner;
  int wraps = 0, creates = 0, unwraps = 0;
  Object? failWith;
  int failTimes = 0;

  @override
  String get id => inner.id;

  @override
  Future<Uint8List> wrap(Uint8List key, {required bool create}) {
    wraps++;
    if (create) creates++;
    return inner.wrap(key, create: create);
  }

  @override
  Future<Uint8List> unwrap(Uint8List wrapped) async {
    unwraps++;
    if (failWith != null) throw failWith!;
    if (failTimes > 0) {
      failTimes--;
      throw StateError('keystore busy');
    }
    return inner.unwrap(wrapped);
  }

  @override
  Future<void> forget() => inner.forget();
}

/// A provider with a new random key, counted.
CountingProvider newProvider() => CountingProvider(FluentKeyProvider.memory(FluentKeyProvider.randomKey()));

SecretPlain text(String s) => SecretPlain(SecretKind.string, Uint8List.fromList(utf8.encode(s)));

String? asText(SecretRecord? r) => r == null ? null : utf8.decode(r.plain.payload);

/// Connections to one store file; [close] closes them all.
class StoreFile {
  StoreFile(this.path);

  final String path;
  final List<Database> opened = [];

  Future<Database> connect() async {
    final Database db = await databaseFactory.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
    opened.add(db);
    return db;
  }

  Future<SecretStoreCore> core(FluentKeyProvider p, {bool app = true, Duration? keepLostFor = SecretStoreCore.defaultKeepLostFor}) async =>
      SecretStoreCore.open(await connect(), p, app: app, keepLostFor: keepLostFor);

  Future<int> count(String table, [String where = '1']) async {
    final Database db = opened.isEmpty ? await connect() : opened.first;
    return Sqflite.firstIntValue(await db.rawQuery('SELECT COUNT(*) FROM "$table" WHERE $where'))!;
  }

  Future<void> close() async {
    for (final Database d in opened) {
      await d.close();
    }
    opened.clear();
  }
}

/// Counts the SQL statements that reach SQLite (every call with SQL: queries, writes, BEGIN / COMMIT).
class StatementCounter {
  StatementCounter._(this._previous);

  final DatabaseFactory _previous;
  final List<String> statements = [];

  int get count => statements.length;

  /// Routes the global factory through the counter (before the store is opened).
  static Future<StatementCounter> install() async {
    final DatabaseFactory inner = databaseFactory;
    final StatementCounter c = StatementCounter._(inner);
    final DatabaseFactory counting = buildDatabaseFactory(
      tag: 'secrets-counting',
      invokeMethod: (String method, [Object? arguments]) {
        final Object? sql = arguments is Map ? arguments['sql'] : null;
        if (sql != null) c.statements.add('$sql');
        return (inner as SqfliteInvokeHandler).invokeMethod<Object?>(method, arguments);
      },
    );
    await counting.setDatabasesPath(await inner.getDatabasesPath());
    databaseFactoryOrNull = counting;
    return c;
  }

  void reset() => statements.clear();

  void uninstall() => databaseFactoryOrNull = _previous;
}
