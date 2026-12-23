// A transaction SQLite ends itself (INSERT OR ROLLBACK, RAISE(ROLLBACK) in a trigger): sqflite skips the COMMIT of a
// transaction that is gone, so a body that caught the error used to return normally with its writes lost.
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../helpers/relation_models.dart';

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late CommentProvider comments;

  setUp(() async {
    db = FluentTestDb(name: 'sqlite_rb_${DateTime.now().microsecondsSinceEpoch}');
    final providers = relationProviders();
    await db.open(providers);
    comments = providers.whereType<CommentProvider>().single;
    await comments.execute('CREATE UNIQUE INDEX uq_comment_text ON comments (text)');
    await comments.execute("CREATE TRIGGER trg_no_x BEFORE INSERT ON comments WHEN NEW.text = 'x' BEGIN SELECT RAISE(ROLLBACK, 'x'); END");
    await comments.save(Comment(text: 'taken'));
    await db.settle();
  });

  tearDown(() => db.close());

  /// A statement that makes SQLite roll the transaction back (unique violation with ROLLBACK conflict handling).
  Future<void> orRollback() => comments.execute("INSERT OR ROLLBACK INTO comments (text, likes) VALUES ('taken', 0)");

  /// The trigger's RAISE(ROLLBACK).
  Future<void> raiseRollback() => comments.execute("INSERT INTO comments (text, likes) VALUES ('x', 0)");

  for (final (String label, Future<void> Function() Function() statement, FluentErrorCode raised) in [
    ('INSERT OR ROLLBACK', () => orRollback, FluentErrorCode.uniqueViolation),
    ('RAISE(ROLLBACK) in a trigger', () => raiseRollback, FluentErrorCode.sqlError),
  ]) {
    group(label, () {
      test('the error swallowed inside the body: the transaction fails with transactionRolledBack, nothing stays', () async {
        bool committed = false;
        final List<FluentChangeKind> events = [];
        final StreamSubscription<FluentChangeEvent<Comment>> sub = FluentDb.onEvent<Comment>().listen((e) => events.add(e.kind));
        Object? caught;
        await expectLater(
          FluentDb.transaction<String>(() async {
            await comments.save(Comment(text: 'kept?'));
            FluentTransactionScope.whenCommitted(comments.dbName, () => committed = true);
            try {
              await statement()();
            } on FluentException catch (e) {
              caught = e;
            }
            return 'done';
          }).timeout(const Duration(seconds: 5)),
          throwsA(
            isA<FluentQueryException>()
                .having((e) => e.code, 'code', FluentErrorCode.transactionRolledBack)
                .having((e) => e.hint, 'hint', allOf(contains('rethrow'), contains('ABORT'))),
          ),
        );
        expect((caught! as FluentException).code, raised, reason: 'the statement itself reported its own error');
        expect(committed, isFalse, reason: 'whenCommitted callbacks do not run');
        await db.settle();
        await Future<void>.delayed(Duration.zero);
        expect(events, isEmpty, reason: 'no change event of lost writes');
        expect(await comments.count(where: FluentFilter.eq('text', 'kept?')), 0);
        expect(await comments.count(), 1);
        await sub.cancel();
      });

      test('the error rethrown: the original error leaves, not transactionRolledBack', () async {
        await expectLater(
          FluentDb.transaction<void>(() async {
            await comments.save(Comment(text: 'kept?'));
            await statement()();
          }),
          throwsA(isA<FluentException>().having((e) => e.code, 'code', raised)),
        );
        expect(await comments.count(), 1);
      });

      test('a later call of the body fails typed, never with the raw transaction_closed', () async {
        await expectLater(
          FluentDb.transaction<void>(() async {
            try {
              await statement()();
            } on FluentException {
              // swallowed
            }
            await comments.save(Comment(text: 'after'));
          }),
          throwsA(isA<FluentQueryException>().having((e) => e.code, 'code', FluentErrorCode.transactionRolledBack)),
        );
        expect(await comments.count(), 1);
      });

      test('later transactions and plain calls work', () async {
        await expectLater(
          FluentDb.transaction<void>(() async {
            try {
              await statement()();
            } on FluentException {
              // swallowed
            }
          }),
          throwsA(isA<FluentQueryException>()),
        );
        final int n = await FluentDb.transaction(() async {
          await comments.save(Comment(text: 'later'));
          return comments.count();
        }).timeout(const Duration(seconds: 5));
        expect(n, 2);
        await comments.save(Comment(text: 'plain'));
        expect(await comments.count(), 3);
      });

      test('a nested transaction that swallows the error fails at once; the outer body catching it still ends in the error', () async {
        Object? inner;
        await expectLater(
          FluentDb.transaction<void>(() async {
            await comments.save(Comment(text: 'outer'));
            try {
              await FluentDb.transaction<void>(() async {
                try {
                  await statement()();
                } on FluentException {
                  // swallowed inside the nested body
                }
              });
            } on FluentException catch (e) {
              inner = e;
            }
          }).timeout(const Duration(seconds: 5)),
          throwsA(isA<FluentQueryException>().having((e) => e.code, 'code', FluentErrorCode.transactionRolledBack)),
        );
        expect((inner! as FluentException).code, FluentErrorCode.transactionRolledBack);
        expect(await comments.count(), 1, reason: 'the whole transaction is gone, the outer write too');
      });
    });
  }

  test('a transaction without such a statement still commits, with its whenCommitted and events', () async {
    bool committed = false;
    final List<FluentChangeKind> events = [];
    final StreamSubscription<FluentChangeEvent<Comment>> sub = FluentDb.onEvent<Comment>().listen((e) => events.add(e.kind));
    await FluentDb.transaction(() async {
      await comments.save(Comment(text: 'fine'));
      FluentTransactionScope.whenCommitted(comments.dbName, () => committed = true);
      // A failing statement with ABORT handling (the default) only undoes itself.
      try {
        await comments.execute("INSERT INTO comments (text, likes) VALUES ('taken', 0)");
      } on FluentException {
        // swallowed: the transaction goes on
      }
    });
    await db.settle();
    expect(committed, isTrue);
    expect(events, isNotEmpty);
    expect(await comments.count(), 2);
    await sub.cancel();
  });

  // The library learns of the rollback only from `closed` of sqflite_common's transaction, read dynamically. A newer
  // sqflite that renames or removes it would turn the check off silently: these tests fail instead. The factory is
  // FFI here and the platform plugin on a device (FLUENT_TEST_PLATFORM).
  group('guard: sqflite internal field `closed` (read by FluentTransactionScope.sqliteEnded)', () {
    const String gone = 'sqflite internal field `closed` of the transaction changed (renamed, removed or retyped): '
        'fix _FluentLazyTxn.sqliteEnded, or lost writes go unnoticed';

    Object? closedOf(Transaction txn) {
      try {
        return (txn as dynamic).closed; // ignore: avoid_dynamic_calls
      } on NoSuchMethodError catch (e) {
        fail('$gone ($e)');
      }
    }

    for (final bool inMemory in [true, false]) {
      test('sqflite internal field `closed`: false while healthy, true after SQLite rolled back (${inMemory ? 'in memory' : 'file'})', () async {
        final String path = inMemory ? inMemoryDatabasePath : '${await getDatabasesPath()}/closed_guard_${DateTime.now().microsecondsSinceEpoch}.db';
        final Database raw = await databaseFactory.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
        addTearDown(() async {
          await raw.close();
          if (!inMemory) await databaseFactory.deleteDatabase(path);
        });
        await raw.execute('CREATE TABLE t (v TEXT UNIQUE)');
        await raw.execute("INSERT INTO t (v) VALUES ('taken')");

        // A healthy transaction: not set yet (`bool?`), also after an ordinary (ABORT) constraint error.
        await raw.transaction((txn) async {
          expect(closedOf(txn), isA<bool?>(), reason: gone);
          expect(closedOf(txn), isNot(true), reason: gone);
          await expectLater(txn.execute("INSERT INTO t (v) VALUES ('taken')"), throwsA(isA<DatabaseException>()));
          expect(closedOf(txn), isNot(true), reason: gone);
        });

        late Transaction ended;
        await raw.transaction((txn) async {
          ended = txn;
          await expectLater(txn.execute("INSERT OR ROLLBACK INTO t (v) VALUES ('taken')"), throwsA(isA<DatabaseException>()));
          expect(closedOf(txn), isA<bool>(), reason: gone);
          expect(closedOf(txn), isTrue, reason: gone);
        }).timeout(const Duration(seconds: 5));
        expect(closedOf(ended), isTrue, reason: gone);
      });
    }
  });

  test('sqliteEnded is false for a transaction that does not say, and for an open one', () async {
    await FluentDb.transaction(() async {
      expect(FluentTransactionScope.of(comments.dbName)!.sqliteEnded, isFalse);
    });
  });
}
