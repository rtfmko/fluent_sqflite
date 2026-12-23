// moveAccountData with a FluentSingle table: the source's object meets the target's one.
@Timeout(Duration(seconds: 30))
library;

import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../helpers/relation_models.dart';

class SingleProfiles extends ProfileProvider with FluentSingle<Profile> {}

void main() {
  setUpFluentTests();

  setUp(() async {
    await FluentAccountRegistry.instance.reset();
    await FluentDb.init(
      [
        FluentGroup.account(name: 'user', providers: [SingleProfiles.new]),
      ],
      accounts: const FluentAccountsConfig(startAccount: FluentStartAccount.none),
    );
  });

  tearDown(() async {
    await FluentDb.close();
    FluentDbInternals.reset();
    await FluentAccountRegistry.instance.reset();
    for (final FileSystemEntity f in Directory(await getDatabasesPath()).listSync()) {
      if (f is File) f.deleteSync();
    }
  });

  Future<void> saveIn(String account, Profile p) => FluentDb.save<Profile>(p, account: account);
  Future<String> stored(String account) async => [for (final Profile p in await FluentDb.findAll<Profile>(account: account)) '${p.id}:${p.bio}'].join(',');

  test('the target keeps its object, or takes the source one when it has none', () async {
    await FluentDb.signIn('guest');
    await saveIn('guest', Profile(id: 1, bio: 'guest'));
    await FluentDb.signIn('empty');
    await FluentDb.moveAccount(from: 'guest', to: 'empty');
    expect(await stored('empty'), '1:guest');

    await FluentDb.signIn('other');
    await saveIn('other', Profile(id: 9, bio: 'other'));
    await FluentDb.moveAccount(from: 'other', to: 'empty');
    expect(await stored('empty'), '1:guest');
  });

  test('a merge rule writes its result into the target object', () async {
    await FluentDb.signIn('guest');
    await saveIn('guest', Profile(id: 2, bio: 'guest'));
    await FluentDb.signIn('user');
    await saveIn('user', Profile(id: 7, bio: 'user'));
    final FluentMoveReport report = await FluentDb.moveAccount(
      from: 'guest',
      to: 'user',
      onConflict: FluentMoveConflicts()..on<Profile>((moved, kept) => Profile(id: kept.id, bio: '${kept.bio}+${moved.bio}')),
    );
    expect(report.merged, 1);
    expect(await stored('user'), '7:user+guest');
  });
}
