/// Where the tests run: on the desktop through FFI, or on a phone / simulator through the platform's sqflite
/// (`--dart-define=FLUENT_TEST_PLATFORM=true`, see `setUpFluentTests`). Use the skip helpers for tests whose subject
/// exists on one side only; never to hide a failure of the library.
library;

import 'package:flutter_test/flutter_test.dart' show setUpAll;
import 'package:sqflite_common/sqflite.dart' show databaseFactory, databaseFactoryOrNull, inMemoryDatabasePath;
import 'package:sqflite_common/sqlite_api.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' show databaseFactoryFfi, sqfliteFfiInit;

/// Whether the tests run on the platform's sqflite (a phone or simulator) instead of FFI.
const bool onPlatform = bool.fromEnvironment('FLUENT_TEST_PLATFORM');

/// A `skip:` reason on phones, `null` on the desktop: for tests of the desktop path, or of files of the repository
/// (`lib/`, `doc/`, goldens, fixtures), which the app on the phone does not have.
String? desktopOnly(String why) => onPlatform ? 'desktop only: $why' : null;

/// A `skip:` reason on the desktop, `null` on phones: for tests of the phone path.
String? phoneOnly(String why) => onPlatform ? null : 'phone only: $why';

/// Whether the SQLite the tests run on has FTS5 (the desktop and iOS do; the SQLite of many Android devices has FTS4
/// only, so `FluentFullText.auto` builds FTS4 indexes there). Probed once on an in-memory database.
Future<bool> hasFts5() => _hasFts5 ??= () async {
  final Database probe = await databaseFactory.openDatabase(inMemoryDatabasePath, options: OpenDatabaseOptions(singleInstance: false));
  try {
    await probe.execute('CREATE VIRTUAL TABLE "fts5_probe" USING fts5(x)');
    return true;
  } catch (_) {
    return false;
  } finally {
    await probe.close();
  }
}();
Future<bool>? _hasFts5;

/// The module `FluentFullText.auto` picks on this SQLite: `fts5`, or `fts4` where FTS5 is missing.
Future<String> autoFullTextModule() async => await hasFts5() ? 'fts5' : 'fts4';

/// For tests whose worker isolates share the app's process (a stand-in for a background worker, which is another
/// process): the app's connections use sqflite FFI like the isolates do, on the same databases path. On a phone the
/// platform's sqflite hands an isolate the app's native connection (its close closes the app's) and the isolate's FFI
/// SQLite is a second SQLite build on one file; with one build everywhere the lock and WAL behaviour is the one the test
/// is about (a real worker, another process, is checked in `fluent_sqflite_background`). Call after `setUpFluentTests()`;
/// does nothing on the desktop, which is FFI already.
void useFfiOnPlatform() {
  setUpAll(() async {
    if (!onPlatform) return;
    final String path = await databaseFactory.getDatabasesPath();
    sqfliteFfiInit();
    databaseFactoryOrNull = databaseFactoryFfi;
    await databaseFactory.setDatabasesPath(path);
  });
}
