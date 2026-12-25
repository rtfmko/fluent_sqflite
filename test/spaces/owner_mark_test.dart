// The owner mark: every writable database file says whose it is. Files made before the mark open as they are and get
// it; a file of another space is refused before anything in it changes.
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../helpers/platform.dart';
import 'space_models.dart';

/// Opens `<dir>/pack/<file>.db` for the space [space] (`''`: the app) in an isolate of its own; answers `ok` or the error code.
Future<String> _openIn(String dir, String file, String space) => Isolate.run(() async {
  sqfliteFfiInit();
  databaseFactoryOrNull = databaseFactoryFfiNoIsolate;
  FluentDb.setupLogging(enabled: false);
  final bool isApp = space.isEmpty;
  final FluentSpace s = isApp ? FluentSpace.app : FluentSpace(space);
  try {
    await s.init([isApp ? appGroup(db: file, directory: '$dir/pack', reset: true) : packGroup(db: file, directory: dir, reset: true)]);
    await (isApp ? s.save(AppNote(text: 'app')) : s.save(PackNote(text: 'pack')));
    return 'ok';
  } on FluentException catch (e) {
    return e.code.name;
  } finally {
    await s.close();
  }
});

void main() {
  setUpFluentTests();
  useFfiOnPlatform();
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

  final Matcher foreign = throwsA(isA<FluentConfigException>().having((e) => e.code, 'code', FluentErrorCode.foreignDatabase));

  test('new files carry their space, also account files', () async {
    final FluentSpace pack = FluentSpace('pack');
    await FluentDb.init([appGroup()]);
    await pack.init([packGroup(), FluentGroup.account(name: 'user', providers: [FolderProvider.new, DocProvider.new])]);
    await pack.signIn('u1');
    final String account = Directory(await fileIn('pack')).listSync().map((f) => f.path).firstWhere((p) => p.contains('user_') && p.endsWith('.db'));
    await restartApp();
    expect(await ownerOf(await fileIn('main.db')), '');
    expect(await ownerOf(await fileIn('pack/main.db')), 'pack');
    expect(await ownerOf(account), 'pack');
  });

  test('a file without a mark keeps its data and relations, gets the mark, and is not migrated', () async {
    FluentGroup group() => FluentGroup(dbKey: mainKey, providerList: [FolderProvider(), DocProvider()]);
    await FluentDb.init([group()]);
    await Folder(name: 'f', docs: [Doc(title: 'a')]).save();
    await restartApp();
    final String path = await fileIn('main.db');
    Future<List<Object?>> state() => onFile(path, (db) async => [
      await db.rawQuery("SELECT name, sql FROM sqlite_master WHERE name <> '__fluent_owner' ORDER BY name"),
      await db.rawQuery('SELECT * FROM __fluent_schema_history'),
      await db.rawQuery('SELECT * FROM folders'),
      await db.rawQuery('SELECT * FROM docs'),
      await db.rawQuery('PRAGMA user_version'),
    ]);
    await onFile(path, (db) => db.execute('DROP TABLE __fluent_owner')); // a file of 2.0.0-dev.8.3
    final List<Object?> before = await state();
    await FluentDb.init([group()]);
    expect((await FluentDb.findFirst<Folder>())!.docs!.single.title, 'a');
    await restartApp();
    expect(await ownerOf(path), '');
    expect('${await state()}', '$before');
    expect(issues.where((i) => i.kind == FluentIssueKind.unknownFile), isEmpty);
  });

  for (final bool reset in [false, true]) {
    test('a file of another space is refused and left byte for byte (resetOnSchemaError: $reset)', () async {
      final FluentSpace pack = FluentSpace('pack');
      await pack.init([packGroup()]);
      await PackNote(text: 'mine').save();
      await restartApp();
      final File file = File(await fileIn('pack/main.db'));
      final List<int> before = file.readAsBytesSync();
      await expectLater(FluentDb.init([appGroup(directory: 'pack', reset: reset)]), foreign);
      expect(FluentDb.isOpen(), isFalse);
      expect(file.readAsBytesSync(), before);
      expect(File('${file.path}-wal').existsSync() && File('${file.path}-wal').lengthSync() > 0, isFalse);
      final FluentSpace again = FluentSpace('pack');
      await again.init([packGroup()]);
      expect((await again.findAll<PackNote>()).single.text, 'mine');
    });
  }

  test('a file another space has open is refused and goes on working there', () async {
    final FluentSpace pack = FluentSpace('pack');
    await pack.init([packGroup()]);
    await expectLater(FluentDb.init([appGroup(directory: 'pack', reset: true)]), foreign);
    await PackNote(text: 'works').save();
    expect(await pack.count<PackNote>(), 1);
  });

  test('two spaces after one new file at once: one gets it', () async {
    final FluentSpace a = FluentSpace('pack_a');
    final FluentSpace b = FluentSpace('pack_b');
    // A shared absolute folder would be the only way to one file; each space keeps its own subfolder there.
    final String dir = await fileIn('shared');
    await Future.wait([a.init([packGroup(directory: dir)]), b.init([packGroup(directory: dir)])]);
    await a.save(PackNote(text: 'a'));
    expect(await b.count<PackNote>(), 0);
    expect(File('$dir/pack_a/main.db').existsSync(), isTrue);
    expect(File('$dir/pack_b/main.db').existsSync(), isTrue);
  });

  test('two isolates after one new file at once: one owner; the same owner opens it from both', () async {
    final String dir = await fileIn('isolates');
    for (int round = 0; round < 4; round++) {
      final List<String> r = await Future.wait([_openIn(dir, 'race$round', ''), _openIn(dir, 'race$round', 'pack')]).timeout(const Duration(seconds: 15));
      expect(r, unorderedEquals(['ok', 'foreignDatabase']), reason: 'round $round');
      final String path = '$dir/pack/race$round.db';
      expect(await ownerOf(path), r.first == 'ok' ? '' : 'pack');
      expect(await onFile(path, (db) => db.rawQuery('SELECT text FROM notes')), [
        {'text': r.first == 'ok' ? 'app' : 'pack'},
      ]);
      expect(await Future.wait([_openIn(dir, 'same$round', 'pack'), _openIn(dir, 'same$round', 'pack')]).timeout(const Duration(seconds: 15)), ['ok', 'ok']);
      expect(await onFile('$dir/pack/same$round.db', (db) => db.rawQuery('SELECT count(*) AS n FROM notes')), [
        {'n': 2},
      ]);
    }
  });

  test('a read-only file is not marked; one of another space is refused too', () async {
    await FluentDb.init([appGroup()]);
    await AppNote(text: 'x').save();
    await restartApp();
    final String path = await fileIn('main.db');
    await onFile(path, (db) => db.execute('DROP TABLE __fluent_owner'));
    FluentGroup readOnly() => FluentGroup(dbKey: mainKey, providerList: [AppNoteProvider()], readOnly: true);
    await FluentDb.init([readOnly()]);
    expect(await FluentDb.count<AppNote>(), 1);
    await restartApp();
    expect(await ownerOf(path), isNull);
    await onFile(path, (db) async {
      await db.execute('CREATE TABLE __fluent_owner (space TEXT NOT NULL)');
      await db.execute("INSERT INTO __fluent_owner VALUES ('pack')");
    });
    await expectLater(FluentDb.init([readOnly()]), foreign);
  });

  test('a file with only strange tables opens with a warning and leaves them alone', () async {
    final String path = await fileIn('main.db');
    await onFile(path, (db) async {
      await db.execute('CREATE TABLE cats (name TEXT)');
      await db.execute("INSERT INTO cats VALUES ('Tom')");
    });
    await FluentDb.init([appGroup()]);
    await AppNote(text: 'x').save();
    expect(issues.where((i) => i.kind == FluentIssueKind.unknownFile), hasLength(1));
    await restartApp();
    expect(await onFile(path, (db) => db.rawQuery('SELECT name FROM cats')), [{'name': 'Tom'}]);
    expect(await ownerOf(path), '');
  });

  test('a file of the app before the library (its own tables among others) opens without a warning', () async {
    await onFile(await fileIn('main.db'), (db) async {
      await db.execute('CREATE TABLE cats (name TEXT)');
      await db.execute('CREATE TABLE notes (id INTEGER PRIMARY KEY, text TEXT)');
      await db.execute("INSERT INTO notes VALUES (1, 'old')");
    });
    await FluentDb.init([appGroup()]);
    expect((await FluentDb.findAll<AppNote>()).single.text, 'old');
    expect(issues.where((i) => i.kind == FluentIssueKind.unknownFile), isEmpty);
  });
}
