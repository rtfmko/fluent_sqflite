// Offline work and accounts: changes recorded before auto sync starts count as unsent, move with their account, and a
// signed-out account whose changes hang under a refused parent ends its drain.
@Timeout(Duration(seconds: 20))
library;

import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' show getDatabasesPath;

import '../provider/sync/offline_models.dart';

void main() {
  setUpFluentTests();

  FluentAutoSync? sync;
  final List<String> sent = [];
  final List<FluentDrainReport> drained = [];
  FluentSendResult Function(FluentOutboxEntry<Object?>)? answer;

  Future<void> init() => FluentDb.init(
    [FluentGroup.account(name: 'user', providers: [Baskets.new, Lines.new])],
    accounts: const FluentAccountsConfig(startAccount: FluentStartAccount.none),
  );

  FluentRoute route<T extends FluentStorable>(String name) => FluentRoute.event<T>(
    name,
    when: (o, n) => true,
    send: FluentSend.one((e) async {
      sent.add('${e.account}:$name:${e.rowKey}:${e.change}');
      return answer?.call(e) ?? const FluentSendResult.sent();
    }),
    window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 1000),
  );

  Future<void> start() async => sync = await FluentDb.autoSync(
    () => FluentSyncSetup(groups: const [], routes: const [], stableFor: Duration.zero, accountRoutes: (a) => [route<Line>('l'), route<Basket>('b')], onDrained: (a, r) => drained.add(r)),
  );

  setUp(() async {
    sent.clear();
    drained.clear();
    answer = null;
    await FluentAccountRegistry.instance.reset();
    await init();
    // Both accounts were synced once: their tables record from the next start on.
    await start();
    for (final String a in ['a', 'b']) {
      await FluentDb.signIn(a);
      await sync!.syncNow();
    }
    await FluentDb.switchTo('a');
    await sync!.stop();
    sync = null;
  });
  tearDown(() async {
    await sync?.stop();
    sync = null;
    await FluentDb.close();
    FluentDbInternals.reset();
    await FluentAccountRegistry.instance.reset();
    for (final FileSystemEntity f in Directory(await getDatabasesPath()).listSync()) {
      if (f is File) f.deleteSync();
    }
  });

  Basket basket(int id) => Basket(id: id, name: 'b$id', lines: [Line(id: id * 10, title: 'x')]);

  test('recorded changes are unsent changes: accountStatus counts them, also of a closed file; a sign-in later sends them', () async {
    await FluentDb.save<Basket>(basket(1));
    Future<int?> pending() async => (await FluentDb.accountStatus('a')).pending;
    expect(await pending(), 2);
    await FluentDb.switchTo('b');
    expect(await pending(), 2);
    await FluentDb.switchTo('a');
    await start();
    await sync!.syncNow();
    expect(sent, ['a:b:1:insert', 'a:l:10:insert']);
    expect(await pending(), 0);
  });

  test('a signed-out account whose lines wait for a refused basket ends its drain: nothing waits forever', () async {
    answer = (e) => e.table == 'baskets' ? const FluentSendResult.rejected('no') : const FluentSendResult.sent();
    await start();
    await FluentDb.save<Basket>(basket(1));
    await FluentDb.signOut();
    for (int i = 0; i < 5 && drained.isEmpty; i++) {
      await sync!.syncNow();
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(sent, ['a:b:1:insert']);
    expect(drained, hasLength(1));
  });

  for (final bool running in [false, true]) {
    test('moveAccount takes the recorded changes and the waits along (auto sync running: $running)', () async {
      await FluentDb.save<Basket>(basket(1)); // recorded, no route known
      if (running) {
        await start(); // now entries, the line waits for the basket
        await FluentDb.save<Basket>(basket(2));
      }
      await FluentDb.signIn('b');
      await FluentDb.moveAccount(from: 'a', to: 'b');
      if (!running) await start();
      sent.clear();
      await sync!.syncNow();
      expect(sent, unorderedEquals(['b:b:1:insert', 'b:l:1:insert', if (running) ...['b:b:2:insert', 'b:l:2:insert']]));
      expect(sent.indexOf('b:b:1:insert'), lessThan(sent.indexOf('b:l:1:insert')));
      expect((await sync!.stats()).pending, 0);
    });
  }

  test('a move keeps a line behind its refused basket', () async {
    answer = (e) => e.table == 'baskets' ? const FluentSendResult.retryLater() : const FluentSendResult.sent();
    await start();
    await FluentDb.save<Basket>(basket(1));
    await sync!.syncNow();
    await FluentDb.signIn('b');
    await FluentDb.moveAccount(from: 'a', to: 'b');
    sent.clear();
    await sync!.syncNow();
    expect(sent, ['b:b:1:insert'], reason: 'the line still waits');
    answer = null;
    await sync!.syncNow();
    expect(sent.last, 'b:l:1:insert');
  });
}
