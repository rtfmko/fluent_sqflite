// dev.8.4 (audit L4): the idempotency key of a row's change must not repeat for another change. After a restore of an
// older copy of the file the versions count again from there: the same row reaches the same version with other values,
// and a server that drops repeated keys would drop the new change. A random mark, set by the write itself, tells them
// apart; a change that is in both copies keeps its key (it is the same change).
@Timeout(Duration(seconds: 30))
library;

import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/old_sqlite.dart';
import '../../helpers/query_counter.dart';
import 'sync_todo_models.dart';

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late TodoProvider todos;

  Future<void> open({bool persistent = false}) async {
    db = FluentTestDb(persistent: persistent);
    todos = TodoProvider();
    await db.open([todos]);
  }

  tearDown(() => db.close());

  Future<Map<Object, String>> keys() async {
    final FluentSyncBatch<Todo> b = await todos.pendingSyncBatch();
    return {for (final Todo t in [...b.changed, ...b.deleted]) t.id!: b.idempotencyKey(t)!};
  }

  Future<List<Object?>> marks() async => [for (final r in await todos.db.rawQuery('SELECT sync_mark FROM todos ORDER BY id')) r['sync_mark']];

  Future<void> pushAll() => todos.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (b) async => const FluentPushResult.accepted());

  test('every local write gives its rows a new mark: insert, update, updateWhere; the key is stable between tries', () async {
    await open();
    await todos.saveAll([Todo(id: 1, title: 'a'), Todo(id: 2, title: 'b')]);
    final Map<Object, String> inserted = await keys();
    expect(await keys(), inserted);
    expect((await marks()).toSet(), hasLength(2));
    await todos.save(Todo(id: 1, title: 'c'));
    final Map<Object, String> updated = await keys();
    expect(updated[1], isNot(inserted[1]));
    expect(updated[2], inserted[2], reason: 'the other row did not change');
    await todos.updateWhere(const FluentFilter('id > 0'), {'title': 'x'});
    expect((await marks()).toSet(), hasLength(2), reason: 'a mark per row, not per statement');
    expect((await marks()).every((m) => m is int && m >= 0), isTrue);
    expect((await keys()).values.toSet().intersection({...inserted.values, ...updated.values}), isEmpty);
  });

  test('a row of the server has no mark until it changes here; a push does not change it', () async {
    await open();
    await todos.syncWithServer(strategy: FluentSyncStrategy.pull, onPull: (q) async => FluentPullResult(items: [Todo(id: 1, title: 'srv')]));
    expect(await marks(), [null]);
    await todos.save(Todo(id: 1, title: 'mine'));
    final List<Object?> mark = await marks();
    expect(mark, [isA<int>()]);
    await pushAll();
    expect(await marks(), mark);
  });

  test('a waiting change made before the column existed keeps its key; the next change of the row gets a mark', () async {
    await open();
    await todos.save(Todo(id: 1, title: 'a'));
    await todos.db.execute('UPDATE todos SET sync_mark = NULL');
    expect((await keys())[1], endsWith(':todos:1:1'));
    await todos.save(Todo(id: 1, title: 'b'));
    expect((await keys())[1], matches(RegExp(r':todos:1:2:\d+$')));
  });

  test('a table of dev.8.3 gets the column in place: no rebuild, rows, versions and keys stay', () async {
    await open(persistent: true);
    await todos.save(Todo(id: 1, title: 'a'));
    final String path = todos.db.path;
    final FluentDbKey key = FluentDbKey(db.name);
    await dropColumn(todos.db, 'todos', 'sync_mark');
    await editSchemaSnapshot(todos.db, (s) {
      s.remove('fingerprint');
      (s['columns'] as Map<String, dynamic>).remove('sync_mark');
    });
    await FluentDb.close();
    final QueryCounter counter = await QueryCounter.install();
    addTearDown(counter.uninstall);
    todos = TodoProvider();
    await FluentDb.init([FluentGroup(dbKey: key, providerList: [todos])]);
    expect(todos.db.path, path);
    expect(counter.statements.where((s) => s.contains('ALTER TABLE') || s.contains('CREATE TABLE "')), [contains('ADD COLUMN "sync_mark"')]);
    expect((await keys())[1], endsWith(':todos:1:1'));
  });

  test('an older copy of the file put back: the same version with other values has another key', () async {
    await open(persistent: true);
    final FluentDbKey key = FluentDbKey(db.name);
    Future<void> reopen() {
      todos = TodoProvider();
      return FluentDb.init([FluentGroup(dbKey: key, providerList: [todos])]);
    }

    await todos.saveAll([Todo(id: 1, title: 'a'), Todo(id: 2, title: 'waits')]);
    final String path = todos.db.path;
    final String copy = '$path.copy';
    await FluentDb.backup(copy);
    final String waiting = (await keys())[2]!;
    await todos.save(Todo(id: 1, title: 'before the restore'));
    final String before = (await keys())[1]!;
    await pushAll();
    await FluentDb.close();
    for (final String end in ['', '-wal', '-shm']) {
      if (File('$path$end').existsSync()) File('$path$end').deleteSync();
    }
    File(copy).renameSync(path);
    await reopen();
    expect((await keys())[2], waiting, reason: 'the same change as the one the server got: it is dropped there, not stored twice');
    await todos.save(Todo(id: 1, title: 'after the restore'));
    final String after = (await keys())[1]!;
    String version(String k) => k.split(':')[3];
    expect(version(after), version(before));
    expect(after, isNot(before));
  });

  test('models, findMaps and field updates do not see the mark; an ordinary save sends the same statements', () async {
    final QueryCounter counter = await QueryCounter.install();
    addTearDown(counter.uninstall);
    await open();
    await todos.save(Todo(id: 1, title: 'a'));
    await todos.save(Todo(id: 1, title: 'b'));
    expect((await todos.findMaps()).single.keys, ['id', 'title']);
    await expectLater(todos.updateWhere(const FluentFilter('id = 1'), {'sync_mark': 1}), throwsA(isA<FluentArgumentException>()));
    counter.reset();
    counter.batchStatements.clear();
    await todos.save(Todo(id: 1, title: 'c'));
    expect([...counter.statements, ...counter.batchStatements].where((s) => s.contains('sync_mark')), hasLength(1), reason: 'set by the UPDATE of the row itself');
  });

  for (final String name in ['sync_mark', 'Sync_Mark']) {
    test('a model with a column "$name" of its own: a clear error, nothing is created; another name for the mark works', () async {
      db = FluentTestDb();
      await expectLater(
        db.open([OwnMarkProvider(name)]),
        throwsA(isA<FluentConfigException>().having((e) => e.message, 'message', contains('"$name" of "own_marks"')).having((e) => e.hint, 'hint', contains('syncMarkColumn'))),
      );
      await db.close();
      db = FluentTestDb();
      final OwnMarkProvider p = OwnMarkProvider(name, mark: 'fluent_mark');
      await db.open([p]);
      await p.save(OwnMark(name, id: 1, value: 'mine'));
      expect((await p.findById(1))!.value, 'mine');
      expect((await p.db.rawQuery('SELECT fluent_mark FROM own_marks')).single['fluent_mark'], isA<int>());
    });
  }
}

/// Has a column of its own called [name].
class OwnMark extends FluentStorable {
  OwnMark(this.name, {this.id, this.value = ''});

  final String name;
  final int? id;
  final String value;

  @override
  List<FluentDbColumn> get tableSchema => [FluentDbColumn.text(name)];

  @override
  Map<String, dynamic> buildJson() => {'id': id, name: value};
}

class OwnMarkProvider extends FluentProvider<OwnMark> with FluentSyncable<OwnMark> {
  OwnMarkProvider(this.name, {this.mark = 'sync_mark'});

  final String name;
  final String mark;

  @override
  String get syncMarkColumn => mark;

  @override
  String get tableName => 'own_marks';

  @override
  OwnMark get modelSample => OwnMark(name);

  @override
  OwnMark fromJson(Map<String, dynamic> json) => OwnMark(name, id: json['id'] as int?, value: json[name] as String);
}
