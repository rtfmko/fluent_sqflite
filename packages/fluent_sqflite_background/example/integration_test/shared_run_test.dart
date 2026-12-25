// One background task for the app and two packages, on a device with the real WorkManager (dev.8.4): the syncs run
// together, one with a server that never answers holds up nobody, a background function writes, the open app hears of
// it, a package that only waits for unsent changes is woken by its own write, and a stopped task ends in time.
// Needs no server of its own: the test is the server (the worker runs in the same process).
//   timeout 600 fvm flutter test integration_test/shared_run_test.dart -d <device>
// The iOS Simulator runs no BGTask; `runNow` works there, so the first test runs on it too.
@Timeout(Duration(minutes: 5))
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate' show RawReceivePort;
import 'dart:ui' show IsolateNameServer;

import 'package:fluent_sqflite/fluent_sqflite.dart';
import 'package:fluent_sqflite/sync.dart';
import 'package:fluent_sqflite_background/fluent_sqflite_background.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:sqflite/sqflite.dart' show deleteDatabase, getDatabasesPath;
import 'package:workmanager/workmanager.dart';

const int port = 8798;

class Item extends FluentStorable {
  Item({this.id, required this.name});

  final int? id;
  final String name;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};
}

class ItemProvider extends FluentProvider<Item> {
  @override
  String get tableName => 'items';

  @override
  Item get modelSample => Item(name: '');

  @override
  Item fromJson(Map<String, dynamic> json) => Item(id: json['id'] as int?, name: json['name'] as String);
}

final FluentSpace one = FluentSpace('pack_one');
final FluentSpace two = FluentSpace('pack_two');

FluentSyncSetup setupOf(String who) => FluentSyncSetup(
  groups: [FluentGroup(dbKey: FluentDbKey('shared_run'), providerList: [ItemProvider()])],
  stableFor: Duration.zero,
  onSyncFinished: (FluentSyncRunReport r) => debugPrint('shared_run: $who ${r.runner.name} sent=${r.sent} failed=${r.failed} skipped=${r.skipped?.name} retryLater=${r.retryLater} errors=${r.errors}'),
  routes: [
    FluentRoute.event<Item>(
      'items',
      when: (Item? old, Item? now) => now != null,
      window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 1000),
      send: FluentSend.one((FluentOutboxEntry<Item> e) async {
        final HttpClient client = HttpClient();
        try {
          final HttpClientResponse r = await (await client.postUrl(Uri.parse('http://127.0.0.1:$port/$who/${e.model!.name}'))).close();
          await r.drain<void>();
          return const FluentSendResult.sent();
        } finally {
          client.close(force: true);
        }
      }),
    ),
  ],
);

@pragma('vm:entry-point')
FluentSyncSetup appSetup() => setupOf('app');
@pragma('vm:entry-point')
FluentSyncSetup oneSetup() => setupOf('one');
@pragma('vm:entry-point')
FluentSyncSetup twoSetup() => setupOf('two');

