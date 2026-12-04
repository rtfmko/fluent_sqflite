// Mutation-driven tests of deleting related rows: soft-delete cascades and restore with two owners, chunked cascades,
// the tables a hard delete tells about (events), polymorphic clean-up.
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

// --- Two soft-deletable owners of the same child table ----------------------------------------------------------------

class Proj extends FluentStorable with FluentRelations, FluentSoftDeletable {
  Proj({this.id, this.name = '', this.tasks});

  int? id;
  String name;
  List<Task>? tasks;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};

  @override
  List<FluentRelation> get relations => [FluentRelation.many<Proj, Task>('tasks', (p) => p.tasks)];
}

class Team extends FluentStorable with FluentRelations, FluentSoftDeletable {
  Team({this.id, this.name = '', this.tasks});

  int? id;
  String name;
  List<Task>? tasks;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};

  @override
  List<FluentRelation> get relations => [FluentRelation.many<Team, Task>('tasks', (t) => t.tasks)];
}

class Task extends FluentStorable with FluentSoftDeletable {
  Task({this.id, this.title = ''});

  int? id;
  String title;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title};
}

class ProjProvider extends FluentProvider<Proj> {
  @override
  String get tableName => 'projs';

  @override
  Proj get modelSample => Proj();

  @override
  Proj fromCacheJson(Map<String, dynamic> json) => Proj(id: json['id'] as int?, name: json['name'] as String? ?? '', tasks: (json['tasks'] as List?)?.cast<Task>());
}

class TeamProvider extends FluentProvider<Team> {
  @override
  String get tableName => 'teams';

  @override
  Team get modelSample => Team();

  @override
  Team fromCacheJson(Map<String, dynamic> json) => Team(id: json['id'] as int?, name: json['name'] as String? ?? '', tasks: (json['tasks'] as List?)?.cast<Task>());
}

class TaskProvider extends FluentProvider<Task> {
  @override
  String get tableName => 'tasks';

  @override
  Task get modelSample => Task();

  @override
  Task fromCacheJson(Map<String, dynamic> json) => Task(id: json['id'] as int?, title: json['title'] as String? ?? '');
}

// --- Three levels without soft delete, with a many-to-many and a reference ----------------------------------------------

class Folder extends FluentStorable with FluentRelations {
  Folder({this.id, this.name = '', this.pages, this.labels});

  int? id;
  String name;
  List<Page>? pages;
  List<Label>? labels;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};

  @override
  List<FluentRelation> get relations => [
    FluentRelation.many<Folder, Page>('pages', (f) => f.pages),
    FluentRelation.manyToMany<Folder, Label>('labels', (f) => f.labels),
  ];
}

class Page extends FluentStorable with FluentRelations {
  Page({this.id, this.text = '', this.lines, this.editor});

  int? id;
  String text;
  List<Line>? lines;
  Editor? editor;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'text': text};

  @override
  List<FluentRelation> get relations => [
    FluentRelation.many<Page, Line>('lines', (p) => p.lines),
    FluentRelation.one<Page, Editor>('editor', (p) => p.editor),
  ];
}

class Line extends FluentStorable {
  Line({this.id, this.text = ''});

  int? id;
  String text;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'text': text};
}

class Label extends FluentStorable {
  Label({this.id, this.name = ''});

  int? id;
  String name;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};
}

class Editor extends FluentStorable {
  Editor({this.id, this.name = ''});

  int? id;
  String name;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': name};
}

class FolderProvider extends FluentProvider<Folder> {
  @override
  String get tableName => 'folders';

  @override
  Folder get modelSample => Folder();

  @override
  Folder fromCacheJson(Map<String, dynamic> json) => Folder(id: json['id'] as int?, name: json['name'] as String? ?? '', pages: (json['pages'] as List?)?.cast<Page>(), labels: (json['labels'] as List?)?.cast<Label>());
}

class PageProvider extends FluentProvider<Page> {
  @override
  String get tableName => 'pages';

  @override
  Page get modelSample => Page();

  @override
  Page fromCacheJson(Map<String, dynamic> json) => Page(id: json['id'] as int?, text: json['text'] as String? ?? '', lines: (json['lines'] as List?)?.cast<Line>(), editor: json['editor'] as Editor?);
}

class LineProvider extends FluentProvider<Line> {
  @override
  String get tableName => 'lines';

