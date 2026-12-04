// The typed errors of a transaction whose statements SQLite refused, and the busy test, found missing by mutation testing.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common/sqlite_api.dart';
import 'package:sqflite_common/src/exception.dart' show SqfliteDatabaseException;

FluentException typed(String message) => FluentTransactionScope.sqlError('tx_errors', SqfliteDatabaseException(message, null), StackTrace.current);

void main() {
  test('a read-only file is the readOnly error, whichever way SQLite names it', () {
    expect(typed('attempt to write a readonly database').code, FluentErrorCode.readOnly);
    expect(typed('attempt to write on a readonly connection').code, FluentErrorCode.readOnly);
  });

  test('a failing disk is a plain sqlError, a locked file is databaseBusy, a damaged one databaseCorrupt, each keeping the cause', () {
    final FluentException disk = typed('disk I/O error');
    expect(disk.code, FluentErrorCode.sqlError);
    expect(disk.cause, isA<DatabaseException>());
    expect(typed('database is locked').code, FluentErrorCode.databaseBusy);
    expect(typed('file is not a database').code, FluentErrorCode.databaseCorrupt);
  });

  test('only SQLite saying another connection holds the lock counts as busy', () {
    expect(fluentIsBusy('database is locked'), isTrue);
    expect(fluentIsBusy('SQLITE_BUSY'), isTrue);
    expect(fluentIsBusy('Error: sqlite_busy'), isTrue, reason: 'whatever the case');
    expect(fluentIsBusy('constraint failed'), isFalse);
  });
}
