// Files of rows and accounts: a file never reaches another user, a sign-out sends it before the account goes, every
// way an account's database leaves or changes its name (removal, split, move, a renamed package) takes its files along.
@Timeout(Duration(seconds: 30))
library;

import 'dart:async';
import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' show join;
import 'package:sqflite_common_ffi/sqflite_ffi.dart' show getDatabasesPath;

import '../provider/sync/files_models.dart';

Matcher failsWith(FluentErrorCode code) => throwsA(isA<FluentException>().having((e) => e.code, 'code', code));

void main() {
  setUpFluentTests();

  late FileServer server;
  late Picked picked;
  late FluentTestClock clock;
  bool down = false;
  FluentAutoSync? sync;

  Future<void> init() => FluentDb.init(
    [FluentGroup.account(name: 'user', providers: [Pics.new])],
    accounts: const FluentAccountsConfig(startAccount: FluentStartAccount.none),
  );
  Future<void> start() async => sync = await FluentDb.autoSync(
    () => FluentSyncSetup(
      groups: const [],
      routes: const [],
      stableFor: Duration.zero,
      accountRoutes: (a) => [
        FluentRoute.state<Pic>(
          window: FluentWindow.immediate,
          onPush: (b) async => down ? throw const SocketException('down') : server.push(b),
          onUpload: (f) async => down ? throw const SocketException('down') : server.upload(f),
        ),
      ],
    ),
  );
  Future<void> stop() async {
    await sync?.stop();
    sync = null;
    for (final FluentSpace space in FluentDbInternals.spaces) {
      await space.close();
    }
    FluentDbInternals.reset();
  }

  Future<void> wipe() async {
    final Directory dir = Directory(await getDatabasesPath());
    if (!dir.existsSync()) return;
    for (final FileSystemEntity f in dir.listSync()) {
      if (f is File || f.path.endsWith('-files') || f.path.endsWith('_pack')) f.deleteSync(recursive: true);
    }
  }

  setUp(() async {
    server = FileServer();
    picked = Picked();
    down = false;
    clock = FluentTestClock();
    await FluentAccountRegistry.instance.reset();
  });
  tearDown(() async {
    await stop();
    await FluentAccountRegistry.instance.reset();
    clock.reset();
    await wipe();
    picked.delete();
  });

  Future<Directory> folderOf(String id) async => Directory('${await getDatabasesPath()}/${FluentAccountIds.fileName('user', id)}-files');
  Future<String> keep(String name) => FluentDb.keepFile<Pic>(picked.file(name).path);
  Future<void> eventually(FutureOr<bool> Function() ok) async {
    for (int i = 0; i < 500 && !await ok(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(await ok(), isTrue);
  }

  group('one user never gets a file of another', () {
    test('a reference of a opens nothing in b, and is never sent from there', () async {
      await init();
      await FluentDb.signIn('a');
      final String ref = await keep('secret');
      await FluentDb.signIn('b');
      expect(await FluentDb.fileOf<Pic>(ref), isNull);
      expect((await FluentDb.fileOf<Pic>(ref, account: 'a'))!.readAsStringSync(), 'content of secret');
      await FluentDb.save(Pic(id: 1, title: 'stolen', photo: ref));
      final FluentSyncResult<Pic> r = await FluentDb.syncWithServer<Pic>(strategy: FluentSyncStrategy.push, onPush: server.push, onUpload: server.upload);
      expect((r.rejected, server.uploads.length, server.rows.length), (1, 0, 0));
    });

    test('files go with the account they belong to, also when the user switched meanwhile', () async {
      await init();
      await start();
      await FluentDb.signIn('a');
      down = true;
      await FluentDb.save(Pic(id: 1, title: 'of a', photo: await keep('a')));
      await FluentDb.signIn('b');
      await FluentDb.save(Pic(id: 2, title: 'of b', photo: await keep('b')));
      down = false;
      await sync!.syncNow();
      await eventually(() => server.rows.length == 2);
      expect(server.accounts.toSet(), {'a', 'b'});
    });

    test('of(account).keepFile / fileOf work in that account', () async {
      await init();
      await FluentDb.signIn('a');
      await FluentDb.signIn('b');
      final String ref = await FluentDb.of('a').keepFile<Pic>(picked.file('x').path);
      expect(await FluentDb.of('a').fileOf<Pic>(ref), isNotNull);
      expect(await FluentDb.of('b').fileOf<Pic>(ref), isNull);
      expect((await folderOf('b')).existsSync(), isFalse);
    });
  });

  group('sign-out and removal', () {
    test('nothing unsent: the files go with the account at once', () async {
      await init();
      await FluentDb.signIn('a');
      await keep('draft');
      expect((await folderOf('a')).existsSync(), isTrue);
      await FluentDb.signOut();
      expect((await folderOf('a')).existsSync(), isFalse);
      expect(picked.folder.listSync(), hasLength(1));
    });

    test('an unsent photo: the account waits, sends file and row, then everything of it is deleted', () async {
      await init();
      await start();
      await FluentDb.signIn('a');
      down = true;
      await FluentDb.save(Pic(id: 1, title: 'a', photo: await keep('a')));
      await sync!.syncNow();
      await FluentDb.signOut();
      expect((await folderOf('a')).listSync(), hasLength(1));
      down = false;
      await sync!.syncNow();
      await eventually(() async => (await FluentDb.accounts()).isEmpty);
      expect((server.log.join(' '), server.accounts.single), ('file row 1', 'a'));
      expect((await folderOf('a')).existsSync(), isFalse);
    });

    test('removeAccount deletes the files too', () async {
      await init();
      await FluentDb.signIn('a');
      await FluentDb.save(Pic(id: 1, title: 'a', photo: await keep('a')));
      await FluentDb.removeAccount('a');
      expect((await folderOf('a')).existsSync(), isFalse);
    });
  });

  group('signIn(fresh: true) of a retired account', () {
    Future<void> retired() async {
      await init();
      await start();
      await FluentDb.signIn('a');
      down = true;
      await FluentDb.save(Pic(id: 1, title: 'a', photo: await keep('a')));
      await sync!.syncNow();
      await FluentDb.signOut();
    }

    test('the old files wait with the old rows, the new account starts without', () async {
      await retired();
      await FluentDb.signIn('a', fresh: true);
      expect((await folderOf('a')).existsSync(), isFalse);
      expect((await folderOf(FluentAccountIds.drainKey('a', 1))).listSync(), hasLength(1));
      down = false;
      await sync!.syncNow();
      await eventually(() => server.rows.length == 1);
      expect(server.files.values.single, 'content of a');
      // Sent: the set-aside database goes with its files (also the end of the library's work here).
      final Directory aside = await folderOf(FluentAccountIds.drainKey('a', 1));
      await eventually(() async => !aside.existsSync() && (await FluentAccountRegistry.instance.drainKeysOf('a')).isEmpty);
    });

    test('a crash before the folder moved: the next start brings it along', () async {
      await retired();
      await stop();
      final String key = FluentAccountIds.drainKey('a', 1);
      expect(await FluentAccountRegistry.instance.beginSplit('a', key), isTrue);
      final String root = await getDatabasesPath();
      File(join(root, FluentAccountIds.fileName('user', 'a'))).renameSync(join(root, FluentAccountIds.fileName('user', key)));
      down = false;
      await init();
      expect((await folderOf('a')).existsSync(), isFalse);
      await start();
      await sync!.syncNow();
      await eventually(() => server.rows.length == 1);
      expect(server.files.values.single, 'content of a');
      // Sent: the set-aside database goes with its files (also the end of the library's work here).
      final Directory aside = await folderOf(FluentAccountIds.drainKey('a', 1));
      await eventually(() async => !aside.existsSync() && (await FluentAccountRegistry.instance.drainKeysOf('a')).isEmpty);
    });
  });

  group('moveAccount', () {
    test('sent and unsent files move with their rows; the unsent one goes from the target', () async {
      await init();
      await FluentDb.signIn('guest');
      final String sent = await keep('sent');
      await FluentDb.save(Pic(id: 1, title: 'sent', photo: sent));
      await FluentDb.syncWithServer<Pic>(strategy: FluentSyncStrategy.push, onPush: server.push, onUpload: server.upload);
      final String ref = await keep('open');
      await FluentDb.save(Pic(id: 2, title: 'open', photo: ref));
      await FluentDb.signIn('u');
      await FluentDb.moveAccount(from: 'guest', to: 'u');
      expect((await folderOf('guest')).existsSync(), isFalse);
      expect((await FluentDb.fileOf<Pic>(ref))!.readAsStringSync(), 'content of open');
      server.accounts.clear();
      final FluentSyncResult<Pic> r = await FluentDb.syncWithServer<Pic>(strategy: FluentSyncStrategy.push, onPush: server.push, onUpload: server.upload);
      expect((r.isSuccess, r.files, server.accounts.join()), (true, 1, 'u'));
      expect((await FluentDb.findAll<Pic>()).map((p) => p.photo), everyElement(startsWith('https://')));
    });

    test('files that cannot be copied: the move fails, the source is as it was, a repeat works', () async {
      await init();
      await FluentDb.signIn('guest');
      final String ref = await keep('a');
      await FluentDb.save(Pic(id: 1, title: 'a', photo: ref));
      await FluentDb.signIn('u');
      final File blocker = File((await folderOf('u')).path)..writeAsStringSync('in the way');
      await expectLater(FluentDb.moveAccount(from: 'guest', to: 'u'), throwsA(isA<FluentException>()));
      expect(await FluentDb.count<Pic>(account: 'guest'), 1);
      expect(await FluentDb.fileOf<Pic>(ref, account: 'guest'), isNotNull);
      expect(await FluentDb.count<Pic>(), 0);
      blocker.deleteSync();
      await FluentDb.moveAccount(from: 'guest', to: 'u');
      expect(await FluentDb.fileOf<Pic>(ref), isNotNull);
    });
  });

  group('a renamed package', () {
    FluentGroup group() => FluentGroup(dbKey: FluentDbKey('main'), providerList: [Pics()]);

    test('its files move with its folder', () async {
      final FluentSpace old = FluentSpace('old_pack');
      await old.init([group()]);
      final String ref = await old.keepFile<Pic>(picked.file('a').path);
      await old.save(Pic(id: 1, title: 'a', photo: ref));
      await stop();
      final FluentSpace now = FluentSpace('new_pack', previousName: 'old_pack');
      await now.init([group()]);
      expect((await now.fileOf<Pic>((await now.findFirst<Pic>())!.photo))!.readAsStringSync(), 'content of a');
      expect(Directory(join(await getDatabasesPath(), 'old_pack')).existsSync(), isFalse);
    });

    test('a move cut before or in the middle of the files goes on', () async {
      final FluentSpace old = FluentSpace('old_pack');
      await old.init([group()]);
      final List<String> refs = [await old.keepFile<Pic>(picked.file('a').path), await old.keepFile<Pic>(picked.file('b').path)];
      await old.save(Pic(id: 1, title: 'a', photo: refs[0], album: [refs[1]]));
      await stop();
      final String root = await getDatabasesPath();
      final Directory from = Directory(join(root, 'old_pack')), to = Directory(join(root, 'new_pack'))..createSync();
      for (final File f in from.listSync().whereType<File>()) {
        f.renameSync(join(to.path, f.uri.pathSegments.last));
      }
      final Directory files = from.listSync().whereType<Directory>().single;
      final Directory half = Directory(join(to.path, 'main.db-files'))..createSync();
      final File first = files.listSync().whereType<File>().first;
      first.renameSync(join(half.path, first.uri.pathSegments.last));
      final FluentSpace now = FluentSpace('new_pack', previousName: 'old_pack');
      await now.init([group()]);
      for (final String ref in refs) {
        expect(await now.fileOf<Pic>(ref), isNotNull);
      }
      expect(from.existsSync(), isFalse);
    });
  });

  test('a package that used the app\'s folder takes its files along, also after a crash before the folder moved', () async {
    FluentGroup group() => FluentGroup(dbKey: FluentDbKey('main'), providerList: [Pics()]);
    for (final bool cut in [false, true]) {
      await FluentDb.init([group()]);
      final String ref = await keep('a');
      await FluentDb.save(Pic(id: 1, title: 'a', photo: ref));
      await stop();
      final String root = await getDatabasesPath();
      if (cut) {
        Directory(join(root, 'new_pack')).createSync();
        File(join(root, 'main.db')).renameSync(join(root, 'new_pack', 'main.db'));
      }
      final FluentSpace now = FluentSpace('new_pack', previousName: '');
      await now.init([group()]);
      expect((await now.fileOf<Pic>(ref))?.readAsStringSync(), 'content of a', reason: 'cut: $cut');
      expect(Directory(join(root, 'main.db-files')).existsSync(), isFalse);
      await stop();
      await wipe();
    }
  });

  test('deleteDatabases takes the files of every account', () async {
    await init();
    for (final String id in ['a', 'b']) {
      await FluentDb.signIn(id);
      await keep(id);
    }
    await FluentDb.deleteDatabases(reopen: false);
    expect((await folderOf('a')).existsSync() || (await folderOf('b')).existsSync(), isFalse);
  });

  test('an unknown account fails as everywhere', () async {
    await init();
    await FluentDb.signIn('a');
    await expectLater(FluentDb.keepFile<Pic>(picked.file('a').path, account: 'nobody'), failsWith(FluentErrorCode.unknownAccount));
  });
}
