// The read pool opens behind init / openDatabase / restart: the start does not wait for it, the first reads use the
// main connection, and closing, restarting or deleting right after the start stays clean.
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../helpers/query_counter.dart';
import '../helpers/schema_models.dart';

void main() {
  setUpFluentTests();

  int counter = 0;
  late String name;
  late DynamicProvider items;
  QueryCounter? queries;

  setUp(() async {
    await FluentDb.close();
    FluentDbInternals.reset();
    name = 'pool_start_${counter++}';
    FluentLifecycleHooks.platformDeletesDamaged = false; // no read-only check open before the writable one (Android)
    items = DynamicProvider('items', () => [FluentDbColumn.text('t')]);
  });

  tearDown(() async {
    await FluentDb.close();
    FluentDbInternals.reset();
    FluentLifecycleHooks.platformDeletesDamaged = null;
    queries?.uninstall();
    queries = null;
    await databaseFactory.deleteDatabase('${await getDatabasesPath()}/$name.db');
  });

  FluentGroup group({FluentJournalMode journalMode = FluentJournalMode.wal, bool readOnly = false, int readers = 2}) => FluentGroup(
    dbKey: FluentDbKey(name),
    providerList: [items],
    readOnly: readOnly,
    config: FluentDbConfig(readConnections: readers, journalMode: journalMode),
  );

  int pool() => FluentEngine().readConnectionCount(name);

  test('init returns before the pool is open; reads and writes work meanwhile, then the pool is attached', () async {
    await FluentDb.init([group()]);
    expect(pool(), 0, reason: 'init does not wait for it');
    await items.save(items.row({'t': 'a'}));
    expect(await items.count(), 1);
    await FluentDbInternals.readersSettled();
    expect(pool(), 2);
    expect(await items.count(), 1);
  });

  test('restart and openDatabase open the pool behind the caller too', () async {
    await FluentDb.init([group()]);
    await FluentDbInternals.readersSettled();
    await FluentDb.restart();
    await FluentDbInternals.readersSettled();
    expect(pool(), 2);
    await FluentDbInternals.closeDatabase(FluentDbKey(name));
    expect(pool(), 0);
    await FluentDbInternals.openDatabase(group());
    await FluentDbInternals.readersSettled();
    expect(pool(), 2);
  });

  test('a close, a restart and a delete right after the start leave no connection open', () async {
    final List<FluentIssue> issues = [];
    final StreamSubscription<FluentIssue> listener = FluentLog.issues.listen(issues.add);
    addTearDown(listener.cancel);
    final QueryCounter q = queries = await QueryCounter.install();
    int closed = 0;
    q.answer = (String method, Object? arguments) {
      if (method == 'closeDatabase') closed++;
      return null;
    };
    await FluentDb.init([group()]);
    await FluentDb.close();
    expect(closed, q.opened.length, reason: 'every opened connection was closed');
    await FluentDb.init([group()]);
    await FluentDb.restart();
    await FluentDb.restart();
    await FluentDbInternals.readersSettled();
    expect(pool(), 2, reason: 'a warm-up a restart cut off does not switch the pool off');
    await FluentDb.close();
    expect(closed, q.opened.length);
    await FluentDb.init([group()]);
    await items.save(items.row({'t': 'a'}));
    await FluentDb.deleteDatabases(); // deletes the file and opens it again
    expect(await items.count(), 0);
    await FluentDbInternals.readersSettled();
    expect(pool(), 2);
    await FluentDb.close();
    expect(closed, q.opened.length);
    await pumpEventQueue();
    expect(issues.where((FluentIssue i) => i.kind == FluentIssueKind.readPoolFallback), isEmpty, reason: 'a close is no pool problem');
  });

  test('the warm-up does not wait for the main connection: a transaction open right after init holds nothing up', () async {
    await FluentDb.init([group()]);
    final Completer<void> entered = Completer<void>();
    final Completer<void> release = Completer<void>();
    final Future<void> held = FluentDb.transaction(() async {
      await items.save(items.row({'t': 'in'}));
      entered.complete();
      await release.future;
    }, dbKey: FluentDbKey(name));
    await entered.future.timeout(const Duration(seconds: 5));
    await FluentDbInternals.readersSettled().timeout(const Duration(seconds: 5));
    expect(pool(), 2);
    release.complete();
    await held.timeout(const Duration(seconds: 5));
  });

  test('a database that is not in WAL mode opens no second connection', () async {
    final QueryCounter q = queries = await QueryCounter.install();
    await FluentDb.init([group(journalMode: FluentJournalMode.delete)]);
    await FluentDbInternals.readersSettled();
    expect(q.opened, hasLength(1));
    expect(pool(), 0);
  });

  test('a read-only group looks at the journal mode of the file on its first reader, then closes it', () async {
    await FluentDb.init([group(journalMode: FluentJournalMode.delete)]);
    await items.save(items.row({'t': 'a'}));
    await FluentDb.close();
    FluentDbInternals.reset();
    final QueryCounter q = queries = await QueryCounter.install();
    int closed = 0;
    q.answer = (String method, Object? arguments) {
      if (method == 'closeDatabase') closed++;
      return null;
    };
    await FluentDb.init([group(journalMode: FluentJournalMode.delete, readOnly: true)]);
    await FluentDbInternals.readersSettled();
    expect(q.opened, hasLength(2));
    expect(closed, 1);
    expect(pool(), 0);
    expect(await items.count(), 1);
  });

  test('a read-only group of a WAL file gets its pool', () async {
    await FluentDb.init([group()]);
    await FluentDb.close();
    FluentDbInternals.reset();
    await FluentDb.init([group(readOnly: true)]);
    await FluentDbInternals.readersSettled();
    expect(pool(), 2);
  });
}
