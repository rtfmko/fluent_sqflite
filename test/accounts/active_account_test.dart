// The active account (dev.6 A4): signIn / switchTo / signOut, the start account, calls by type resolved to the
// active account (or `account:`), account operations in call order, foreground / background of account databases.
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';
import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class Item extends FluentStorable {
  Item({this.id, required this.title});

  final int? id;
  final String title;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title};
}

class ItemProvider extends FluentProvider<Item> {
  @override
  String get tableName => 'items';

  @override
  Item get modelSample => Item(title: '');

  @override
  Item fromCacheJson(Map<String, dynamic> json) => Item(id: json['id'] as int?, title: json['title'] as String);
}

class Product extends FluentStorable {
  Product({this.id, required this.name});

  final int? id;
  final String name;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};
}

class ProductProvider extends FluentProvider<Product> {
  @override
  String get tableName => 'products';

  @override
  Product get modelSample => Product(name: '');

  @override
  Product fromCacheJson(Map<String, dynamic> json) => Product(id: json['id'] as int?, name: json['name'] as String);
}

/// New instances for the template and the first account, then the template again: the second account's database
/// cannot be made (a provider instance belongs to one database).
int _made = 0;
ItemProvider? _template;
ItemProvider failsOnSecondAccount() {
  _made++;
  if (_made == 3) return _template!;
  final ItemProvider p = ItemProvider();
  _template ??= p;
  return p;
}

final FluentDbKey catalog = FluentDbKey('catalog');

List<FluentGroup> groups({List<FluentProviderFactory>? providers}) => [
  FluentGroup.account(name: 'user', providers: providers ?? [ItemProvider.new]),
  FluentGroup(dbKey: catalog, providerList: [ProductProvider()]),
];

Matcher failsWith(FluentErrorCode code) => throwsA(isA<FluentException>().having((e) => e.code, 'code', code));

Future<String> fileOf(String id) async => '${await getDatabasesPath()}/${FluentAccountIds.fileName('user', id)}';

String dbOf(String id) => 'user_${FluentAccountIds.short(id)}';

