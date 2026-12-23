// FluentSqlSanitizer.nulCutsText: the default follows the platform AND the database factory (M6, dev.8 audit).
// iOS and macOS share sqflite_darwin, which cuts a text at a NUL; sqflite_common_ffi (desktop tests) keeps it.
@Timeout(Duration(seconds: 20))
library;

import 'dart:io' show Platform;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  DatabaseFactory? saved;
  setUp(() {
    saved = databaseFactoryOrNull;
    FluentSqlSanitizer.nulCuts = null;
  });
  tearDown(() {
    databaseFactory = saved;
    FluentSqlSanitizer.nulCuts = null;
  });

  test('the sqflite plugin as factory: cuts on iOS and macOS only', () {
    databaseFactory = databaseFactorySqflitePlugin;
    expect(FluentSqlSanitizer.nulCutsText, Platform.isIOS || Platform.isMacOS);
  });

  test('sqflite_common_ffi as factory (desktop tests, FFI apps): never cuts, also on macOS', () {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    expect(FluentSqlSanitizer.nulCutsText, isFalse);
  });

  test('an explicit nulCuts wins over the platform and the factory', () {
    databaseFactory = databaseFactoryFfi;
    FluentSqlSanitizer.nulCuts = true;
    expect(FluentSqlSanitizer.nulCutsText, isTrue);
    databaseFactory = databaseFactorySqflitePlugin;
    FluentSqlSanitizer.nulCuts = false;
    expect(FluentSqlSanitizer.nulCutsText, isFalse);
  });
}
