// The closed-file counts of accountStatus (dev.8 audit M4): a closed account's file is opened again only when it changed
// (signature of the file and its -wal); a write of another connection during a read leaves nothing cached (the
// signature is taken before the read and compared after it); the counts are forgotten on close, restart and when the
// account's files go; the key holds the synced tables (another model set counts other tables).
@Timeout(Duration(seconds: 30))
library;

import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../helpers/faults.dart';

class Todo extends FluentStorable {
  Todo({this.id, required this.title});

  final int? id;
  final String title;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title};
}

class TodoProvider extends FluentProvider<Todo> with FluentSyncable<Todo> {
  @override
  String get tableName => 'todos';

  @override
  Todo get modelSample => Todo(title: '');

  @override
  Todo fromJson(Map<String, dynamic> json) => Todo(id: json['id'] as int?, title: json['title'] as String);
}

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

Future<String> fileOf(String id) async => '${await getDatabasesPath()}/${FluentAccountIds.fileName('user', id)}';

void main() {
  setUpFluentTests();

  late FaultyDatabaseFactory faults;

  Future<void> init({bool notes = false}) => FluentDb.init([
    FluentGroup.account(name: 'user', providers: [TodoProvider.new, if (notes) NoteProvider.new]),
  ], accounts: const FluentAccountsConfig(startAccount: FluentStartAccount.none));

  int opens() => faults.calls.where((c) => c.method == 'openDatabase').length;

  /// Signs 'a' in, saves [n] todos (not synced: pending) and closes the account (its data kept).
  Future<void> closedWith(int n) async {
    await FluentDb.signIn('a');
    for (int i = 1; i <= n; i++) {
      await Todo(id: i, title: 't$i').save();
    }
    await FluentDb.signOut(data: FluentAccountData.keep);
  }

  /// Adds one pending todo to the closed file of 'a' through a connection of its own (a background worker).
  Future<void> writeFromOutside() async {
    final Database raw = await databaseFactory.openDatabase(await fileOf('a'), options: OpenDatabaseOptions(singleInstance: false));
    try {
      final List<String> cols = [
        for (final Map<String, Object?> c in await raw.rawQuery('PRAGMA table_info("todos")'))
          if (c['name'] != 'id') '"${c['name']}"',
      ];
      await raw.execute('INSERT INTO "todos" (${cols.join(', ')}) SELECT ${cols.join(', ')} FROM "todos" LIMIT 1');
    } finally {
      await raw.close();
    }
  }

  setUp(() async {
    await FluentAccountRegistry.instance.reset();
    faults = await FaultyDatabaseFactory.install();
  });

  tearDown(() async {
    faults.beforeEach = null;
    await FluentDb.close();
    FluentDbInternals.reset();
    await FluentAccountRegistry.instance.reset();
    faults.uninstall();
    final Directory dir = Directory(await getDatabasesPath());
    if (dir.existsSync()) {
      for (final FileSystemEntity f in dir.listSync()) {
        if (f is File) f.deleteSync();
      }
    }
  });

  test('hit: a closed file nobody wrote is not opened again', () async {
    await init();
    await closedWith(2);
    expect((await FluentDb.accountStatus('a')).pending, 2);
    expect(FluentDbInternals.closedCountsKept, 1);
    final int before = opens();
    for (int i = 0; i < 3; i++) {
      expect((await FluentDb.accountStatus('a')).pending, 2);
    }
    expect(opens(), before, reason: 'no open of the file for an unchanged signature');
  });

  test('miss: a closed account without a file costs no open and keeps nothing', () async {
    await init();
    await closedWith(0);
    File(await fileOf('a')).deleteSync();
    final int before = opens();
    expect((await FluentDb.accountStatus('a')).pending, 0);
    expect(opens(), before);
    expect(FluentDbInternals.closedCountsKept, 0);
  });

  test('a write of another connection makes the next count read the file again', () async {
    await init();
    await closedWith(1);
    expect((await FluentDb.accountStatus('a')).pending, 1);
    await writeFromOutside();
    final int before = opens();
    expect((await FluentDb.accountStatus('a')).pending, 2);
    expect(opens(), greaterThan(before));
  });

  test('a write during the read is not hidden: nothing is kept, the next count sees it', () async {
    await init();
    await closedWith(1);
    bool armed = true;
    faults.beforeEach = (SqlCall c) async {
      // The status read's connection closes after its counts: the other connection writes right then.
      if (!armed || c.method != 'closeDatabase') return;
      armed = false;
      await writeFromOutside();
    };
    expect((await FluentDb.accountStatus('a')).pending, 1, reason: 'counted before the write');
    expect(armed, isFalse, reason: 'the write ran during the read');
    faults.beforeEach = null;
    expect((await FluentDb.accountStatus('a')).pending, 2, reason: 'before the fix the count of the read stayed under the new signature');
  });

  test('close and restart forget the counts; another model set counts its own tables', () async {
    await init();
    await closedWith(1);
    await FluentDb.accountStatus('a');
    expect(FluentDbInternals.closedCountsKept, 1);
    await FluentDb.close();
    expect(FluentDbInternals.closedCountsKept, 0);
    await init(notes: true);
    await FluentDb.switchTo('a');
    await Note(id: 1, text: 'n').save();
    await FluentDb.signOut(data: FluentAccountData.keep);
    expect((await FluentDb.accountStatus('a')).pending, 2, reason: 'todos and notes');
    expect(FluentDbInternals.closedCountsKept, 1);
    await FluentDb.restart();
    expect(FluentDbInternals.closedCountsKept, 0);
  });

  test('the connection of a closed-file count waits for a lock (busy_timeout) and retries a busy open', () async {
    await init();
    await closedWith(1);
    bool setsBusy(SqlCall c) => c.method == 'query' && (c.sql ?? '').contains('PRAGMA busy_timeout = ${FluentBusyWait.nativeTimeout.inMilliseconds}');
    faults.failWhere(setsBusy, times: 2, kind: FaultKind.busy);
    final int from = faults.calls.length;
    expect((await FluentDb.accountStatus('a')).pending, 1, reason: 'before: a raw open with SQLite\'s default (no wait)');
    expect(faults.injected, hasLength(2));
    expect(faults.calls.skip(from).where(setsBusy), hasLength(3), reason: 'set on the connection, after two busy tries');
  });

  test('removing the account forgets its counts', () async {
    await init();
    await closedWith(1);
    await FluentDb.signIn('b');
    await FluentDb.accountStatus('a');
    expect(FluentDbInternals.closedCountsKept, 1);
    await FluentDb.removeAccount('a');
    expect(FluentDbInternals.closedCountsKept, 0);
  });
}
