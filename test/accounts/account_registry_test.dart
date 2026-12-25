// The account registry (dev.6 A2): records in fluent_system.db, one active account, crash-safe delete markers, short
// hashes instead of ids in logs and file names, the old telemetry file of the same name.
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' show join;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../helpers/schema_models.dart';

FluentAccountRegistry get registry => FluentAccountRegistry.instance;

Future<String> registryPath() => FluentAccountRegistry.pathOf();

/// A connection of its own to the registry file, like a background worker in another isolate.
Future<Database> otherConnection() async => openDatabase(await registryPath(), singleInstance: false);

void main() {
  setUpFluentTests();

  late FluentTestClock clock;

  setUp(() async {
    await registry.reset();
    clock = FluentTestClock();
    final String path = await registryPath();
    await FluentAccountRegistry.deleteFiles([path]);
  });

  tearDown(() async {
    clock.reset();
    FluentLifecycleHooks.deleteFile = (String path) => databaseFactory.deleteDatabase(path);
    await registry.reset();
  });

  group('ids', () {
    test('the hash is SHA-256 of the UTF-8 id (known vectors)', () {
      expect(FluentAccountIds.hash(''), 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855');
      expect(FluentAccountIds.hash('abc'), 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad');
      expect(
        FluentAccountIds.hash('abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq'),
        '248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1',
      );
    });

    test('the hash matches package:crypto around every padding edge, for non-ASCII ids and a long id', () {
      // 55 / 56 bytes: the length still fits / no longer fits in the first block; 63 / 64 / 65: block edges.
      final List<String> ids = [
        for (int n = 0; n <= 130; n++) 'x' * n,
        'Анна@почта.рф',
        '用户42',
        '🙂👩‍💻',
        'u' * 100000,
      ];
      for (final String id in ids) {
        expect(FluentAccountIds.hash(id), crypto.sha256.convert(utf8.encode(id)).toString(), reason: 'length ${id.length}');
      }
    });

    test('the short hash is the first 12 hex digits; the file name is <group>_<short>.db', () {
      expect(FluentAccountIds.short('abc'), 'ba7816bf8f01');
      expect(FluentAccountIds.fileName('user', 'abc'), 'user_ba7816bf8f01.db');
    });

    test('ids are compared exactly: case and white space make other accounts', () {
      final Set<String> shorts = {for (final String id in ['u42', 'U42', ' u42', 'u42 ']) FluentAccountIds.short(id)};
      expect(shorts, hasLength(4));
    });

    test('an empty or blank id is an invalidArgument error with a hint', () {
      for (final String id in ['', ' ', '\t\n']) {
        expect(
          () => FluentAccountIds.check(id),
          throwsA(isA<FluentArgumentException>().having((e) => e.code, 'code', FluentErrorCode.invalidArgument).having((e) => e.hint, 'hint', contains('signIn'))),
        );
      }
      FluentAccountIds.check('x'); // one character is enough
    });

    test('the label shows the short hash, the id only with showSqlArguments on', () {
      const String id = 'alice@example.com';
      expect(FluentAccountIds.label(id), 'account #${FluentAccountIds.short(id)}');
      FluentDb.setupLogging(showSqlArguments: true);
      expect(FluentAccountIds.label(id), contains(id));
    });

    test('FluentAccount.toString never shows the id', () {
      final FluentAccount a = FluentAccount(id: 'alice@example.com', state: FluentAccountState.active, createdAt: DateTime(2026), lastUsed: DateTime(2026));
      expect(a.toString(), isNot(contains('alice')));
      expect(a.toString(), contains(FluentAccountIds.short('alice@example.com')));
    });
  });

  group('records', () {
    test('the file is created by the first call, not before', () async {
      expect(File(await registryPath()).existsSync(), isFalse);
      expect(await registry.list(), isEmpty);
      expect(File(await registryPath()).existsSync(), isTrue);
    });

    test('add creates a closed record once; meta is replaced only when given', () async {
      clock.set(DateTime(2026, 1, 1, 10));
      final first = await registry.add('u1', meta: {'role': 'admin'});
      expect(first.created, isTrue);
      expect(first.account.state, FluentAccountState.closed);
      expect(first.account.meta, {'role': 'admin'});
      expect(first.account.createdAt, DateTime(2026, 1, 1, 10));
      expect(first.account.lastUsed, DateTime(2026, 1, 1, 10));
      expect(first.account.retiredAt, isNull);

      clock.advance(const Duration(hours: 1));
      final again = await registry.add('u1');
      expect(again.created, isFalse);
      expect(again.account.meta, {'role': 'admin'}, reason: 'no meta given: kept');
      expect(again.account.lastUsed, DateTime(2026, 1, 1, 10), reason: 'add does not touch');

      final replaced = await registry.add('u1', meta: {'role': 'user', 'n': 1, 'tags': ['a'], 'nested': {'x': null}});
      expect(replaced.account.meta, {'role': 'user', 'n': 1, 'tags': ['a'], 'nested': {'x': null}});
      final emptied = await registry.add('u1', meta: {});
      expect(emptied.account.meta, isEmpty);
      expect(await registry.list(), hasLength(1));
    });

    test('meta that is not JSON fails with invalidArgument and stores nothing', () async {
      await expectLater(registry.add('u1', meta: {'when': DateTime(2026)}), throwsA(isA<FluentArgumentException>()));
      expect(await registry.get('u1'), isNull);
      await registry.add('u1', meta: {'ok': true});
      await expectLater(registry.setMeta('u1', {'x': Object()}), throwsA(isA<FluentArgumentException>()));
      expect((await registry.get('u1'))!.meta, {'ok': true});
    });

    test('an empty id fails through the Future of every call', () async {
      final List<Future<Object?>> calls = [
        registry.get(''),
        registry.add(''),
        registry.activate(''),
        registry.touch(''),
        registry.setMeta('', const {}),
        registry.retire(''),
        registry.markClosed(''),
        registry.markDeleting('', const []),
        registry.remove(''),
      ];
      for (final Future<Object?> call in calls) {
        await expectLater(call, throwsA(isA<FluentArgumentException>()));
      }
    });

    test('unknown ids: get is null, changes report false', () async {
      expect(await registry.get('nobody'), isNull);
      expect(await registry.activate('nobody'), isNull);
      expect(await registry.touch('nobody'), isFalse);
      expect(await registry.setMeta('nobody', const {}), isFalse);
      expect(await registry.retire('nobody'), isFalse);
      expect(await registry.markClosed('nobody'), isFalse);
      expect(await registry.markDeleting('nobody', const ['x.db']), isFalse);
      expect(await registry.remove('nobody'), isFalse);
      expect(await registry.list(), isEmpty);
    });

    test('list: most recently used first, then by id', () async {
      clock.set(DateTime(2026));
      await registry.add('b');
      await registry.add('a');
      clock.advance(const Duration(minutes: 1));
      await registry.add('c');
      expect([for (final a in await registry.list()) a.id], ['c', 'a', 'b']);
      clock.advance(const Duration(minutes: 1));
      expect(await registry.touch('b'), isTrue);
      expect([for (final a in await registry.list()) a.id], ['b', 'c', 'a']);
    });

    test('one account active: activate switches, deactivate clears, unknown or deleting does nothing', () async {
      expect(await registry.activeId(), isNull);
      await registry.add('a');
      await registry.add('b');
      clock.set(DateTime(2026, 2));
      final a = await registry.activate('a');
      expect(a!.state, FluentAccountState.active);
      expect(a.lastUsed, DateTime(2026, 2));
      expect(await registry.activeId(), 'a');

      await registry.activate('b');
      expect(await registry.activeId(), 'b');
      expect((await registry.get('a'))!.state, FluentAccountState.closed);

      expect(await registry.activate('b'), isNotNull, reason: 'again: stays active');
      expect([for (final x in await registry.list()) if (x.state == FluentAccountState.active) x.id], ['b']);

      await registry.markDeleting('a', const []);
      final deleting = await registry.activate('a');
      expect(deleting!.state, FluentAccountState.deleting);
      expect(await registry.activeId(), 'b', reason: 'an account being deleted is not activated');

      expect(await registry.deactivate(), 'b');
      expect(await registry.activeId(), isNull);
      expect((await registry.get('b'))!.state, FluentAccountState.closed);
      expect(await registry.deactivate(), isNull);
    });

    test('the file itself refuses a second active account (another writer cannot break it)', () async {
      await registry.add('a');
      await registry.add('b');
      await registry.activate('a');
      await registry.closeFile();
      final Database other = await otherConnection();
      try {
        await expectLater(
          other.update(FluentAccountRegistry.table.quotedIdentifier, {'"state"': 'active'}, where: '"id" = ?', whereArgs: ['b']),
          throwsA(isA<DatabaseException>()),
        );
      } finally {
        await other.close();
      }
    });

    test('retire: from active or closed, with the time; activate takes it back; markClosed ends it', () async {
      await registry.add('a');
      await registry.activate('a');
      clock.set(DateTime(2026, 3));
      expect(await registry.retire('a'), isTrue);
      final retired = (await registry.get('a'))!;
      expect(retired.state, FluentAccountState.retired);
      expect(retired.retiredAt, DateTime(2026, 3));
      expect(await registry.activeId(), isNull, reason: 'a retired account is not active');

      final back = await registry.activate('a');
      expect(back!.state, FluentAccountState.active);
      expect(back.retiredAt, isNull);

      await registry.retire('a');
      expect(await registry.markClosed('a'), isTrue);
      final closed = (await registry.get('a'))!;
      expect(closed.state, FluentAccountState.closed);
      expect(closed.retiredAt, isNull);
    });

    test('kept sign-outs: retired and closed for the app, told apart by keptIds; activate and a plain close end them', () async {
      for (final String id in ['a', 'b', 'c']) {
        await registry.add(id);
      }
      expect(await registry.keptIds(), isA<({Set<String> draining, Set<String> signedOut})>().having((k) => [...k.draining, ...k.signedOut], 'ids', isEmpty));
      await registry.retire('a', keep: true);
      await registry.markClosed('b', signedOut: true);
      await registry.retire('c');
      expect([for (final String id in ['a', 'b', 'c']) (await registry.get(id))!.state], [FluentAccountState.retired, FluentAccountState.closed, FluentAccountState.retired]);
      expect((await registry.get('b', isOpen: (_) => true))!.state, FluentAccountState.open);
      final ({Set<String> draining, Set<String> signedOut}) kept = await registry.keptIds();
      expect(kept.draining, {'a'});
      expect(kept.signedOut, {'b'});
      await registry.activate('b');
      await registry.markClosed('a');
      final ({Set<String> draining, Set<String> signedOut}) none = await registry.keptIds();
      expect([...none.draining, ...none.signedOut], isEmpty);
    });

    test('an account being deleted cannot be retired or closed again', () async {
      await registry.add('a');
      await registry.markDeleting('a', const ['a.db']);
      expect(await registry.retire('a'), isFalse);
      expect(await registry.markClosed('a'), isFalse);
      expect((await registry.get('a'))!.state, FluentAccountState.deleting);
    });

    test('open is reported from isOpen, only for closed records', () async {
      await registry.add('a');
      await registry.add('b');
      await registry.add('c');
      await registry.activate('a');
      await registry.retire('c');
      bool isOpen(String id) => true;
      final Map<String, FluentAccountState> states = {for (final x in await registry.list(isOpen: isOpen)) x.id: x.state};
      expect(states, {'a': FluentAccountState.active, 'b': FluentAccountState.open, 'c': FluentAccountState.retired});
      expect((await registry.get('b', isOpen: (id) => false))!.state, FluentAccountState.closed);
      expect((await registry.get('b'))!.state, FluentAccountState.closed);
    });

    test('records survive closing the file (a restart)', () async {
      clock.set(DateTime(2026, 4));
      await registry.add('a', meta: {'role': 'admin'});
      await registry.activate('a');
      await registry.reset();
      expect(registry.isOpen, isFalse);
      final a = (await registry.get('a'))!;
      expect(a.state, FluentAccountState.active);
      expect(a.meta, {'role': 'admin'});
      expect(a.lastUsed, DateTime(2026, 4));
      expect(await registry.activeId(), 'a');
    });

    test('a state written by a newer version reads as closed', () async {
      await registry.add('a');
      await registry.closeFile();
      final Database other = await otherConnection();
      await other.update(FluentAccountRegistry.table.quotedIdentifier, {'"state"': 'paused'}, where: '"id" = ?', whereArgs: ['a']);
      await other.close();
      expect((await registry.get('a'))!.state, FluentAccountState.closed);
    });

    test('a short hash shared with another known id is refused, nothing stored', () async {
      await registry.add('a');
      await registry.closeFile();
      // Simulate a collision: a record under another id that holds the short hash of 'b'.
      final Database other = await otherConnection();
      await other.insert(FluentAccountRegistry.table.quotedIdentifier, {
        '"id"': 'not-b',
        '"hash"': FluentAccountIds.short('b'),
        '"state"': 'closed',
        '"created_at"': 0,
        '"last_used"': 0,
      });
      await other.close();
      await expectLater(registry.add('b'), throwsA(isA<FluentArgumentException>().having((e) => e.message, 'message', isNot(contains('"b"')))));
      expect(await registry.get('b'), isNull);
    });
  });

  group('file lifetime and concurrency', () {
    test('the file closes after 30 s without calls and opens again on the next call', () async {
      await registry.add('a');
      expect(registry.isOpen, isTrue);
      clock.advance(const Duration(seconds: 29));
      await pumpEventQueue();
      expect(registry.isOpen, isTrue, reason: 'not idle long enough');
      await registry.touch('a'); // a call starts the idle time again
      clock.advance(const Duration(seconds: 29));
      await pumpEventQueue();
      expect(registry.isOpen, isTrue);
      clock.advance(const Duration(seconds: 2));
      await registry.closeFile().timeout(const Duration(seconds: 5)); // waits for the idle close queued before it
      expect(registry.isOpen, isFalse);
      expect((await registry.get('a'))!.id, 'a');
      expect(registry.isOpen, isTrue);
    });

    test('calls of one isolate run in call order', () async {
      final List<Future<Object?>> calls = [
        for (int i = 0; i < 20; i++) registry.add('u$i'),
        for (int i = 0; i < 20; i++) registry.activate('u$i'),
        registry.retire('u3'),
        registry.activate('u7'),
      ];
      await Future.wait(calls);
      expect(await registry.activeId(), 'u7', reason: 'the last activate wins');
      expect((await registry.get('u3'))!.state, FluentAccountState.retired);
      expect(await registry.list(), hasLength(20));
    });

    test('a failed call does not stop the calls after it', () async {
      final Future<Object?> bad = registry.add('a', meta: {'x': Object()});
      final Future<Object?> good = registry.add('b');
      await expectLater(bad, throwsA(isA<FluentArgumentException>()));
      expect((await good as ({FluentAccount account, bool created})).created, isTrue);
      expect([for (final FluentAccount a in await registry.list()) a.id], ['b'], reason: 'the failed call left nothing behind');
    });

    test('the connection waits for another writer (a background worker) like every connection: short native wait, the long one in Dart', () async {
      // The long wait is FluentBusyWait's loop (test/db/busy_wait_test.dart); the native busy_timeout stays short so a
      // holder in the same process can commit (Android, the FFI isolate).
      expect(await registry.busyTimeout(), FluentBusyWait.nativeTimeout.inMilliseconds);
      await registry.reset();
      expect(await registry.busyTimeout(), FluentBusyWait.nativeTimeout.inMilliseconds, reason: 'set again on every open');
    });

    group('a damaged file', () {
      List<File> aside(String path) => [
        for (final FileSystemEntity f in File(path).parent.listSync()) if (f is File && RegExp(r'\.corrupt-\d+$').hasMatch(f.path)) f, // without side files
      ];

      test('is set aside as it was, a new list is made, reported once', () async {
        final File file = File(await registryPath());
        await file.writeAsString('not a database at all, but the user data of someone');
        final List<FluentIssue> issues = [];
        final StreamSubscription<FluentIssue> sub = FluentDb.onIssue().listen(issues.add);
        expect(await registry.list(), isEmpty);
        await registry.add('a');
        expect((await registry.get('a'))!.id, 'a');
        await pumpEventQueue();
        await sub.cancel();
        expect(issues.where((i) => i.kind == FluentIssueKind.accountsRecreated), hasLength(1));
        expect(aside(file.path).single.readAsStringSync(), startsWith('not a database'));
        await registry.remove('a');
        expect(await registry.deleteIfEmpty(), isTrue);
        expect(file.parent.listSync().where((f) => f.path.contains('.corrupt-')), isEmpty, reason: 'it holds user ids');
      });

      test('behind the first page: the call that meets it goes on with a new list', () async {
        for (int i = 0; i < 300; i++) {
          await registry.add('user $i', meta: {'name': 'x' * 100});
        }
        await registry.closeFile();
        final String path = await registryPath();
        File(path).openSync(mode: FileMode.append)
          ..setPositionSync(4096)
          ..writeFromSync(List.filled(File(path).lengthSync() - 4096, 7))
          ..closeSync();
        expect((await registry.add('a')).created, isTrue);
        expect(await registry.list(), hasLength(1));
        expect(aside(path), hasLength(1));
      });

      test('a background worker fails and leaves it to the app', () async {
        final File file = File(await registryPath());
        await file.writeAsString('not a database at all, but the user data of someone');
        FluentLifecycleHooks.workerMode = true;
        addTearDown(() => FluentLifecycleHooks.workerMode = false);
        await expectLater(registry.list(), throwsA(isA<FluentException>().having((e) => e.code, 'code', FluentErrorCode.databaseCorrupt)));
        expect(await file.readAsString(), startsWith('not a database'));
        expect(registry.isOpen, isFalse);
      });
    });

    test('a newer layout version is used as it is (its extra columns are kept)', () async {
      final Database other = await otherConnection();
      await other.execute(
        'CREATE TABLE "__fluent_accounts" ("id" TEXT NOT NULL PRIMARY KEY, "hash" TEXT NOT NULL UNIQUE, "meta" TEXT, '
        '"state" TEXT NOT NULL, "created_at" INTEGER NOT NULL, "last_used" INTEGER NOT NULL, "retired_at" INTEGER, '
        '"delete_files" TEXT, "future" TEXT)',
      );
      await other.execute('PRAGMA user_version = 7');
      await other.close();
      await registry.add('a');
      expect((await registry.get('a'))!.id, 'a');
    });
  });

  group('deletes', () {
    Future<String> makeDb(String name) async {
      final String path = join(await getDatabasesPath(), name);
      final Database db = await openDatabase(path, singleInstance: false);
      await db.execute('CREATE TABLE t (x)');
      await db.close();
      for (final String side in ['-wal', '-shm', '-journal']) {
        File('$path$side').writeAsStringSync('side file');
      }
      return path;
    }

    test('markDeleting stores the files first; a crash before remove is finished at the next start', () async {
      await registry.add('a');
      await registry.activate('a');
      final String main = await makeDb(FluentAccountIds.fileName('user', 'a'));
      final String extra = await makeDb(FluentAccountIds.fileName('notes', 'a'));
      expect(await registry.markDeleting('a', [main, extra]), isTrue);
      expect(await registry.activeId(), isNull, reason: 'an account being deleted is not active');

      // One file deleted, then the app is killed.
      expect(await FluentAccountRegistry.deleteFiles([main]), isEmpty);
      await registry.reset();

      // Next start: the mark and both files are still known.
      final List<FluentPendingDelete> pending = await registry.pendingDeletes();
      expect(pending, hasLength(1));
      expect(pending.single.account.id, 'a');
      expect(pending.single.account.state, FluentAccountState.deleting);
      expect(pending.single.files, [main, extra]);
      expect(await FluentAccountRegistry.deleteFiles(pending.single.files), isEmpty, reason: 'deleting a missing file is no error');
      for (final String f in [extra, '$extra-wal', '$extra-shm', '$extra-journal']) {
        expect(File(f).existsSync(), isFalse, reason: f);
      }
      expect(await registry.remove('a'), isTrue);
      expect(await registry.pendingDeletes(), isEmpty);
      expect(await registry.get('a'), isNull);
    });

    test('a second mark keeps the files of the first, without duplicates', () async {
      await registry.add('a');
      await registry.markDeleting('a', ['x.db', 'y.db']);
      await registry.markDeleting('a', ['y.db', 'z.db']);
      expect((await registry.pendingDeletes()).single.files, ['x.db', 'y.db', 'z.db']);
    });

    test('only accounts being deleted are pending, oldest first', () async {
      clock.set(DateTime(2026, 5));
      await registry.add('new');
      await registry.add('old');
      await registry.add('kept');
      await registry.touch('new');
      clock.advance(const Duration(days: 1));
      await registry.touch('new');
      await registry.markDeleting('new', const []);
      await registry.markDeleting('old', const []);
      expect([for (final p in await registry.pendingDeletes()) p.account.id], ['old', 'new']);
    });

    test('deleteFiles tries every file: a failing delete call is followed by a direct delete of each file', () async {
      final String failing = await makeDb('failing.db');
      final String free = await makeDb('free.db');
      FluentLifecycleHooks.deleteFile = (String path) async {
        if (path == failing) throw const FileSystemException('locked');
        await databaseFactory.deleteDatabase(path);
      };
      expect(await FluentAccountRegistry.deleteFiles([failing, free]), isEmpty);
      for (final String db in [failing, free]) {
        for (final String f in [db, '$db-wal', '$db-shm', '$db-journal']) {
          expect(File(f).existsSync(), isFalse, reason: f);
        }
      }
    });

    test('deleteFiles reports a file that cannot be removed', () async {
      // Something that is no file stays where the database file is expected: it cannot be deleted as a file.
      final String path = join(await getDatabasesPath(), 'stuck.db');
      Directory(join(path, 'inner')).createSync(recursive: true);
      FluentLifecycleHooks.deleteFile = (String path) async {};
      expect(await FluentAccountRegistry.deleteFiles([path]), [path]);
      Directory(path).deleteSync(recursive: true);
    });
  });

  group('the old telemetry file of the same name', () {
    Future<void> writeLegacyFile() async {
      final Database db = await openDatabase(await registryPath(), singleInstance: false);
      await db.execute('CREATE TABLE stats (shape TEXT, cost REAL)');
      await db.close();
    }

    test('a file without the account table is deleted', () async {
      await writeLegacyFile();
      expect(await registry.deleteLegacyFile(), isTrue);
      expect(File(await registryPath()).existsSync(), isFalse);
      expect(await registry.deleteLegacyFile(), isFalse, reason: 'nothing left to delete');
    });

    test('a file that holds accounts is kept, open or closed', () async {
      await registry.add('a');
      expect(await registry.deleteLegacyFile(), isFalse, reason: 'open');
      await registry.closeFile();
      expect(await registry.deleteLegacyFile(), isFalse, reason: 'closed, holds accounts');
      expect((await registry.get('a'))!.id, 'a');
    });

    test('FluentDb.init deletes the old file but keeps the registry', () async {
      Future<void> initOnce() async {
        final DynamicProvider p = DynamicProvider('reg_items', () => [FluentDbColumn.primary()]);
        await FluentDb.init([FluentGroup(dbKey: FluentDbKey('reg_app'), providerList: [p])]);
        // The clean-up runs in the background after init; the registry's queue is behind it once it started.
        for (int i = 0; i < 100 && File(await registryPath()).existsSync(); i++) {
          await registry.closeFile();
          await pumpEventQueue();
        }
        await FluentDb.close();
        FluentDbInternals.reset();
      }

      await writeLegacyFile();
      await initOnce();
      expect(File(await registryPath()).existsSync(), isFalse, reason: 'the old telemetry file is gone');

      await registry.add('a');
      await registry.closeFile();
      await initOnce();
      expect((await registry.get('a'))!.id, 'a', reason: 'the registry survives init');
    });
  });

  test('no account id in any log record, issue or error of the registry', () async {
    const String id = 'alice@example.com';
    final List<String> texts = [];
    FluentDb.setupLogging(
      enabled: true,
      level: FluentLogLevel.debug,
      console: false,
      onRecord: (r) => texts.add('${r.message} ${r.hint} ${r.context} ${r.error}'),
    );
    final StreamSubscription<FluentIssue> issues = FluentLog.issues.listen((i) => texts.add('${i.title} ${i.details} ${i.fix}'));
    try {
      await registry.add(id, meta: {'role': 'admin'});
      await registry.activate(id);
      await registry.touch(id);
      await registry.retire(id);
      await registry.markDeleting(id, const ['a.db']);
      await registry.list();
      await registry.remove(id);
      await expectLater(registry.add(id, meta: {'x': Object()}), throwsA(isA<FluentArgumentException>()));
    } finally {
      await issues.cancel();
    }
    expect(texts, isNotEmpty, reason: 'the registry logs at debug level');
    expect(texts.where((t) => t.contains('alice')), isEmpty);
  });
}

