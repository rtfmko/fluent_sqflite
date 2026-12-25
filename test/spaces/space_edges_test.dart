// Spaces: what a file of another owner, a call out of order and a missing piece must not break.
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../helpers/faults.dart';
import 'space_models.dart';

const Duration limit = Duration(seconds: 8);

void main() {
  setUpFluentTests();
  setUp(resetSpaces);
  tearDown(() async {
    FluentLifecycleHooks.workerMode = false;
    await resetSpaces().timeout(limit);
  });

  FluentGroup appMain() => FluentGroup(dbKey: mainKey, providerList: [AppNoteProvider(), FolderProvider(), DocProvider()]);

  group("previousName '' and the app's own file with a table of the same name", () {
    Future<void> check({required bool marked}) async {
      await FluentDb.init([appMain()]);
      await FluentDb.save(AppNote(text: 'of the app'));
      await FluentDb.save(Folder(name: 'of the app'));
      await restartApp();
      if (!marked) await onFile(await fileIn('main.db'), (db) => db.execute('DROP TABLE __fluent_owner'));
      // The app adds a package that ships previousName: '' for its older users; the package starts first.
      final FluentSpace pack = FluentSpace('pack', previousName: '');
      await pack.init([packGroup()]);
      expect(await pack.count<PackNote>(), 0, reason: 'the package must not see rows of the app');
      await FluentDb.init([appMain()]);
      expect(await FluentDb.count<Folder>(), 1, reason: 'the app keeps its data');
    }

    test('file without a mark', () => check(marked: false));
    test('file marked as the app\'s', () => check(marked: true));
  });

  test('a damaged file of another space is not deleted by resetOnSchemaError', () async {
    final FluentSpace pack = FluentSpace('pack');
    await pack.init([packGroup()]);
    await pack.saveAll([for (int i = 0; i < 2000; i++) PackNote(text: 'x' * 200)]);
    await pack.close();
    final File file = File(await fileIn('pack/main.db'));
    final RandomAccessFile f = file.openSync(mode: FileMode.append)..setPositionSync(4096 * 20);
    f
      ..writeFromSync(List.filled(4096 * 4, 7))
      ..closeSync();
    final int size = file.lengthSync();
    Object? error;
    try {
      await FluentDb.init([appGroup(directory: 'pack', reset: true)]);
    } catch (e) {
      error = e;
    }
    printOnFailure('$error');
    expect(file.lengthSync(), size, reason: 'the file of the package is still there');
  });

  test('a closed account opens inside a transaction while addProviders waits for that transaction', () async {
    await FluentDb.init([
      appGroup(),
      FluentGroup.account(name: 'user', providers: [FolderProvider.new, DocProvider.new]),
    ]);
    await FluentDb.signIn('u1');
    await FluentDb.save(Folder(name: 'f'));
    await FluentDb.signIn('u2');
    final Completer<void> inside = Completer<void>(), queued = Completer<void>();
    final Future<int> tx = FluentDb.transaction(() async {
      inside.complete();
      await queued.future;
      return FluentDb.count<Folder>(account: 'u1');
    }, dbKey: mainKey);
    await inside.future;
    final Future<void> adding = FluentDb.addProviders([PackNoteProviderOther()], dbKey: mainKey);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    queued.complete();
    expect(await tx.timeout(limit), 1);
    await adding.timeout(limit);
  });

  test('init(A), init(B), close() in a row: no error', () async {
    final List<Object> errors = [];
    Future<void> guard(Future<void> f) => f.then((_) {}, onError: (Object e) => errors.add(e));
    await Future.wait([
      guard(FluentDb.init([appGroup()])),
      guard(FluentDb.init([packGroup(db: 'second')])),
      guard(FluentDb.close()),
    ]).timeout(limit);
    expect(errors, isEmpty);
    expect(FluentDb.isOpen(), isFalse);
  });

  test("previousName '': an account group added later, cut between its files and the list", () async {
    FluentGroup accounts() => FluentGroup.account(name: 'user', providers: [FolderProvider.new, DocProvider.new]);
    await FluentDb.init([packGroup(), accounts()]);
    await FluentDb.signIn('u1');
    await FluentDb.save(Folder(name: 'f'));
    await restartApp();
    final Directory root = Directory(await getDatabasesPath());
    final Directory to = Directory(join(root.path, 'pack'))..createSync();
    for (final FileSystemEntity f in root.listSync()) {
      if (f is File && basename(f.path) != 'fluent_system.db') f.renameSync(join(to.path, basename(f.path)));
    }
    final FluentSpace pack = FluentSpace('pack', previousName: '');
    await pack.init([packGroup()]);
    await pack.addGroups([accounts()]);
    expect(pack.account, 'u1');
    expect(await pack.accounts(), hasLength(1));
  });

  test('previousName: accounts() asked before init does not cut the old account list off', () async {
    FluentGroup accounts() => FluentGroup.account(name: 'user', providers: [FolderProvider.new, DocProvider.new]);
    final FluentSpace old = FluentSpace('old_pack');
    await old.init([packGroup(), accounts()]);
    await old.signIn('u1');
    await old.save(Folder(name: 'f'));
    await restartApp();
    final FluentSpace pack = FluentSpace('pack', previousName: 'old_pack');
    Object? early;
    try {
      await pack.accounts();
    } catch (e) {
      early = e;
    }
    printOnFailure('accounts() before init: $early');
    await pack.init([packGroup(), accounts()]);
    expect(pack.account, 'u1');
  });

  test('a read-only database opens while another connection holds the file for a moment', () async {
    await FluentDb.init([appGroup()], config: const FluentConfig());
    await FluentDb.save(AppNote(text: 'x'));
    await restartApp();
    final Database other = await databaseFactory.openDatabase(await fileIn('main.db'), options: OpenDatabaseOptions(singleInstance: false));
    await other.rawQuery('PRAGMA journal_mode = DELETE');
    await other.execute('BEGIN EXCLUSIVE');
    unawaited(Future<void>.delayed(const Duration(milliseconds: 300), () => other.execute('COMMIT')));
    try {
      await FluentDb.init([
        FluentGroup(dbKey: mainKey, providerList: [AppNoteProvider()], readOnly: true),
      ]).timeout(limit);
      expect(await FluentDb.count<AppNote>(), 1);
    } finally {
      await Future<void>.delayed(const Duration(milliseconds: 400));
      await other.close();
    }
  });

  test('the app opens the file of a space while that space is opening it: the space goes on working', () async {
    final FluentSpace pack = FluentSpace('pack');
    final List<Object?> r = await Future.wait([
      pack.init([packGroup()]).then<Object?>((_) => null, onError: (Object e) => e),
      FluentDb.init([appGroup(directory: 'pack')]).then<Object?>((_) => null, onError: (Object e) => e),
    ]).timeout(limit);
    expect(r.where((e) => e != null), hasLength(1), reason: '$r');
    if (r.first == null) {
      await pack.save(PackNote(text: 'a')).timeout(limit);
      expect(await pack.count<PackNote>(), 1);
    } else {
      await FluentDb.save(AppNote(text: 'a')).timeout(limit);
      expect(await FluentDb.count<AppNote>(), 1);
    }
  });

  test('addProviders with a close, a restart and writes around it ends', () async {
    await FluentDb.init([appGroup()]);
    final FluentSpace pack = FluentSpace('pack');
    await pack.init([packGroup()]);
    final List<Future<void>> all = [
      for (int i = 0; i < 10; i++) FluentDb.save(AppNote(text: '$i')),
      FluentDb.addProviders([DocProvider()]),
      FluentDb.restart(),
      FluentDb.addProviders([FolderProvider()]),
      FluentDb.close(),
      pack.addProviders([DocProvider()]),
    ];
    await Future.wait([for (final Future<void> f in all) f.catchError((Object _) {})]).timeout(limit);
    expect(FluentDb.isOpen(), isFalse);
    await pack.save(Doc(title: 'x'));
    expect(await pack.count<Doc>(), 1);
    await FluentDb.init([FluentGroup(dbKey: mainKey, providerList: [AppNoteProvider(), DocProvider(), FolderProvider()])]);
    expect(await FluentDb.count<AppNote>(), 10);
  });

  test('the look for unsent changes before init (FluentBackgroundSync.register) does not cut the old account list off', () async {
    FluentGroup accounts() => FluentGroup.account(name: 'user', providers: [FolderProvider.new, DocProvider.new]);
    final FluentSpace old = FluentSpace('old_pack');
    await old.init([packGroup(), accounts()]);
    await old.signIn('u1');
    await old.save(Folder(name: 'f'));
    await restartApp();
    final FluentSpace pack = FluentSpace('pack', previousName: 'old_pack');
    await FluentDbInternals.hasUnsentFiles([packGroup(), accounts()], space: pack);
    await pack.init([packGroup(), accounts()]);
    expect(pack.account, 'u1');
  });

  test('a file of another space with a damaged first page (the owner cannot be read) is not deleted by resetOnSchemaError', () async {
    final FluentSpace pack = FluentSpace('pack');
    await pack.init([packGroup()]);
    await pack.saveAll([for (int i = 0; i < 2000; i++) PackNote(text: 'x' * 200)]);
    await pack.close();
    final File file = File(await fileIn('pack/main.db'));
    file.openSync(mode: FileMode.append)
      ..setPositionSync(100)
      ..writeFromSync(List.filled(3900, 7))
      ..closeSync();
    final int size = file.lengthSync();
    try {
      await FluentDb.init([appGroup(directory: 'pack', reset: true)]);
    } catch (_) {}
    expect(file.lengthSync(), size);
  });

  test('private: cascades, relation loading, soft calls and watch work through the object', () async {
    final FluentSpace pack = FluentSpace('pack', private: true);
    await pack.init([
      FluentGroup(dbKey: mainKey, providerList: [FolderProvider(), DocProvider()]),
    ]);
    final List<int> seen = [];
    final StreamSubscription<List<Folder>> w = pack.watch<Folder>().listen((l) => seen.add(l.fold(0, (n, f) => n + (f.docs?.length ?? 0))));
    await pack.save(Folder(id: 1, name: 'f', docs: [Doc(title: 'a'), Doc(title: 'b')]));
    final Folder f = (await pack.findById<Folder>(1))!;
    expect(f.docs, hasLength(2));
    expect(await pack.countRelated(f, 'docs'), 2);
    await pack.transaction(() async => pack.save(Folder(id: 2, name: 'g', docs: [Doc(title: 'c')])));
    while (seen.isEmpty || seen.last != 3) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await pack.delete(f);
    expect(await pack.count<Doc>(), 1);
    await expectLater(Folder(name: 'x').save(), throwsA(isA<FluentException>()));
    await w.cancel();
  });

  group("previousName '': whose file is it", () {
    final List<FluentIssue> issues = [];
    late StreamSubscription<FluentIssue> sub;
    late FluentSpace pack;
    setUp(() {
      issues.clear();
      sub = FluentDb.onIssue().listen(issues.add);
    });
    tearDown(() => sub.cancel());

    /// `init` of the package next to `main.db`; how many `previousFilesKept` issues it raised.
    Future<int> keptBy(FluentGroup group) async {
      pack = FluentSpace('pack', previousName: '');
      await pack.init([group]);
      await pumpEventQueue();
      return issues.where((i) => i.kind == FluentIssueKind.previousFilesKept).length;
    }

    FluentGroup folders() => FluentGroup(dbKey: mainKey, providerList: [FolderProvider(), DocProvider()]);

    test('no table of the package: the app\'s, nothing to say', () async {
      await FluentDb.init([folders()]);
      await restartApp();
      expect(await keptBy(packGroup()), 0);
      expect(File(await fileIn('main.db')).existsSync(), isTrue);
    });

    test('a part of its tables is the package\'s: stays, reported once', () async {
      await FluentDb.init([appMain()]);
      await restartApp();
      expect(await keptBy(packGroup()), 1);
      await restartApp();
      expect(await keptBy(packGroup()), 1, reason: 'the package has its own file now');
    });

    test('every table is the package\'s, fewer than it has now: moves', () async {
      await FluentDb.init([packGroup()]);
      await FluentDb.save(PackNote(text: 'x'));
      await restartApp();
      expect(await keptBy(FluentGroup(dbKey: mainKey, providerList: [PackNoteProvider(), FolderProvider(), DocProvider()])), 0);
      expect(await pack.count<PackNote>(), 1);
      expect(File(await fileIn('main.db')).existsSync(), isFalse);
    });

    test('a link table the schema snapshot names counts as the package\'s, one it does not name does not', () async {
      for (final bool named in [true, false]) {
        await resetSpaces();
        issues.clear();
        await FluentDb.init([packGroup()]);
        await restartApp();
        await onFile(await fileIn('main.db'), (db) async {
          await db.execute('CREATE TABLE notes_tags (note_id INTEGER, tag_id INTEGER)');
          if (named) {
            final Map<String, Object?> snapshot = jsonDecode((await db.rawQuery("SELECT snapshot FROM __fluent_schema WHERE table_name = 'notes'")).single['snapshot']! as String) as Map<String, Object?>;
            snapshot['relations'] = {'tags': 'link|notes_tags|note_id|tag_id'};
            await db.rawUpdate("UPDATE __fluent_schema SET snapshot = ? WHERE table_name = 'notes'", [jsonEncode(snapshot)]);
          }
        });
        expect(await keptBy(packGroup()), named ? 0 : 1);
        expect(File(await fileIn('main.db')).existsSync(), !named);
      }
    });

    test('a damaged file stays, and the package starts', () async {
      await File(await fileIn('main.db')).writeAsBytes(List.filled(8192, 7));
      expect(await keptBy(packGroup()), 1);
      expect(FluentSpace.app.isOpen(), isFalse);
      expect(File(await fileIn('main.db')).lengthSync(), 8192);
    });
  });

  group('resetOnSchemaError and a damaged file', () {
    Future<void> damage(String file, {required bool first}) async {
      final RandomAccessFile f = File(await fileIn(file)).openSync(mode: FileMode.append);
      f
        ..setPositionSync(first ? 100 : 4096 * 20)
        ..writeFromSync(List.filled(first ? 3900 : 4096 * 4, 7))
        ..closeSync();
    }

    Future<void> notes(FluentSpace space, FluentGroup group) async {
      await space.init([group]);
      await space.transaction(() async {
        for (int i = 0; i < 1500; i++) {
          await space.save(PackNote(text: 'x' * 200));
        }
      });
      await space.close();
    }

    tearDown(() => FluentLifecycleHooks.platformDeletesDamaged = null);

    test('its own file is made new, also in a folder of its own choice', () async {
      for (final String? directory in [null, 'cache']) {
        await resetSpaces();
        await notes(FluentSpace.app, packGroup(directory: directory));
        await damage(directory == null ? 'main.db' : 'cache/main.db', first: true);
        await FluentDb.init([packGroup(directory: directory, reset: true)]);
        expect(await FluentDb.count<PackNote>(), 0);
      }
    });

    test('damage the check of Android finds before the owner is asked: the file of another space stays', () async {
      await notes(FluentSpace('pack'), packGroup());
      await damage('pack/main.db', first: false);
      FluentLifecycleHooks.platformDeletesDamaged = true;
      final int size = File(await fileIn('pack/main.db')).lengthSync();
      await expectLater(FluentDb.init([packGroup(directory: 'pack', reset: true)]), throwsA(isA<FluentException>()));
      expect(File(await fileIn('pack/main.db')).lengthSync(), size);
    });

    test('the space is not made in this run: a file of it in the same folder tells', () async {
      final FluentSpace pack = FluentSpace('pack');
      await pack.init([packGroup(db: 'other')]);
      await pack.close();
      await notes(pack, packGroup());
      await restartApp(); // forgets the name
      await damage('pack/main.db', first: true);
      final int size = File(await fileIn('pack/main.db')).lengthSync();
      await expectLater(FluentDb.init([packGroup(directory: 'pack', reset: true)]), throwsA(isA<FluentException>()));
      expect(File(await fileIn('pack/main.db')).lengthSync(), size);
    });
  });

  test('a file without a mark opens on a full disk and gets the mark at the next start; another error still fails', () async {
    await FluentDb.init([appGroup()]);
    await FluentDb.save(AppNote(text: 'x'));
    await restartApp();
    await onFile(await fileIn('main.db'), (db) => db.execute('DROP TABLE __fluent_owner'));
    final FaultyDatabaseFactory faults = await FaultyDatabaseFactory.install();
    addTearDown(faults.uninstall);
    bool marking(SqlCall c) => c.isWrite && c.matches('__fluent_owner');
    faults.failWhere(marking, times: 1);
    await expectLater(FluentDb.init([appGroup()]), throwsA(isA<FluentException>()));
    faults
      ..heal()
      ..failWhere(marking, times: 1, kind: FaultKind.full);
    await FluentDb.init([appGroup()]);
    expect(await FluentDb.count<AppNote>(), 1);
    faults.heal();
    await restartApp();
    expect(await ownerOf(await fileIn('main.db')), isNull);
    await FluentDb.init([appGroup()]);
    expect(await ownerOf(await fileIn('main.db')), '');
  });

  test('accounts() before init makes no file and knows nobody', () async {
    expect(await FluentSpace('pack').accounts(), isEmpty);
    expect(Directory(await fileIn('pack')).existsSync(), isFalse);
  });
}

class Extra extends FluentStorable {
  Extra({this.id});
  final int? id;
  @override
  Map<String, dynamic> buildJson() => {'id': id};
}

class PackNoteProviderOther extends FluentProvider<Extra> {
  @override
  String get tableName => 'extra';
  @override
  Extra get modelSample => Extra();
  @override
  Extra fromJson(Map<String, dynamic> json) => Extra(id: json['id'] as int?);
}
