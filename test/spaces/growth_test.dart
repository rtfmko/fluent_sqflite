// Databases and providers added while the app runs: addGroups, addProviders. Nothing written meanwhile is lost, watches
// go on, relations work over old and new tables, and a failure changes nothing.
@Timeout(Duration(seconds: 30))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/query_counter.dart';
import 'space_models.dart';


Matcher fails(FluentErrorCode code) => throwsA(isA<FluentException>().having((e) => e.code, 'code', code));

void main() {
  setUpFluentTests();
  setUp(resetSpaces);
  tearDown(resetSpaces);

  for (final bool inSpace in [false, true]) {
    group(inSpace ? 'in a space' : 'in the app', () {
      late FluentSpace db;
      setUp(() => db = inSpace ? FluentSpace('pack') : FluentSpace.app);

      test('addGroups opens a database next to the others', () async {
        await db.init([packGroup()]);
        await db.addGroups([
          FluentGroup(dbKey: FluentDbKey('files'), providerList: [FolderProvider(), DocProvider()]),
        ]);
        await Folder(name: 'f', docs: [Doc(title: 'a')]).save();
        expect((await FluentDb.findFirst<Folder>())!.docs, hasLength(1));
        expect(db.isOpen(dbKey: FluentDbKey('files')), isTrue);
        // Again: nothing. After a restart it is there too.
        await db.addGroups([
          FluentGroup(dbKey: FluentDbKey('files'), providerList: [FolderProvider(), DocProvider()]),
        ]);
        await db.restart();
        expect(await db.count<Doc>(), 1);
      });

      test('addGroups with an account group opens the account', () async {
        await db.init([packGroup()]);
        await db.addGroups([
          FluentGroup.account(name: 'user', providers: [FolderProvider.new, DocProvider.new]),
        ]);
        await db.signIn('u1');
        await db.save(Folder(name: 'mine'));
        await db.addGroups([
          FluentGroup.account(name: 'extra', providers: [AppNoteProvider.new]),
        ]);
        await db.save(AppNote(text: 'in the second group'));
        await db.signIn('u2');
        expect(await db.count<AppNote>(), 0);
        await db.switchTo('u1');
        expect(await db.count<AppNote>(), 1);
        expect(await db.count<Folder>(), 1);
      });

      test('addProviders: the table, its rows and its relations', () async {
        await db.init([
          FluentGroup(dbKey: mainKey, providerList: [DocProvider()]),
        ]);
        await Doc(id: 1, title: 'old').save();
        await db.addProviders([FolderProvider()]);
        await Folder(name: 'f', docs: [Doc(id: 1, title: 'old'), Doc(title: 'new')]).save();
        expect((await FluentDb.findFirst<Folder>())!.docs!.map((d) => d.title), ['old', 'new']);
        await db.addProviders([FolderProvider()]); // there already: nothing
        await restartApp();
        final FluentSpace again = inSpace ? FluentSpace('pack') : FluentSpace.app;
        await again.init([
          FluentGroup(dbKey: mainKey, providerList: [DocProvider(), FolderProvider()]),
        ]);
        expect((await again.findFirst<Folder>())!.docs, hasLength(2));
      });
    });
  }

  test('writes, reads, a transaction and a watch around addProviders lose nothing', () async {
    await FluentDb.init([
      FluentGroup(dbKey: mainKey, providerList: [DocProvider(), AppNoteProvider()]),
    ]);
    final List<int> seen = [];
    final StreamSubscription<List<Doc>> watch = FluentDb.watch<Doc>().listen((d) => seen.add(d.length));
    final List<Future<void>> all = [];
    for (int i = 0; i < 20; i++) {
      all.add(Doc(title: 'a$i').save());
    }
    all.add(
      FluentDb.transaction(() async {
        await Doc(title: 't1').save();
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await AppNote(text: 't2').save();
      }),
    );
    final Future<void> adding = FluentDb.addProviders([FolderProvider()]);
    for (int i = 0; i < 20; i++) {
      all.add(Doc(title: 'b$i').save());
      all.add(FluentDb.findAll<Doc>());
    }
    await Future.wait([...all, adding]);
    await Folder(name: 'f', docs: [Doc(title: 'child')]).save();
    expect(await FluentDb.count<Doc>(), 42);
    expect(await FluentDb.count<AppNote>(), 1);
    while (seen.isEmpty || seen.last != 42) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await watch.cancel();
  });

  test('two additions at once run one after the other', () async {
    await FluentDb.init([
      FluentGroup(dbKey: mainKey, providerList: [AppNoteProvider()]),
    ]);
    await Future.wait([
      FluentDb.addProviders([DocProvider()]),
      FluentDb.addProviders([FolderProvider()]),
      FluentDb.addGroups([packGroup(db: 'pack')]),
    ]);
    await Folder(name: 'f', docs: [Doc(title: 'x')]).save();
    await PackNote(text: 'x').save();
    expect((await FluentDb.findFirst<Folder>())!.docs, hasLength(1));
    await FluentDb.restart(); // opens what was added too
    expect((await FluentDb.findFirst<Folder>())!.docs, hasLength(1));
    expect(await FluentDb.count<PackNote>(), 1);
  });

  test('reads made before an addition see the new columns after it, on every connection', () async {
    await FluentDb.init([
      FluentGroup(dbKey: mainKey, providerList: [DocProvider()]),
    ]);
    await Doc(title: 'a').save();
    // Android keeps prepared statements with their column names: the read repeated below must not be one of them.
    Future<List<Map<String, dynamic>>> read() async => [for (final rows in await Future.wait([for (int i = 0; i < 4; i++) FluentDb.findMaps<Doc>(policy: ExecutionPolicy.fresh)])) ...rows];
    expect((await read()).every((r) => !r.containsKey('folder_id')), isTrue);
    await FluentDb.addProviders([FolderProvider()]);
    final List<Map<String, dynamic>> after = await read();
    expect(after, hasLength(4));
    expect(after.map((r) => r.keys.toSet()), everyElement(containsAll(['id', 'title', 'folder_id'])));
    expect(await FluentDb.transaction(() => FluentDb.findMaps<Doc>()), [containsPair('folder_id', null)]);
  });

  test('a provider that cannot be added changes nothing', () async {
    await FluentDb.init([
      FluentGroup(dbKey: mainKey, providerList: [FolderProvider(), DocProvider()]),
    ]);
    await Folder(name: 'f', docs: [Doc(title: 'a')]).save();
    await expectLater(FluentDb.addProviders([AppNoteProvider(), PackNoteProvider()]), throwsA(isA<FluentException>())); // one table, two providers
    await expectLater(AppNote(text: 'x').save(), fails(FluentErrorCode.providerNotFound));
    expect((await FluentDb.findFirst<Folder>())!.docs, hasLength(1));
    await Folder(name: 'g', docs: [Doc(title: 'b')]).save();
    await FluentDb.addProviders([AppNoteProvider()]);
    await AppNote(text: 'x').save();
  });

  test('a schema change that fails is taken back, relations included', () async {
    await FluentDb.init([
      FluentGroup(dbKey: mainKey, providerList: [DocProvider()]),
    ]);
    await Doc(title: 'a').save();
    // A view takes the name of the new table: CREATE TABLE fails inside the schema transaction.
    await FluentDb.provider<DocProvider>().db.execute('CREATE VIEW folders AS SELECT 1 AS x');
    await expectLater(FluentDb.addProviders([FolderProvider()]), throwsA(isA<FluentException>()));
    await expectLater(Folder(name: 'x').save(), fails(FluentErrorCode.providerNotFound));
    await Doc(title: 'b').save();
    expect(await FluentDb.count<Doc>(), 2);
    await FluentDb.provider<DocProvider>().db.execute('DROP VIEW folders');
    await FluentDb.addProviders([FolderProvider()]);
    await Folder(name: 'f', docs: [Doc(title: 'c')]).save();
    expect((await FluentDb.findFirst<Folder>())!.docs, hasLength(1));
  });

  test('where nothing can be added: typed errors', () async {
    await expectLater(FluentDb.addProviders([DocProvider()]), fails(FluentErrorCode.notInitialized));
    await expectLater(FluentDb.addGroups([packGroup()]), fails(FluentErrorCode.notInitialized));
    await FluentDb.init([appGroup(), appGroup2()]);
    await expectLater(FluentDb.addProviders([DocProvider()]), fails(FluentErrorCode.ambiguousProvider));
    await expectLater(FluentDb.addProviders([DocProvider()], dbKey: FluentDbKey('none')), fails(FluentErrorCode.databaseNotOpen));
    await expectLater(FluentDb.transaction(() => FluentDb.addProviders([DocProvider()], dbKey: mainKey), dbKey: mainKey), fails(FluentErrorCode.deadlock));
    await expectLater(FluentDb.transaction(() => FluentDb.addGroups([packGroup(db: 'p')]), dbKey: mainKey), fails(FluentErrorCode.deadlock));
    await FluentDb.addProviders([DocProvider()], dbKey: mainKey);
    await Doc(title: 'x').save();
  });

  test('calls after an addition cost what they did', () async {
    final QueryCounter counter = await QueryCounter.install();
    addTearDown(counter.uninstall);
    await FluentDb.init([appGroup()], config: const FluentConfig(readConnections: 0));
    Future<List<String>> cost() async {
      counter.reset();
      await AppNote(id: 1, text: 'x').save();
      await FluentDb.findById<AppNote>(1);
      return List.of(counter.statements);
    }

    await cost();
    final List<String> before = await cost();
    await FluentDb.addProviders([DocProvider()]);
    expect(await cost(), before);
  });
}

FluentGroup appGroup2() => packGroup(db: 'second');
