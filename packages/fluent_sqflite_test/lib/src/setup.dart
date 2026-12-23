// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

// The log is reset and busy waits are capped through the library's internals (this package always ships with the same version).
// ignore_for_file: implementation_imports, invalid_use_of_internal_member

import 'dart:io';

import 'package:fluent_sqflite/fluent_sqflite.dart';
import 'package:fluent_sqflite/src/internal.dart' show FluentBusyWait, FluentLog;
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart' show databaseFactorySqflitePlugin;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'fluent_test_db.dart';

/// Whether the tests run on the platform's sqflite (a phone or emulator) instead of FFI.
const bool _onPlatform = bool.fromEnvironment('FLUENT_TEST_PLATFORM');

/// The platform's databases path, read once.
String? _platformRoot;

/// The longest wait of a call for a database file another connection holds, in tests ([setUpFluentTests]).
const Duration busyWaitCap = Duration(seconds: 10);

/// Prepares fluent_sqflite for the tests of one file; call it once at the top of `main()`.
///
/// * sqflite runs through FFI (SQLite of the desktop; no device or emulator needed); built with
///   `--dart-define=FLUENT_TEST_PLATFORM=true` (e.g. `flutter test integration_test -d <phone>`) the tests use the
///   platform's sqflite and SQLite instead, with the temporary directory under the databases path;
/// * the file gets its own temporary databases directory, removed after its last test (under the system temporary
///   directory, or under the `FLUENT_TEST_TMP` directory when that environment variable is set — e.g. a faster disk);
/// * library logs are off unless [logging] (default: when the `FLUENT_LOG` environment variable is set) — the issues
///   are still collected in `FluentTestDb.issues`;
/// * the logging setup (sink, level, mute, `showSqlArguments`) is reset after every test, so a test that calls
///   `FluentDb.setupLogging` does not leak into the next one (configure it in `setUp` or in the test, not in `setUpAll`);
/// * a call that waits for a database file another connection holds gives up after [busyWaitCap] with `databaseBusy`
///   (the library waits without a limit by default): a lock nobody releases fails the test instead of hanging it. A
///   test of the unlimited wait sets `FluentBusyWait.testCap = null` (internal); it is set again after every test;
/// * a `FluentTestDb` left open is closed after the last test.
void setUpFluentTests({bool? logging}) {
  late Directory dir;
  final bool logsOn = logging ?? (_onPlatform ? const bool.fromEnvironment('FLUENT_LOG') : Platform.environment.containsKey('FLUENT_LOG'));

  setUpAll(() async {
    FluentBusyWait.testCap = busyWaitCap;
    if (_onPlatform) {
      // A test before may have switched to FFI: every file starts on the plugin's factory again.
      databaseFactoryOrNull = databaseFactorySqflitePlugin;
      _platformRoot ??= await getDatabasesPath(); // the app's own path, before any file set its temporary one
      final Directory parent = await Directory('$_platformRoot/fluent_tests').create(recursive: true);
      dir = await parent.createTemp('t_');
      await databaseFactory.setDatabasesPath(dir.path);
      FluentDb.setupLogging(enabled: logsOn);
      return;
    }
    sqfliteFfiInit();
    databaseFactoryOrNull = databaseFactoryFfi; // the setter without the "changing the default factory" warning
    final String? base = Platform.environment['FLUENT_TEST_TMP'];
    final Directory parent = base == null || base.isEmpty ? Directory.systemTemp : await Directory(base).create(recursive: true);
    dir = await parent.createTemp('fluent_sqflite_test_');
    await databaseFactory.setDatabasesPath(dir.path);
    FluentDb.setupLogging(enabled: logsOn);
  });

  tearDown(() {
    FluentBusyWait.testCap = busyWaitCap; // a test of the unlimited wait took it away
    // ignore: invalid_use_of_visible_for_testing_member
    FluentLog.reset();
    FluentDb.setupLogging(enabled: logsOn);
  });

  tearDownAll(() async {
    // On a phone every file runs in one process: a test that paused or detached the app must not leave the next file
    // with a background app (no read pool is opened for it).
    if (_onPlatform) TestWidgetsFlutterBinding.ensureInitialized().handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await FluentTestDb.closeCurrent();
    // On Windows a file closed a moment ago can still be locked; the system cleans its temporary directory.
    try {
      if (dir.existsSync()) await dir.delete(recursive: true);
    } on FileSystemException {
      // Best effort.
    }
  });
}
