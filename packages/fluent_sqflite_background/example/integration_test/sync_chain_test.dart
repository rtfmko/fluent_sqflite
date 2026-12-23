// The whole sync chain on a device: the app syncs a mirrored table (notes) and status events (orders) with a real
// HTTP server, pulls the server's edits, rides out 503s and a changed token (401 → new token from FluentSecrets),
// and hands work to a real WorkManager task, which reads the token from FluentSecrets in its own isolate and sends.
//
// Needs the server of tool/sync_server.dart on the computer and the port forwarded:
//   fvm dart run tool/sync_server.dart
//   adb reverse tcp:8787 tcp:8787
//   timeout 900 fvm flutter test integration_test/sync_chain_test.dart -d <device>
// Logs: `chain_sync:` lines (app and worker) in logcat.
// iOS Simulator: it shares the Mac's localhost (no port forwarding); the worker test is skipped there.
@Timeout(Duration(minutes: 8))
library;

import 'dart:convert';
import 'dart:io';

import 'package:fluent_sqflite/diagnostics.dart';
import 'package:fluent_sqflite/fluent_sqflite.dart';
import 'package:fluent_sqflite/schema.dart';
import 'package:fluent_sqflite/sync.dart';
import 'package:fluent_sqflite_background/fluent_sqflite_background.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:sqflite/sqflite.dart' show deleteDatabase, getDatabasesPath;

/// The server of `tool/sync_server.dart`; a real phone: `--dart-define=SYNC_SERVER=http://<the Mac's address>:8787`.
const String base = String.fromEnvironment('SYNC_SERVER', defaultValue: 'http://127.0.0.1:8787');

class Note extends FluentStorable {
  Note({required this.id, required this.title});

  final String id;
  final String title;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title};

  @override
  FluentDbColumn get primaryKey => FluentDbColumn(name: 'id', type: FluentDbDataType.text, isPrimaryKey: true);
}

class NoteProvider extends FluentProvider<Note> with FluentSyncable<Note> {
  @override
  String get tableName => 'notes';

  @override
  Note get modelSample => Note(id: '', title: '');

  @override
  Note fromJson(Map<String, dynamic> json) => Note(id: json['id'] as String, title: json['title'] as String);
}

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

enum ChainDb implements FluentDbKey {
  chain;

  @override
  String get dbName => name;
}

/// The app holds its sends while this is true (a worker isolate always sees `false`).
bool holdInApp = false;

/// The setup the app and the worker share.
FluentSyncSetup chainSetup() => FluentSyncSetup(
  groups: [FluentGroup(dbKey: ChainDb.chain, providerList: [NoteProvider(), OrderProvider()])],
  routes: [
    FluentRoute.state<Note>(onPush: Api.pushNotes, onPull: Api.pullNotes, window: FluentWindow.immediate),
    FluentRoute.event<Order>('status', when: (Order? old, Order? now) => now != null && old?.status != now.status, send: FluentSend.http(Api.sendStatus)),
  ],
  reachability: FluentReachability.check(Api.ping),
  ready: () => !holdInApp,
  logEntries: true,
  onSyncFinished: (FluentSyncRunReport r) => debugPrint('chain_sync: ${r.runner.name} sent=${r.sent} failed=${r.failed} dead=${r.dead} pulled=${r.pulled} skipped=${r.skipped?.name} errors=${r.errors}'),
  onError: (FluentSyncError e) => debugPrint('chain_sync: error ${e.route}: ${e.error}'),
);

@pragma('vm:entry-point')
void chainDispatcher() {
  FluentDb.setupLogging(level: FluentLogLevel.debug);
  FluentBackgroundSync.handleTasks(chainSetup);
}

