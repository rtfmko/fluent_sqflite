@Timeout(Duration(seconds: 20))
library;

import 'dart:async';
import 'dart:io';

import 'package:fluent_sqflite/fluent_sqflite.dart';
import 'package:fluent_sqflite/sync.dart';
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

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late NoteProvider notes;
  int served = 0;
  setUp(() async {
    served = 0;
    db = FluentTestDb();
    await db.open([notes = NoteProvider()]);
    await notes.save(Note(id: 1, text: 'a'));
  });
  tearDown(() => db.close());

  Future<FluentSyncResult<Note>> push() => notes.syncWithServer(
    strategy: FluentSyncStrategy.push,
    onPush: (_) async {
      served++;
      return const FluentPushResult.accepted();
    },
  );

  test('offline and serverDown never reach the server, loseAnswers does; online sends', () async {
    db.network.offline();
    expect((db.network.isOffline, (await push()).isSuccess, served), (true, false, 0));
    db.network.serverDown();
    expect((db.network.isOffline, (await push()).isSuccess, served), (false, false, 0));
    db.network.loseAnswers();
    expect(((await push()).isSuccess, served, await notes.pendingChanges()), (false, 1, 1));
    db.network.online();
    expect(((await push()).isSuccess, served, await notes.pendingChanges()), (true, 2, 0));
    expect((db.network.failed, db.network.reached), (3, 2));
  });

  test('calls: only the next ones fail; 0 or less: none', () async {
    db.network.offline(calls: 2);
    expect([for (int i = 0; i < 3; i++) (await push()).isSuccess], [false, false, true]);
    db.network.serverDown(calls: 0);
    await notes.save(Note(id: 1, text: 'b'));
    expect((await push()).isSuccess, isTrue);
  });

  test('the errors are the ones of a real network', () async {
    Future<int> call() async => 1;
    db.network.offline();
    await expectLater(db.network.through(call), throwsA(isA<SocketException>()));
    db.network.serverDown();
    await expectLater(db.network.through(call), throwsA(isA<FluentSyncException>().having((e) => e.statusCode, 'statusCode', 503)));
    db.network.loseAnswers();
    await expectLater(db.network.through(call), throwsA(isA<TimeoutException>()));
  });

  test('closing the database brings the network back for the next test', () async {
    db.network.offline();
    await db.close();
    db = FluentTestDb();
    await db.open([notes = NoteProvider()]);
    await notes.save(Note(id: 1, text: 'a'));
    expect(((await push()).isSuccess, db.network.failed), (true, 0));
  });
}
