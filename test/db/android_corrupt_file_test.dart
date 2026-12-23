// dev.8.2 audit M4: Android's default error handler deletes a database SQLite reports as corrupt, at a writable open even
// without any error, and the library only checked the header text before. A damaged file must fail with databaseCorrupt and
// stay on disk (it can still be recovered). On a phone these tests meet the platform's own handler, on the desktop
// AndroidLikeDatabaseFactory, which does the same.
@Timeout(Duration(seconds: 60))
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';

import '../helpers/android_factory.dart';
import '../helpers/faults.dart';
import '../helpers/platform.dart';
import '../helpers/schema_models.dart';

void main() {
  setUpFluentTests();

  const String marker = 'recoverable-row';
  const int page = 4096;
  AndroidLikeDatabaseFactory? android;

  setUp(() async {
    if (!onPlatform) android = await AndroidLikeDatabaseFactory.install();
    // iOS and macOS never delete the file, so the library does not check it there; turned on, the check itself must work
    // with their SQLite too.
    if (onPlatform && !Platform.isAndroid) FluentLifecycleHooks.platformDeletesDamaged = true;
  });

  tearDown(() {
    android?.uninstall();
    android = null;
    FluentLifecycleHooks.platformDeletesDamaged = null;
  });

  final Matcher corrupt = throwsA(isA<FluentConfigException>().having((e) => e.code, 'code', FluentErrorCode.databaseCorrupt).having((e) => e.cause, 'cause', isNotNull));

  bool contains(List<int> bytes, String text) => String.fromCharCodes(bytes).contains(text);

  DynamicProvider provider() => DynamicProvider('t', () => [FluentDbColumn.text('a')]);

  /// The closed file of a database with 1000 rows.
  Future<(FluentTestDb, File)> filled(FluentJournalMode mode) async {
    final FluentTestDb db = FluentTestDb(name: 'corrupt_${DateTime.now().microsecondsSinceEpoch}', persistent: true);
    final DynamicProvider p = provider();
    await db.open([p], config: FluentDbConfig(journalMode: mode));
    addTearDown(db.close);
    await p.saveAll([for (int i = 0; i < 1000; i++) p.row({'a': '$marker $i ${'x' * 100}'})]);
    final File file = File(p.db.path);
    await FluentDb.close(); // not db.close(): the helper would delete the file
    expect(await file.length(), greaterThan(page * 8));
    return (db, file);
  }

  Future<Uint8List> damage(File file, Uint8List Function(Uint8List) change) async {
    final Uint8List bytes = change(await file.readAsBytes());
    await file.writeAsBytes(bytes, flush: true);
    return bytes;
  }

  Uint8List schemaPage(Uint8List b) => b..fillRange(100, page, 0xAA);
  Uint8List cut(Uint8List b) => b.sublist(0, page * 8);
  // The page that holds the last row: a table page a read of every row has to visit.
  Uint8List dataPage(Uint8List b) {
    final int at = String.fromCharCodes(b).lastIndexOf('$marker 999 ') ~/ page;
    return b..fillRange(page * at, page * (at + 1), 0xAA);
  }

  for (final FluentJournalMode mode in [FluentJournalMode.delete, FluentJournalMode.wal]) {
    for (final (String label, Uint8List Function(Uint8List) change) in <(String, Uint8List Function(Uint8List))>[
      ('a damaged schema page', schemaPage),
      ('a damaged data page', dataPage),
      ('its end cut off', cut),
    ]) {
      test('a ${mode.value} file with $label fails init with databaseCorrupt and stays as it is', () async {
        final (FluentTestDb db, File file) = await filled(mode);
        final Uint8List bytes = await damage(file, change);
        for (int i = 0; i < 2; i++) {
          await expectLater(db.open([provider()], config: FluentDbConfig(journalMode: mode)), corrupt, reason: 'start ${i + 1}');
          expect(await file.readAsBytes(), bytes);
        }
      });
    }
  }

  group('fullFileCheck: false', () {
    const FluentConfig off = FluentConfig(fullFileCheck: false);
    bool warned(FluentTestDb db) => db.issues.any((i) => i.kind == FluentIssueKind.fileCheckOff);

    for (final (String label, Uint8List Function(Uint8List) change) in <(String, Uint8List Function(Uint8List))>[('a damaged schema page', schemaPage), ('its end cut off', cut)]) {
      test('a file with $label is refused all the same', () async {
        final (FluentTestDb db, File file) = await filled(FluentJournalMode.wal);
        final Uint8List bytes = await damage(file, change);
        await expectLater(db.open([provider()], fluentConfig: off), corrupt);
        expect(await file.readAsBytes(), bytes);
      });
    }

    test('a damaged data page is found by the read, with an error (what the warning says)', () async {
      final (FluentTestDb db, File file) = await filled(FluentJournalMode.delete);
      await damage(file, dataPage);
      final DynamicProvider p = provider();
      await db.open([p], config: const FluentDbConfig(journalMode: FluentJournalMode.delete), fluentConfig: off);
      expect(warned(db), isTrue);
      await expectLater(p.find(), throwsA(isA<FluentQueryException>().having((e) => e.code, 'code', FluentErrorCode.databaseCorrupt)));
      await FluentDb.close();
    });

    test('the database setting wins over the global one, both ways', () async {
      final (FluentTestDb db, File file) = await filled(FluentJournalMode.wal);
      final Uint8List bytes = await damage(file, dataPage);
      await expectLater(db.open([provider()], config: const FluentDbConfig(fullFileCheck: true), fluentConfig: off), corrupt);
      expect(await file.readAsBytes(), bytes);
      expect(warned(db), isFalse);
      await db.open([provider()], config: const FluentDbConfig(fullFileCheck: false));
      expect(warned(db), isTrue);
      await FluentDb.close();
    });

    test('the warning can be muted; none for a read-only or in-memory database, a worker, or with the check on', () async {
      final (FluentTestDb db, File _) = await filled(FluentJournalMode.wal);
      await db.open([provider()]);
      expect(warned(db), isFalse, reason: 'on by default');
      final Set<String> muted = FluentLog.mute;
      FluentDb.setupLogging(mute: {'fileCheckOff:*'});
      addTearDown(() => FluentDb.setupLogging(mute: muted));
      await db.restart([provider()], fluentConfig: off);
      expect(warned(db), isFalse, reason: 'muted');
      FluentDb.setupLogging(mute: muted);
      FluentLifecycleHooks.workerMode = true;
      await db.restart([provider()], fluentConfig: off);
      FluentLifecycleHooks.workerMode = false;
      expect(warned(db), isFalse, reason: 'a worker');
      final FluentTestDb memory = FluentTestDb();
      await memory.open([provider()], fluentConfig: off);
      expect(warned(memory), isFalse, reason: 'in memory');
      await memory.close();
    });
  });

  test('planMigrations and a background worker leave the damaged file alone', () async {
    final (FluentTestDb db, File file) = await filled(FluentJournalMode.wal);
    final Uint8List bytes = await damage(file, schemaPage);
    await expectLater(db.plan([provider()]), throwsA(isA<FluentException>()));
    expect(await file.readAsBytes(), bytes);
    FluentLifecycleHooks.workerMode = true;
    try {
      await expectLater(db.open([provider()]), corrupt);
    } finally {
      FluentLifecycleHooks.workerMode = false;
    }
    expect(await file.readAsBytes(), bytes);
  });

  test('without the check (iOS, desktop) a damaged file gives a typed error too and stays', () async {
    final (FluentTestDb db, File file) = await filled(FluentJournalMode.wal);
    final Uint8List bytes = await damage(file, schemaPage);
    android?.uninstall();
    android = null;
    FluentLifecycleHooks.platformDeletesDamaged = false;
    await expectLater(db.plan([provider()]), corrupt);
    await expectLater(db.open([provider()]), corrupt);
    expect(await file.readAsBytes(), bytes);
  }, skip: onPlatform && Platform.isAndroid ? 'Android deletes such a file without the check' : null);

  test('resetOnSchemaError still starts empty when asked to, reported', () async {
    final (FluentTestDb db, File file) = await filled(FluentJournalMode.wal);
    await damage(file, dataPage);
    final DynamicProvider p = provider();
    await db.open([p], resetOnSchemaError: true);
    expect(await p.count(), 0);
    expect(db.issues.where((i) => i.kind == FluentIssueKind.databaseRecreated), hasLength(1));
  });

  group('a file that is not damaged opens:', () {
    test('rows that break a CHECK rule', () async {
      final (FluentTestDb db, File file) = await filled(FluentJournalMode.wal);
      final Database raw = await openDatabase(file.path, singleInstance: false);
      await raw.execute('CREATE TABLE ruled (n INTEGER CHECK (n > 5))');
      await raw.rawQuery('PRAGMA ignore_check_constraints = ON');
      await raw.execute('INSERT INTO ruled VALUES (1)');
      await raw.close();
      final DynamicProvider p = provider();
      await db.open([p]);
      expect(await p.count(), 1000);
    });

    test('commits a crash left in the -wal', () async {
      final (FluentTestDb db, File file) = await filled(FluentJournalMode.wal);
      final Database raw = await openDatabase(file.path, singleInstance: false);
      await raw.rawQuery('PRAGMA journal_mode = WAL');
      await raw.rawQuery('PRAGMA wal_autocheckpoint = 0');
      await raw.execute("INSERT INTO t (a) VALUES ('in the wal')");
      for (final String part in ['', '-wal']) {
        await File('${file.path}$part').copy('${file.path}.crash$part');
      }
      await raw.close();
      for (final String part in ['', '-wal']) {
        await File('${file.path}.crash$part').rename('${file.path}$part');
      }
      final DynamicProvider p = provider();
      await db.open([p]);
      expect(await p.count(), 1001);
    });

    test('a transaction a crash left in the -journal is rolled back', () async {
      final (FluentTestDb db, File file) = await filled(FluentJournalMode.delete);
      final Database raw = await openDatabase(file.path, singleInstance: false);
      await raw.rawQuery('PRAGMA journal_mode = DELETE');
      await raw.rawQuery('PRAGMA cache_spill = 1');
      await raw.rawQuery('PRAGMA cache_size = 1'); // changed pages go to the file before the commit
      final Completer<void> copied = Completer<void>();
      await expectLater(
        raw.transaction<void>((txn) async {
          await txn.execute("UPDATE t SET a = 'half done ' || a");
          for (final String part in ['', '-journal']) {
            await File('${file.path}$part').copy('${file.path}.crash$part');
          }
          copied.complete();
          throw StateError('rolled back');
        }),
        throwsStateError,
      );
      expect(copied.isCompleted, isTrue);
      await raw.close();
      for (final String part in ['', '-journal']) {
        await File('${file.path}.crash$part').rename('${file.path}$part');
      }
      expect(contains(await file.readAsBytes(), 'half done'), isTrue, reason: 'the state is a real crash state');
      final DynamicProvider p = provider();
      await db.open([p], config: const FluentDbConfig(journalMode: FluentJournalMode.delete));
      expect(await p.count(), 1000);
      expect(await p.count(where: FluentFilter.like('a', 'half done%')), 0);
    });

    test('a new and an empty file, without a check', () async {
      final FluentTestDb db = FluentTestDb(name: 'corrupt_new_${DateTime.now().microsecondsSinceEpoch}', persistent: true);
      addTearDown(db.close);
      File('${await getDatabasesPath()}/${db.name}.db').writeAsBytesSync(const []);
      final FaultyDatabaseFactory calls = await FaultyDatabaseFactory.install();
      addTearDown(calls.uninstall);
      final DynamicProvider p = provider();
      await db.open([p], config: const FluentDbConfig(readConnections: 0));
      expect(calls.calls.where((c) => c.method == 'openDatabase'), hasLength(1));
      await p.save(p.row({'a': 'x'}));
      await FluentDb.close();
      calls.calls.clear();
      await db.open([provider()], config: const FluentDbConfig(readConnections: 0));
      expect(calls.calls.where((c) => c.method == 'openDatabase'), hasLength(2), reason: 'one check, one open');
      expect(calls.calls.where((c) => c.matches('quick_check')), hasLength(1));
      await FluentDb.close();
      calls.calls.clear();
      await db.open([provider()], config: const FluentDbConfig(readConnections: 0, fullFileCheck: false));
      expect(calls.calls.where((c) => c.matches('quick_check')), isEmpty);
    });
  });

  test('a file another connection holds is waited for, not taken for damaged', () async {
    final (FluentTestDb db, File file) = await filled(FluentJournalMode.delete);
    final FaultyDatabaseFactory faults = await FaultyDatabaseFactory.install();
    addTearDown(faults.uninstall);
    faults.failWhere((c) => c.matches('sqlite_master') || c.matches('quick_check'), times: 2, kind: FaultKind.busy);
    final DynamicProvider p = provider();
    await db.open([p], config: const FluentDbConfig(journalMode: FluentJournalMode.delete));
    expect(faults.injected, hasLength(2));
    expect(await p.count(), 1000);
    expect(file.existsSync(), isTrue);
  });

  test('a writable open that stays busy for a while does not read every page again on each try', () async {
    final (FluentTestDb db, File _) = await filled(FluentJournalMode.delete);
    final FaultyDatabaseFactory faults = await FaultyDatabaseFactory.install();
    addTearDown(faults.uninstall);
    int opens = 0;
    faults.failWhere((c) => c.method == 'openDatabase' && (++opens).isEven, times: 3, kind: FaultKind.busy); // the writable ones
    await db.open([provider()], config: const FluentDbConfig(journalMode: FluentJournalMode.delete));
    expect(faults.injected.where((c) => c.method == 'openDatabase'), hasLength(3));
    expect(faults.calls.where((c) => c.matches('quick_check')), hasLength(1));
  });

  test('what quick_check reports as damage', () {
    bool damaged(String text) => FluentLifecycleHooks.isPageDamage(text);
    expect(damaged('ok'), isFalse);
    expect(damaged('*** in database main ***\nTree 4 page 21: btreeInitPage() returns error code 11'), isTrue);
    expect(damaged('*** in database main ***\nPage 7 is never used'), isFalse);
    expect(damaged('*** in database main ***\nPage 7: never used'), isFalse);
    expect(damaged('*** in database main ***\nPage 7: never used\nTree 2 page 3: invalid page number 900'), isTrue);
    expect(damaged('CHECK constraint failed in ruled'), isFalse);
    expect(damaged('NULL value in t.a'), isFalse);
    expect(damaged('malformed inverted index for FTS5 table main.t_fts'), isFalse);
  });
}