/// The server's API, made per call (works in any isolate); the token comes from FluentSecrets.
abstract final class Api {
  static Future<(int, Object?)> call(String method, String path, {Object? body, bool auth = true, String? key}) async {
    final HttpClient client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final HttpClientRequest req = await client.openUrl(method, Uri.parse('$base$path'));
      if (auth) req.headers.set('authorization', 'Bearer ${await FluentSecrets.read('api_token') ?? ''}');
      if (key != null) req.headers.set('idempotency-key', key);
      if (body != null) {
        req.headers.contentType = ContentType.json;
        req.write(jsonEncode(body));
      }
      final HttpClientResponse res = await req.close();
      final String text = await utf8.decodeStream(res);
      return (res.statusCode, text.isEmpty ? null : jsonDecode(text));
    } finally {
      client.close();
    }
  }

  static Future<bool> ping() async {
    try {
      return (await call('GET', '/ping', auth: false)).$1 == 200;
    } on Object {
      return false;
    }
  }

  static Future<FluentPushResult<Note>> pushNotes(FluentSyncBatch<Note> b) async {
    final (int code, _) = await call('POST', '/notes/push', body: {
      'changed': [for (final Note n in b.changed) n.buildJson()],
      'deleted': [for (final Note n in b.deleted) n.buildJson()],
      'deletedKeys': b.deletedKeys,
    });
    if (code != 200) throw FluentSyncException('HTTP $code', statusCode: code);
    return const FluentPushResult.accepted();
  }

  static Future<FluentPullResult<Note>> pullNotes(FluentPullRequest q) async {
    final (int code, Object? out) = await call('GET', '/notes/pull?since=${q.since?.millisecondsSinceEpoch ?? 0}');
    if (code != 200) throw FluentSyncException('HTTP $code', statusCode: code);
    final Map<String, Object?> m = out! as Map<String, Object?>;
    return FluentPullResult(
      items: [
        for (final Map<String, Object?> i in (m['items']! as List<Object?>).cast<Map<String, Object?>>()) Note(id: i['id']! as String, title: i['title']! as String),
      ],
      deletedKeys: [for (final Object? k in m['deletedKeys']! as List<Object?>) k!],
      serverTime: DateTime.fromMillisecondsSinceEpoch(m['serverTime']! as int),
    );
  }

  static Future<FluentHttpResponse> sendStatus(FluentOutboxEntry<Order> e) async =>
      FluentHttpResponse((await call('POST', '/orders/status', body: {'id': e.model!.id, 'status': e.model!.status}, key: e.key)).$1);

  static Future<Map<String, Object?>> admin(String what, [Map<String, Object?> body = const {}]) async =>
      (await call('POST', '/admin/$what', body: body, auth: false)).$2! as Map<String, Object?>;
}

Future<Map<String, Object?>> serverState() => Api.admin('state');

List<Object?> historyOf(Map<String, Object?> state, int order) => ((state['orders']! as Map<String, Object?>)['$order'] as Map<String, Object?>?)?['history'] as List<Object?>? ?? const [];

