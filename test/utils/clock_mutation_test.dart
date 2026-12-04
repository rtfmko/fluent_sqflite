// Library-clock alarms and timers, found missing by mutation testing.
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  setUpFluentTests();

  late FluentTestClock clock;
  late List<FluentLogRecord> records;

  setUp(() {
    clock = FluentTestClock()..set(DateTime.utc(2030));
    records = [];
    FluentLog.configure(enabled: true, level: FluentLogLevel.warning, onRecord: records.add, console: false);
  });

  tearDown(() {
    clock.reset();
    FluentLog.reset();
  });

  Future<void> turn() => Future<void>.delayed(Duration.zero);

  group('FluentClockAlarm', () {
    test('runs once, exactly when the library time reaches its due time, not before', () async {
      int runs = 0;
      final FluentClockAlarm alarm = FluentClockAlarm(FluentClock.millis + 1000, () => runs++);
      clock.advance(const Duration(milliseconds: 999));
      await turn();
      expect(runs, 0);
      expect(alarm.isDone, isFalse);
      clock.advance(const Duration(milliseconds: 1));
      await turn();
      expect(runs, 1);
      expect(alarm.isDone, isTrue);
      clock.advance(const Duration(days: 1));
      await turn();
      expect(runs, 1, reason: 'a one-shot alarm never runs again');
    });

    test('a failing job is reported and never thrown', () async {
      final Completer<void> ran = Completer<void>();
      FluentClockAlarm(FluentClock.millis - 1, () {
        ran.complete();
        throw StateError('alarm job failed');
      }, tag: 'test:alarm');
      await ran.future.timeout(const Duration(seconds: 5));
      await turn();
      expect(records.where((r) => r.tag == 'test:alarm' && '${r.error}'.contains('alarm job failed')), hasLength(1));
    });
  });

  group('FluentClockTimer', () {
    test('a failing run is reported with its tag and the timer keeps running', () async {
      int runs = 0;
      final FluentClockTimer timer = FluentClockTimer(const Duration(hours: 1), () async {
        runs++;
        throw StateError('timer job failed');
      }, tag: 'test:timer');
      clock.advance(const Duration(hours: 1, minutes: 1));
      await turn();
      await turn();
      expect(runs, 1);
      expect(records.where((r) => r.tag == 'test:timer' && '${r.error}'.contains('timer job failed')), hasLength(1));
      clock.advance(const Duration(hours: 2));
      await turn();
      await turn();
      expect(runs, 2);
      timer.cancel();
    });

    test('on a clock that runs, a timer keeps running by itself, and runs no more once cancelled', () async {
      clock.reset();
      int runs = 0;
      final Completer<bool> three = Completer<bool>();
      late final FluentClockTimer timer;
      timer = FluentClockTimer(const Duration(milliseconds: 20), () async {
        runs++;
        if (runs == 3) {
          timer.cancel();
          three.complete(true);
        }
      });
      expect(await three.future.timeout(const Duration(seconds: 5), onTimeout: () => false), isTrue, reason: 'it ran $runs times');
      expect(timer.isCancelled, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(runs, 3, reason: 'a cancelled timer does not run again');
    });
  });
}
