// dev.8 audit (open path): the secrets store opens through the library's connection opener: a connection of its own
// (singleInstance: false), no rollback of another isolate's transaction on open (rollbackActiveTransactionOnOpen:
// false), and on Android in WAL mode at once (androidWalEnabled: true; a plain open switched the store to truncate
// before it set WAL again).
// ignore_for_file: implementation_imports, depend_on_referenced_packages
@Timeout(Duration(seconds: 30))
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:fluent_sqflite/src/internal.dart' show FluentLifecycleHooks;
import 'package:fluent_sqflite_background/fluent_sqflite_background.dart';
import 'package:fluent_sqflite_background/src/secrets/fluent_secrets.dart' show secretsResetForTests;
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common/src/database.dart' show SqfliteDatabase, SqfliteDatabaseOpenHelper;
import 'package:sqflite_common/src/factory.dart' show SqfliteDatabaseFactory;
import 'package:sqflite_common/src/open_options.dart' show SqfliteOpenDatabaseOptions;

/// The global factory, recording the options of every open.
class _Recording implements SqfliteDatabaseFactory {
  _Recording(DatabaseFactory inner) : inner = inner as SqfliteDatabaseFactory;

  final SqfliteDatabaseFactory inner;
  final List<({String path, SqfliteOpenDatabaseOptions options})> opens = [];

  @override
  Future<Database> openDatabase(String path, {OpenDatabaseOptions? options}) {
    opens.add((path: path, options: options! as SqfliteOpenDatabaseOptions));
    return inner.openDatabase(path, options: options);
  }

  @override
  Future<String> getDatabasesPath() => inner.getDatabasesPath();

  @override
  Future<void> setDatabasesPath(String path) => inner.setDatabasesPath(path);

  @override
  Future<void> deleteDatabase(String path) => inner.deleteDatabase(path);

  @override
  Future<bool> databaseExists(String path) => inner.databaseExists(path);

  @override
  Future<Uint8List> readDatabaseBytes(String path) => inner.readDatabaseBytes(path);

  @override
  Future<void> writeDatabaseBytes(String path, Uint8List bytes) => inner.writeDatabaseBytes(path, bytes);

  @override
  Future<T> wrapDatabaseException<T>(Future<T> Function() action) => inner.wrapDatabaseException(action);

  @override
  SqfliteDatabase newDatabase(SqfliteDatabaseOpenHelper openHelper, String path) => inner.newDatabase(openHelper, path);

  @override
  void removeDatabaseOpenHelper(String path) => inner.removeDatabaseOpenHelper(path);

  @override
  Future<void> closeDatabase(SqfliteDatabase database) => inner.closeDatabase(database);

  @override
  Future<T> invokeMethod<T>(String method, [Object? arguments]) => inner.invokeMethod<T>(method, arguments);
}

void main() {
  setUpFluentTests();

  late DatabaseFactory previous;
  late _Recording rec;
  late String dir;

  setUp(() async {
    previous = databaseFactory;
    rec = _Recording(previous);
    databaseFactoryOrNull = rec;
    dir = '${await databaseFactory.getDatabasesPath()}/secrets_open_${DateTime.now().microsecondsSinceEpoch}';
    await Directory(dir).create(recursive: true);
  });

  tearDown(() async {
    await secretsResetForTests();
    FluentLifecycleHooks.androidWalOption = null;
    debugDefaultTargetPlatformOverride = null;
    databaseFactoryOrNull = previous;
    if (Directory(dir).existsSync()) Directory(dir).deleteSync(recursive: true);
  });

  List<SqfliteOpenDatabaseOptions> storeOpens() => [for (final o in rec.opens) if (o.path.endsWith(FluentSecrets.fileName)) o.options];

  test('an own connection without rollback on open; the store works', () async {
    await FluentSecrets.open(keyProvider: FluentKeyProvider.memory(FluentKeyProvider.randomKey()), directory: dir);
    await FluentSecrets.write('token', 't');
    expect(await FluentSecrets.read('token'), 't');
    final SqfliteOpenDatabaseOptions o = storeOpens().single;
    expect((o.singleInstance, o.rollbackActiveTransactionOnOpen), (false, false), reason: 'before: the debug default rolled back on open');
    expect(o.extraOpenArguments, isNull, reason: 'not the plugin on Android: nothing added');
  });

  test('Android with the plugin: opened in WAL mode at once (androidWalEnabled: true), still WAL afterwards', () async {
    FluentLifecycleHooks.androidWalOption = true;
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await FluentSecrets.open(keyProvider: FluentKeyProvider.memory(FluentKeyProvider.randomKey()), directory: dir);
    await FluentSecrets.write('token', 't');
    expect(await FluentSecrets.read('token'), 't');
    final SqfliteOpenDatabaseOptions o = storeOpens().single;
    expect(o.extraOpenArguments, {'androidWalEnabled': true}, reason: 'before: a plain open');
    expect((o.singleInstance, o.rollbackActiveTransactionOnOpen), (false, false));
    expect(await FluentLifecycleHooks.isWalFile('$dir/${FluentSecrets.fileName}'), isTrue);
  });
}