Future<void> until(Future<bool> Function() ok, {required Duration within, required String what}) async {
  final Stopwatch w = Stopwatch()..start();
  while (!await ok()) {
    if (w.elapsed > within) fail('not within $within: $what');
    await Future<void>.delayed(const Duration(milliseconds: 500));
  }
  debugPrint('chain_sync: "$what" after ${w.elapsedMilliseconds} ms');
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  late FluentAutoSync sync;
  FluentAutoSyncStatus? last;

  Future<void> start() async {
    sync = await FluentDb.autoSync(chainSetup);
    sync.status.listen((FluentAutoSyncStatus s) => last = s);
  }

  setUpAll(() async {
    FluentDb.setupLogging(level: FluentLogLevel.debug);
    expect(await Api.ping(), isTrue, reason: 'start tool/sync_server.dart and run adb reverse tcp:8787 tcp:8787');
    await Api.admin('reset');
    await FluentSecrets.open();
    await FluentSecrets.write('api_token', 'chain-token-1');
    await FluentBackgroundSync.initialize(chainDispatcher);
    final String path = '${await getDatabasesPath()}/${ChainDb.chain.dbName}.db';
    if (File(path).existsSync()) await deleteDatabase(path);
    await start();
  });

  tearDownAll(() async {
    await sync.stop();
    await FluentDb.close();
  });

  test('app: local changes reach the server', () async {
    await FluentDb.saveAll<Note>([Note(id: 'a', title: 'first'), Note(id: 'b', title: 'second')]);
    final Order o = Order(id: 1, status: 'new');
    await FluentDb.save<Order>(o);
    await FluentDb.save<Order>(Order(id: o.id, status: 'paid'));
    await sync.syncNow();
    await until(() async {
      final Map<String, Object?> s = await serverState();
      return (s['notes']! as Map<String, Object?>).length == 2 && historyOf(s, o.id!).length == 2;
    }, within: const Duration(seconds: 30), what: 'notes and statuses on the server');
    expect(historyOf(await serverState(), o.id!), ['new', 'paid'], reason: 'events of one row arrive in order');
    expect(await FluentDb.pendingChanges<Note>(), 0);
  });

  test('app: edits made on the server are pulled', () async {
    await Api.admin('edit', {'id': 'c', 'title': 'from the server'});
    await Api.admin('edit', {'id': 'b', 'title': 'second, edited elsewhere'});
    await Api.admin('delete', {'id': 'a'});
    await sync.syncNow();
    final List<Note> all = await FluentDb.findAll<Note>(orderBy: 'id');
    expect([for (final Note n in all) '${n.id}:${n.title}'], ['b:second, edited elsewhere', 'c:from the server']);
  });

  test('app: 503 answers are tried again until sent', () async {
    await Api.admin('fail', {'n': 2});
    final Order o = (await FluentDb.findAll<Order>()).first;
    await FluentDb.save<Order>(Order(id: o.id, status: 'shipped'));
    await until(() async {
      await sync.syncNow();
      return historyOf(await serverState(), o.id!).contains('shipped');
    }, within: const Duration(minutes: 2), what: 'a status sent after two 503 answers');
    final List<FluentOutboxEntry<Object?>> sent = await sync.entries(route: 'status', status: FluentOutboxStatus.sent);
    debugPrint('chain_sync: status entries ${[for (final FluentOutboxEntry<Object?> e in sent) '${e.key}:${e.attempts}']}');
  });

  test('app: 401 pauses the route until a new token and syncNow', () async {
    await Api.admin('token', {'token': 'chain-token-2'});
    final Order o = (await FluentDb.findAll<Order>()).first;
    await FluentDb.save<Order>(Order(id: o.id, status: 'done'));
    await sync.syncNow();
    await until(() async => last?.needsAttention.isNotEmpty ?? false, within: const Duration(seconds: 20), what: 'the route paused on 401');
    expect(historyOf(await serverState(), o.id!), isNot(contains('done')));
    await FluentSecrets.write('api_token', 'chain-token-2');
    await sync.syncNow();
    await until(() async => historyOf(await serverState(), o.id!).contains('done'), within: const Duration(seconds: 30), what: 'sent with the new token');
  });

  // The iOS Simulator refuses BGTask requests (BGTaskSchedulerErrorDomain code 1): no WorkManager run can start there.
  // The worker path on iOS is checked by hand with a background fetch (doc/ios_mac_report.md, step 5).
  // A simulator app does not always get SIMULATOR_DEVICE_NAME (flutter test did not pass it in the 2026-12 run); its
  // binary and home always lie under CoreSimulator, and the other SIMULATOR_* variables are set too.
  final bool iosSimulator = Platform.isIOS &&
      (Platform.environment.keys.any((String k) => k.startsWith('SIMULATOR_')) ||
          Platform.resolvedExecutable.contains('/CoreSimulator/') ||
          (Platform.environment['HOME'] ?? '').contains('/CoreSimulator/'));
  test('worker: a WorkManager task sends what the app left, with the token from FluentSecrets', skip: iosSimulator ? 'the iOS Simulator runs no BGTask' : false, () async {
    holdInApp = true;
    // A run of the app that passed `ready` before the hold goes on and would send what is saved now (a follow-up of
    // the run above can still be under way): wait for it. syncNow answers with the run after it, which is held.
    expect((await sync.syncNow()).skipped, FluentSyncSkip.notReady);
    await FluentDb.save<Note>(Note(id: 'd', title: 'written before the app went away'));
    final Order o = (await FluentDb.findAll<Order>()).first;
    await FluentDb.save<Order>(Order(id: o.id, status: 'archived'));
    final FluentSyncRunReport held = await sync.syncNow();
    expect(held.skipped, FluentSyncSkip.notReady);
    expect((await sync.stats()).pending, greaterThan(0));
    await sync.stop(); // gives the claim back, like an app that went away
    await FluentDb.close();

    await FluentBackgroundSync.syncWhenOnline();
    await until(() async {
      final Map<String, Object?> s = await serverState();
      return (s['notes']! as Map<String, Object?>).containsKey('d') && historyOf(s, o.id!).contains('archived');
    }, within: const Duration(minutes: 3), what: 'the worker sent the note and the status');

    holdInApp = false;
    await Future<void>.delayed(const Duration(seconds: 3)); // the worker closes its databases
    await start();
    final List<FluentSyncRunReport> runs = await sync.backgroundRuns();
    debugPrint('chain_sync: background runs ${[for (final FluentSyncRunReport r in runs) '${r.runner.name} sent=${r.sent} pulled=${r.pulled} errors=${r.errors}']}');
    expect(runs.where((FluentSyncRunReport r) => r.runner == FluentSyncRunner.worker && r.sent >= 2), isNotEmpty);
    expect((await sync.stats()).pending, 0);
    final Map<String, Object?> s = await serverState();
    debugPrint('chain_sync: server ${jsonEncode(s)}');
    expect(historyOf(s, o.id!), ['new', 'paid', 'shipped', 'done', 'archived']);
  });
}