  @override
  Line get modelSample => Line();

  @override
  Line fromCacheJson(Map<String, dynamic> json) => Line(id: json['id'] as int?, text: json['text'] as String? ?? '');
}

class LabelProvider extends FluentProvider<Label> {
  @override
  String get tableName => 'labels';

  @override
  Label get modelSample => Label();

  @override
  Label fromCacheJson(Map<String, dynamic> json) => Label(id: json['id'] as int?, name: json['name'] as String? ?? '');
}

class EditorProvider extends FluentProvider<Editor> {
  @override
  String get tableName => 'editors';

  @override
  Editor get modelSample => Editor();

  @override
  Editor fromCacheJson(Map<String, dynamic> json) => Editor(id: json['id'] as int?, name: json['name'] as String? ?? '');
}

// --- A polymorphic reference that is cleared, not deleted -----------------------------------------------------------------

class Clip extends FluentStorable {
  Clip({this.id, this.title = ''});

  int? id;
  String title;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title};
}

class Remark extends FluentStorable with FluentRelations {
  Remark({this.id, this.text = '', this.target});

  int? id;
  String text;
  FluentStorable? target;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'text': text};

  @override
  List<FluentRelation> get relations => [
    FluentRelation.oneOf<Remark>('target', (r) => r.target, types: [Clip], onDelete: FluentOnDelete.setNull),
  ];
}

class ClipProvider extends FluentProvider<Clip> {
  @override
  String get tableName => 'clips';

  @override
  Clip get modelSample => Clip();

  @override
  Clip fromCacheJson(Map<String, dynamic> json) => Clip(id: json['id'] as int?, title: json['title'] as String? ?? '');
}

class RemarkProvider extends FluentProvider<Remark> {
  @override
  String get tableName => 'remarks';

  @override
  Remark get modelSample => Remark();

  @override
  Remark fromCacheJson(Map<String, dynamic> json) => Remark(id: json['id'] as int?, text: json['text'] as String? ?? '', target: json['target'] as FluentStorable?);
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late ProjProvider projs;
  late TeamProvider teams;
  late TaskProvider tasks;
  late FolderProvider folders;
  late PageProvider pages;
  late LineProvider lines;
  late LabelProvider labels;
  late EditorProvider editors;
  late ClipProvider clips;
  late RemarkProvider remarks;

  setUp(() async {
    db = FluentTestDb(name: 'rd_${DateTime.now().microsecondsSinceEpoch}');
    projs = ProjProvider();
    teams = TeamProvider();
    tasks = TaskProvider();
    folders = FolderProvider();
    pages = PageProvider();
    lines = LineProvider();
    labels = LabelProvider();
    editors = EditorProvider();
    clips = ClipProvider();
    remarks = RemarkProvider();
    await db.open([projs, teams, tasks, folders, pages, lines, labels, editors, clips, remarks]);
  });

  tearDown(() => db.close());

  /// The `table.kind` events [action] publishes.
  Future<Set<String>> eventsOf(Future<void> Function() action) async {
    final Set<String> events = {};
    final StreamSubscription<FluentChangeEvent<FluentStorable>> sub = FluentDb.onEvent<FluentStorable>().listen((e) => events.add('${e.table}.${e.kind.name}'));
    await action();
    await db.settle();
    await sub.cancel();
    return events;
  }

  /// How many times [stream] emits again because of [action].
  Future<int> updates(Stream<Object?> stream, Future<void> Function() action) async {
    int n = 0;
    final StreamSubscription<Object?> sub = stream.listen((_) => n++);
    await db.settle();
    final int before = n;
    await action();
    await db.settle();
    await sub.cancel();
    return n - before;
  }

  group('soft delete cascades', () {
    test('a child with two owners stays in the trash while either owner is deleted; the owner brings it back', () async {
      final Proj p = Proj(name: 'p', tasks: [Task(title: 'of project')]);
      final Team t = Team(name: 't', tasks: [Task(title: 'of team')]);
      await projs.save(p);
      await teams.save(t);
      await projs.delete(p);
      await teams.delete(t);
      expect(await tasks.trash.count(), 2);
      final Task fromProject = p.tasks!.single;
      final Task fromTeam = t.tasks!.single;
      expect(await tasks.trash.restore(fromProject), 0, reason: 'its project is deleted');
      expect(await tasks.trash.restore(fromTeam), 0, reason: 'its team is deleted');
      expect(db.issues.where((i) => i.kind == FluentIssueKind.trashStays), isNotEmpty);
      await projs.trash.restore(p);
      expect([for (final Task x in await tasks.find()) x.title], ['of project'], reason: 'the team is still deleted');
      expect(await tasks.trash.restore(fromTeam), 0, reason: 'only the team owns this task, and it is deleted');
      await teams.trash.restore(t);
      expect(await tasks.count(), 2);
    });
  });

