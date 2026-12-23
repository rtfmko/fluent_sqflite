// SQLite errors become typed exceptions by the extended result code first, then by the message text (platforms word
// them differently); closed transactions and databases get typed errors too.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common/sqlite_api.dart';
import 'package:sqflite_common/src/exception.dart' show SqfliteDatabaseException;

import '../../helpers/relation_models.dart';

DatabaseException fake(String message) => SqfliteDatabaseException(message, null);

void main() {
  setUpFluentTests();

  group('real SQLite errors (FFI) map by their result code', () {
    late FluentTestDb db;
    late CommentProvider comments;

    setUp(() async {
      db = FluentTestDb(name: 'sql_map_${DateTime.now().microsecondsSinceEpoch}');
      final providers = relationProviders();
      await db.open(providers);
      comments = providers.whereType<CommentProvider>().single;
      await comments.execute('CREATE TABLE m_parent (id INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE, qty INTEGER CHECK (qty >= 0))');
      await comments.execute('CREATE TABLE m_child (id INTEGER PRIMARY KEY, parent_id INTEGER REFERENCES m_parent(id))');
      await comments.execute("INSERT INTO m_parent (id, name, qty) VALUES (1, 'a', 1)");
    });

    tearDown(() => db.close());

    Future<void> expectCode(String sql, FluentErrorCode code, int resultCode, Type type) async {
      Object? error;
      try {
        await comments.execute(sql);
      } catch (e) {
        error = e;
      }
      expect(error, isA<FluentException>().having((e) => e.code, 'code', code), reason: sql);
      expect(error.runtimeType, type);
      final Object? cause = (error! as FluentException).cause;
      expect(cause, isA<DatabaseException>());
      expect((cause! as DatabaseException).getResultCode(), resultCode, reason: 'FFI reports the extended code');
    }

    test('UNIQUE (2067)', () => expectCode("INSERT INTO m_parent (id, name, qty) VALUES (2, 'a', 1)", FluentErrorCode.uniqueViolation, 2067, FluentConstraintException));
    test('PRIMARY KEY (1555) is a uniqueViolation', () => expectCode("INSERT INTO m_parent (id, name, qty) VALUES (1, 'b', 1)", FluentErrorCode.uniqueViolation, 1555, FluentConstraintException));
    test('FOREIGN KEY (787)', () => expectCode('INSERT INTO m_child (id, parent_id) VALUES (1, 99)', FluentErrorCode.foreignKeyViolation, 787, FluentConstraintException));
    test('NOT NULL (1299)', () => expectCode('INSERT INTO m_parent (id, name, qty) VALUES (3, NULL, 1)', FluentErrorCode.notNullViolation, 1299, FluentConstraintException));
    test('CHECK (275)', () => expectCode("INSERT INTO m_parent (id, name, qty) VALUES (4, 'c', -1)", FluentErrorCode.checkViolation, 275, FluentConstraintException));
    test('a syntax error is a plain sqlError with the syntax hint', () async {
      Object? error;
      try {
        await comments.execute('SELEC 1 FROM comments');
      } catch (e) {
        error = e;
      }
      expect(error, isA<FluentQueryException>().having((e) => e.code, 'code', FluentErrorCode.sqlError).having((e) => e.hint, 'hint', contains('quoted')));
    });
  });

  group('constraintCode', () {
    test('the extended code wins over the message text', () {
      expect(TableHelper.constraintCode(fake('error (code 2067) boom'), 'boom'), FluentErrorCode.uniqueViolation);
      expect(TableHelper.constraintCode(fake('error (code 1555) boom'), 'boom'), FluentErrorCode.uniqueViolation);
      expect(TableHelper.constraintCode(fake('error (code 787) boom'), 'boom'), FluentErrorCode.foreignKeyViolation);
      expect(TableHelper.constraintCode(fake('error (code 1299) boom'), 'boom'), FluentErrorCode.notNullViolation);
      expect(TableHelper.constraintCode(fake('error (code 275) boom'), 'boom'), FluentErrorCode.checkViolation);
      // A code of one kind beats a text of another kind.
      expect(TableHelper.constraintCode(fake('(code 787) NOT NULL constraint failed: t.c'), 'NOT NULL constraint failed: t.c'), FluentErrorCode.foreignKeyViolation);
    });

    test('platform variants: the iOS and Android code spellings are read', () {
      expect(TableHelper.constraintCode(fake('Error Domain=SqfliteDarwinDatabase Code=2067 "UNIQUE constraint failed: t.c" (sqlite code=2067)'), 'x'), FluentErrorCode.uniqueViolation);
      expect(TableHelper.constraintCode(fake('UNIQUE constraint failed: t.c (Sqlite code 2067 SQLITE_CONSTRAINT_UNIQUE), (OS error - 2:No such file)'), 'x'), FluentErrorCode.uniqueViolation);
    });

    test('without a code the message text decides', () {
      expect(TableHelper.constraintCode(fake('x'), 'UNIQUE constraint failed: t.c'), FluentErrorCode.uniqueViolation);
      expect(TableHelper.constraintCode(fake('x'), 'FOREIGN KEY constraint failed'), FluentErrorCode.foreignKeyViolation);
      expect(TableHelper.constraintCode(fake('x'), 'NOT NULL constraint failed: t.c'), FluentErrorCode.notNullViolation);
      expect(TableHelper.constraintCode(fake('x'), 'CHECK constraint failed: c'), FluentErrorCode.checkViolation);
      expect(TableHelper.constraintCode(fake('x'), 'disk I/O error'), isNull);
    });

    test('plain code 19 is a constraint of an unknown kind; other codes are not', () {
      expect(TableHelper.isOtherConstraint(fake('failed (code 19)')), isTrue);
      expect(TableHelper.isOtherConstraint(fake('failed (code 1811)')), isFalse, reason: 'RAISE(ABORT) / trigger errors keep their own handling');
      expect(TableHelper.isOtherConstraint(fake('failed (code 1)')), isFalse);
      expect(TableHelper.isOtherConstraint(fake('no code')), isFalse);
    });
  });

  group('closed transaction and closed database', () {
    test('transaction_closed is transactionRolledBack, keeping the cause', () {
      final FluentException e = FluentTransactionScope.sqlError('d', fake('error transaction_closed'), StackTrace.current);
      expect(e.code, FluentErrorCode.transactionRolledBack);
      expect(e, isA<FluentQueryException>());
      expect(e.cause, isA<DatabaseException>());
      expect(e.hint, contains('rethrow'));
    });

    test('database_closed is databaseNotOpen, keeping the cause', () {
      for (final String text in ['error database_closed', 'This database has already been closed']) {
        final FluentException e = FluentTransactionScope.sqlError('d', fake(text), StackTrace.current);
        expect(e.code, FluentErrorCode.databaseNotOpen, reason: text);
        expect(e, isA<FluentConfigException>());
        expect(e.cause, isA<DatabaseException>());
      }
    });

    test('the closed checks ignore other errors and non-database errors', () {
      expect(TableHelper.isTransactionClosed(fake('disk I/O error')), isFalse);
      expect(TableHelper.isTransactionClosed(StateError('transaction_closed')), isFalse);
      expect(TableHelper.isDatabaseClosed(fake('disk I/O error')), isFalse);
      expect(TableHelper.isDatabaseClosed(null), isFalse);
    });

    test('a provider call on a closed database gets databaseNotOpen', () async {
      final FluentTestDb db = FluentTestDb(name: 'sql_closed_${DateTime.now().microsecondsSinceEpoch}');
      final providers = relationProviders();
      await db.open(providers);
      final CommentProvider comments = providers.whereType<CommentProvider>().single;
      await db.close();
      await expectLater(comments.count(), throwsA(isA<FluentException>().having((e) => e.code, 'code', anyOf(FluentErrorCode.databaseNotOpen, FluentErrorCode.engineClosed))));
    });
  });
}
