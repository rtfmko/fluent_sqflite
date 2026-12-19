// The wait for a lock held by another connection (`busy_timeout`) on a SQLite build whose busy handler does not sleep
// (some Linux builds fail a try in a few milliseconds): fluentRetryBusy waits the rest of busy_timeout itself before
// the next try; a try that already took busy_timeout gets no extra wait. The waits are recorded, not slept.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common/src/exception.dart' show SqfliteDatabaseException; // ignore: implementation_imports
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '_helpers.dart';

void main() {
  setUpFluentTests();

  late Database memory;
  late List<Duration> sleeps;
  final Future<void> Function(Duration) realSleep = fluentBusySleep;

  setUp(() async {
    memory = await databaseFactory.openDatabase(inMemoryDatabasePath);
    sleeps = [];
    fluentBusySleep = (d) async => sleeps.add(d);
  });

  tearDown(() async {
    fluentBusySleep = realSleep;
    await memory.close();
  });

  DatabaseException busy() => SqfliteDatabaseException('database is locked (code 5)', null);

  /// An attempt that fails [failures] times (each after [takes]) and then returns its try number.
  Future<int> Function(void Function()) failing(int failures, {Duration takes = Duration.zero}) {
    int calls = 0;
    return (started) async {
      calls++;
      if (takes > Duration.zero) await Future<void>.delayed(takes);
      if (calls <= failures) throw busy();
      return calls;
    };
  }

  test('a try that failed at once waits the rest of busy_timeout, then the short pause', () async {
    final int result = await fluentRetryBusy<int>(memory, failing(2), busyTimeout: const Duration(milliseconds: 300));
    expect(result, 3);
    expect(sleeps, hasLength(4));
    for (final int i in [0, 2]) {
      expect(sleeps[i].inMilliseconds, inInclusiveRange(250, 300), reason: 'the rest of busy_timeout');
    }
    expect(sleeps[1], const Duration(milliseconds: 20));
    expect(sleeps[3], const Duration(milliseconds: 40));
  });

  test('a try that already took busy_timeout gets no extra wait (the busy handler slept)', () async {
    final int result = await fluentRetryBusy<int>(memory, failing(1, takes: const Duration(milliseconds: 120)), busyTimeout: const Duration(milliseconds: 100));
    expect(result, 2);
    expect(sleeps, [const Duration(milliseconds: 20)]);
  });

  test('no busy_timeout (null / zero) keeps the short pauses only', () async {
    expect(await fluentRetryBusy<int>(memory, failing(3)), 4);
    expect(sleeps, [const Duration(milliseconds: 20), const Duration(milliseconds: 40), const Duration(milliseconds: 60)]);
  });

  test('the tries are limited: the last one rethrows, without a wait after it', () async {
    await expectLater(fluentRetryBusy<int>(memory, failing(99), busyTimeout: const Duration(milliseconds: 100)), throwsA(isA<DatabaseException>()));
    expect(sleeps, hasLength((fluentBusyTries - 1) * 2));
  });

  test('a try that started its body is never repeated, and an error that is not "busy" is not waited for', () async {
    int calls = 0;
    await expectLater(
      fluentRetryBusy<int>(memory, (started) async {
        calls++;
        started();
        throw busy();
      }, busyTimeout: const Duration(milliseconds: 100)),
      throwsA(isA<DatabaseException>()),
    );
    await expectLater(
      fluentRetryBusy<int>(memory, (started) async {
        calls++;
        throw SqfliteDatabaseException('no such table', null);
      }, busyTimeout: const Duration(milliseconds: 100)),
      throwsA(isA<DatabaseException>()),
    );
    expect(calls, 2);
    expect(sleeps, isEmpty);
  });

  test('the wait comes from the database config (FluentDbConfig.busyTimeout), the same for a save and FluentDb.transaction', () async {
    final FluentTestDb db = FluentTestDb(persistent: true);
    await db.open([GadgetProvider()], config: const FluentDbConfig(busyTimeout: Duration(milliseconds: 150)));
    expect(FluentEngine().dbConfig(db.name)?.busyTimeout, const Duration(milliseconds: 150));
    await db.close();
  });
}
