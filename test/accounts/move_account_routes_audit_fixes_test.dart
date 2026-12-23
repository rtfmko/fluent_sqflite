// dev.8 audit H2: an account database counts as "routed" (its captures tell which event routes it has, so a move drops
// entries of the others) only once its routes joined with their captures. A route setup that fails at the target (a
// wrong `after`, a state route of a provider that is not syncable) or an engine that stopped must never make
// moveAccount drop the unsent entries; stop() takes back every mark of its engine, also of a database without routes.
@Timeout(Duration(seconds: 20))
library;

import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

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

String dbOf(String id) => 'user_${FluentAccountIds.short(id)}';

void main() {
  setUpFluentTests();

  FluentAutoSync? sync;
  final List<FluentIssue> issues = [];

  FluentRoute status({List<String> after = const []}) => FluentRoute.event<Order>(
    'status',
    when: (o, n) => n != null,
    send: FluentSend.one((e) async => const FluentSendResult.retryLater()), // the server is down: entries stay
    window: FluentWindow.immediate,
    after: after,
  );

  Future<void> init() => FluentDb.init([
    FluentGroup.account(name: 'user', providers: [OrderProvider.new]),
  ], accounts: const FluentAccountsConfig(startAccount: FluentStartAccount.none));

  Future<void> startWith(List<FluentRoute> Function(String account) routes) async => sync = await FluentDb.autoSync(
    () => FluentSyncSetup(groups: const [], routes: const [], accountRoutes: (a) => routes(a.id), stableFor: Duration.zero),
  );

  Future<int> unsentOf(String account) async =>
      (await FluentDb.rawQuery<Order>("SELECT COUNT(*) AS n FROM __fluent_outbox WHERE kind = 'event' AND status IN ('pending', 'failed', 'sending')", account: account)).single['n']! as int;

  Future<void> guestEntry() async {
    await FluentDb.signIn('u42');
    await FluentDb.signIn('guest');
    await Order(status: 'guest').save();
    await sync!.syncNow();
    expect(await unsentOf('guest'), 1);
  }

  setUp(() async {
    issues.clear();
    await FluentAccountRegistry.instance.reset();
  });

  tearDown(() async {
    await sync?.stop();
    sync = null;
    await FluentDb.close();
    FluentDbInternals.reset();
    await FluentAccountRegistry.instance.reset();
    final Directory dir = Directory(await getDatabasesPath());
    if (dir.existsSync()) {
      for (final FileSystemEntity f in dir.listSync()) {
        if (f is File) f.deleteSync();
      }
    }
  });

  test('a target whose routes fail their check (a wrong `after`) keeps the entries: it is not marked routed', () async {
    await init();
    final sub = FluentDb.onIssue().listen(issues.add);
    addTearDown(sub.cancel);
    await startWith((id) => id == 'u42' ? [status(after: const ['nope'])] : [status()]);
    await guestEntry();
    expect(FluentOutboxCore.routedDbs.contains(dbOf('u42')), isFalse);
    expect(FluentOutboxCore.routedDbs.contains(dbOf('guest')), isTrue);
    final FluentMoveReport report = await FluentDb.moveAccount(from: 'guest', to: 'u42');
    expect((report.entries, report.droppedEntries), (1, 0), reason: 'nothing known about the target: carried over, never lost');
    expect(await unsentOf('u42'), 1);
    expect(issues.where((i) => i.kind == FluentIssueKind.configFallback && i.subject == 'accountRoutes'), isNotEmpty, reason: 'the broken setup is still reported');
  });

  test('a target with a state route of a provider that is not syncable keeps the entries too', () async {
    await init();
    await startWith((id) => id == 'u42' ? [FluentRoute.state<Order>(onPull: (q) async => const FluentPullResult(items: []))] : [status()]);
    await guestEntry();
    expect(FluentOutboxCore.routedDbs.contains(dbOf('u42')), isFalse);
    final FluentMoveReport report = await FluentDb.moveAccount(from: 'guest', to: 'u42');
    expect((report.entries, report.droppedEntries), (1, 0));
  });

  test('stop() takes back the mark of a database without routes; a restart marks it again', () async {
    await init();
    await startWith((id) => id == 'u42' ? const [] : [status()]);
    await guestEntry();
    expect(FluentOutboxCore.routedDbs, containsAll([dbOf('u42'), dbOf('guest')]));
    await sync!.stop();
    sync = null;
    expect(FluentOutboxCore.routedDbs, isEmpty, reason: 'every mark of the engine is gone, also of u42 (no route)');
    final FluentMoveReport report = await FluentDb.moveAccount(from: 'guest', to: 'u42');
    expect((report.entries, report.droppedEntries), (1, 0), reason: 'no engine: nothing known, carried over');

    await startWith((id) => id == 'u42' ? const [] : [status()]);
    expect(FluentOutboxCore.routedDbs, contains(dbOf('u42')));
    await sync!.stop();
    sync = null;
    expect(FluentOutboxCore.routedDbs, isEmpty);
  });

  test('a target with no route while the engine runs: entries are still dropped (the intended case)', () async {
    await init();
    await startWith((id) => id == 'u42' ? const [] : [status()]);
    await guestEntry();
    final FluentMoveReport report = await FluentDb.moveAccount(from: 'guest', to: 'u42');
    expect((report.entries, report.droppedEntries), (0, 1));
  });
}
