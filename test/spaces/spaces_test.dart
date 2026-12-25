// Spaces: a package keeps its databases apart from the app's (FluentSpace). Own folder, providers, accounts, settings
// and close; calls by model class find the space; one private setting closes that; a second init, relations over the
// border and wrong names say what to do.
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';
import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/query_counter.dart';
import 'space_models.dart';

/// A relation to a model of the app from a package.
class Quote extends FluentStorable with FluentRelations {
  Quote({this.id, this.note});

  final int? id;
  final AppNote? note;

  @override
  Map<String, dynamic> buildJson() => {'id': id};

  @override
  List<FluentRelation> get relations => [FluentRelation.one<Quote, AppNote>('note', (q) => q.note)];
}

class QuoteProvider extends FluentProvider<Quote> {
  @override
  String get tableName => 'quotes';

  @override
  Quote get modelSample => Quote();

  @override
  Quote fromJson(Map<String, dynamic> json) => Quote(id: json['id'] as int?, note: json['note'] as AppNote?);
}

/// The app's own table `notes` of another class.
class OtherNoteProvider extends PackNoteProvider {}

Matcher fails(FluentErrorCode code, [String text = '']) =>
    throwsA(isA<FluentException>().having((e) => e.code, 'code', code).having((e) => '${e.message} ${e.hint}', 'text', contains(text)));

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
    await listening.cancel();
    await resetSpaces();
  });

  List<FluentIssue> of(FluentIssueKind kind) => issues.where((i) => i.kind == kind).toList();

  group('apart', () {
    for (final bool appFirst in [true, false]) {
      test('same database and table names, ${appFirst ? 'app' : 'package'} first', () async {
        final FluentSpace pack = FluentSpace('pack');
        if (appFirst) await FluentDb.init([appGroup()]);
        await pack.init([packGroup()]);
        if (!appFirst) await FluentDb.init([appGroup()]);
        await AppNote(text: 'app').save();
        await PackNote(text: 'pack').save();
        await PackNote(text: 'pack 2').save();
        expect((await FluentDb.findAll<AppNote>()).map((n) => n.text), ['app']);
        expect((await FluentDb.findAll<PackNote>()).map((n) => n.text), ['pack', 'pack 2']);
        expect((await pack.findAll<PackNote>()).length, 2);
        expect(File(await fileIn('main.db')).existsSync(), isTrue);
        expect(File(await fileIn('pack/main.db')).existsSync(), isTrue);
        expect(of(FluentIssueKind.secondInit), isEmpty);
      });
    }

    test('two spaces start at once, each called twice at once', () async {
      final FluentSpace a = FluentSpace('pack_a');
      final FluentSpace b = FluentSpace('pack_b');
      await Future.wait([a.init([packGroup()]), b.init([packGroup(db: 'other')]), a.init([packGroup()]), FluentDb.init([appGroup()]), b.init([packGroup(db: 'other')])]);
      await a.save(PackNote(text: 'a'));
      expect(await b.findAll<PackNote>(), isEmpty);
      expect(await a.findAll<PackNote>(), hasLength(1));
      expect(issues.where((i) => i.type == FluentIssueType.error), isEmpty);
    });

    test('closing the app leaves a space working, also with a call under way', () async {
      final FluentSpace pack = FluentSpace('pack');
      await FluentDb.init([appGroup()]);
      await pack.init([packGroup()]);
      final Future<FluentSaveResult> running = pack.saveAll([for (int i = 0; i < 500; i++) PackNote(text: '$i')]);
      await FluentDb.close();
      await running;
      expect(FluentDb.isOpen(), isFalse);
      expect(pack.isOpen(), isTrue);
      expect(await pack.count<PackNote>(), 500);
      await FluentDb.init([appGroup()]);
      await AppNote(text: 'again').save();
      expect(await FluentDb.count<AppNote>(), 1);
    });

    test('closing a space leaves the app working; it opens again, its name stays taken', () async {
      final FluentSpace pack = FluentSpace('pack');
      await FluentDb.init([appGroup()]);
      await pack.init([packGroup()]);
      await PackNote(text: 'kept').save();
      await pack.close();
      await AppNote(text: 'x').save();
      await expectLater(pack.findAll<PackNote>(), throwsA(isA<FluentException>()));
      expect(() => FluentSpace('pack'), fails(FluentErrorCode.spaceTaken, 'top-level final'));
      await pack.init([packGroup()]);
      expect((await pack.findAll<PackNote>()).single.text, 'kept');
    });

    test('deleteDatabases, clear, pause and settings stay in their space', () async {
      final FluentSpace pack = FluentSpace('pack');
      await FluentDb.init([appGroup()], config: const FluentConfig(trashRetention: Duration(days: 3)));
      await pack.init([packGroup()], config: const FluentConfig(trashRetention: Duration(days: 9)));
      expect(FluentDb.config.trashRetention, const Duration(days: 3));
      expect(pack.config.trashRetention, const Duration(days: 9));
      pack.configure(const FluentConfig(trashRetention: Duration(days: 8)));
      expect(FluentDb.config.trashRetention, const Duration(days: 3));

      await AppNote(text: 'app').save();
      await PackNote(text: 'pack').save();
      await pack.pauseQueue();
      bool done = false;
      final Future<void> waiting = PackNote(text: 'later').save().then((_) => done = true);
      await AppNote(text: 'not paused').save();
      expect(done, isFalse);
      pack.resumeQueue();
      await waiting;

      await pack.clear();
      expect(await FluentDb.count<PackNote>(), 0);
      expect(await FluentDb.count<AppNote>(), 2);
      await FluentDb.deleteDatabases();
      expect(File(await fileIn('pack/main.db')).existsSync(), isTrue);
      await PackNote(text: 'alive').save();
      expect(await pack.count<PackNote>(), 1);
      await pack.deleteDatabases(reopen: false);
      expect(File(await fileIn('pack/main.db')).existsSync(), isFalse);
    });

    test('watches and events see their own space only', () async {
      final FluentSpace pack = FluentSpace('pack');
      await FluentDb.init([appGroup()]);
      await pack.init([packGroup()]);
      final List<int> seen = [];
      final StreamSubscription<List<PackNote>> watch = FluentDb.watch<PackNote>().listen((l) => seen.add(l.length));
      final List<String> app = [], own = [];
      final StreamSubscription<void> a = FluentDb.onEvent().listen((e) => app.add(e.table));
      final StreamSubscription<void> p = pack.onEvent().listen((e) => own.add(e.dbName));
      await AppNote(text: 'x').save();
      await PackNote(text: 'y').save();
      while (seen.isEmpty || seen.last != 1) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(app, ['notes']);
      expect(own, ['pack/main']);
      await watch.cancel();
      await a.cancel();
      await p.cancel();
    });

    test('accounts of one id have a file each; signing out in one leaves the other', () async {
      final FluentSpace pack = FluentSpace('pack');
      await FluentDb.init([FluentGroup.account(name: 'user', providers: [AppNoteProvider.new])]);
      await pack.init([FluentGroup.account(name: 'user', providers: [PackNoteProvider.new])]);
      await FluentDb.signIn('u1');
      await pack.signIn('u1');
      await AppNote(text: 'app').save();
      await PackNote(text: 'pack').save();
      expect(File(await fileIn('fluent_system.db')).existsSync(), isTrue);
      expect(File(await fileIn('pack/fluent_system.db')).existsSync(), isTrue);
      await FluentDb.signOut();
      expect(FluentDb.account, isNull);
      expect(pack.account, 'u1');
      expect((await pack.findAll<PackNote>()).single.text, 'pack');
      expect((await pack.of('u1').findAll<PackNote>()).single.text, 'pack');
      expect(await pack.accounts(), hasLength(1));
      expect(await FluentDb.accounts(), isEmpty);
    });

    test('ordinary calls cost the same statements with spaces', () async {
      final QueryCounter counter = await QueryCounter.install();
      addTearDown(counter.uninstall);
      Future<List<String>> cost() async {
        counter.reset();
        await AppNote(id: 1, text: 'x').save();
        await FluentDb.findById<AppNote>(1);
        return List.of(counter.statements);
      }

      await FluentDb.init([appGroup()], config: const FluentConfig(readConnections: 0));
      await cost();
      final List<String> alone = await cost();
      final FluentSpace pack = FluentSpace('pack');
      await pack.init([packGroup()], config: const FluentConfig(readConnections: 0));
      expect(await cost(), alone);
    });
  });

  group('calls by class', () {
    test('every kind of call finds the space', () async {
      final FluentSpace pack = FluentSpace('pack');
      await pack.init([
        FluentGroup(dbKey: mainKey, providerList: [FolderProvider(), DocProvider()]),
      ]);
      final Folder f = Folder(name: 'f', docs: [Doc(title: 'a'), Doc(title: 'b')]);
      await f.save();
      expect((await FluentDb.findFirst<Folder>())!.docs, hasLength(2));
      expect(await f.countRelated('docs'), 2);
      expect((await f.findRelated<Doc>('docs')).first.title, 'a');
      expect(await f.exists(), isTrue);
      expect((await f.refresh())!.name, 'f');
      await [Doc(id: 1, title: 'c')].updateAll();
      expect(await FluentDb.findById<Doc>(1).then((d) => d!.title), 'c');
      expect(FluentDb.provider<DocProvider>().dbName, 'pack/main');
      await pack.transaction(() => Doc(title: 't').save());
      expect(await FluentDb.count<Doc>(), 3);
      expect(await Doc(id: 1, title: 'c').delete(), 1);
    });

    test('a class of two places asks for space:, with code to copy', () async {
      final FluentSpace pack = FluentSpace('pack');
      await FluentDb.init([packGroup()]);
      await pack.init([packGroup()]);
      await expectLater(PackNote(text: 'x').save(), fails(FluentErrorCode.ambiguousProvider, 'space:'));
      await expectLater(FluentDb.findAll<PackNote>(), fails(FluentErrorCode.ambiguousProvider, 'FluentSpace.app'));
      await PackNote(text: 'p').save(space: pack);
      await FluentDb.save(PackNote(text: 'app'), space: FluentSpace.app);
      expect((await FluentDb.findAll<PackNote>(space: pack)).single.text, 'p');
      expect((await FluentDb.findAll<PackNote>(space: FluentSpace.app)).single.text, 'app');
      expect((await pack.findAll<PackNote>()).single.text, 'p');
      // Inside a transaction its own space is meant.
      await pack.transaction(() => PackNote(text: 'in').save());
      expect(await pack.count<PackNote>(), 2);
    });

    test('private: only the object works', () async {
      final FluentSpace pack = FluentSpace('pack', private: true);
      await FluentDb.init([appGroup()]);
      await pack.init([packGroup()]);
      await expectLater(PackNote(text: 'x').save(), fails(FluentErrorCode.providerNotFound, 'private'));
      await expectLater(FluentDb.findAll<PackNote>(), fails(FluentErrorCode.providerNotFound, 'private'));
      await expectLater(FluentDb.watch<PackNote>().first, fails(FluentErrorCode.providerNotFound, 'private'));
      await pack.save(PackNote(text: 'y'));
      await PackNote(text: 'z').save(space: pack);
      expect(await pack.count<PackNote>(), 2);
      expect(await AppNote(text: 'free').save(), isNotNull);
    });

    test('private: a class the app has too is the app\'s', () async {
      final FluentSpace pack = FluentSpace('pack', private: true);
      await FluentDb.init([packGroup()]);
      await pack.init([packGroup()]);
      await PackNote(text: 'x').save();
      expect(await pack.count<PackNote>(), 0);
      expect(await FluentDb.count<PackNote>(space: FluentSpace.app), 1);
    });

    test('a call before init of the space names it', () async {
      FluentSpace('pack');
      await expectLater(PackNote(text: 'x').save(), throwsA(isA<FluentException>()));
    });
  });

  group('names', () {
    test('only package names', () {
      for (final String bad in ['', 'Pack', '1pack', 'a-b', 'a/b', '../x', 'a b']) {
        expect(() => FluentSpace(bad), fails(FluentErrorCode.invalidDatabaseName), reason: bad);
      }
      expect(() => FluentSpace('pack', previousName: 'pack'), throwsA(isA<FluentArgumentException>()));
      FluentSpace('pack'); // the refused calls took no name
    });

    test('another package than the caller is reported (debug)', () async {
      expect(fluentCallingPackage('#0 new FluentSpace (package:fluent_sqflite/src/x.dart:1:2)\n#1 main (package:acme_analytics/src/db.dart:3:4)'), 'acme_analytics');
      expect(fluentCallingPackage('#0 a (package:fluent_sqflite_test/x.dart:1:2)\n<asynchronous suspension>\n#1 b (package:shop/main.dart:3:4)'), 'shop');
      expect(fluentCallingPackage('#0 main (file:///x/test.dart:1:2)'), isNull);
      expect(fluentCallingPackage(''), isNull);
      expect(fluentCallingPackage('*** *** ***\n#00 abs 0000007a virt 0001 _kDartIsolateSnapshotInstructions+0x1'), isNull);
    });
  });

  group('second init', () {
    test('the same databases: nothing', () async {
      await FluentDb.init([appGroup()]);
      await FluentDb.init([appGroup()]);
      expect(issues.where((i) => i.type != FluentIssueType.hint), isEmpty);
    });

    test('a plain one with other databases opens them and warns', () async {
      await FluentDb.init([appGroup()]);
      await FluentDb.init([packGroup(db: 'pack_db')]);
      await AppNote(text: 'a').save();
      await PackNote(text: 'p').save();
      expect(await FluentDb.count<PackNote>(), 1);
      expect(of(FluentIssueKind.secondInit).single.fix, contains("FluentSpace('package_name')"));
    });

    test('two plain ones at the same time: both databases open', () async {
      await Future.wait([FluentDb.init([appGroup()]), FluentDb.init([packGroup(db: 'pack_db')])]);
      await PackNote(text: 'p').save();
      await AppNote(text: 'a').save();
      expect(of(FluentIssueKind.secondInit), hasLength(1));
    });

    test('an equal database name with other providers: an error in the log, typed errors for its models', () async {
      await FluentDb.init([appGroup()]);
      await FluentDb.init([packGroup()]);
      await pumpEventQueue();
      expect(of(FluentIssueKind.secondInitRefused).single.fix, contains('FluentSpace'));
      await AppNote(text: 'a').save();
      await expectLater(PackNote(text: 'p').save(), fails(FluentErrorCode.providerNotFound, 'second init'));
      await expectLater(FluentDb.findAll<PackNote>(dbKey: mainKey), fails(FluentErrorCode.providerNotFound, 'second init'));
      // Its owner fixes it with a space.
      final FluentSpace pack = FluentSpace('pack');
      await pack.init([packGroup()]);
      await PackNote(text: 'p').save();
      expect(await pack.count<PackNote>(), 1);
    });

    test('of a space with other databases: refused', () async {
      final FluentSpace pack = FluentSpace('pack');
      await pack.init([packGroup()]);
      await pack.init([appGroup(db: 'more')]);
      await pumpEventQueue();
      expect(of(FluentIssueKind.secondInitRefused).single.fix, contains('addGroups'));
      expect(File(await fileIn('pack/more.db')).existsSync(), isFalse);
      await expectLater(AppNote(text: 'x').save(), throwsA(isA<FluentException>()));
    });
  });

  test('a relation to a model of another place fails init with the way out', () async {
    await FluentDb.init([appGroup()]);
    final FluentSpace pack = FluentSpace('pack');
    await expectLater(
      pack.init([
        FluentGroup(dbKey: mainKey, providerList: [QuoteProvider()]),
      ]),
      fails(FluentErrorCode.invalidRelation, 'plain column'),
    );
    expect(pack.isOpen(), isFalse);
    await AppNote(text: 'still works').save();
  });
}
