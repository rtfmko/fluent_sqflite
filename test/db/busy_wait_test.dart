// The one wait for a database file another connection holds (FluentBusyWait, owner's decision V4):
// - busyTimeout null (the default) waits as long as it takes, warns (databaseLocked) after 5 s and every 30 s after,
//   once each per operation; a number is the total wait of one operation (not per try); zero tries once;
// - the sleeps back off 10 ms doubling to 200 ms and never pass the deadline; a try follows the last sleep;
// - a transaction whose body started is never tried again; an error that is not busy is never waited for;
// - cancel (close / restart / deleteDatabases / closing one database) wakes every waiter at once with a
//   FluentCancelledException, and calls that meet a busy file while the database closes fail the same way;
// - a background worker never waits past its run budget (or workerLimit); tests are capped (testCap).
// Time is the library's clock, moved by the recorded sleeps: nothing is slept for real except where a test says so.
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common/src/exception.dart' show SqfliteDatabaseException; // ignore: implementation_imports
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpFluentTests();

  late FluentTestClock clock;
  late List<Duration> sleeps;
  final List<FluentIssue> issues = [];
  StreamSubscription<FluentIssue>? listening;
  final Future<void> Function(Duration) realSleep = fluentBusySleep;

  setUp(() {
    clock = FluentTestClock()..set(DateTime(2026, 2, 3));
    sleeps = [];
    // A sleep moves the library's clock by what it asked for, at once.
    fluentBusySleep = (Duration d) async {
      sleeps.add(d);
      clock.advance(d);
    };
    issues.clear();
    listening = FluentDb.onIssue().listen(issues.add);
  });

  tearDown(() async {
    await listening?.cancel();
    fluentBusySleep = realSleep;
    FluentBusyWait.closed();
    FluentBusyWait.workerDeadline = null;
    FluentLifecycleHooks.workerMode = false;
    clock.reset();
    expect(FluentBusyWait.liveCount(), 0, reason: 'no wait outlives its operation');
  });

  DatabaseException busy() => SqfliteDatabaseException('database is locked (code 5 SQLITE_BUSY)', null, resultCode: 5);

  Duration total() => sleeps.fold(Duration.zero, (a, b) => a + b);

  /// An attempt that fails busy until the clock reaches [freeAt] (from the start of the test), counting its tries.
  ({Future<int> Function(void Function()) attempt, List<int> tries}) lockedUntil(Duration? freeAt) {
    final DateTime start = FluentClock.now();
    final List<int> tries = [];
    return (
      attempt: (_) async {
        tries.add(tries.length + 1);
        if (freeAt == null || FluentClock.now().difference(start) < freeAt) throw busy();
        return tries.length;
      },
      tries: tries,
    );
  }

  List<FluentIssue> warnings() => issues.where((i) => i.kind == FluentIssueKind.databaseLocked).toList();

  group('no limit (null, the default)', () {
    setUp(() => FluentBusyWait.testCap = null);

    test('waits past 5 s and succeeds when the lock goes; a warning at 5 s and again at 35 s, none in between', () async {
      final l = lockedUntil(const Duration(seconds: 40));
      final int result = await FluentBusyWait.run('db', null, l.attempt, what: 'transaction');
      await pumpEventQueue();
      expect(result, l.tries.length);
      expect(total(), greaterThanOrEqualTo(const Duration(seconds: 40)));
      final List<FluentIssue> w = warnings();
      expect(w, hasLength(2), reason: 'at 5 s and 35 s; the next one is due at 65 s');
      expect(w.first.title, contains('waited 5 s'));
      expect(w.last.title, contains('waited 35 s'));
      expect(w.first.database, 'db');
      expect(w.first.title, contains('another connection'));
      expect(w.first.fix, contains('busyTimeout'));
      expect(w.first.type, FluentIssueType.warning);
    });

    test('no warning when the wait is short (under 5 s)', () async {
      final l = lockedUntil(const Duration(seconds: 4));
      await FluentBusyWait.run('db', null, l.attempt);
      await pumpEventQueue();
      expect(warnings(), isEmpty);
    });

    test('each operation warns on its own (the warning repeats, it is not once per run)', () async {
      for (int i = 0; i < 2; i++) {
        await FluentBusyWait.run('db', null, lockedUntil(const Duration(seconds: 6)).attempt);
      }
      await pumpEventQueue();
      expect(warnings(), hasLength(2));
    });

    test('the sleeps back off: 10 ms doubling to 200 ms, then 200 ms', () async {
      await FluentBusyWait.run('db', null, lockedUntil(const Duration(seconds: 1)).attempt);
      expect(sleeps.take(7).map((d) => d.inMilliseconds), [10, 20, 40, 80, 160, 200, 200]);
      expect(sleeps.every((d) => d <= FluentBusyWait.maxPause), isTrue);
    });
  });

  group('a limit', () {
    test('fails at the limit (the total of the operation, not per try) with the busy error; a try after the last sleep', () async {
      const Duration limit = Duration(milliseconds: 1000);
      final l = lockedUntil(null);
      await expectLater(FluentBusyWait.run('db', limit, l.attempt), throwsA(isA<DatabaseException>().having(fluentIsBusy, 'busy', isTrue)));
      expect(total(), limit, reason: 'the last sleep is cut to what was left');
      expect(l.tries, hasLength(sleeps.length + 1));
    });

    test('released just before the limit: succeeds', () async {
      final l = lockedUntil(const Duration(milliseconds: 990));
      expect(await FluentBusyWait.run('db', const Duration(seconds: 1), l.attempt), l.tries.length);
    });

    test('released just after the limit: fails', () async {
      await expectLater(FluentBusyWait.run('db', const Duration(seconds: 1), lockedUntil(const Duration(milliseconds: 1010)).attempt), throwsA(isA<DatabaseException>()));
    });

    test('zero fails at once: one try, no sleep', () async {
      final l = lockedUntil(null);
      await expectLater(FluentBusyWait.run('db', Duration.zero, l.attempt), throwsA(isA<DatabaseException>()));
      expect(l.tries, [1]);
      expect(sleeps, isEmpty);
    });

    test('a limit shorter than the first warning never warns', () async {
      await expectLater(FluentBusyWait.run('db', const Duration(seconds: 2), lockedUntil(null).attempt), throwsA(isA<DatabaseException>()));
      await pumpEventQueue();
      expect(warnings(), isEmpty);
    });

    test('the native busy_timeout follows a shorter limit', () {
      expect(FluentBusyWait.nativeTimeoutFor(null), FluentBusyWait.nativeTimeout);
      expect(FluentBusyWait.nativeTimeoutFor(const Duration(seconds: 30)), FluentBusyWait.nativeTimeout);
      expect(FluentBusyWait.nativeTimeoutFor(const Duration(milliseconds: 40)), const Duration(milliseconds: 40));
      expect(FluentBusyWait.nativeTimeoutFor(Duration.zero), Duration.zero);
    });
  });

  group('what is never tried again', () {
    test('a try whose body started (a transaction past BEGIN) is never repeated', () async {
      int calls = 0;
      await expectLater(
        FluentBusyWait.run<int>('db', null, (started) async {
          calls++;
          started();
          throw busy();
        }),
        throwsA(isA<DatabaseException>()),
      );
      expect(calls, 1);
      expect(sleeps, isEmpty);
    });

    test('an error that is not busy (and SQLITE_LOCKED of the same connection) is not waited for', () async {
      for (final DatabaseException e in [SqfliteDatabaseException('no such table: x', null), SqfliteDatabaseException('database table is locked', null, resultCode: 6)]) {
        int calls = 0;
        await expectLater(
          FluentBusyWait.run<int>('db', null, (_) async {
            calls++;
            throw e;
          }),
          throwsA(same(e)),
        );
        expect(calls, 1);
      }
      expect(sleeps, isEmpty);
    });
  });

  group('cancel', () {
    setUp(() => FluentBusyWait.testCap = null);

    test('wakes a waiter at once with a typed FluentCancelledException (a real sleep: its timer is cancelled)', () async {
      fluentBusySleep = realSleep;
      final Future<int> waiting = FluentBusyWait.run('db', null, lockedUntil(null).attempt);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(FluentBusyWait.liveCount('db'), 1);
      FluentBusyWait.cancel('db');
      final Object? error = await waiting.then<Object?>((_) => null, onError: (Object e) => e).timeout(const Duration(seconds: 2));
      expect(error, isA<FluentCancelledException>().having((e) => e.code, 'code', FluentErrorCode.engineClosed).having((e) => e.hint, 'hint', isNotNull));
      expect(FluentBusyWait.liveCount(), 0);
    });

    test('only the waiters of that database; cancel() stops all of them', () async {
      fluentBusySleep = realSleep;
      final Future<Object?> a = FluentBusyWait.run('a', null, lockedUntil(null).attempt).then<Object?>((_) => null, onError: (Object e) => e);
      final Future<Object?> b = FluentBusyWait.run('b', null, lockedUntil(null).attempt).then<Object?>((_) => null, onError: (Object e) => e);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      FluentBusyWait.cancel('a');
      expect(await a.timeout(const Duration(seconds: 2)), isA<FluentCancelledException>());
      expect(FluentBusyWait.liveCount('b'), 1, reason: 'b keeps waiting');
      FluentBusyWait.cancel();
      expect(await b.timeout(const Duration(seconds: 2)), isA<FluentCancelledException>());
    });

    test('many concurrent waiters all stop; none is left', () async {
      fluentBusySleep = realSleep;
      final List<Future<Object?>> all = [for (int i = 0; i < 25; i++) FluentBusyWait.run('db', null, lockedUntil(null).attempt).then<Object?>((_) => null, onError: (Object e) => e)];
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(FluentBusyWait.liveCount('db'), 25);
      FluentBusyWait.cancel('db');
      expect(await Future.wait(all).timeout(const Duration(seconds: 2)), everyElement(isA<FluentCancelledException>()));
      expect(FluentBusyWait.liveCount(), 0);
    });

    test('while the database closes, a call that meets a busy file fails at once; after closed() it waits again', () async {
      FluentBusyWait.cancel('db');
      final l = lockedUntil(null);
      await expectLater(FluentBusyWait.run('db', null, l.attempt), throwsA(isA<FluentCancelledException>()));
      expect(l.tries, [1]);
      expect(await FluentBusyWait.run('db', null, (_) async => 7), 7, reason: 'a call that is not busy still runs (the drain of the close)');
      FluentBusyWait.closed('db');
      expect(await FluentBusyWait.run('db', null, lockedUntil(const Duration(milliseconds: 50)).attempt), greaterThan(1));
    });

    test('a cancel during a try: the try finishes, a busy answer then fails cancelled', () async {
      final Completer<void> inTry = Completer<void>();
      final Completer<void> go = Completer<void>();
      final Future<int> waiting = FluentBusyWait.run<int>('db', null, (_) async {
        inTry.complete();
        await go.future;
        throw busy();
      });
      await inTry.future;
      FluentBusyWait.cancel('db');
      go.complete();
      await expectLater(waiting, throwsA(isA<FluentCancelledException>().having((e) => e.cause, 'cause', isA<DatabaseException>())));
    });
  });

  group('caps', () {
    test('tests: a lock nobody releases fails after testCap instead of hanging', () async {
      expect(FluentBusyWait.testCap, busyWaitCap, reason: 'set by setUpFluentTests');
      await expectLater(FluentBusyWait.run('db', null, lockedUntil(null).attempt), throwsA(isA<DatabaseException>()));
      expect(total(), busyWaitCap);
    });

    test('a shorter limit than the cap wins', () async {
      await expectLater(FluentBusyWait.run('db', const Duration(seconds: 2), lockedUntil(null).attempt), throwsA(isA<DatabaseException>()));
      expect(total(), const Duration(seconds: 2));
    });

    test('a background worker without a budget and without busyTimeout waits exactly 3 s, without a warning', () async {
      FluentBusyWait.testCap = null;
      FluentLifecycleHooks.workerMode = true;
      await expectLater(FluentBusyWait.run('db', null, lockedUntil(null).attempt), throwsA(isA<DatabaseException>()));
      await pumpEventQueue();
      expect(FluentBusyWait.workerLimit, const Duration(seconds: 3));
      expect(total(), const Duration(seconds: 3));
      expect(warnings(), isEmpty, reason: 'it gives up before the first warning');
    });

    test('a worker: a lock that goes just before 3 s is waited for, one that goes just after is not', () async {
      FluentBusyWait.testCap = null;
      FluentLifecycleHooks.workerMode = true;
      final l = lockedUntil(const Duration(milliseconds: 2990));
      expect(await FluentBusyWait.run('db', null, l.attempt), l.tries.length);
      await expectLater(FluentBusyWait.run('db', null, lockedUntil(const Duration(milliseconds: 3010)).attempt), throwsA(isA<DatabaseException>()));
    });

    for (final (String name, Duration? limit, Duration? budget, Duration waits) in [
      ('a budget shorter than 3 s wins over the worker limit', null, const Duration(milliseconds: 1500), const Duration(milliseconds: 1500)),
      ('a budget longer than 3 s does not extend the worker limit', null, const Duration(seconds: 10), const Duration(seconds: 3)),
      ('a busyTimeout shorter than 3 s wins without a budget', const Duration(seconds: 1), null, const Duration(seconds: 1)),
      ('a busyTimeout longer than 3 s wins without a budget', const Duration(seconds: 8), null, const Duration(seconds: 8)),
      ('a busyTimeout longer than 3 s is kept within a longer budget', const Duration(seconds: 8), const Duration(seconds: 10), const Duration(seconds: 8)),
    ]) {
      test('a background worker: $name', () async {
        FluentBusyWait.testCap = null;
        FluentLifecycleHooks.workerMode = true;
        if (budget != null) FluentBusyWait.workerDeadline = FluentClock.millis + budget.inMilliseconds;
        await expectLater(FluentBusyWait.run('db', limit, lockedUntil(null).attempt), throwsA(isA<DatabaseException>()));
        expect(total(), waits);
      });
    }

    test('the app (not a worker) is not cut to the worker limit', () async {
      FluentBusyWait.testCap = null;
      final l = lockedUntil(const Duration(seconds: 4));
      expect(await FluentBusyWait.run('db', null, l.attempt), l.tries.length);
    });

    test('a background worker never waits past its run budget', () async {
      FluentBusyWait.testCap = null;
      FluentLifecycleHooks.workerMode = true;
      FluentBusyWait.workerDeadline = FluentClock.millis + 1500;
      await expectLater(FluentBusyWait.run('db', const Duration(seconds: 30), lockedUntil(null).attempt), throwsA(isA<DatabaseException>()));
      expect(total(), const Duration(milliseconds: 1500));
    });

    test('a worker whose budget is used up tries once', () async {
      FluentLifecycleHooks.workerMode = true;
      FluentBusyWait.workerDeadline = FluentClock.millis - 10;
      final l = lockedUntil(null);
      await expectLater(FluentBusyWait.run('db', null, l.attempt), throwsA(isA<DatabaseException>()));
      expect(l.tries, [1]);
    });

    for (final (String name, Duration? limit, int left, Duration waits) in [
      ('a budget used up', null, -10000, const Duration(seconds: 2)),
      ('a budget almost used up', null, 500, const Duration(seconds: 2)),
      ('more budget left than the reserve', null, 2500, const Duration(milliseconds: 2500)),
      ('a shorter busyTimeout still wins', const Duration(seconds: 1), -10, const Duration(seconds: 1)),
    ]) {
      test('a worker storing an answer waits with a small reserve: $name', () async {
        FluentBusyWait.testCap = null;
        FluentLifecycleHooks.workerMode = true;
        FluentBusyWait.workerDeadline = FluentClock.millis + left;
        await expectLater(FluentBusyWait.storing(() => FluentBusyWait.run('db', limit, lockedUntil(null).attempt)), throwsA(isA<DatabaseException>()));
        expect(total(), waits);
        // The reserve ends with the storing, also after a failure.
        FluentBusyWait.workerDeadline = FluentClock.millis - 10;
        final l = lockedUntil(null);
        await expectLater(FluentBusyWait.run('db', null, l.attempt), throwsA(isA<DatabaseException>()));
        expect(l.tries, [1]);
      });
    }
  });

  test('a worker never leaves the app-waiting signal; the app removes its signal after the wait', () async {
    final String path = '${await getDatabasesPath()}/signal_probe.db';
    bool seenDuring = false;
    int tries = 0;
    await FluentBusyWait.run<void>('db', null, path: path, (_) async {
      tries++;
      if (tries > 1) seenDuring = fluentAppIsWaiting(path);
      if (tries < 3) throw busy();
    });
    expect(seenDuring, isTrue, reason: 'a worker checks it before its next call and gives way');
    expect(fluentAppIsWaiting(path), isFalse);
    FluentLifecycleHooks.workerMode = true;
    tries = 0;
    await FluentBusyWait.run<void>('db', null, path: path, (_) async {
      tries++;
      if (tries > 1) expect(fluentAppIsWaiting(path), isFalse);
      if (tries < 3) throw busy();
    });
  });
}
