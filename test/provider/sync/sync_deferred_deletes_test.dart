// dev.8.4 (audit H3): a deletion a worker received waits for the app; until then the row may come back (a later page or
// pull, watchRemote, a push the server accepted). The app must then keep the row: only deletions the server still means
// are applied.
@Timeout(Duration(seconds: 30))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common/sqflite.dart' show Database, OpenDatabaseOptions, databaseFactory;

import 'sync_todo_models.dart';

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late FluentDbKey key;
  late String path;
  late TodoProvider todos;

  setUp(() async {
    db = FluentTestDb(persistent: true);
    db.clock.set(DateTime.utc(2026, 12, 9, 12));
    todos = TodoProvider();
    await db.open([todos]);
    path = todos.db.path;
    key = FluentDbKey(db.name);
  });

  tearDown(() => db.close());

  FluentRoute route(List<FluentPullResult<Todo>> pages, {bool push = true}) {
    int page = 0;
    return FluentRoute.state<Todo>(
      onPush: push ? (b) async => const FluentPushResult.accepted() : null,
      onPull: (q) async => page < pages.length ? pages[page++] : const FluentPullResult(),
      window: hold,
    );
  }

  /// The app has synced rows 1..[n] and is closed.
  Future<void> appHas(int n) async {
    final FluentAutoSync sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], stableFor: Duration.zero, routes: [route([FluentPullResult(items: [for (int i = 1; i <= n; i++) Todo(id: i, title: 'old')])])]));
    await sync.syncNow();
    await sync.stop();
    await FluentDb.close();
  }

  Future<void> worker(List<FluentPullResult<Todo>> pages) async {
    final FluentSyncRunReport r = await FluentDb.runSync(() => FluentSyncSetup(groups: [FluentGroup(dbKey: key, providerList: [TodoProvider()])], routes: [route(pages)]));
    expect(r.errors, isEmpty);
  }

  Future<List<Object?>> deferred() async {
    final Database raw = await databaseFactory.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
    try {
      return [for (final r in await raw.rawQuery('SELECT key FROM __fluent_deferred_deletes ORDER BY key')) r['key']];
    } finally {
      await raw.close();
    }
  }

  /// The app opens, starts auto sync (which applies what the worker kept) and answers with its rows.
  Future<List<String>> appStarts({Future<void> Function()? before}) async {
    todos = TodoProvider();
    await FluentDb.init([FluentGroup(dbKey: key, providerList: [todos])]);
    await before?.call();
    final FluentAutoSync sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], stableFor: Duration.zero, routes: [route(const [])]));
    await sync.syncNow();
    await sync.stop();
    return [for (final Todo t in await todos.findAll()) '${t.id}:${t.title}'];
  }

  test('a deletion that still stands is applied by the app', () async {
    await appHas(3);
    await worker([const FluentPullResult(deletedKeys: [2])]);
    expect(await deferred(), ['2']);
    expect(await appStarts(), ['1:old', '3:old']);
    expect(await deferred(), isEmpty);
  });

  test('a later page or a later run of the worker brings the row back: it stays', () async {
    await appHas(3);
    await worker([const FluentPullResult(deletedKeys: [1, 2], hasMore: true, cursor: 'b'), FluentPullResult(items: [Todo(id: 1, title: 'again')])]);
    expect(await deferred(), ['2']);
    await worker([FluentPullResult(items: [Todo(id: 2, title: 'again')])]);
    expect(await deferred(), isEmpty);
    expect(await appStarts(), ['1:again', '2:again', '3:old']);
  });

  test('one page with the row and its deletion: the deletion counts, as in the app', () async {
    await appHas(1);
    await worker([FluentPullResult(items: [Todo(id: 1, title: 'x')], deletedKeys: const [1])]);
    expect(await deferred(), ['1']);
    expect(await appStarts(), isEmpty);
  });

  test('a pull of the app (syncWithServer) before auto sync starts brings the row back: it stays', () async {
    await appHas(2);
    await worker([const FluentPullResult(deletedKeys: [1, 2])]);
    expect(
      await appStarts(before: () async {
        await todos.syncWithServer(strategy: FluentSyncStrategy.pull, onPull: (q) async => FluentPullResult(items: [Todo(id: 1, title: 'again')]));
      }),
      ['1:again'],
    );
  });

  for (final (String name, FluentConflictPolicy<Todo> policy) in [
    ('keepLocal', const FluentConflictPolicy<Todo>.keepLocal()),
    ('keepServer', const FluentConflictPolicy<Todo>.keepServer()),
    ('merge', FluentConflictPolicy<Todo>.merge((l, r) async => Todo(id: l.id, title: '${l.title}+${r.title}'))),
  ]) {
    test('the row comes back over a local change ($name): it stays', () async {
      await appHas(1);
      await worker([const FluentPullResult(deletedKeys: [1])]);
      final List<String> rows = await appStarts(before: () async {
        await todos.save(Todo(id: 1, title: 'mine'));
        await todos.syncWithServer(strategy: FluentSyncStrategy.pull, conflicts: policy, onPull: (q) async => FluentPullResult(items: [Todo(id: 1, title: 'srv')]));
        expect(await deferred(), isEmpty);
      });
      expect(rows, [{'keepLocal': '1:mine', 'keepServer': '1:srv', 'merge': '1:mine+srv'}[name]]);
    });
  }

  test('the server accepted a local change of the row: it exists there again and stays; a refused one goes', () async {
    await appHas(2);
    await worker([const FluentPullResult(deletedKeys: [1, 2])]);
    final List<String> rows = await appStarts(before: () async {
      await todos.saveAll([Todo(id: 1, title: 'mine'), Todo(id: 2, title: 'mine')]);
      await todos.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (b) async => const FluentPushResult.accepted(rejected: [2]));
      expect(await deferred(), ['2']);
    });
    expect(rows, contains('1:mine'));
    expect(await deferred(), isEmpty);
  });

  test('more keys than one statement binds', () async {
    await appHas(3);
    await worker([FluentPullResult(deletedKeys: [for (int i = 2; i <= 2500; i++) i])]);
    expect(await deferred(), hasLength(2499));
    expect(await appStarts(before: () async {
      await todos.syncWithServer(strategy: FluentSyncStrategy.pull, onPull: (q) async => FluentPullResult(items: [for (int i = 3; i <= 2400; i++) Todo(id: i, title: 'n')]));
    }), hasLength(2399)); // 1 and 3..2400
    expect(await deferred(), isEmpty);
  });
}
