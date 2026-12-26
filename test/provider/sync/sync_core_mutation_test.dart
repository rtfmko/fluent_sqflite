// What the sync bookkeeping of one table may never do to another, and deletions that wait.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

class Note extends FluentStorable {
  Note({this.id, required this.text});

  final int? id;
  final String text;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'text': text};
}

class NoteProvider extends FluentProvider<Note> with FluentSyncable<Note> {
  @override
  String get tableName => 'notes';

  @override
  Note get modelSample => Note(text: '');

  @override
  Note fromJson(Map<String, dynamic> json) => Note(id: json['id'] as int?, text: json['text'] as String);
}

class Memo extends Note {
  Memo({super.id, required super.text});
}

class MemoProvider extends FluentProvider<Memo> with FluentSyncable<Memo> {
  @override
  String get tableName => 'memos';

  @override
  Memo get modelSample => Memo(text: '');

  @override
  Memo fromJson(Map<String, dynamic> json) => Memo(id: json['id'] as int?, text: json['text'] as String);
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late NoteProvider notes;
  late MemoProvider memos;
  final DateTime t0 = DateTime.utc(2026, 11, 21, 10);

  setUp(() async {
    db = FluentTestDb();
    db.clock.set(t0);
    notes = NoteProvider();
    memos = MemoProvider();
    await db.open([notes, memos]);
  });

  tearDown(() => db.close());

  Future<FluentPushResult<T>> accept<T extends FluentStorable>(FluentSyncBatch<T> b) async => const FluentPushResult.accepted();

  Future<void> push<T extends FluentStorable>(FluentSyncable<T> p) async =>
      expect((await p.syncWithServer(strategy: FluentSyncStrategy.push, onPush: accept<T>)).isSuccess, isTrue);

  test('deletions that wait count for their own table only, with the times of the first and the last', () async {
    await notes.saveAll([Note(id: 1, text: 'a'), Note(id: 2, text: 'b')]);
    await memos.saveAll([Memo(id: 1, text: 'a')]);
    await push(notes);
    await push(memos);
    db.clock.advance(const Duration(minutes: 1));
    await notes.deleteById(1);
    db.clock.advance(const Duration(minutes: 1));
    await notes.deleteById(2);
    final int first = t0.add(const Duration(minutes: 1)).millisecondsSinceEpoch;
    expect(await notes.pendingWindow(), (count: 2, oldest: first, newest: first + 60000, blocked: 0, rejected: 0));
    expect(await memos.pendingWindow(), (count: 0, oldest: 0, newest: 0, blocked: 0, rejected: 0));
  });

  test('a reset of one table keeps the deletions another table waits to send', () async {
    await notes.save(Note(id: 1, text: 'a'));
    await memos.save(Memo(id: 1, text: 'a'));
    await push(notes);
    await push(memos);
    await notes.deleteById(1);
    await memos.deleteById(1);
    expect(await notes.forgetPendingChanges(), 1);
    expect((await notes.pendingChanges(), await memos.pendingChanges()), (0, 1));
  });
}
