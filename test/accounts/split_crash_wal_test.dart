// dev.8.2 audit L1: `signIn(fresh: true)` renames the files of a retired account. A crash between two of the renames must
// never separate a -wal from its main file: the commits that are only in the -wal would be lost. Every state such a crash
// can leave (also the ones of versions that moved the side files first) is finished at the next start.
@Timeout(Duration(seconds: 30))
library;

import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'sign_out_drain_test.dart' show Api, Order, OrderProvider, TodoProvider, fileOf;

void main() {
  setUpFluentTests();

  late Api api;
  FluentAutoSync? sync;
  final String key = FluentAccountIds.drainKey('a', 1);

  Future<void> init() async {
    await FluentDb.init(
      [FluentGroup.account(name: 'user', providers: [OrderProvider.new, TodoProvider.new])],
      accounts: const FluentAccountsConfig(startAccount: FluentStartAccount.none),
    );
    sync = await FluentDb.autoSync(
      () => FluentSyncSetup(
        groups: const [],
        routes: const [],
        accountRoutes: (a) => [
          FluentRoute.event<Order>('status', when: (o, n) => n != null && o?.status != n.status, send: api.sender('status'), window: FluentWindow.immediate),
        ],
        stableFor: Duration.zero,
      ),
    );
  }

  Future<void> stop() async {
    await sync?.stop();
    sync = null;
    await FluentDb.close();
    FluentDbInternals.reset();
  }

  setUp(() async {
    api = Api()..down = true;
    await FluentAccountRegistry.instance.reset();
  });

  tearDown(() async {
    await stop();
    await FluentAccountRegistry.instance.reset();
    for (final FileSystemEntity f in Directory(await getDatabasesPath()).listSync()) {
      if (f is File) f.deleteSync();
    }
  });

  /// Leaves the closed file of the retired account 'a' with order 1 in the main file and order 2 only in its -wal, as a
  /// crash does. Returns its path.
  Future<String> crashedWithWal() async {
    await init();
    await FluentDb.signIn('a');
    await Order(id: 1, status: 'new').save();
    await sync!.syncNow();
    await FluentDb.signOut(); // retired: one unsent change
    await stop();
    final String path = await fileOf('a');
    final Database raw = await databaseFactory.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
    await raw.rawQuery('PRAGMA journal_mode = WAL');
    await raw.rawQuery('PRAGMA wal_autocheckpoint = 0');
    await raw.rawInsert('INSERT INTO orders (id, status) VALUES (2, ?)', ['only in the wal']);
    await File(path).copy('$path.crash');
    await File('$path-wal').copy('$path-wal.crash');
    await raw.close();
    await File('$path.crash').rename(path);
    await File('$path-wal.crash').rename('$path-wal');
    return path;
  }

  Future<List<Object?>> idsOf(String path) async {
    final Database db = await databaseFactory.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
    final List<Map<String, Object?>> rows = await db.rawQuery('SELECT id FROM orders ORDER BY id');
    await db.close();
    return [for (final Map<String, Object?> r in rows) r['id']];
  }

  for (final (String label, List<String> moved, bool emptyWal) in <(String, List<String>, bool)>[
    ('before the first rename', [], false),
    ('after the main file moved', [''], false),
    ('after the main file and the -wal moved', ['', '-wal'], false),
    ('after the -wal moved (side files first, before dev.8.2)', ['-wal'], false),
    ('after the -wal moved, and something opened the main file since (an empty -wal next to it)', ['-wal'], true),
  ]) {
    test('a split interrupted $label keeps the commits in the -wal', () async {
      final String path = await crashedWithWal();
      expect(await FluentAccountRegistry.instance.beginSplit('a', key), isTrue);
      final String target = await fileOf(key);
      for (final String part in moved) {
        await File('$path$part').rename('$target$part');
      }
      if (emptyWal) await File('$path-wal').writeAsBytes(const []);

      await init(); // finishes the split
      await stop();
      expect(await idsOf(target), [1, 2]);
      expect(File(path).existsSync(), isFalse, reason: 'the user is a new account');
      expect(File('$path-wal').existsSync(), isFalse, reason: 'nothing of the old database is left at the names of the new account');
    });
  }

  test('a main file at both names: the one of the user is a new account, its -wal stays with it', () async {
    final String path = await crashedWithWal();
    expect(await FluentAccountRegistry.instance.beginSplit('a', key), isTrue);
    final String target = await fileOf(key);
    await File(path).copy(target);
    await init();
    await stop();
    expect(await idsOf(target), [1]);
    expect(await idsOf(path), [1, 2]);
  });

  test('files without a record at the names of the next key are left alone: the split takes a free key', () async {
    await init();
    await FluentDb.signIn('a');
    await Order(id: 1, status: 'new').save();
    await sync!.syncNow();
    await FluentDb.signOut();
    final File stray = File('${await fileOf(key)}-wal')..writeAsStringSync('a stale wal');
    await FluentDb.signIn('a', fresh: true);
    expect(await FluentDb.count<Order>(), 0);
    expect(stray.readAsStringSync(), 'a stale wal');
    expect(await FluentAccountRegistry.instance.drainKeysOf('a'), [FluentAccountIds.drainKey('a', 2)]);
    await stop();
    expect(await idsOf(await fileOf(FluentAccountIds.drainKey('a', 2))), [1]);
  });
}
