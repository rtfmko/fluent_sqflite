// Files of rows (`keepFile` / `fileOf` / `onUpload`): the copy next to the database, the file before its row, once on the
// server whatever happens to the answer, what a missing or refused file does, edits and deletions meanwhile.
@Timeout(Duration(seconds: 30))
library;

import 'dart:async';
import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' show getDatabasesPath;

import '../../helpers/query_counter.dart';
import 'files_models.dart';

Matcher failsWith(FluentErrorCode code) => throwsA(isA<FluentException>().having((e) => e.code, 'code', code));

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late Pics pics;
  late FileServer server;
  late Picked picked;

  setUp(() async {
    db = FluentTestDb(persistent: true);
    pics = Pics();
    server = FileServer();
    picked = Picked();
    await db.open([pics]);
  });
  tearDown(() async {
    await db.close();
    picked.delete();
  });

  Future<FluentSyncResult<Pic>> push({int? batchSize = 500, FluentCancelToken? cancel, bool upload = true}) =>
      pics.syncWithServer(strategy: FluentSyncStrategy.push, onPush: server.push, onUpload: upload ? server.upload : null, batchSize: batchSize, cancel: cancel);

  Future<Directory> folder() async => Directory('${await getDatabasesPath()}/${db.name}.db-files');
  Future<List<String>> copies() async => (await folder()).existsSync() ? [for (final FileSystemEntity f in (await folder()).listSync()) f.path.split('/').last] : [];
  String keyOf(String ref) => ref.substring('fluent-file:'.length).split('.').first;

  group('keepFile / fileOf', () {
    test('copies the file, leaves the original alone, and gives the copy back', () async {
      final File original = picked.file('Cat.JPG');
      final String ref = await pics.keepFile(original.path);
      expect(ref, matches(RegExp(r'^fluent-file:[0-9a-f-]{36}\.jpg$')));
      expect(original.readAsStringSync(), 'content of Cat.JPG');
      original.deleteSync();
      final File? copy = await pics.fileOf(ref);
      expect(copy!.readAsStringSync(), 'content of Cat.JPG');
      expect(await copies(), hasLength(1), reason: 'no .part left');
    });

    test('an empty file, a name without an extension and a strange one work; two calls make two copies', () async {
      final Set<String> refs = {
        await pics.keepFile(picked.file('empty.txt', '').path),
        await pics.keepFile(picked.file('plain').path),
        await pics.keepFile(picked.file('a.b c').path),
        await pics.keepFile(picked.file('plain').path),
      };
      expect(refs, hasLength(4));
      expect(refs.skip(1).every((r) => RegExp(r'^fluent-file:[0-9a-f-]{36}$').hasMatch(r)), isTrue);
      expect((await pics.fileOf(refs.first))!.lengthSync(), 0);
    });

    test('no file at the path: fileMissing, nothing is kept', () async {
      await expectLater(pics.keepFile('${picked.folder.path}/none.jpg'), failsWith(FluentErrorCode.fileMissing));
      await expectLater(pics.keepFile(picked.folder.path), failsWith(FluentErrorCode.fileMissing));
      expect((await folder()).existsSync(), isFalse);
    });

    test('fileOf answers null for anything that is no file of this database', () async {
      final String ref = await pics.keepFile(picked.file('a.jpg').path);
      for (final String? other in [null, '', 'https://x/y.jpg', 'fluent-file:', 'fluent-file:../../x.db', '$ref/../x', '${ref}x' * 2, ' $ref', 'fluent-file:00000000-0000-4000-8000-000000000000.jpg']) {
        expect(await pics.fileOf(other), isNull, reason: '$other');
      }
    });

    test('works inside a transaction; a rollback leaves a copy without a record, which goes later', () async {
      late String kept, lost;
      await FluentDb.transaction(() async {
        kept = await pics.keepFile(picked.file('a.jpg').path);
        await pics.save(Pic(id: 1, title: 'a', photo: kept));
      });
      await expectLater(
        FluentDb.transaction(() async {
          lost = await pics.keepFile(picked.file('b.jpg').path);
          throw const FormatException('no');
        }),
        throwsFormatException,
      );
      expect((await push()).files, 1);
      await pics.save(Pic(id: 2, title: 'b', photo: lost));
      final FluentSyncResult<Pic> r = await push();
      expect((r.isSuccess, r.rejected, server.files.length), (true, 1, 1));
    });

    test('a database in memory keeps files too, and they are gone after the close', () async {
      final FluentTestDb memory = FluentTestDb();
      final Pics p = Pics();
      await memory.open([p]);
      final File copy = (await p.fileOf(await p.keepFile(picked.file('a.jpg').path)))!;
      expect(copy.existsSync(), isTrue);
      await memory.close();
      expect(copy.parent.existsSync(), isFalse);
    });

    test('a database without files pays nothing: no table, no folder, no statement', () async {
      await pics.save(Pic(id: 1, title: 'a'));
      final QueryCounter counter = await QueryCounter.install();
      try {
        await pics.purgeFiles();
        await pics.fileOf('https://x');
        await push();
        expect([for (final String s in [...counter.statements, ...counter.batchStatements]) if (s.contains('__fluent_files')) s], isEmpty);
      } finally {
        counter.uninstall();
      }
      expect((await folder()).existsSync(), isFalse);
    });

    test('FluentDb.keepFile / fileOf are the same calls', () async {
      final String ref = await FluentDb.keepFile<Pic>(picked.file('a.jpg').path);
      expect((await FluentDb.fileOf<Pic>(ref))!.path, (await pics.fileOf(ref))!.path);
    });
  });

  group('push', () {
    test('the file goes first, the row gets the URL, once each; the copy still shows', () async {
      final String ref = await pics.keepFile(picked.file('a.jpg').path);
      await pics.save(Pic(id: 1, title: 'a', photo: ref));
      final FluentSyncResult<Pic> r = await push();
      final String url = FileServer.urlOf(keyOf(ref));
      expect((r.isSuccess, r.pushed, r.files, r.rejected), (true, 1, 1, 0));
      expect(server.log, ['file', 'row 1']);
      expect(server.files.values, ['content of a.jpg']);
      expect(server.rows[1]!.photo, url);
      expect((await pics.findById(1))!.photo, url);
      expect((await pics.fileOf(url))!.readAsStringSync(), 'content of a.jpg');
      expect(await pics.pendingChanges(), 0);
      expect((await push()).files, 0);
      expect(server.log, ['file', 'row 1']);
    });

    test('several files of one row, in a JSON list too, keep the list readable', () async {
      final List<String> refs = [for (final String n in ['a', 'b', 'c']) await pics.keepFile(picked.file('$n.jpg').path)];
      await pics.save(Pic(id: 1, title: 'a', photo: refs[0], album: [refs[1], 'https://old', refs[2], refs[1]]));
      expect((await push()).files, 3);
      final List<String> urls = [for (final String r in refs) FileServer.urlOf(keyOf(r))];
      final Pic stored = (await pics.findById(1))!;
      expect(stored.photo, urls[0]);
      expect(stored.album, [urls[1], 'https://old', urls[2], urls[1]]);
      expect(server.rows[1]!.album, stored.album);
    });

    test('rows without files go first; each other row right after its own', () async {
      await pics.save(Pic(id: 1, title: 'a', photo: await pics.keepFile(picked.file('a').path)));
      await pics.save(Pic(id: 2, title: 'b'));
      await pics.save(Pic(id: 3, title: 'c', photo: await pics.keepFile(picked.file('c').path)));
      await pics.save(Pic(id: 4, title: 'd'));
      for (final int? size in [1, null]) {
        server.log.clear();
        await push(batchSize: size);
        if (size == 1) {
          expect(server.log, ['row 2', 'row 4', 'file', 'row 1', 'file', 'row 3']);
        } else {
          expect(server.log, isEmpty);
        }
      }
    });

    test('batches full of rows with files do not hide the rows behind them', () async {
      for (int i = 1; i <= 6; i++) {
        await pics.save(Pic(id: i, title: '$i', photo: i <= 5 ? await pics.keepFile(picked.file('$i').path) : null));
      }
      final FluentSyncResult<Pic> r = await push(batchSize: 2);
      expect((r.pushed, r.files, server.log.first), (6, 5, 'row 6'));
      expect(await pics.pendingChanges(), 0);
    });

    test('a watch shows the URL after the sync; the row is not sent twice for it', () async {
      final String ref = await pics.keepFile(picked.file('a').path);
      await pics.save(Pic(id: 1, title: 'a', photo: ref));
      final List<String?> seen = [];
      final StreamSubscription<Pic?> watch = pics.watchById(1).listen((p) => seen.add(p?.photo));
      await db.settle();
      await push();
      await db.settle();
      await watch.cancel();
      expect((seen.first, seen.last), (ref, FileServer.urlOf(keyOf(ref))));
      expect(await pics.pendingChanges(), 0);
    });

    test('without onUpload the row waits and the sync says why; the others go', () async {
      await pics.save(Pic(id: 1, title: 'a', photo: await pics.keepFile(picked.file('a').path)));
      await pics.save(Pic(id: 2, title: 'b'));
      final FluentSyncResult<Pic> r = await push(upload: false);
      expect((r.isSuccess, r.pushed, server.log.single), (false, 1, 'row 2'));
      expect((r.error! as FluentException).hint, contains('onUpload'));
      expect(await pics.pendingChanges(), 1);
      expect((await push()).pushed, 1);
    });

    test('an onUpload that returns nothing usable fails, and the row does not go with it', () async {
      final String ref = await pics.keepFile(picked.file('a').path);
      await pics.save(Pic(id: 1, title: 'a', photo: ref));
      for (final String answer in ['', '  ', ref]) {
        final FluentSyncResult<Pic> r = await pics.syncWithServer(strategy: FluentSyncStrategy.push, onPush: server.push, onUpload: (_) async => answer);
        expect((r.isSuccess, r.pushed), (false, 0), reason: '"$answer"');
      }
      expect((await pics.findById(1))!.photo, ref);
    });
  });

  group('offline, lost answers, restarts', () {
    test('kept offline, killed and started again: file and row arrive once', () async {
      db.network.offline();
      final String ref = await pics.keepFile(picked.file('a').path);
      await pics.save(Pic(id: 1, title: 'a', photo: ref));
      final FluentSyncResult<Pic> r = await push();
      expect((r.isSuccess, r.files, server.uploads.length), (false, 0, 0));
      picked.file('a').deleteSync(); // the system cleans the picker's cache
      await db.restart([pics = Pics()]);
      expect((await pics.fileOf((await pics.findById(1))!.photo))!.readAsStringSync(), 'content of a');
      db.network.online();
      expect((await push()).pushed, 1);
      expect((server.files.length, server.rows[1]!.photo), (1, FileServer.urlOf(keyOf(ref))));
    });

    test('the answer to the file is lost: sent again with the same key, stored once', () async {
      final String ref = await pics.keepFile(picked.file('a').path);
      await pics.save(Pic(id: 1, title: 'a', photo: ref));
      db.network.loseAnswers(calls: 1);
      expect((await push()).isSuccess, isFalse);
      expect(server.rows, isEmpty);
      await db.restart([pics = Pics()]);
      expect((await push()).isSuccess, isTrue);
      expect(server.uploads, [keyOf(ref), keyOf(ref)]);
      expect((server.files.length, server.applied.length, server.repeats), (1, 1, 0));
    });

    test('the answer to the row is lost: the file does not go again, the row does with the same key', () async {
      await pics.save(Pic(id: 1, title: 'a', photo: await pics.keepFile(picked.file('a').path)));
      final FluentSyncResult<Pic> r = await pics.syncWithServer(
        strategy: FluentSyncStrategy.push,
        onUpload: server.upload,
        onPush: (b) async {
          await server.push(b);
          throw const SocketException('lost');
        },
      );
      expect((r.isSuccess, r.files), (false, 1));
      expect((await push()).isSuccess, isTrue);
      expect((server.uploads.length, server.applied.length, server.repeats), (1, 1, 1));
    });

    test('a cancel in the middle of a file: the late answer is still used', () async {
      final String ref = await pics.keepFile(picked.file('a').path);
      await pics.save(Pic(id: 1, title: 'a', photo: ref));
      final Completer<void> started = Completer<void>(), answer = Completer<void>();
      server.onFile = (_) {
        started.complete();
        return answer.future;
      };
      final FluentCancelToken cancel = FluentCancelToken();
      final Future<FluentSyncResult<Pic>> running = push(cancel: cancel);
      await started.future;
      cancel.cancel();
      expect((await running).isCancelled, isTrue);
      final Future<FluentSyncResult<Pic>> next = push(); // joins the upload that still runs
      await Future<void>.delayed(const Duration(milliseconds: 30));
      server.onFile = null;
      answer.complete();
      expect((await next).pushed, 1);
      expect(server.uploads, [keyOf(ref)]);
    });
  });

  group('files that cannot go', () {
    test('missing, cut or grown copy: the row is refused with the reason, the others go', () async {
      final List<String> refs = [for (int i = 0; i < 3; i++) await pics.keepFile(picked.file('$i').path)];
      for (int i = 0; i < 3; i++) {
        await pics.save(Pic(id: i + 1, title: '$i', photo: refs[i]));
      }
      await pics.save(Pic(id: 9, title: 'ok', photo: await pics.keepFile(picked.file('ok').path)));
      (await pics.fileOf(refs[0]))!.deleteSync();
      (await pics.fileOf(refs[1]))!.writeAsStringSync('cut');
      (await pics.fileOf(refs[2]))!.writeAsStringSync('much more than there was before');
      final FluentSyncResult<Pic> r = await push();
      expect((r.isSuccess, r.pushed, r.rejected, r.files), (true, 1, 3, 1));
      final List<FluentRejectedChange<Pic>> refused = await pics.rejectedChanges();
      expect(refused.map((c) => c.reason), everyElement(contains('is not on this device')));
      expect(refused.map((c) => c.isNew), everyElement(isTrue));
      expect((await push()).rejected, 0, reason: 'not tried again by itself');
      await pics.save(Pic(id: 1, title: '0', photo: await pics.keepFile(picked.file('new').path)));
      await pics.save(Pic(id: 2, title: '1'));
      expect((await push()).pushed, 2);
      expect(await pics.rejectedChanges(), hasLength(1));
    });

    test('a refused row that is deleted tells the server nothing', () async {
      final String ref = await pics.keepFile(picked.file('a').path);
      await pics.save(Pic(id: 1, title: 'a', photo: ref));
      (await pics.fileOf(ref))!.deleteSync();
      await push();
      await pics.trash.deleteForever((await pics.findById(1))!);
      await push();
      expect((server.rows.length, server.deleted.length), (0, 0));
    });

    test('413: refused; retryRejected sends it again', () async {
      await pics.save(Pic(id: 1, title: 'a', photo: await pics.keepFile(picked.file('a').path)));
      server.onFile = (_) async => throw FluentSyncException('too big', statusCode: 413);
      final FluentSyncResult<Pic> r = await push();
      expect((r.isSuccess, r.rejected), (true, 1));
      expect((await pics.rejectedChanges()).single.reason, contains('too big'));
      server.onFile = null;
      expect(await pics.retryRejected(), 1);
      expect((await push()).pushed, 1);
    });

    test('401, 429 and no network end the sync at the first file; nothing is refused', () async {
      for (int i = 1; i <= 3; i++) {
        await pics.save(Pic(id: i, title: '$i', photo: await pics.keepFile(picked.file('$i').path)));
      }
      for (final Object error in [FluentSyncException('who?', statusCode: 401), FluentSyncException('slow', statusCode: 429), const SocketException('gone')]) {
        int asked = 0;
        server.onFile = (_) async {
          asked++;
          throw error;
        };
        final FluentSyncResult<Pic> r = await push();
        expect((r.isSuccess, asked, r.rejected), (false, 1, 0), reason: '$error');
      }
      expect(await pics.pendingChanges(), 3);
    });

    test('one file the server always fails on does not hold the others or the pull', () async {
      final String bad = await pics.keepFile(picked.file('bad').path);
      await pics.save(Pic(id: 1, title: 'bad', photo: bad));
      await pics.save(Pic(id: 2, title: 'good', photo: await pics.keepFile(picked.file('good').path)));
      server.onFile = (f) async => f.key == keyOf(bad) ? throw FluentSyncException('oops', statusCode: 500) : null;
      int pulls = 0;
      final FluentSyncResult<Pic> r = await pics.syncWithServer(
        onPush: server.push,
        onUpload: server.upload,
        onPull: (_) async {
          pulls++;
          return FluentPullResult(items: [Pic(id: 7, title: 'pulled')]);
        },
      );
      expect((r.isSuccess, r.pushed, r.pulled, pulls), (false, 1, 1, 1));
      expect((r.error! as FluentSyncException).statusCode, 500);
      expect((r.rejected, await pics.pendingChanges()), (0, 1));
    });

    test('a server that is down is asked three times, not for every file; the failed ones go last next time', () async {
      final List<String> refs = [];
      for (int i = 1; i <= 5; i++) {
        refs.add(await pics.keepFile(picked.file('$i').path));
        await pics.save(Pic(id: i, title: '$i', photo: refs.last));
      }
      final List<String> asked = [];
      server.onFile = (f) async {
        asked.add(f.key);
        if (refs.take(3).map(keyOf).contains(f.key)) throw FluentSyncException('down', statusCode: 503);
      };
      expect((await push()).pushed, 0);
      expect(asked, refs.take(3).map(keyOf));
      asked.clear();
      expect((await push()).pushed, 2);
      expect(asked.take(2), refs.skip(3).map(keyOf));
    });
  });

  group('edits and deletions while the file waits or goes', () {
    test('deleted before it left: neither file nor row nor deletion is sent', () async {
      await pics.save(Pic(id: 1, title: 'a', photo: await pics.keepFile(picked.file('a').path)));
      await pics.withTrash.findById(1).then((p) => pics.trash.deleteForever(p!));
      await push();
      expect((server.log.length, server.deleted.length), (0, 0));
    });

    test('in the trash: sent without its file; restored: the file goes', () async {
      await pics.save(Pic(id: 1, title: 'a'));
      await push();
      final Pic p = Pic(id: 1, title: 'a', photo: await pics.keepFile(picked.file('a').path));
      await pics.save(p);
      await pics.delete(p);
      await push();
      expect((server.uploads.length, server.deleted.single), (0, 1));
      await pics.trash.restore(p);
      expect((await push()).files, 1);
      expect(server.rows[1]!.photo, startsWith('https://'));
    });

    test('replaced before it left: only the new file goes', () async {
      await pics.save(Pic(id: 1, title: 'a', photo: await pics.keepFile(picked.file('old').path)));
      await pics.save(Pic(id: 1, title: 'a', photo: await pics.keepFile(picked.file('new').path)));
      await push();
      expect(server.files.values, ['content of new']);
    });

    test('edited while its file goes: the edit and the URL are both kept', () async {
      final String ref = await pics.keepFile(picked.file('a').path);
      await pics.save(Pic(id: 1, title: 'a', photo: ref));
      server.onFile = (_) async => pics.save(Pic(id: 1, title: 'edited', photo: ref));
      await push();
      expect((server.rows[1]!.title, server.rows[1]!.photo), ('edited', FileServer.urlOf(keyOf(ref))));
      expect(await pics.pendingChanges(), 0);
    });

    test('replaced while the old one goes, also when the old one is refused: the new one goes next time', () async {
      for (final int? status in [null, 413]) {
        server.files.clear();
        await pics.save(Pic(id: 1, title: 'a', photo: await pics.keepFile(picked.file('old').path)));
        final String next = await pics.keepFile(picked.file('new').path);
        server.onFile = (_) async {
          await pics.save(Pic(id: 1, title: 'a', photo: next));
          if (status != null) throw FluentSyncException('no', statusCode: status);
        };
        final FluentSyncResult<Pic> r = await push();
        expect((r.pushed, r.rejected, await pics.pendingChanges()), (0, 0, 1), reason: '$status');
        server.onFile = null;
        expect((await push()).pushed, 1);
        expect(server.rows[1]!.photo, FileServer.urlOf(keyOf(next)));
      }
    });

    test('deleted for good while its file goes: the row is not sent', () async {
      final Pic p = Pic(id: 1, title: 'a', photo: await pics.keepFile(picked.file('a').path));
      await pics.save(p);
      server.onFile = (_) async => pics.trash.deleteForever(p);
      final FluentSyncResult<Pic> r = await push();
      expect((r.isSuccess, r.pushed, server.log.single), (true, 0, 'file'));
    });

    test('an old model saved again after the sync brings the URL back, without a second upload', () async {
      final Pic old = Pic(id: 1, title: 'a', photo: await pics.keepFile(picked.file('a').path));
      await pics.save(old);
      await push();
      await pics.save(old);
      final FluentSyncResult<Pic> r = await push();
      expect((r.pushed, r.files, server.uploads.length), (1, 0, 1));
      expect((await pics.findById(1))!.photo, startsWith('https://'));
    });

    test('the same file in two rows is sent once', () async {
      final String ref = await pics.keepFile(picked.file('a').path);
      await pics.saveAll([Pic(id: 1, title: 'a', photo: ref), Pic(id: 2, title: 'b', photo: ref)]);
      expect((await push()).files, 1);
      expect(server.rows[1]!.photo, server.rows[2]!.photo);
    });
  });

  group('clean-up', () {
    Future<void> days(int n) async {
      for (int i = 0; i < n; i++) {
        db.clock.advance(const Duration(days: 1, minutes: 1));
        await db.restart([pics = Pics()]);
        await pics.purgeFiles();
      }
    }

    test('a copy the server has goes after a day or two; its name is remembered for an old model', () async {
      final Pic old = Pic(id: 1, title: 'a', photo: await pics.keepFile(picked.file('a').path));
      await pics.save(old);
      await push();
      await pics.purgeFiles();
      expect(await copies(), hasLength(1));
      await days(3);
      expect(await copies(), isEmpty);
      expect(await pics.fileOf((await pics.findById(1))!.photo), isNull);
      await pics.save(old);
      expect(((await push()).pushed, server.uploads.length), (1, 1));
      await days(1);
      db.clock.advance(const Duration(days: 91));
      await days(1);
      expect(await FluentDb.rawQuery<Pic>('SELECT * FROM __fluent_files'), isEmpty);
    });

    test('a copy of an unsent row stays however long it waits; it goes days after the row does', () async {
      await pics.save(Pic(id: 1, title: 'a', photo: await pics.keepFile(picked.file('a').path)));
      await days(40);
      expect(await copies(), hasLength(1));
      await pics.trash.deleteForever((await pics.findById(1))!);
      await days(1);
      expect(await copies(), hasLength(1), reason: 'seen free for the first time: an undo may bring the row back');
      await days(2);
      expect(await copies(), isEmpty);
    });

    test('a row that comes back in time keeps its file', () async {
      final Pic p = Pic(id: 1, title: 'a', photo: await pics.keepFile(picked.file('a').path));
      await pics.save(p);
      await days(1);
      await pics.trash.deleteForever(p);
      await days(1);
      await pics.save(p);
      await days(3);
      expect(await copies(), hasLength(1));
      expect((await push()).files, 1);
    });

    test('a file of a form that is still open is never taken in the same run', () async {
      final String ref = await pics.keepFile(picked.file('a').path);
      for (int i = 0; i < 4; i++) {
        db.clock.advance(const Duration(days: 2));
        await pics.purgeFiles();
      }
      await pics.save(Pic(id: 1, title: 'a', photo: ref));
      expect((await push()).files, 1);
    });

    test('never saved: gone after a restart and some days; files without a record too', () async {
      await pics.keepFile(picked.file('a').path);
      File('${(await folder()).path}/stray.part').writeAsStringSync('x');
      await days(3);
      expect(await copies(), isEmpty);
      expect(picked.folder.listSync(), hasLength(1), reason: 'the original is the user\'s');
    });

    test('names in a table no provider knows keep the file', () async {
      final String ref = await pics.keepFile(picked.file('a').path);
      await FluentDb.execute<Pic>('CREATE TABLE notes_of_plugin (x BLOB, "odd name" TEXT)');
      await FluentDb.execute<Pic>('INSERT INTO notes_of_plugin VALUES (?, ?)', arguments: [null, 'see $ref, please']);
      await days(4);
      expect(await copies(), hasLength(1));
    });

    test('clear drops the files at once, inside a transaction after its commit', () async {
      await pics.save(Pic(id: 1, title: 'a', photo: await pics.keepFile(picked.file('a').path)));
      await FluentDb.clear();
      expect(await copies(), isEmpty);
      await pics.save(Pic(id: 1, title: 'a', photo: await pics.keepFile(picked.file('a').path)));
      await FluentDb.transaction(() async {
        await FluentDb.clear();
        expect(await copies(), hasLength(1));
      });
      await db.settle();
      expect(await copies(), isEmpty);
    });

    test('deleteDatabases takes the folder with the file', () async {
      await pics.keepFile(picked.file('a').path);
      await FluentDb.deleteDatabases(reopen: false);
      expect((await folder()).existsSync(), isFalse);
    });
  });
}
