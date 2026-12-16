// Secrets linked to FluentDb accounts (dev.6 A12): once the app opened the store, deleting an account (signOut with its
// data, removeAccount, the end of a drain) removes FluentSecrets.account(id); keep and a draining (retired) account keep
// them; without an opened store nothing is opened; a background task reads each account's token while it syncs that
// account.
@Timeout(Duration(seconds: 60))
library;

import 'dart:io';

import 'package:fluent_sqflite/accounts.dart';
import 'package:fluent_sqflite/diagnostics.dart';
import 'package:fluent_sqflite/fluent_sqflite.dart';
import 'package:fluent_sqflite/src/internal.dart' show FluentAccountRegistry, FluentDbInternals;
import 'package:fluent_sqflite/sync.dart';
import 'package:fluent_sqflite_background/fluent_sqflite_background.dart';
import 'package:fluent_sqflite_background/src/secrets/fluent_secrets.dart' show secretsResetForTests;
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';

import 'secret_test_helpers.dart';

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

final List<String> sentWith = [];
bool serverDown = false;

List<FluentGroup> groups() => [FluentGroup.account(name: 'user', providers: [OrderProvider.new])];

FluentSyncSetup syncSetup() => FluentSyncSetup(
  groups: groups(),
  routes: const [],
  accountRoutes: (a) => [
    FluentRoute.event<Order>('status', when: (o, n) => n != null, send: FluentSend.one((e) async {
      if (serverDown) return const FluentSendResult.retryLater();
      sentWith.add('${e.account}:${await FluentSecrets.account(e.account!).read('token')}');
      return const FluentSendResult.sent();
    }), window: FluentWindow.immediate),
  ],
  stableFor: Duration.zero,
);

void main() {
  setUpFluentTests();

  late String dir;
  late CountingProvider provider;
  FluentAutoSync? sync;

  Future<void> init() => FluentDb.init(groups(), accounts: const FluentAccountsConfig(startAccount: FluentStartAccount.none));

  Future<void> openSecrets() async {
    await FluentSecrets.open(keyProvider: provider, directory: dir);
    await FluentSecrets.account('a').write('token', 'A');
    await FluentSecrets.account('b').write('token', 'B');
  }

  setUp(() async {
    sentWith.clear();
    serverDown = false;
    dir = '${await databaseFactory.getDatabasesPath()}/acc_secrets_${DateTime.now().microsecondsSinceEpoch}';
    await Directory(dir).create(recursive: true);
    provider = newProvider();
    await FluentAccountRegistry.instance.reset();
  });

  tearDown(() async {
    await sync?.stop();
    sync = null;
    await secretsResetForTests();
    await FluentDb.close();
    FluentDbInternals.reset();
    await FluentAccountRegistry.instance.reset();
  });

  test('signOut with data and removeAccount remove the account\'s secrets; other accounts keep theirs', () async {
    await openSecrets();
    await init();
    await FluentDb.signIn('a');
    await FluentDb.signIn('b');
    await FluentDb.signOut(account: 'a');
    expect(await FluentSecrets.account('a').read('token'), isNull);
    expect(await FluentSecrets.accounts(), isNot(contains('a')));
    expect(await FluentSecrets.account('b').read('token'), 'B');
    await FluentDb.removeAccount('b');
    expect(await FluentSecrets.account('b').read('token'), isNull);
  });

  test('signOut(keep) keeps them', () async {
    await openSecrets();
    await init();
    await FluentDb.signIn('a');
    await FluentDb.signOut(data: FluentAccountData.keep);
    expect(await FluentSecrets.account('a').read('token'), 'A');
  });

  test('a draining (retired) account keeps its token until the drain ends, then it goes', () async {
    await openSecrets();
    await init();
    sync = await FluentDb.autoSync(syncSetup);
    await FluentDb.signIn('a');
    serverDown = true;
    await Order(id: 1, status: 'new').save();
    await sync!.syncNow();
    await FluentDb.signOut();
    expect(FluentDbInternals.isRetired('a'), isTrue);
    expect(await FluentSecrets.account('a').read('token'), 'A', reason: 'the drain still needs it');
    serverDown = false;
    await sync!.syncNow();
    expect(sentWith, ['a:A']);
    for (int i = 0; i < 300 && await FluentAccountRegistry.instance.get('a') != null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(await FluentAccountRegistry.instance.get('a'), isNull);
    expect(await FluentSecrets.account('a').read('token'), isNull);
  });

  test('a store the app never opened is not opened (nor made) by a deletion', () async {
    await init();
    await FluentDb.signIn('a');
    await FluentDb.signOut();
    expect(File('$dir/${FluentSecrets.fileName}').existsSync(), isFalse);
    expect(provider.creates + provider.unwraps, 0);
  });

  test('a background task reads each account\'s own token while it syncs that account', () async {
    await openSecrets();
    await init();
    sync = await FluentDb.autoSync(syncSetup);
    serverDown = true;
    await FluentDb.signIn('a');
    await Order(id: 1, status: 'new').save();
    await FluentDb.signIn('b');
    await Order(id: 2, status: 'new').save();
    await sync!.syncNow();
    await sync!.stop();
    sync = null;
    await FluentDb.close();
    FluentDbInternals.reset();
    await secretsResetForTests(); // the app goes away
    serverDown = false;
    expect(await FluentBackgroundSync.runTask(FluentBackgroundSync.taskName, null, syncSetup, keyProvider: provider, secretsDirectory: dir), isTrue);
    expect(sentWith, ['b:B', 'a:A']);
  });
  test('deleting an account named "main" never removes FluentSecrets.main', () async {
    await openSecrets();
    await FluentSecrets.main.write('api', 'app-wide');
    await init();
    final List<FluentIssue> issues = [];
    final sub = FluentDb.onIssue().listen(issues.add);
    addTearDown(sub.cancel);
    await FluentDb.signIn('main');
    await FluentDb.removeAccount('main');
    expect(await FluentSecrets.main.read('api'), 'app-wide');
    await pumpEventQueue();
    expect(issues.where((i) => i.kind == FluentIssueKind.ignoredCall && "${i.title} ${i.details}".contains("main")), isNotEmpty);
  });

  test('an account deleted before the app opened the store loses its secrets at the open', () async {
    await openSecrets();
    await secretsResetForTests(); // the next run of the app
    await init();
    await FluentDb.signIn('a');
    await FluentDb.removeAccount('a');

    await FluentSecrets.open(keyProvider: provider, directory: dir);

    expect(await FluentSecrets.account('a').read('token'), isNull);
    expect(await FluentSecrets.account('b').read('token'), 'B');
    expect(await FluentAccountRegistry.instance.pendingRemovals(), isEmpty);
  });

  test('signing in again before the store was opened does not give the new account the old secrets', () async {
    await openSecrets();
    await secretsResetForTests();
    await init();
    await FluentDb.signIn('a');
    await FluentDb.removeAccount('a');
    await FluentDb.signIn('a');

    await FluentSecrets.open(keyProvider: provider, directory: dir);
    expect(await FluentSecrets.account('a').read('token'), isNull);

    await FluentSecrets.account('a').write('token', 'new');
    await FluentDbInternals.runPendingAccountRemovals();
    expect(await FluentSecrets.account('a').read('token'), 'new', reason: 'removed once, not again');
  });
}