@pragma('vm:entry-point')
Future<void> writeOne(FluentCancelToken cancel) async {
  await one.save<Item>(Item(name: 'by_function'));
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  late HttpServer server;
  final List<String> asked = [];
  final Set<String> hanging = {};

  Future<void> until(FutureOr<bool> Function() ok, String what, {Duration within = const Duration(minutes: 2)}) async {
    final Stopwatch w = Stopwatch()..start();
    while (!await ok()) {
      if (w.elapsed > within) fail('not within $within: $what (asked: $asked, ${await FluentBackgroundSync.wakeUps()})');
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    debugPrint('shared_run: $what after ${w.elapsedMilliseconds} ms');
  }

  /// [space] writes [name] and goes away.
  Future<void> leaves(FluentSpace space, FluentSyncSetup Function() setup, String name) async {
    final FluentAutoSync sync = await space.autoSync(setup);
    await space.save<Item>(Item(name: name));
    await sync.stop();
    await space.close();
  }

  setUpAll(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    server.listen((HttpRequest q) {
      asked.add(q.uri.path);
      if (!hanging.contains(q.uri.pathSegments.first)) unawaited(q.response.close());
    });
    final String dir = await getDatabasesPath();
    for (final String f in ['shared_run.db', 'pack_one/shared_run.db', 'pack_two/shared_run.db', 'fluent_background.db']) {
      await deleteDatabase('$dir/$f');
    }
  });

  tearDownAll(() async {
    await FluentBackgroundSync.cancel(all: true);
    for (final FluentSpace s in [FluentSpace.app, one, two]) {
      await s.close();
    }
    await server.close(force: true);
  });

  test('one task: the app, a package, a function of it, and a package whose server never answers', () async {
    hanging.add('two');
    await leaves(FluentSpace.app, appSetup, 'a');
    await leaves(two, twoSetup, 't');
    await FluentBackgroundSync.register(appSetup, space: FluentSpace.app);
    await FluentBackgroundSync.register(oneSetup, space: one);
    await FluentBackgroundSync.register(twoSetup, space: two);
    await FluentBackgroundSync.addFunction('write', writeOne, space: one, every: const Duration(hours: 1));

    // The app shows the table of the package while the background isolate writes it.
    await (await one.autoSync(oneSetup)).stop(); // no sync of the open app: the background run sends
    int shown = -1;
    final StreamSubscription<List<Item>> sub = one.watch<Item>().listen((List<Item> l) => shown = l.length);
    await until(() => shown == 0, 'the screen is empty');

    // A second Flutter engine that opened the databases too listens under the next name (FluentBackgroundLink.nameOf).
    final List<Object?> second = [];
    final RawReceivePort engine = RawReceivePort(second.add);
    expect(IsolateNameServer.registerPortWithName(engine.sendPort, 'fluent_sqflite.app.1'), isTrue);
    addTearDown(() {
      IsolateNameServer.removePortNameMapping('fluent_sqflite.app.1');
      engine.close();
    });

    // Android starts a new periodic task at once: the system's own run. The package's own dispatcher.
    await FluentBackgroundSync.initialize();
    if (!Platform.isAndroid) await FluentBackgroundSync.runNow();
    await until(() => asked.contains('/app/a') && asked.contains('/one/by_function'), 'the app and the function\'s row were sent');
    await until(() => shown == 1, 'the open app shows the row', within: const Duration(seconds: 10));
    await until(() async => (await FluentBackgroundSync.wakeUps()).isNotEmpty, 'the run ended', within: const Duration(seconds: 90));
    if (Platform.isAndroid) await until(() => second.any((Object? m) => m is Map && '$m'.contains('items')) && second.contains(null), 'the second engine heard the tables and the end');
    final FluentWakeUp run = (await FluentBackgroundSync.wakeUps()).first;
    debugPrint('shared_run: $run');
    expect((await FluentBackgroundSync.status(space: FluentSpace.app))!.sent, 1);
    expect((await FluentBackgroundSync.status(space: one, function: 'write'))!.lastOutcome, FluentBackgroundOutcome.done);
    expect((await FluentBackgroundSync.status(space: two))!.lastOutcome, FluentBackgroundOutcome.stopped);
    await sub.cancel();
    await one.close();

    hanging.clear();
    asked.clear();
    await FluentBackgroundSync.runNow();
    await until(() => asked.contains('/two/t'), 'the next run sent what the hanging one left');
    await until(() async => (await FluentBackgroundSync.status(space: two))!.lastOutcome == FluentBackgroundOutcome.done, 'that run ended');
  });

  test('WorkManager stops the task: it ends in seconds, the next run sends', skip: Platform.isAndroid ? false : 'Android only', () async {
    asked.clear();
    hanging.add('two');
    await leaves(two, twoSetup, 'stopped');
    final int before = (await FluentBackgroundSync.wakeUps()).length;
    await FluentBackgroundSync.runNow();
    await until(() => asked.contains('/two/stopped'), 'the call hangs');
    await Workmanager().cancelByUniqueName(FluentBackgroundSync.nowName);
    await until(() async => (await FluentBackgroundSync.wakeUps()).length > before, 'the stopped run wrote its end', within: const Duration(seconds: 10));
    expect((await FluentBackgroundSync.status(space: two))!.lastOutcome, FluentBackgroundOutcome.stopped);
    hanging.clear();
    asked.clear();
    await FluentBackgroundSync.runNow();
    await until(() => asked.contains('/two/stopped'), 'sent by the next run');
    await until(() async => (await FluentBackgroundSync.status(space: two))!.lastOutcome == FluentBackgroundOutcome.done, 'that run ended');
  });

  test('a package that only waits for unsent changes: its write wakes the app, and nothing stays scheduled', skip: Platform.isAndroid ? false : 'Android only', () async {
    await FluentBackgroundSync.cancel(all: true);
    asked.clear();
    await FluentBackgroundSync.register(twoSetup, space: two, wake: FluentWake.whenPending, every: const Duration(seconds: 3));
    await until(() async => !await Workmanager().isScheduledByUniqueName(FluentBackgroundSync.pendingName), 'nothing is set', within: const Duration(seconds: 10)); // WorkManager cancels a little later
    await leaves(two, twoSetup, 'pending');
    expect(await Workmanager().isScheduledByUniqueName(FluentBackgroundSync.pendingName), isTrue);
    await until(() => asked.contains('/two/pending'), 'woken by the write');
    await until(() async => !await Workmanager().isScheduledByUniqueName(FluentBackgroundSync.pendingName), 'nothing is scheduled any more', within: const Duration(seconds: 30));
    // The run told the app that it ends: the next write sets the task again.
    await Future<void>.delayed(const Duration(seconds: 5));
    await leaves(two, twoSetup, 'again');
    await until(() => asked.contains('/two/again'), 'woken again');
  });
}
