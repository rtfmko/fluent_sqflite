// dev.8.2 audit H1: the same guarantees as sqlite_rollback_test.dart, on a database FILE. Every file connection is wrapped by
// the busy wait, whose transaction hides sqflite's `closed` from the rollback guard.
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/relation_models.dart';

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late CommentProvider comments;

  setUp(() async {
    db = FluentTestDb(name: 'sqlite_rb_file_${DateTime.now().microsecondsSinceEpoch}', persistent: true);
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

  // Every combination of connection wrappers must pass sqflite's `closed` on: one that hides it turns the guard off.
  for (final bool persistent in [true, false]) {
    for (final bool counted in [true, false]) {
      test('the guard sees the rollback through the wrappers (${persistent ? 'file' : 'in memory'}${counted ? ', statement counter' : ''})', () async {
        final FluentStatementCounter? counter = counted ? FluentStatementCounter.install() : null;
        addTearDown(() => counter?.uninstall());
        final FluentTestDb other = FluentTestDb(name: 'sqlite_rb_wrap_${DateTime.now().microsecondsSinceEpoch}', persistent: persistent);
        await db.close(); // one set of databases at a time
        await other.open(relationProviders());
        addTearDown(other.close);
        final CommentProvider c = FluentDb.providerOf<Comment>() as CommentProvider;
        await c.execute('CREATE UNIQUE INDEX uq_comment_text ON comments (text)');
        await c.save(Comment(text: 'taken'));
        final List<bool> ended = [];
        await expectLater(
          FluentDb.transaction<void>(() async {
            ended.add(FluentTransactionScope.of(c.dbName)!.sqliteEnded);
            try {
              await c.execute("INSERT OR ROLLBACK INTO comments (text, likes) VALUES ('taken', 0)");
            } on FluentException {
              // swallowed
            }
            ended.add(FluentTransactionScope.of(c.dbName)!.sqliteEnded);
          }).timeout(const Duration(seconds: 5)),
          throwsA(isA<FluentQueryException>().having((e) => e.code, 'code', FluentErrorCode.transactionRolledBack)),
        );
        expect(ended, [false, true]);
        expect(await c.count(), 1);
      });
    }
  }
}
