// Secrets in a background run (runTask, the work of the callback dispatcher): the send callback reads the token the
// app wrote, through a session, with the same provider; a run that needs no secret never opens the store; a store the
// app never opened gives null (a warning) and the run still succeeds; the store is closed when the run ends.
@Timeout(Duration(seconds: 60))
library;

import 'dart:io';

import 'package:fluent_sqflite/fluent_sqflite.dart';
import 'package:fluent_sqflite/sync.dart';
import 'package:fluent_sqflite_background/fluent_sqflite_background.dart';
import 'package:fluent_sqflite_background/src/secrets/fluent_secrets.dart' show secretsResetForTests;
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';

import 'secret_test_helpers.dart';

class Note extends FluentStorable {
  Note({this.id, required this.text});

  final int? id;
  final String text;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'text': text};
}

class NoteProvider extends FluentProvider<Note> {
  @override
  String get tableName => 'notes';

  @override
  Note get modelSample => Note(text: '');

  @override
  Note fromJson(Map<String, dynamic> json) => Note(id: json['id'] as int?, text: json['text'] as String);
}

final List<String?> tokens = [];
bool useSecrets = true;
String dbName = 'bg_secrets';

FluentSyncSetup syncSetup() => FluentSyncSetup(
  groups: [FluentGroup(dbKey: FluentDbKey(dbName), providerList: [NoteProvider()])],
  routes: [
    FluentRoute.event<Note>('note', when: (old, now) => now != null, send: FluentSend.one((e) async {
      if (!useSecrets) return const FluentSendResult.sent();
      final FluentSecretSession s = await FluentSecrets.session();
      tokens.add(s['token']);
      return FluentSendResult.fromStatus(s['token'] == null ? 503 : 200);
    }), window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 1000)),
  ],
);

void main() {
  setUpFluentTests();

  late String dir;
  late CountingProvider provider;

  setUp(() async {
    tokens.clear();
    useSecrets = true;
    dbName = 'bg_secrets_${DateTime.now().microsecondsSinceEpoch}';
    dir = '${await databaseFactory.getDatabasesPath()}/bg_secrets_${DateTime.now().microsecondsSinceEpoch}';
    await Directory(dir).create(recursive: true);
    provider = newProvider();
  });

  tearDown(() async {
    await secretsResetForTests();
    await FluentDb.close();
  });

  Future<void> appWrites({bool token = true}) async {
    if (token) {
      await FluentSecrets.open(keyProvider: provider, directory: dir);
      await FluentSecrets.write('token', 'T-1');
    }
    final FluentAutoSync app = await FluentDb.autoSync(syncSetup);
    await FluentDb.providerOf<Note>().saveAll([Note(id: 1, text: 'a'), Note(id: 2, text: 'b')]);
    await app.stop();
    await FluentDb.close();
    await secretsResetForTests(); // the app goes away; the task is another isolate
  }

  test('the send callback reads the token the app wrote; one provider call for the run; the store is closed after', () async {
    await appWrites();
    final int unwraps = provider.unwraps;
    expect(await FluentBackgroundSync.runTask(FluentBackgroundSync.taskName, null, syncSetup, keyProvider: provider, secretsDirectory: dir), isTrue);
    expect(tokens, ['T-1', 'T-1']);
    expect(provider.unwraps - unwraps, 1, reason: 'the store key is unwrapped once per run');
    expect(provider.creates, 1, reason: 'the task made no key');
    // Closed: the file can be removed (Windows refuses while it is open).
    await Directory(dir).delete(recursive: true);
  });

  test('a run that needs no secret never opens the store', () async {
    useSecrets = false;
    await appWrites(token: false);
    expect(await FluentBackgroundSync.runTask(FluentBackgroundSync.taskName, null, syncSetup, keyProvider: provider, secretsDirectory: dir), isTrue);
    expect(File('$dir/${FluentSecrets.fileName}').existsSync(), isFalse);
    expect(provider.unwraps + provider.wraps, 0);
  });

  test('a store the app never opened gives null; the run succeeds and nothing is lost', () async {
    await appWrites(token: false);
    expect(await FluentBackgroundSync.runTask(FluentBackgroundSync.taskName, null, syncSetup, keyProvider: provider, secretsDirectory: dir), isTrue);
    expect(tokens.first, isNull);
    expect(provider.creates, 0);
  });
}
