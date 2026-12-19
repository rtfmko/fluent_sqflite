// Another connection on the same file (a background worker, another isolate or process) holding the write lock
// longer than busy_timeout: a write of the app waits for it (a few tries) instead of failing; a lock that never goes
// away fails with the typed, transient `databaseBusy`; the app's waiting is signalled next to the file so a worker
// yields before its next call.
@Timeout(Duration(seconds: 60))
library;

import 'dart:async';
import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '_helpers.dart';

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late GadgetProvider gadgets;
  Database? other;

  setUp(() async {
    db = FluentTestDb(persistent: true);
    gadgets = GadgetProvider();
    // A short busy_timeout keeps the test fast; the rule is the same with the default 5 s.
    await db.open([gadgets], config: const FluentDbConfig(busyTimeout: Duration(milliseconds: 200)));
    await gadgets.save(Gadget(id: 1, name: 'a'));
    other = await databaseFactory.openDatabase(gadgets.db.path, options: OpenDatabaseOptions(singleInstance: false));
  });

  tearDown(() async {
    try {
      await other?.execute('ROLLBACK');
    } catch (_) {}
    await other?.close();
    other = null;
    await db.close();
  });

  // The test's own connection takes the lock (it may wait for a short write of the library, e.g. its stats).
  Future<void> takeLock() async {
    for (int i = 0;; i++) {
      try {
        await other!.execute('BEGIN IMMEDIATE');
        return;
      } on DatabaseException {
        if (i > 50) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }
  }

  Future<void> holdLock(Duration d) async {
    await takeLock();
    unawaited(Future<void>.delayed(d, () => other!.execute('COMMIT')));
  }

  test('a save waits for a lock held longer than busy_timeout (several tries) and succeeds', () async {
    await holdLock(const Duration(milliseconds: 500)); // 2.5 x busy_timeout
    await gadgets.save(Gadget(id: 2, name: 'b'));
    expect((await gadgets.findById(2))?.name, 'b');
  });

  test('FluentDb.transaction waits too', () async {
    await holdLock(const Duration(milliseconds: 500));
    await FluentDb.transaction(() async {
      await gadgets.save(Gadget(id: 3, name: 'c'));
    }, dbKey: db.key);
    expect((await gadgets.findById(3))?.name, 'c');
  });

  test('a lock that never goes away fails with the typed, transient databaseBusy; nothing is written', () async {
    await takeLock();
    await expectLater(gadgets.save(Gadget(id: 4, name: 'd')), throwsA(isA<FluentException>().having((e) => e.code, 'code', FluentErrorCode.databaseBusy)));
    await other!.execute('COMMIT');
    expect(await gadgets.findById(4), isNull);
    await gadgets.save(Gadget(id: 4, name: 'd')); // works again at once
  });

  test('while the app waits for the lock it leaves a signal next to the file; it is gone after the write', () async {
    await holdLock(const Duration(milliseconds: 500));
    final File signal = File(fluentAppWaitingSignal(gadgets.db.path));
    final Future<void> save = gadgets.save(Gadget(id: 5, name: 'e'));
    bool seen = false;
    for (int i = 0; i < 50 && !seen; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      seen = fluentAppIsWaiting(gadgets.db.path);
    }
    await save;
    expect(seen, isTrue, reason: 'a worker checks this before each call and yields');
    expect(signal.existsSync(), isFalse);
  });
}
