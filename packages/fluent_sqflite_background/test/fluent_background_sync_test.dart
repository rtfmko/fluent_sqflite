// fluent_sqflite_background: the task routing, the budget per platform, and a real background sync through runTask
// (the work of the callback dispatcher) on a file the app prepared.
@Timeout(Duration(seconds: 60))
library;

import 'dart:async';

import 'package:fluent_sqflite/fluent_sqflite.dart';
import 'package:fluent_sqflite/sync.dart';
import 'package:fluent_sqflite_background/fluent_sqflite_background.dart';
import 'package:fluent_sqflite_background/src/background/fluent_background_run.dart' show BackgroundTimes;
import 'package:fluent_sqflite_background/src/fluent_background_sync.dart' show FluentTaskStops;
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:workmanager/workmanager.dart' show NetworkType;

class Order extends FluentStorable {
  Order({this.id, required this.status});

  final int? id;
  final String status;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'status': status};
}

class OrderProvider extends FluentProvider<Order> {
  @override
  String get tableName => 'orders';

  @override
  Order get modelSample => Order(status: '');

  @override
  Order fromJson(Map<String, dynamic> json) => Order(id: json['id'] as int?, status: json['status'] as String);
}

final List<String> sent = [];
Object? failWith;
String dbName = 'background_sync';

FluentSyncSetup syncSetup() => FluentSyncSetup(
  groups: [FluentGroup(dbKey: FluentDbKey(dbName), providerList: [OrderProvider()])],
  routes: [
    FluentRoute.event<Order>('status', when: (old, now) => now != null && old?.status != now.status, send: FluentSend.one((e) async {
      if (failWith != null) throw failWith!;
      sent.add('${e.model!.id}:${e.model!.status}');
      return const FluentSendResult.sent();
    }), window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 1000)),
  ],
);

