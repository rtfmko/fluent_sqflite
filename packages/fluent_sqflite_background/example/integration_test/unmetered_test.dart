// A route with sendUnmeteredOnly on a device: the native network check in the app and in the worker, the WorkManager task
// that waits for an unmetered network, the send once it comes. Start it on mobile data and turn Wi-Fi on when the log
// says `unmetered: WAITING` (the test cannot switch the network itself):
//   adb -s <device> shell svc wifi disable
//   timeout 600 fvm flutter test integration_test/unmetered_test.dart -d <device>
//   adb -s <device> shell svc wifi enable      # after `unmetered: WAITING`
// Android only: iOS has no such task.
@Timeout(Duration(minutes: 5))
library;

import 'dart:async';
import 'dart:io';

import 'package:fluent_sqflite/fluent_sqflite.dart';
import 'package:fluent_sqflite/sync.dart';
import 'package:fluent_sqflite_background/fluent_sqflite_background.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:sqflite/sqflite.dart' show deleteDatabase, getDatabasesPath;
import 'package:workmanager/workmanager.dart';

const int port = 8799;

class Photo extends FluentStorable {
  Photo({this.id, required this.name});

  final int? id;
  final String name;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};
}

class PhotoProvider extends FluentProvider<Photo> {
  @override
  String get tableName => 'photos';

  @override
  Photo get modelSample => Photo(name: '');

  @override
  Photo fromJson(Map<String, dynamic> json) => Photo(id: json['id'] as int?, name: json['name'] as String);
}

final FluentSpace heavy = FluentSpace('pack_heavy');

@pragma('vm:entry-point')
FluentSyncSetup heavySetup() => FluentSyncSetup(
  groups: [FluentGroup(dbKey: FluentDbKey('unmetered_run'), providerList: [PhotoProvider()])],
  stableFor: Duration.zero,
  unmetered: FluentBackgroundSync.isUnmetered,
  onSyncFinished: (FluentSyncRunReport r) => debugPrint('unmetered: ${r.runner.name} sent=${r.sent} failed=${r.failed} held=${r.waitingForUnmetered} errors=${r.errors}'),
  routes: [
    FluentRoute.event<Photo>(
      'photos',
      when: (Photo? old, Photo? now) => now != null,
      window: FluentWindow.immediate,
      sendUnmeteredOnly: true,
      send: FluentSend.one((FluentOutboxEntry<Photo> e) async {
        final HttpClient client = HttpClient();
        try {
          await (await (await client.postUrl(Uri.parse('http://127.0.0.1:$port/${e.model!.name}'))).close()).drain<void>();
          return const FluentSendResult.sent();
        } finally {
          client.close(force: true);
        }
      }),
    ),
  ],
);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  test('held on mobile data in the app and in the worker, sent by the task that waits for Wi-Fi', skip: Platform.isAndroid ? false : 'Android only', () async {
    final List<String> asked = [];
    final HttpServer server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    server.listen((HttpRequest q) {
      asked.add(q.uri.path);
      unawaited(q.response.close());
    });
    final String dir = await getDatabasesPath();
    for (final String f in ['pack_heavy/unmetered_run.db', 'fluent_background.db']) {
      await deleteDatabase('$dir/$f');
    }
    addTearDown(() async {
      await FluentBackgroundSync.cancel(all: true);
      await heavy.close();
      await server.close(force: true);
    });

    Future<void> until(FutureOr<bool> Function() ok, String what) async {
      final Stopwatch w = Stopwatch()..start();
      while (!await ok()) {
        if (w.elapsed > const Duration(minutes: 2)) fail('not in time: $what (asked: $asked, ${await FluentBackgroundSync.wakeUps()})');
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      debugPrint('unmetered: $what after ${w.elapsedMilliseconds} ms');
    }

    expect(await FluentBackgroundSync.isUnmetered(), isFalse, reason: 'start the test with Wi-Fi off (adb shell svc wifi disable)');
    await FluentBackgroundSync.cancel(all: true);
    await FluentBackgroundSync.initialize();
    await FluentBackgroundSync.register(heavySetup, space: heavy, wake: FluentWake.whenPending, every: const Duration(seconds: 3));

    final FluentAutoSync sync = await heavy.autoSync(heavySetup);
    await heavy.save<Photo>(Photo(name: 'big'));
    await sync.syncNow();
    expect(sync.current.waitingForUnmetered, 1, reason: 'the app holds it');
    expect(asked, isEmpty);
    await sync.stop();
    await heavy.close();

    await until(() => Workmanager().isScheduledByUniqueName(FluentBackgroundSync.unmeteredName), 'the worker set the task that waits for Wi-Fi');
    await Future<void>.delayed(const Duration(seconds: 5));
    final int woken = (await FluentBackgroundSync.wakeUps()).length;
    await Future<void>.delayed(const Duration(seconds: 20)); // `every` is 3 s: a task set again would run many times
    expect((await FluentBackgroundSync.wakeUps()).length, woken, reason: 'no worker is woken for what it cannot send');
    expect(asked, isEmpty, reason: 'nothing left over mobile data');
    debugPrint('unmetered: WAITING');
    await until(() => asked.contains('/big'), 'sent after Wi-Fi came');
    expect(await FluentBackgroundSync.isUnmetered(), isTrue);
    await until(() async => !await Workmanager().isScheduledByUniqueName(FluentBackgroundSync.unmeteredName), 'nothing is left scheduled');
  });
}
