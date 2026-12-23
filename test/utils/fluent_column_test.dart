// Typed columns (FluentColumn, FluentOrder), the filters not / allOf / anyOf / ignoreCase / column comparison / JSON
// path, and findOne.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/diagnostics.dart';
import 'package:fluent_sqflite/fluent_sqflite.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';


class Task extends FluentStorable {
  Task({this.id, required this.title, this.done = false, this.priority = 0, this.limit = 0, this.meta = '{}', this.note});

  static const FluentColumn<int> idColumn = FluentColumn('id');
  static const FluentColumn<String> titleColumn = FluentColumn('title');
  static const FluentColumn<bool> doneColumn = FluentColumn('done');
  static const FluentColumn<int> priorityColumn = FluentColumn('priority');
  static const FluentColumn<int> limitColumn = FluentColumn('limit'); // an SQL keyword
  static const FluentColumn<String> metaColumn = FluentColumn('meta');
  static const FluentColumn<String?> noteColumn = FluentColumn('note');

  final int? id;
  final String title;
  final bool done;
  final int priority;
  final int limit;
  final String meta;
  final String? note;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title, 'done': done, 'priority': priority, 'limit': limit, 'meta': meta, 'note': note};

  static Task fromJson(Map<String, dynamic> j) => Task(
    id: j['id'] as int?,
    title: j['title'] as String,
    done: j['done'] as bool,
    priority: j['priority'] as int,
    limit: j['limit'] as int,
    meta: j['meta'] as String,
    note: j['note'] as String?,
  );
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late FluentProvider<Task> tasks;

  setUp(() async {
    tasks = FluentProvider<Task>.table('tasks', sample: Task(title: '', note: ''), fromJson: Task.fromJson);
    db = FluentTestDb();
    await db.open([tasks]);
    await tasks.saveAll([
      Task(title: 'Milk', priority: 2, limit: 1, meta: '{"tag":"home","list":[{"n":1}],"ok":true}'),
      Task(title: 'bread', done: true, priority: 1, limit: 5, meta: '{"tag":"work","list":[]}', note: 'x'),
      Task(title: 'Молоко', priority: 1, limit: 1),
    ]);
  });

  tearDown(() => db.close());

  Future<List<String>> titles(FluentFilter where, {String? orderBy = 'id'}) async => [for (final Task t in await tasks.find(where: where, orderBy: orderBy)) t.title];

  test('every operator of a column', () async {
    expect(await titles(Task.doneColumn.eq(true)), ['bread']);
    expect(await titles(Task.doneColumn.notEq(true)), ['Milk', 'Молоко']);
    expect(await titles(Task.priorityColumn.gt(1)), ['Milk']);
    expect(await titles(Task.priorityColumn.gte(1)), hasLength(3));
    expect(await titles(Task.priorityColumn.lt(2)), ['bread', 'Молоко']);
    expect(await titles(Task.priorityColumn.lte(1)), ['bread', 'Молоко']);
    expect(await titles(Task.priorityColumn.between(2, 3)), ['Milk']);
    expect(await titles(Task.titleColumn.inList(['Milk', 'bread'])), ['Milk', 'bread']);
    expect(await titles(Task.titleColumn.inList(const [])), isEmpty);
    expect(await titles(Task.titleColumn.notInList(['Milk', 'bread'])), ['Молоко']);
    expect(await titles(Task.noteColumn.isNull()), ['Milk', 'Молоко']);
    expect(await titles(Task.noteColumn.isNotNull()), ['bread']);
    expect(await titles(Task.noteColumn.eq(null)), ['Milk', 'Молоко']);
    expect(await titles(Task.titleColumn.contains('il')), ['Milk']);
    expect(await titles(Task.titleColumn.startsWith('BR')), ['bread']);
    expect(await titles(Task.titleColumn.endsWith('ad')), ['bread']);
    expect(await titles(Task.titleColumn.like('M_lk')), ['Milk']);
    expect(() => Task.noteColumn.gt(null), throwsA(isA<FluentArgumentException>()));
  });

  test('FluentOrder in find, watch and findPage', () async {
    final FluentOrder order = Task.priorityColumn.desc.then(Task.titleColumn.asc);
    expect(await titles(FluentFilter.empty, orderBy: order), ['Milk', 'bread', 'Молоко']);
    expect((await tasks.watch(orderBy: Task.idColumn.desc).first).first.title, 'Молоко');
    final FluentPage<Task> first = await tasks.findPage(orderBy: Task.priorityColumn.desc, limit: 2);
    expect(first.items.first.title, 'Milk');
    final FluentPage<Task> next = await tasks.findPage(orderBy: Task.priorityColumn.desc, limit: 2, after: first.next);
    expect([...first.items, ...next.items].map((t) => t.id).toSet(), {1, 2, 3});
    expect((await tasks.findPage(orderBy: Task.limitColumn.asc, limit: 3)).items.last.title, 'bread');
  });

  test('not, allOf, anyOf', () async {
    expect(await titles(FluentFilter.not(Task.doneColumn.eq(true))), ['Milk', 'Молоко']);
    expect(await titles(FluentFilter.not(FluentFilter.ids([1, 2]))), ['Молоко']);
    expect(await titles(FluentFilter.not(FluentFilter.empty)), isEmpty);
    expect(await titles(FluentFilter.not(Task.noteColumn.eq('x'))), isEmpty, reason: 'NULL matches neither side, as in SQL');
    expect(await titles(FluentFilter.allOf(const [])), hasLength(3));
    expect(await titles(FluentFilter.anyOf(const [])), isEmpty);
    expect(await titles(FluentFilter.allOf([Task.priorityColumn.eq(1), Task.doneColumn.eq(false)])), ['Молоко']);
    expect(await titles(FluentFilter.anyOf([Task.doneColumn.eq(true), FluentFilter.ids([1])])), ['Milk', 'bread']);
  });

  test('ignoreCase folds ASCII and hints for other alphabets', () async {
    expect(await titles(Task.titleColumn.eq('milk')), isEmpty);
    expect(await titles(Task.titleColumn.eq('MILK', ignoreCase: true)), ['Milk']);
    expect(await titles(Task.titleColumn.notEq('MILK', ignoreCase: true)), ['bread', 'Молоко']);
    expect(db.issues.where((i) => i.kind == FluentIssueKind.asciiCaseOnly), isEmpty);
    expect(await titles(Task.titleColumn.eq('молоко', ignoreCase: true)), isEmpty);
    expect(db.issues.map((i) => i.kind), contains(FluentIssueKind.asciiCaseOnly));
  });

  test('column against column, keyword names too', () async {
    expect(await titles(Task.priorityColumn.gtColumn(Task.limitColumn)), ['Milk']);
    expect(await titles(Task.priorityColumn.eqColumn(Task.limitColumn)), ['Молоко']);
    expect(await titles(Task.priorityColumn.notEqColumn(Task.limitColumn)), ['Milk', 'bread']);
    expect(await titles(Task.priorityColumn.ltColumn(Task.limitColumn)), ['bread']);
    expect(await titles(Task.priorityColumn.gteColumn(Task.limitColumn)), ['Milk', 'Молоко']);
    expect(await titles(Task.priorityColumn.lteColumn(Task.limitColumn)), ['bread', 'Молоко']);
    expect(() => FluentFilter.compareColumns('priority', '= 1 OR', 'limit'), throwsA(isA<FluentArgumentException>()));
    await expectLater(titles(FluentFilter.compareColumns('priority', '=', 'nope')), throwsA(isA<FluentException>()));
  });

  test('JSON paths', () async {
    // Android before 14 may lack the JSON functions; the error for that is covered by regressions/limits_dev82_test.
    try {
      await tasks.rawQuery("SELECT json_extract('{}', '\$.a')");
    } on FluentQueryException {
      return markTestSkipped('this SQLite has no JSON functions');
    }
    expect(await titles(Task.metaColumn.json<String>('tag').eq('home')), ['Milk']);
    expect(await titles(Task.metaColumn.json<int>('list[0].n').gt(0)), ['Milk']);
    expect(await titles(Task.metaColumn.json<bool>('ok').eq(true)), ['Milk']);
    expect(await titles(Task.metaColumn.json<String>('missing').isNull()), hasLength(3));
    for (final String bad in ['', "a') OR 1=1 --", 'a..b', 'a[x]', '.a']) {
      expect(() => FluentFilter.jsonPath('meta', bad), throwsA(isA<FluentArgumentException>()), reason: bad);
    }
  });

  test('findOne: none, one, several; one statement', () async {
    expect(await tasks.findOne(Task.titleColumn.eq('nothing')), isNull);
    expect((await tasks.findOne(Task.titleColumn.eq('Milk')))?.priority, 2);
    expect((await FluentDb.findOne<Task>(Task.doneColumn.eq(true)))?.title, 'bread');
    await expectLater(tasks.findOne(Task.priorityColumn.eq(1)), throwsA(isA<FluentQueryException>().having((e) => e.code, 'code', FluentErrorCode.invalidArgument)));
  });
}