void main() {
  setUpFluentTests();

  final List<FluentIssue> issues = [];
  StreamSubscription<FluentIssue>? listening;

  setUp(() async {
    issues.clear();
    listening = FluentDb.onIssue().listen(issues.add);
    await FluentAccountRegistry.instance.reset();
  });

  tearDown(() async {
    await listening?.cancel();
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

  group('without accounts', () {
    test('signIn before init fails with notInitialized, without account groups with invalidConfiguration', () async {
      await expectLater(FluentDb.signIn('a'), failsWith(FluentErrorCode.notInitialized));
      await FluentDb.init([FluentGroup(dbKey: catalog, providerList: [ProductProvider()])]);
      await expectLater(FluentDb.signIn('a'), failsWith(FluentErrorCode.invalidConfiguration));
      await expectLater(FluentDb.switchTo('a'), failsWith(FluentErrorCode.invalidConfiguration));
      expect(FluentDb.account, isNull);
      expect(File(await FluentAccountRegistry.pathOf()).existsSync(), isFalse, reason: 'an app without accounts never makes the registry');
    });

    test('an empty id fails through the future', () async {
      await FluentDb.init(groups());
      for (final Future<void> call in [FluentDb.signIn(''), FluentDb.switchTo(' '), FluentDb.signOut(account: '')]) {
        await expectLater(call, failsWith(FluentErrorCode.invalidArgument));
      }
    });
  });

  group('sign-in and switching', () {
    test('signIn opens the account database, makes it active and publishes the change', () async {
      await FluentDb.init(groups());
      expect(FluentDb.account, isNull);
      final List<String?> changes = [];
      final StreamSubscription<String?> sub = FluentDb.accountChanges.listen(changes.add);
      await FluentDb.signIn('a', meta: {'role': 'admin'});
      await pumpEventQueue();
      expect(FluentDb.account, 'a');
      expect(changes, ['a']);
      expect(File(await fileOf('a')).existsSync(), isTrue);
      expect(FluentDb.isOpen(dbKey: FluentDbKey(dbOf('a'))), isTrue);
      final List<FluentAccount> all = await FluentDb.accounts();
      expect(all.single.id, 'a');
      expect(all.single.state, FluentAccountState.active);
      expect(all.single.meta, {'role': 'admin'});
      await sub.cancel();
    });

    test('calls by type go to the active account; data stays apart; the shared zone needs no account', () async {
      await FluentDb.init(groups());
      await FluentDb.save(Product(name: 'tea')); // shared: works without anyone signed in
      await expectLater(FluentDb.find<Item>(), failsWith(FluentErrorCode.noActiveAccount));
      await expectLater(FluentDb.save(Item(title: 'x')), failsWith(FluentErrorCode.noActiveAccount));
      expect(() => FluentDb.providerOf<Item>(), throwsA(isA<FluentException>().having((e) => e.code, 'code', FluentErrorCode.noActiveAccount)));

      await FluentDb.signIn('a');
      await FluentDb.save(Item(title: 'a1'));
      await FluentDb.signIn('b');
      await FluentDb.save(Item(title: 'b1'));
      await FluentDb.saveAll([Item(title: 'b2'), Item(title: 'b3')]);
      expect([for (final Item i in await FluentDb.find<Item>()) i.title], ['b1', 'b2', 'b3']);
      await FluentDb.switchTo('a');
      expect([for (final Item i in await FluentDb.find<Item>()) i.title], ['a1']);
      expect(await FluentDb.count<Product>(), 1);
      expect(FluentDb.providerOf<Item>().dbName, dbOf('a'));
    });

    test('the account active before stays open; accounts() reports active and open', () async {
      await FluentDb.init(groups());
      await FluentDb.signIn('a');
      await FluentDb.signIn('b');
      final Map<String, FluentAccountState> states = {for (final FluentAccount x in await FluentDb.accounts()) x.id: x.state};
      expect(states, {'b': FluentAccountState.active, 'a': FluentAccountState.open});
    });

    test('switchTo an unknown id fails with unknownAccount and changes nothing', () async {
      await FluentDb.init(groups());
      await FluentDb.signIn('a');
      await expectLater(FluentDb.switchTo('nobody'), failsWith(FluentErrorCode.unknownAccount));
      expect(FluentDb.account, 'a');
      expect(File(await fileOf('nobody')).existsSync(), isFalse);
    });

    test('account operations run in call order', () async {
      await FluentDb.init(groups());
      final List<Future<void>> ops = [FluentDb.signIn('a'), FluentDb.signIn('b'), FluentDb.switchTo('a'), FluentDb.signIn('c'), FluentDb.switchTo('b')];
      await Future.wait(ops);
      expect(FluentDb.account, 'b');
      expect(await FluentAccountRegistry.instance.activeId(), 'b');
    });

    test('a failed operation does not stop the ones after it', () async {
      await FluentDb.init(groups());
      final Future<void> bad = FluentDb.switchTo('nobody');
      final Future<void> good = FluentDb.signIn('a');
      await expectLater(bad, failsWith(FluentErrorCode.unknownAccount));
      await good;
      expect(FluentDb.account, 'a');
    });

    test('a first sign-in that fails leaves no record and no file; the account active before stays active', () async {
      _made = 0;
      _template = null;
      await FluentDb.init(groups(providers: [failsOnSecondAccount]));
      await FluentDb.signIn('a'); // the first account gets the instance
      await expectLater(FluentDb.signIn('b'), failsWith(FluentErrorCode.invalidConfiguration));
      expect(FluentDb.account, 'a');
      expect(await FluentAccountRegistry.instance.get('b'), isNull);
      expect(File(await fileOf('b')).existsSync(), isFalse);
      await expectLater(FluentDb.switchTo('b'), failsWith(FluentErrorCode.unknownAccount));
    });

    test('signIn of a known account keeps its data and replaces meta only when given', () async {
      await FluentDb.init(groups());
      await FluentDb.signIn('a', meta: {'role': 'user'});
      await FluentDb.save(Item(title: 'kept'));
      await FluentDb.signIn('b');
      await FluentDb.signIn('a');
      expect((await FluentDb.find<Item>()).single.title, 'kept');
      expect((await FluentAccountRegistry.instance.get('a'))!.meta, {'role': 'user'});
      await FluentDb.signIn('a', meta: {'role': 'admin'});
      expect((await FluentAccountRegistry.instance.get('a'))!.meta, {'role': 'admin'});
    });

    test('the active account is foreground in the engine, the others background', () async {
      await FluentDb.init(groups());
      await FluentDb.signIn('a');
      expect(FluentEngine().isBackground(dbOf('a')), isFalse);
      await FluentDb.signIn('b');
      expect(FluentEngine().isBackground(dbOf('a')), isTrue);
      expect(FluentEngine().isBackground(dbOf('b')), isFalse);
      expect(FluentEngine().isBackground(catalog.dbName), isFalse, reason: 'the shared zone is never background');
      await FluentDb.switchTo('a');
      expect(FluentEngine().isBackground(dbOf('a')), isFalse);
      expect(FluentEngine().isBackground(dbOf('b')), isTrue);
      await FluentDb.restart();
      expect(FluentDb.account, 'a', reason: 'restart keeps the active account');
      expect(FluentEngine().isBackground(dbOf('a')), isFalse);
      expect(FluentDb.isOpen(dbKey: FluentDbKey(dbOf('b'))), isFalse, reason: 'only the active account is reopened');
      await FluentDb.count<Item>(account: 'b');
      expect(FluentEngine().isBackground(dbOf('b')), isTrue, reason: 'set again when it opens');
    });

    test('a database opened for a call with account: starts in the background', () async {
      await FluentDb.init(groups());
      await FluentDb.signIn('a');
      await FluentDb.signIn('b');
      await FluentDb.signOut(account: 'a', data: FluentAccountData.keep);
      expect(FluentDb.isOpen(dbKey: FluentDbKey(dbOf('a'))), isFalse);
      await FluentDb.count<Item>(account: 'a');
      expect(FluentDb.isOpen(dbKey: FluentDbKey(dbOf('a'))), isTrue);
      expect(FluentEngine().isBackground(dbOf('a')), isTrue);
    });

    test('a transaction without dbKey runs in the active account', () async {
      await FluentDb.init(groups());
      await FluentDb.signIn('a');
      await FluentDb.transaction(() async {
        await FluentDb.save(Item(title: 't1'));
        await FluentDb.save(Item(title: 't2'));
      });
      expect(await FluentDb.count<Item>(), 2);
      await FluentDb.signIn('b');
      await FluentDb.transaction(() => FluentDb.save(Item(title: 'other')), account: 'a');
      expect(await FluentDb.count<Item>(account: 'a'), 3);
      expect(await FluentDb.count<Item>(), 0);
    });
  });

  group('sign-out', () {
    test('keep: closes, nobody active, the data stays for the next sign-in', () async {
      await FluentDb.init(groups());
      await FluentDb.signIn('a');
      await FluentDb.save(Item(title: 'kept'));
      final List<String?> changes = [];
      final StreamSubscription<String?> sub = FluentDb.accountChanges.listen(changes.add);
      await FluentDb.signOut(data: FluentAccountData.keep);
      await pumpEventQueue();
      expect(changes, [null]);
      expect(FluentDb.account, isNull);
      expect(FluentDb.isOpen(dbKey: FluentDbKey(dbOf('a'))), isFalse);
      expect(File(await fileOf('a')).existsSync(), isTrue);
      expect(await FluentAccountRegistry.instance.activeId(), isNull);
      expect((await FluentDb.accounts()).single.state, FluentAccountState.closed);
      await FluentDb.signIn('a');
      expect((await FluentDb.find<Item>()).single.title, 'kept');
      await sub.cancel();
    });

    test('deleteNow: the files and the record are gone; the id is unknown afterwards', () async {
      await FluentDb.init(groups());
      await FluentDb.signIn('a');
      await FluentDb.save(Item(title: 'x'));
      await FluentDb.signIn('b');
      await FluentDb.signOut(account: 'a', data: FluentAccountData.deleteNow);
      expect(FluentDb.account, 'b', reason: 'signing out another account keeps the active one');
      for (final String suffix in ['', '-wal', '-shm', '-journal']) {
        expect(File('${await fileOf('a')}$suffix').existsSync(), isFalse);
      }
      expect(await FluentAccountRegistry.instance.get('a'), isNull);
      await expectLater(FluentDb.switchTo('a'), failsWith(FluentErrorCode.unknownAccount));
      await expectLater(FluentDb.count<Item>(account: 'a'), failsWith(FluentErrorCode.unknownAccount));
      await FluentDb.signIn('a');
      expect(await FluentDb.count<Item>(), 0, reason: 'a new, empty account');
    });

    test('the default (drain, then delete) with nothing to send deletes at once', () async {
      await FluentDb.init(groups());
      await FluentDb.signIn('a');
      await FluentDb.save(Item(title: 'x'));
      await FluentDb.signOut();
      expect(FluentDb.account, isNull);
      expect(File(await fileOf('a')).existsSync(), isFalse);
      expect(await FluentAccountRegistry.instance.get('a'), isNull);
    });

    test('nobody signed in: nothing happens (ignoredCall); an unknown account fails', () async {
      await FluentDb.init(groups());
      await FluentDb.signOut(data: FluentAccountData.keep);
      await pumpEventQueue();
      expect(issues.map((i) => i.kind), contains(FluentIssueKind.ignoredCall));
      await expectLater(FluentDb.signOut(account: 'nobody', data: FluentAccountData.keep), failsWith(FluentErrorCode.unknownAccount));
    });
  });

  group('start account', () {
    test('last (default): the account active when the app closed is active again; nobody after signing out', () async {
      await FluentDb.init(groups());
      await FluentDb.signIn('a');
      await FluentDb.signIn('b');
      await FluentDb.close();
      expect(FluentDb.account, isNull, reason: 'close leaves nobody active');
      FluentDbInternals.reset();
      await FluentDb.init(groups());
      expect(FluentDb.account, 'b');
      expect(FluentDb.isOpen(dbKey: FluentDbKey(dbOf('b'))), isTrue);
      expect(FluentDb.isOpen(dbKey: FluentDbKey(dbOf('a'))), isFalse, reason: 'other accounts stay closed until used');
      await FluentDb.signOut(data: FluentAccountData.keep);
      await FluentDb.close();
      FluentDbInternals.reset();
      await FluentDb.init(groups());
      expect(FluentDb.account, isNull);
    });

    test('none: nobody is active, the stored one is kept for later', () async {
      await FluentDb.init(groups());
      await FluentDb.signIn('a');
      await FluentDb.close();
      FluentDbInternals.reset();
      await FluentDb.init(groups(), accounts: const FluentAccountsConfig(startAccount: FluentStartAccount.none));
      expect(FluentDb.account, isNull);
      expect(await FluentAccountRegistry.instance.activeId(), 'a');
      await FluentDb.switchTo('a');
      expect(FluentDb.account, 'a');
    });

    test('id: the account is signed in at start, made when new', () async {
      await FluentDb.init(groups(), accounts: const FluentAccountsConfig(startAccount: FluentStartAccount.id('kiosk')));
      expect(FluentDb.account, 'kiosk');
      expect(File(await fileOf('kiosk')).existsSync(), isTrue);
      expect(const FluentStartAccount.id('kiosk').toString(), isNot(contains('kiosk')));
    });

    test('a background worker does not sign anybody in at start', () async {
      await FluentDb.init(groups());
      await FluentDb.signIn('a');
      await FluentDb.close();
      FluentDbInternals.reset();
      FluentLifecycleHooks.workerMode = true;
      try {
        await FluentDb.init(groups());
        expect(FluentDb.account, isNull);
      } finally {
        FluentLifecycleHooks.workerMode = false;
      }
    });
  });

  test('no account id in any log record or issue of sign-in, switching and sign-out', () async {
    const String id = 'alice@example.com';
    final List<String> texts = [];
    FluentDb.setupLogging(enabled: true, level: FluentLogLevel.debug, console: false, onRecord: (r) => texts.add('${r.message} ${r.hint} ${r.context} ${r.error}'));
    await FluentDb.init(groups());
    await FluentDb.signIn(id);
    await FluentDb.save(Item(title: 'x'));
    await FluentDb.signIn('bob@example.com');
    await FluentDb.switchTo(id);
    await FluentDb.signOut(data: FluentAccountData.deleteNow);
    await expectLater(FluentDb.switchTo(id), failsWith(FluentErrorCode.unknownAccount));
    expect(texts, isNotEmpty);
    expect(texts.where((t) => t.contains('alice') || t.contains('bob@')), isEmpty);
    expect(issues.where((i) => '${i.title} ${i.details} ${i.fix}'.contains('alice')), isEmpty);
  });
}