  group('hard delete tells every table it changes', () {
    Future<Folder> seed() async {
      final Folder f = Folder(
        name: 'f',
        pages: [
          Page(text: 'p1', lines: [Line(text: 'l1')], editor: Editor(name: 'e1')),
          Page(text: 'p2'),
        ],
        labels: [Label(name: 'a')],
      );
      await folders.save(f);
      return f;
    }

    test('deleting the top owner changes pages and lines (deleted), the link rows (labels updated)', () async {
      final Folder f = await seed();
      final Set<String> events = await eventsOf(() => folders.delete(f));
      expect(events, containsAll(['folders.delete', 'pages.delete', 'lines.delete', 'labels.update']));
      expect(await pages.count(), 0);
      expect(await lines.count(), 0);
      expect(await labels.count(), 1, reason: 'the label itself is shared');
    });

    test('watchers of the children and of the many-to-many target re-run', () async {
      final Folder f = await seed();
      expect(await updates(lines.watch(), () => folders.delete(f)), 1);
      final Folder g = await seed();
      expect(await updates(labels.watch(), () => folders.delete(g)), 1);
    });

    test('deleting a referenced row clears the reference: the referencing table is told', () async {
      await seed();
      final Editor e = (await editors.find()).single;
      final Set<String> events = await eventsOf(() => editors.delete(e));
      expect(events, contains('pages.update'));
      expect((await pages.find(orderBy: 'id')).first.editor, isNull);
    });

    test('deleting a shared many-to-many target tells the tables that list it', () async {
      await seed();
      final Label l = (await labels.find()).single;
      final Set<String> events = await eventsOf(() => labels.delete(l));
      expect(events, contains('folders.update'));
      expect((await folders.find()).single.labels, isEmpty);
    });

    test('changes that touch no row publish nothing', () async {
      await seed();
      expect(await eventsOf(() => folders.deleteById(999)), isEmpty);
      expect(await eventsOf(() => folders.deleteWhere(FluentFilter.eq('name', 'zzz'))), isEmpty);
      expect(await eventsOf(() => projs.deleteById(999)), isEmpty);
      expect(await eventsOf(() => projs.trash.restoreById(999)), isEmpty);
      expect(await updates(pages.watch(), () => folders.deleteById(999)), 0);
    });

    test('a reference to a missing row is a typed foreign key error and writes nothing', () async {
      await expectLater(
        pages.execute("INSERT INTO pages (text, editor_id) VALUES ('x', 999)"),
        throwsA(isA<FluentConstraintException>().having((e) => e.code, 'code', FluentErrorCode.foreignKeyViolation).having((e) => e.hint ?? '', 'hint', contains('referenced row does not exist'))),
      );
      expect(await pages.count(), 0);
    });

    test('a leaf table with no relations tells only itself', () async {
      await seed();
      final Line only = (await lines.find()).single;
      final Set<String> events = await eventsOf(() => lines.delete(only));
      expect(events, {'lines.delete'});
    });
  });

  group('polymorphic references', () {
    test('deleting the target clears the reference and tells the referencing table', () async {
      final Clip c = Clip(title: 'c');
      await clips.save(c);
      final Remark r = Remark(text: 'r', target: c);
      await remarks.save(r);
      expect((await remarks.findById(r.primaryKeyValue))!.target, isA<Clip>());
      final Set<String> events = await eventsOf(() => clips.delete(c));
      expect(events, contains('remarks.update'));
      expect(await updates(remarks.watch(), () => remarks.save(Remark(text: 'x'))), 1);
      final Remark after = (await remarks.findById(r.primaryKeyValue))!;
      expect(after.target, isNull);
      expect(await remarks.count(), 2, reason: 'the remark stays');
    });
  });
}
