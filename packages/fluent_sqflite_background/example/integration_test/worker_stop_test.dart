// What only a real Android shows (dev.8.4): rows over the 2 MB CursorWindow go through both kinds of routes, and a
// WorkManager task the system stops ends its sync at once: the claim is free, its entries wait untouched, and the app
// sends them. Needs no server of its own: the test is the server (the worker runs in the same process).
//   timeout 600 fvm flutter test integration_test/worker_stop_test.dart -d <device>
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
import 'package:sqflite/sqflite.dart' show Database, deleteDatabase, getDatabasesPath, openDatabase;

const int port = 8799;

class Doc extends FluentStorable {
  Doc({this.id, required this.title, this.body = '', this.data});

  final int? id;
  final String title;
  final String body;
  final Uint8List? data;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title, 'body': body, 'data': data ?? Uint8List(0)};
}

class DocProvider extends FluentProvider<Doc> with FluentSyncable<Doc> {
  @override
  String get tableName => 'docs';

  @override
  Doc get modelSample => Doc(title: '');

  @override
  Doc fromJson(Map<String, dynamic> json) => Doc(id: json['id'] as int?, title: json['title'] as String, body: json['body'] as String, data: json['data'] as Uint8List?);
}

enum StopDb implements FluentDbKey {
  stop;

  @override
  String get dbName => 'worker_stop';
}

/// The setup the app and the worker share: every entry is one request that the server of the test answers when it likes.
FluentSyncSetup stopSetup() => FluentSyncSetup(
  groups: [FluentGroup(dbKey: StopDb.stop, providerList: [DocProvider()])],
  routes: [
    FluentRoute.event<Doc>(
      'docs',
      when: (Doc? old, Doc? now) => true,
      window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 1000),
      send: FluentSend.one((FluentOutboxEntry<Doc> e) async {
        final HttpClient client = HttpClient();
        try {
          final Doc doc = e.model!;
          final HttpClientResponse r = await (await client.postUrl(Uri.parse('http://127.0.0.1:$port/${e.change}/${doc.title}/${doc.body.length}/${doc.data!.length}'))).close();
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
void stopDispatcher() => FluentBackgroundSync.handleTasks(stopSetup);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  late HttpServer server;
  final List<String> asked = [];
  bool hang = false;
  final List<HttpRequest> hanging = [];
  late String path;

  setUpAll(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    server.listen((HttpRequest q) {
      asked.add(q.uri.path);
      if (hang) {
        hanging.add(q);
      } else {
        unawaited(q.response.close());
      }
    });
    path = '${await getDatabasesPath()}/${StopDb.stop.dbName}.db';
    await deleteDatabase(path);
    await FluentBackgroundSync.initialize(stopDispatcher);
    await FluentDb.init(stopSetup().groups);
  });

  tearDownAll(() async {
    await FluentDb.close();
    await deleteDatabase(path);
    await server.close(force: true);
  });

  final String body = List.filled(1000000, 'дa€').join(); // 6 MB as UTF-8
  final Uint8List data = Uint8List.fromList(List<int>.generate(2500000, (int i) => i % 251));

  test('a row over the window: pushed whole by syncWithServer, and carried by the entries of an event route', () async {
    final DocProvider docs = FluentDb.providerOf<Doc>() as DocProvider;
    await docs.saveAll([Doc(id: 1, title: 'big', body: body), Doc(id: 2, title: 'small')]);
    final List<Doc> got = [];
    final FluentSyncResult<Doc> r = await docs.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (FluentSyncBatch<Doc> b) async {
      got.addAll(b.changed);
      return const FluentPushResult.accepted();
    });
    expect((r.errorMessage, r.pushed), (null, 2));
    expect(got.first.body == body, isTrue);

    final FluentAutoSync sync = await FluentDb.autoSync(stopSetup);
    await docs.save(Doc(id: 1, title: 'changed', body: body));
    await docs.save(Doc(id: 3, title: 'new', data: data));
    await docs.deleteById(1);
    expect((await sync.entries()).where((FluentOutboxEntry<Object?> e) => e.kind == FluentOutboxKind.event), hasLength(3));
    final FluentSyncRunReport run = await sync.syncNow();
    expect(run.errors, isEmpty);
    expect(asked, ['/update/changed/${body.length}/0', '/insert/new/0/${data.length}', '/delete/changed/${body.length}/0']);
    await sync.stop();
  });

  test('WorkManager stops the task in a call that hangs: free claim, the entry waits untried, the app sends it', skip: Platform.isAndroid ? false : 'Android only', () async {
    final FluentAutoSync before = await FluentDb.autoSync(stopSetup);
    await FluentDb.save<Doc>(Doc(id: 10, title: 'waits'));
    await before.stop();
    await FluentDb.close();
    asked.clear();
    hang = true;
    await FluentBackgroundSync.syncWhenOnline();
    final Stopwatch watch = Stopwatch()..start();
    while (hanging.isEmpty) {
      if (watch.elapsed > const Duration(minutes: 2)) fail('the worker did not start');
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    Future<Map<String, Object?>> read(String sql) async {
      final Database raw = await openDatabase(path, singleInstance: false);
      try {
        return (await raw.rawQuery(sql)).single;
      } finally {
        await raw.close();
      }
    }

    expect((await read('SELECT kind, alive_until FROM __fluent_sync_owner'))['alive_until'], greaterThan(DateTime.now().millisecondsSinceEpoch));
    await FluentBackgroundSync.cancel(); // WorkManager stops the running task: `onStopped`, like a lost constraint
    watch.reset();
    Map<String, Object?> claim;
    while ((claim = await read('SELECT kind, alive_until FROM __fluent_sync_owner'))['alive_until'] != 0) {
      if (watch.elapsed > const Duration(seconds: 20)) fail('the claim is still held: $claim');
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    debugPrint('worker_stop: the claim was free ${watch.elapsedMilliseconds} ms after the stop');
    expect(watch.elapsed, lessThan(const Duration(seconds: 10)));
    expect(claim['kind'], 'worker');
    final Map<String, Object?> entry = await read("SELECT status, attempts, lease_owner FROM __fluent_outbox WHERE kind = 'event' AND status <> 'sent'");
    expect((entry['status'], entry['attempts'], entry['lease_owner']), ('failed', 0, null));

    hang = false;
    await FluentDb.init(stopSetup().groups);
    final FluentAutoSync app = await FluentDb.autoSync(stopSetup);
    expect((await app.syncNow()).errors, isEmpty);
    expect((await app.stats()).pending, 0);
    await app.stop();
  });
}