void main() {
  setUpFluentTests();

  setUp(() {
    BackgroundTimes.current = const BackgroundTimes(usual: Duration(seconds: 1)); // no second try within a run
    sent.clear();
    failWith = null;
    dbName = 'background_sync_${DateTime.now().microsecondsSinceEpoch}';
  });

  tearDown(() async {
    BackgroundTimes.current = const BackgroundTimes();
    await FluentDb.close();
  });

  /// The app writes and goes away (nothing sent yet).
  Future<void> appWrites() async {
    final FluentAutoSync app = await FluentDb.autoSync(syncSetup);
    await FluentDb.providerOf<Order>().saveAll([Order(id: 1, status: 'new'), Order(id: 2, status: 'paid')]);
    await app.stop();
    await FluentDb.close();
  }

  test('the budget follows the platform', () {
    const FluentBackgroundBudget b = FluentBackgroundBudget(ios: Duration(seconds: 20), android: Duration(minutes: 4));
    expect(b.of(TargetPlatform.iOS), const Duration(seconds: 20));
    expect(b.of(TargetPlatform.android), const Duration(minutes: 4));
    expect(b.of(TargetPlatform.windows), const Duration(minutes: 1));
    expect(const FluentBackgroundBudget().of(TargetPlatform.iOS), lessThan(const Duration(seconds: 30)), reason: 'below the iOS limit');
    expect(const FluentBackgroundBudget().of(TargetPlatform.android), lessThan(const Duration(minutes: 10)), reason: 'below the WorkManager limit');
  });

  test('the network the tasks wait for: any, Wi-Fi / unmetered only, none', () {
    expect(FluentBackgroundSync.networkType(requiresNetwork: true, unmeteredOnly: false), NetworkType.connected);
    expect(FluentBackgroundSync.networkType(requiresNetwork: true, unmeteredOnly: true), NetworkType.unmetered);
    expect(FluentBackgroundSync.networkType(requiresNetwork: false, unmeteredOnly: true), NetworkType.notRequired);
  });

  test('tasks of other names go to the app, and succeed doing nothing without a handler', () async {
    final List<String> other = [];
    expect(await FluentBackgroundSync.runTask('my.task', {'a': 1}, syncSetup, otherTasks: (t, d) async {
      other.add('$t $d');
      return false;
    }), isFalse);
    expect(other, ['my.task {a: 1}']);
    expect(await FluentBackgroundSync.runTask('my.task', null, syncSetup), isTrue);
    expect(sent, isEmpty);
  });

  test('a background task syncs what the app left, and the app sees the report', () async {
    await appWrites();
    expect(await FluentBackgroundSync.runTask(FluentBackgroundSync.taskName, null, syncSetup, platform: TargetPlatform.android), isTrue);
    expect(sent, ['1:new', '2:paid']);
    final FluentAutoSync app = await FluentDb.autoSync(syncSetup);
    expect((await app.backgroundRuns()).single.sent, 2);
    await app.stop();
  });

  test('dev.8 B15: a task run inside the app\'s isolate leaves the app\'s open database open and usable', () async {
    await FluentDb.init([FluentGroup(dbKey: FluentDbKey(dbName), providerList: [OrderProvider()])]);
    await FluentDb.providerOf<Order>().saveAll([Order(id: 1, status: 'new')]);
    expect(await FluentBackgroundSync.runTask(FluentBackgroundSync.taskName, null, syncSetup, platform: TargetPlatform.android), isTrue);
    expect(FluentDb.isOpen(), isTrue, reason: 'the worker did not open it, so it must not close it');
    expect((await FluentDb.providerOf<Order>().findAll()).single.status, 'new');
    await FluentDb.providerOf<Order>().saveAll([Order(id: 2, status: 'paid')]);
    expect(await FluentDb.providerOf<Order>().count(), 2);
  });

  test('iOS: a periodic run arrives under its unique name (BGTask identifier) and syncs', () async {
    // workmanager_apple 0.9 hands a BGAppRefresh run to Dart under the BGTask identifier, which is the unique name
    // `fluent_sqflite.sync.periodic`, not the task name.
    await appWrites();
    final List<String> other = [];
    expect(await FluentBackgroundSync.runTask(FluentBackgroundSync.periodicName, null, syncSetup, platform: TargetPlatform.iOS, otherTasks: (t, _) async {
      other.add(t);
      return true;
    }), isTrue);
    expect(other, isEmpty, reason: 'the sync task of this package, not one of the app');
    expect(sent, ['1:new', '2:paid']);
  });

  test('a server error fails the task (Android retries it), nothing is lost', () async {
    await appWrites();
    failWith = FluentSyncException('server down', statusCode: 500);
    expect(await FluentBackgroundSync.runTask(FluentBackgroundSync.taskName, null, syncSetup), isFalse);
    failWith = null;
    final FluentAutoSync app = await FluentDb.autoSync(syncSetup);
    await app.syncNow();
    expect(sent, ['1:new', '2:paid']);
    await app.stop();
  });

  // KNOWN_BUGS 18: errors a retry repeats succeed the task (no WorkManager backoff for nothing); the entries wait.
  for (final (String name, Object error, bool retry) in [
    ('no answer (timeout)', const _NoAnswer(), true),
    ('a 503', FluentSyncException('busy', statusCode: 503), true),
    ('a 429', FluentSyncException('slow down', statusCode: 429), true),
    ('the app code threw', StateError('bug'), true),
    ('a 401 (sign in again)', FluentSyncException('expired', statusCode: 401), false),
    ('a 403', FluentSyncException('forbidden', statusCode: 403), false),
    ('a 400 (the data is refused)', FluentSyncException('bad request', statusCode: 400), false),
  ]) {
    test('$name: the task ${retry ? 'fails (a later try may work)' : 'succeeds (a retry would fail the same way)'}', () async {
      await appWrites();
      failWith = error;
      expect(await FluentBackgroundSync.runTask(FluentBackgroundSync.taskName, null, syncSetup), !retry);
      failWith = null;
    });
  }

  test('a zero budget starts no call (the run ends before the system would stop it)', () async {
    await appWrites();
    expect(await FluentBackgroundSync.runTask(FluentBackgroundSync.taskName, null, syncSetup, budget: const FluentBackgroundBudget(ios: Duration.zero), platform: TargetPlatform.iOS), isTrue);
    expect(sent, isEmpty);
  });

  group('dev.8.4: the system stops the task', () {
    test('a sync in a call that hangs: the stop handler answers once the task ended, the files are closed, nothing is lost', () async {
      await appWrites();
      final FluentTaskStops stops = FluentTaskStops();
      final Completer<void> inCall = Completer<void>();
      FluentSyncSetup hanging() => FluentSyncSetup(
        groups: syncSetup().groups,
        routes: [
          FluentRoute.event<Order>('status', when: (o, n) => n != null, send: FluentSend.one((e) {
            if (!inCall.isCompleted) inCall.complete();
            return Completer<FluentSendResult>().future;
          })),
        ],
        stableFor: Duration.zero,
      );
      bool ended = false;
      final Future<bool> task = stops.run((cancel) => FluentBackgroundSync.runTask(FluentBackgroundSync.taskName, null, hanging, platform: TargetPlatform.android, cancel: cancel));
      unawaited(task.whenComplete(() => ended = true));
      await inCall.future;
      final Stopwatch watch = Stopwatch()..start();
      await stops.stop();
      expect(FluentDb.isOpen(), isFalse, reason: 'the engine is destroyed as soon as the handler answers');
      await Future<void>.delayed(Duration.zero);
      expect(ended, isTrue);
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
      expect(await task, isTrue);
      expect(await FluentBackgroundSync.runTask(FluentBackgroundSync.taskName, null, syncSetup), isTrue);
      expect(sent, ['1:new', '2:paid']);
    });

    test('without a task, after it ended, and with a task that throws, the handler answers', () async {
      final FluentTaskStops stops = FluentTaskStops();
      await stops.stop();
      expect(await stops.run((cancel) async => true), isTrue);
      await stops.stop();
      await expectLater(stops.run((cancel) async => throw StateError('bug')), throwsStateError);
      await stops.stop();
    });
  });
}

/// A call that got no answer.
class _NoAnswer implements Exception {
  const _NoAnswer();

  @override
  String toString() => 'TimeoutException: no answer';
}
