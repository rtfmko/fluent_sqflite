// Account ids at the registry level (dev.8 audit): drain keys of dev.7 / dev.8 (NUL separator) are still found and
// removed with their user; ids that contain "drain" are ordinary accounts; an account stored before SOH became the
// separator (an id with SOH) can still be signed in, signed out and removed, while a new one is refused.
@Timeout(Duration(seconds: 30))
library;

import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../helpers/platform.dart';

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

Matcher failsWith(FluentErrorCode code) => throwsA(isA<FluentException>().having((e) => e.code, 'code', code));

Future<String> fileOf(String id) async => '${await getDatabasesPath()}/${FluentAccountIds.fileName('user', id)}';

void main() {
  setUpFluentTests();

  final FluentAccountRegistry registry = FluentAccountRegistry.instance;

  Future<void> init() => FluentDb.init([
    FluentGroup.account(name: 'user', providers: [ItemProvider.new]),
  ], accounts: const FluentAccountsConfig(startAccount: FluentStartAccount.none));

  /// Stores [id] in the registry as a closed account the way an older version did (no id check of this version).
  Future<void> storeAsOlderVersion(String id) async {
    await registry.list(); // creates the file and its tables
    await registry.closeFile();
    final Database raw = await databaseFactory.openDatabase(await FluentAccountRegistry.pathOf(), options: OpenDatabaseOptions(singleInstance: false));
    try {
      await raw.insert(FluentAccountRegistry.table.quotedIdentifier, {
        'id': id,
        'hash': FluentAccountIds.short(id),
        'state': 'closed',
        'created_at': 1,
        'last_used': 1,
      }.quotedKeys);
    } finally {
      await raw.close();
    }
  }

  setUp(() async => registry.reset());

  tearDown(() async {
    await FluentDb.close();
    FluentDbInternals.reset();
    await registry.reset();
    final Directory dir = Directory(await getDatabasesPath());
    if (dir.existsSync()) {
      for (final FileSystemEntity f in dir.listSync()) {
        if (f is File) f.deleteSync();
      }
    }
  });

  group('drainKeysOf', () {
    test('finds a legacy NUL key and a new SOH key of the user, nothing of other ids', () async {
      for (final String id in ['a', 'ab', 'b', 'a drain1', 'adrain1']) {
        await registry.add(id);
      }
      await registry.retire('a');
      expect(await registry.beginSplit('a', 'a\u0000drain1'), isTrue, reason: 'a key written by dev.7 / dev.8');
      await registry.finishSplit('a', 'a\u0000drain1');
      await registry.retire('a');
      expect(await registry.beginSplit('a', FluentAccountIds.drainKey('a', 2)), isTrue);
      await registry.retire('ab');
      expect(await registry.beginSplit('ab', FluentAccountIds.drainKey('ab', 1)), isTrue);
      expect(await registry.drainKeysOf('a'), unorderedEquals(['a\u0000drain1', FluentAccountIds.drainKey('a', 2)]));
      expect(await registry.drainKeysOf('ab'), [FluentAccountIds.drainKey('ab', 1)]);
      expect(await registry.drainKeysOf('b'), isEmpty);
      expect(await registry.drainKeysOf('adrain1'), isEmpty);
      expect(await registry.drainKeysOf('a drain1'), isEmpty);
    }, skip: onPlatform && !Platform.isAndroid ? 'sqflite on iOS and macOS cuts text at NUL: such a key was never written there' : null);

    test('an empty registry and an unknown id: none', () async {
      expect(await registry.drainKeysOf('a'), isEmpty);
      await registry.add('a');
      expect(await registry.drainKeysOf('zzz'), isEmpty);
    });
  });

  group('ids that contain "drain"', () {
    test('are ordinary accounts: sign in, write, sign out, removed alone', () async {
      await init();
      for (final String id in ['drain', 'drain1', 'adrain1', 'a drain1', 'a_drain2']) {
        expect(FluentAccountIds.isDrainKey(id), isFalse, reason: id);
        await FluentDb.signIn(id);
        await Item(id: 1, name: id).save();
        expect(FluentDb.account, id);
      }
      await FluentDb.signIn('a');
      await FluentDb.removeAccount('a');
      expect((await FluentDb.accounts()).map((x) => x.id), unorderedEquals(['drain', 'drain1', 'adrain1', 'a drain1', 'a_drain2']));
      await FluentDb.switchTo('adrain1');
      expect((await FluentDb.findAll<Item>()).single.name, 'adrain1');
    });
  });

  group('an id with SOH stored by an older version', () {
    const String legacy = 'x\u0001y';

    test('a new account with SOH is refused', () async {
      await init();
      await expectLater(FluentDb.signIn(legacy), failsWith(FluentErrorCode.invalidArgument));
      await expectLater(registry.add('n\u0001drain1'), failsWith(FluentErrorCode.invalidArgument));
      expect(await FluentDb.accounts(), isEmpty);
    });

    test('can be signed in, signed out and removed with its file', () async {
      await storeAsOlderVersion(legacy);
      await init();
      expect((await FluentDb.accounts()).map((a) => a.id), [legacy]);
      await FluentDb.signIn(legacy);
      await Item(id: 1, name: 'kept').save();
      expect(File(await fileOf(legacy)).existsSync(), isTrue);
      await FluentDb.signOut(data: FluentAccountData.keep);
      await FluentDb.switchTo(legacy);
      expect((await FluentDb.findAll<Item>()).single.name, 'kept');
      await FluentDb.removeAccount(legacy);
      expect(await FluentDb.accounts(), isEmpty);
      expect(File(await fileOf(legacy)).existsSync(), isFalse);
    });

    test('deleteDatabases() removes it too', () async {
      await storeAsOlderVersion(legacy);
      await init();
      await FluentDb.signIn(legacy);
      await FluentDb.deleteDatabases(reopen: false);
      expect(File(await fileOf(legacy)).existsSync(), isFalse);
      expect(await registry.list(), isEmpty, reason: 'before: the id check failed the deletion (markDeleting)');
    });
  });
}
