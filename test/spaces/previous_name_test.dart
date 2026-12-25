// previousName: a renamed package keeps its data. Its folder moves (accounts, registry, WAL files included), a move cut
// at any point goes on at the next start, and the files of others stay.
@Timeout(Duration(seconds: 30))
library;

import 'dart:async';
import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'space_models.dart';

void main() {
  setUpFluentTests();
  final List<FluentIssue> issues = [];
  late StreamSubscription<FluentIssue> listening;

  setUp(() async {
    await resetSpaces();
    issues.clear();
    listening = FluentDb.onIssue().listen(issues.add);
  });
  tearDown(() async {
    FluentLifecycleHooks.workerMode = false;
    await listening.cancel();
    await resetSpaces();
  });

  FluentGroup accounts() => FluentGroup.account(name: 'user', providers: [FolderProvider.new, DocProvider.new]);

  /// What the package had before: a shared database and an account with rows and relations, signed in.
  Future<void> before(FluentSpace old) async {
    await old.init([packGroup(), accounts()]);
    await old.save(PackNote(text: 'shared'));
    await old.signIn('u1');
    await old.save(Folder(name: 'f', docs: [Doc(title: 'a')]));
    await restartApp();
  }

  Future<void> expectAll(FluentSpace now) async {
    expect((await now.findAll<PackNote>()).single.text, 'shared');
    expect(now.account, 'u1');
    expect((await now.findFirst<Folder>())!.docs!.single.title, 'a');
    expect(await now.accounts(), hasLength(1));
  }

  Set<String> filesIn(Directory d) => d.existsSync() ? {for (final FileSystemEntity f in d.listSync()) basename(f.path)} : {};

  group('of a renamed space', () {
    test('everything moves, the marks follow, and the next start finds nothing to do', () async {
      await before(FluentSpace('old_pack'));
      for (int start = 0; start < 2; start++) {
        final FluentSpace now = FluentSpace('new_pack', previousName: 'old_pack');
        await now.init([packGroup(), accounts()]);
        await expectAll(now);
        await restartApp();
      }
      expect(Directory(await fileIn('old_pack')).existsSync(), isFalse);
      final Directory folder = Directory(await fileIn('new_pack'));
      for (final String f in filesIn(folder).where((f) => f.endsWith('.db') && f != 'fluent_system.db')) {
        expect(await ownerOf(join(folder.path, f)), 'new_pack', reason: f);
      }
      // Without previousName from now on.
      final FluentSpace later = FluentSpace('new_pack');
      await later.init([packGroup(), accounts()]);
      await expectAll(later);
    });

    test('rows still in the -wal file move with it', () async {
      final FluentSpace old = FluentSpace('old_pack');
      await old.init([packGroup()]);
      await old.save(PackNote(text: 'one'));
      final String path = await fileIn('old_pack/main.db');
      // The app is killed: a copy of the files as they are now, the last row only in the WAL.
      final Directory copy = Directory(await fileIn('copy'))..createSync();
      for (final FileSystemEntity f in Directory(dirname(path)).listSync()) {
        (f as File).copySync(join(copy.path, basename(f.path)));
      }
      await restartApp();
      Directory(dirname(path)).deleteSync(recursive: true);
      copy.renameSync(dirname(path));
      expect(File('$path-wal').lengthSync(), greaterThan(0));
      final FluentSpace now = FluentSpace('new_pack', previousName: 'old_pack');
      await now.init([packGroup()]);
      expect((await now.findAll<PackNote>()).single.text, 'one');
    });

    test('a move cut at any point goes on', () async {
      await before(FluentSpace('old_pack'));
      final String root = await getDatabasesPath();
      final Directory keep = Directory(join(root, 'keep'));
      Directory(join(root, 'old_pack')).renameSync(keep.path);
      final List<String> files = filesIn(keep).toList()..sort();
      expect(files.length, greaterThanOrEqualTo(3));
      for (int moved = 0; moved <= files.length; moved++) {
        final Directory old = Directory(join(root, 'old_pack'))..createSync();
        final Directory now = Directory(join(root, 'new_pack'))..createSync(); // a half moved folder exists already
        for (int i = 0; i < files.length; i++) {
          File(join(keep.path, files[i])).copySync(join((i < moved ? now : old).path, files[i]));
        }
        final FluentSpace space = FluentSpace('new_pack', previousName: 'old_pack');
        await space.init([packGroup(), accounts()]);
        await expectAll(space);
        await restartApp();
        expect(old.existsSync(), isFalse, reason: 'moved: $moved');
        now.deleteSync(recursive: true);
      }
    });

    test('a side file at the new place, its database still at the old one', () async {
      final FluentSpace old = FluentSpace('old_pack');
      await old.init([packGroup()]);
      await old.save(PackNote(text: 'one'));
      final Directory from = Directory(await fileIn('old_pack'));
      final Directory copy = Directory(await fileIn('copy'))..createSync();
      for (final FileSystemEntity f in from.listSync()) {
        (f as File).copySync(join(copy.path, basename(f.path)));
      }
      await restartApp();
      from.deleteSync(recursive: true);
      final Directory to = Directory(await fileIn('new_pack'))..createSync();
      copy.renameSync(from.path);
      File(join(from.path, 'main.db-wal')).renameSync(join(to.path, 'main.db-wal'));
      final FluentSpace now = FluentSpace('new_pack', previousName: 'old_pack');
      await now.init([packGroup()]);
      expect((await now.findAll<PackNote>()).single.text, 'one');
    });

    test('a file at both places: the new one is used, the old one kept and reported', () async {
      final FluentSpace old = FluentSpace('old_pack');
      await old.init([packGroup()]);
      await old.save(PackNote(text: 'old'));
      await restartApp();
      final FluentSpace early = FluentSpace('new_pack');
      await early.init([packGroup()]);
      await early.save(PackNote(text: 'new'));
      await restartApp();
      final FluentSpace now = FluentSpace('new_pack', previousName: 'old_pack');
      await now.init([packGroup()]);
      expect((await now.findAll<PackNote>()).single.text, 'new');
      await pumpEventQueue();
      expect(issues.where((i) => i.kind == FluentIssueKind.previousFilesKept), hasLength(1));
      expect(File(await fileIn('old_pack/main.db')).existsSync(), isTrue);
    });

    test('a worker moves nothing and opens nothing while files wait', () async {
      await before(FluentSpace('old_pack'));
      FluentLifecycleHooks.workerMode = true;
      final FluentSpace worker = FluentSpace('new_pack', previousName: 'old_pack');
      await expectLater(worker.init([packGroup(), accounts()]), throwsA(isA<FluentException>().having((e) => e.code, 'code', FluentErrorCode.migrationRefused)));
      expect(Directory(await fileIn('new_pack')).existsSync(), isFalse);
      expect(File(await fileIn('old_pack/main.db')).existsSync(), isTrue);
      FluentLifecycleHooks.workerMode = false;
      await worker.init([packGroup(), accounts()]); // the app's start
      await expectAll(worker);
    });

    test('nothing of an old name: an ordinary first start', () async {
      final FluentSpace now = FluentSpace('new_pack', previousName: 'old_pack');
      await now.init([packGroup(), accounts()]);
      expect(await now.count<PackNote>(), 0);
      await pumpEventQueue();
      expect(issues.where((i) => i.type == FluentIssueType.warning), isEmpty);
    });

    test('planMigrations reads the old place and moves nothing', () async {
      final FluentSpace old = FluentSpace('old_pack');
      await old.init([packGroup()]);
      await restartApp();
      final FluentSpace now = FluentSpace('new_pack', previousName: 'old_pack');
      final FluentMigrationPlan plan = (await now.planMigrations([packGroup()])).single;
      expect(plan.isNewDatabase, isFalse);
      expect(plan.isEmpty, isTrue);
      expect(File(await fileIn('old_pack/main.db')).existsSync(), isTrue);
    });
  });

  group('of a package that used FluentDb itself', () {
    for (final bool appFirst in [true, false]) {
      test('its files move out of the app\'s folder, the app keeps its own (${appFirst ? 'app' : 'package'} starts first)', () async {
        await FluentDb.init([appGroup(db: 'app_db'), packGroup(db: 'pack_db')]);
        await AppNote(text: 'app').save();
        await PackNote(text: 'pack').save();
        await restartApp();
        final FluentSpace pack = FluentSpace('pack', previousName: '');
        if (appFirst) await FluentDb.init([appGroup(db: 'app_db')]);
        await pack.init([packGroup(db: 'pack_db')]);
        if (!appFirst) await FluentDb.init([appGroup(db: 'app_db')]);
        expect((await FluentDb.findAll<AppNote>()).single.text, 'app');
        expect((await pack.findAll<PackNote>()).single.text, 'pack');
        expect(File(await fileIn('pack_db.db')).existsSync(), isFalse);
        expect(File(await fileIn('app_db.db')).existsSync(), isTrue);
      });
    }

    test('accounts move with their list; the app\'s list stays for the app', () async {
      await before(FluentSpace.app);
      final FluentSpace pack = FluentSpace('pack', previousName: '');
      await pack.init([packGroup(), accounts()]);
      await expectAll(pack);
      expect(File(await fileIn('fluent_system.db')).existsSync(), isTrue);
      expect(filesIn(Directory(await getDatabasesPath())).where((f) => f.startsWith('user_')), isEmpty);
    });

    test('a group added later takes its file over too', () async {
      await FluentDb.init([packGroup(db: 'one'), appGroup(db: 'two')]);
      await FluentDb.save(AppNote(text: 'old'));
      await restartApp();
      final FluentSpace pack = FluentSpace('pack', previousName: '');
      await pack.init([packGroup(db: 'one')]);
      expect(File(await fileIn('two.db')).existsSync(), isTrue);
      await pack.addGroups([appGroup(db: 'two')]);
      expect((await pack.findAll<AppNote>()).single.text, 'old');
    });

    test('a file of the same name that is the app\'s stays', () async {
      await FluentDb.init([
        FluentGroup(dbKey: mainKey, providerList: [FolderProvider(), DocProvider()]),
      ]);
      await Folder(name: 'app').save();
      await restartApp();
      final FluentSpace pack = FluentSpace('pack', previousName: '');
      await pack.init([packGroup()]);
      expect(await pack.count<PackNote>(), 0);
      expect(File(await fileIn('main.db')).existsSync(), isTrue);
      await FluentDb.init([
        FluentGroup(dbKey: mainKey, providerList: [FolderProvider(), DocProvider()]),
      ]);
      expect((await FluentDb.findFirst<Folder>())!.name, 'app');
    });

    test('a file the app has open stays and is reported', () async {
      await FluentDb.init([packGroup()]);
      await FluentDb.save(PackNote(text: 'x'));
      final FluentSpace pack = FluentSpace('pack', previousName: '');
      await pack.init([packGroup()]);
      await pumpEventQueue();
      expect(issues.where((i) => i.kind == FluentIssueKind.previousFilesKept), hasLength(1));
      expect(await FluentDb.count<PackNote>(space: FluentSpace.app), 1);
    });

    test('a crash before the account list was copied is made up for', () async {
      await before(FluentSpace.app);
      final Directory root = Directory(await getDatabasesPath());
      final Directory to = Directory(join(root.path, 'pack'))..createSync();
      for (final FileSystemEntity f in root.listSync()) {
        if (f is File && basename(f.path) != 'fluent_system.db') f.renameSync(join(to.path, basename(f.path)));
      }
      final FluentSpace pack = FluentSpace('pack', previousName: '');
      await pack.init([packGroup(), accounts()]);
      await expectAll(pack);
    });
  });
}
