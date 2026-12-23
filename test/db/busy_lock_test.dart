// Another connection on the same file (a background worker, another isolate or process) holding the write lock: a
// write of the app waits for it (FluentBusyWait: short native busy_timeout, the long wait in Dart, so the holder's
// COMMIT gets through the shared FFI isolate) and succeeds once it is gone; with busyTimeout it fails with the typed,
// transient `databaseBusy` after that total wait; the default (null) waits as long as it takes and is stopped by
// FluentDb.close / restart / deleteDatabases / closing the database with a FluentCancelledException; the app's
// waiting is signalled next to the file so a worker yields before its next call.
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

  Future<void> openWith(FluentDbConfig config) async {
    db = FluentTestDb(persistent: true);
    gadgets = GadgetProvider();
    await db.open([gadgets], config: config);
    await gadgets.save(Gadget(id: 1, name: 'a'));
    other = await databaseFactory.openDatabase(gadgets.db.path, options: OpenDatabaseOptions(singleInstance: false));
  }

  tearDown(() async {
    try {
      await other?.execute('ROLLBACK');
    } catch (_) {}
    await other?.close();
    other = null;
    await db.close();
    expect(FluentBusyWait.liveCount(), 0, reason: 'no wait outlives its database');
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

  Future<void> waiting() async {
    for (int i = 0; i < 200 && FluentBusyWait.liveCount(db.name) == 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(FluentBusyWait.liveCount(db.name), greaterThan(0), reason: 'the call waits for the lock');
  }

  group('a limit (busyTimeout: 300 ms)', () {
    setUp(() => openWith(const FluentDbConfig(busyTimeout: Duration(milliseconds: 300))));

    test('the native busy_timeout is short (the long wait is in Dart)', () async {
      expect((await gadgets.db.rawQuery('PRAGMA busy_timeout')).single.values.first, FluentBusyWait.nativeTimeout.inMilliseconds);
    });

    test('a save waits for a lock that goes within the limit and succeeds', () async {
      await holdLock(const Duration(milliseconds: 150));
      await gadgets.save(Gadget(id: 2, name: 'b'));
      expect((await gadgets.findById(2))?.name, 'b');
    });

    test('a lock that stays fails with the typed, transient databaseBusy; nothing is written; it works again at once', () async {
      await takeLock();
      await expectLater(
        gadgets.save(Gadget(id: 4, name: 'd')),
        throwsA(isA<FluentException>().having((e) => e.code, 'code', FluentErrorCode.databaseBusy).having((e) => e.hint, 'hint', contains('busyTimeout (300 ms)'))),
      );
      await other!.execute('COMMIT');
      expect(await gadgets.findById(4), isNull);
      await gadgets.save(Gadget(id: 4, name: 'd'));
    });

    test('FluentDb.transaction fails typed too, its body never ran', () async {
      await takeLock();
      bool ran = false;
      await expectLater(
        FluentDb.transaction(() async {
          ran = true;
        }, dbKey: db.key),
        throwsA(isA<FluentException>().having((e) => e.code, 'code', FluentErrorCode.databaseBusy)),
      );
      expect(ran, isFalse);
    });
  });

  group('no limit (the default)', () {
    setUp(() async {
      FluentBusyWait.testCap = null;
      await openWith(const FluentDbConfig());
    });

    test('the default busyTimeout is null', () => expect(FluentEngine().dbConfig(db.name)?.busyTimeout, isNull));

    test('a save waits for a lock held longer than the old 4 x busy_timeout tries, then succeeds', () async {
      await holdLock(const Duration(milliseconds: 600));
      await gadgets.save(Gadget(id: 2, name: 'b'));
      expect((await gadgets.findById(2))?.name, 'b');
    });

    test('FluentDb.transaction waits too', () async {
      await holdLock(const Duration(milliseconds: 400));
      await FluentDb.transaction(() async {
        await gadgets.save(Gadget(id: 3, name: 'c'));
      }, dbKey: db.key);
      expect((await gadgets.findById(3))?.name, 'c');
    });

    test('a read on the main connection is never held (WAL)', () async {
      await takeLock();
      expect((await gadgets.findById(1))?.name, 'a');
      await other!.execute('COMMIT');
    });

    test('several waiting saves all go through when the lock goes', () async {
      await holdLock(const Duration(milliseconds: 300));
      await Future.wait([for (int i = 10; i < 15; i++) gadgets.save(Gadget(id: i, name: 'n$i'))]);
      expect(await gadgets.count(), 6);
    });

    test('FluentDb.close stops a waiting save with FluentCancelledException; nothing is written', () async {
      await takeLock();
      final Future<Object?> save = gadgets.save(Gadget(id: 5, name: 'e')).then<Object?>((_) => null, onError: (Object e) => e);
      await waiting();
      await FluentDb.close().timeout(const Duration(seconds: 5));
      expect(await save.timeout(const Duration(seconds: 5)), isA<FluentCancelledException>().having((e) => e.hint, 'hint', isNotNull));
      await other!.execute('COMMIT');
      expect((await other!.rawQuery('SELECT COUNT(*) AS n FROM gadgets WHERE id = 5')).single['n'], 0);
    });

    test('FluentDb.restart stops a waiting transaction; the database opens again and works', () async {
      await takeLock();
      final Future<Object?> txn = FluentDb.transaction(() => gadgets.save(Gadget(id: 6, name: 'f')), dbKey: db.key).then<Object?>((_) => null, onError: (Object e) => e);
      await waiting();
      final Future<void> restart = FluentDb.restart();
      expect(await txn.timeout(const Duration(seconds: 5)), isA<FluentCancelledException>());
      await other!.execute('COMMIT'); // the reopen needs the file
      await restart.timeout(const Duration(seconds: 10));
      await gadgets.save(Gadget(id: 7, name: 'g')); // the same providers, opened again
      expect(await gadgets.count(), 2);
    });

    test('FluentDb.deleteDatabases stops a waiting save', () async {
      await takeLock();
      final Future<Object?> save = gadgets.save(Gadget(id: 8, name: 'h')).then<Object?>((_) => null, onError: (Object e) => e);
      await waiting();
      final Future<Object?> delete = FluentDb.deleteDatabases(dbKey: db.key, reopen: false).then<Object?>((_) => null, onError: (Object e) => e);
      expect(await save.timeout(const Duration(seconds: 5)), isA<FluentCancelledException>());
      await other!.execute('COMMIT');
      await other!.close();
      other = null;
      await delete.timeout(const Duration(seconds: 10));
    });

    test('closing the one database (an account sign-out closes its databases this way) stops its waiting save', () async {
      await takeLock();
      final Future<Object?> save = gadgets.save(Gadget(id: 9, name: 'i')).then<Object?>((_) => null, onError: (Object e) => e);
      await waiting();
      await FluentDbInternals.closeDatabase(db.key).timeout(const Duration(seconds: 5));
      expect(await save.timeout(const Duration(seconds: 5)), isA<FluentCancelledException>());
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
  });
}
