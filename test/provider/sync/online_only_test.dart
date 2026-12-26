// Online-only tables: reads wait for the server, writes go there first, nothing is saved without it.
@Timeout(Duration(seconds: 30))
library;

import 'dart:async';
import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' show getDatabasesPath;

import 'offline_models.dart';
import 'sync_todo_models.dart';

class Note extends FluentStorable with FluentSoftDeletable, FluentTimestamps {
  Note({this.id, required this.text});

  final int? id;
  final String text;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'text': text};
}

class Notes extends FluentProvider<Note> with FluentSyncable<Note> {
  @override
  String get tableName => 'notes';
  @override
  Note get modelSample => Note(text: '');
  @override
  Note fromJson(Map<String, dynamic> json) => Note(id: json['id'] as int?, text: json['text'] as String);
}

class Parent extends FluentStorable with FluentRelations {
  Parent({this.id, this.children});

  final int? id;
  final List<Child>? children;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'name': 'p'};
  @override
  List<FluentRelation> get relations => [FluentRelation.many<Parent, Child>('children', (p) => p.children)];
}

class Child extends FluentStorable {
  Child({this.id, this.parentId});

  final int? id;
  final int? parentId;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'parent_id': parentId};
}

class Parents extends FluentProvider<Parent> with FluentSyncable<Parent> {
  @override
  String get tableName => 'parents';
  @override
  Parent get modelSample => Parent();
  @override
  Parent fromJson(Map<String, dynamic> json) => Parent(id: json['id'] as int?);
}

class Children extends FluentProvider<Child> with FluentSyncable<Child> {
  @override
  String get tableName => 'children';
  @override
  Child get modelSample => Child(parentId: 0);
  @override
  Child fromJson(Map<String, dynamic> json) => Child(id: json['id'] as int?, parentId: json['parent_id'] as int?);
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late TodoProvider todos;
  FluentAutoSync? sync;
  int pulls = 0;
  final Map<int, String> server = {};
  final List<String> pushed = [];
  FluentPushResult<Todo> Function(FluentSyncBatch<Todo> b)? answer;
  Completer<void>? holdPush;
  final List<StreamSubscription<Object?>> open = [];

  Future<FluentPullResult<Todo>> onPull(FluentPullRequest r) async {
    pulls++;
    return FluentPullResult(items: [for (final MapEntry<int, String> e in server.entries) Todo(id: e.key, title: e.value)], serverTime: FluentClock.now());
  }

  Future<FluentPushResult<Todo>> onPush(FluentSyncBatch<Todo> b) async {
    pushed.add([for (final Todo t in b.changed) '${t.id}=${t.title}', for (final Object k in b.deletedKeys) '-$k'].join(','));
    final FluentPushResult<Todo> a = answer?.call(b) ?? const FluentPushResult.accepted();
    if (a.isAccepted) {
      for (final Todo t in b.changed) {
        if (!a.rejected.contains(t.id) && !a.reasons.containsKey(t.id)) server[t.id!] = t.title;
      }
      b.deletedKeys.forEach(server.remove);
    }
    await holdPush?.future;
    return a;
  }

  setUp(() async {
    pulls = 0;
    server.clear();
    pushed.clear();
    answer = null;
    holdPush = null;
    db = FluentTestDb(persistent: true);
    todos = TodoProvider();
    await db.open([todos, Baskets(), SyncedLines(), Notes()]);
  });
  tearDown(() async {
    for (final StreamSubscription<Object?> s in open) {
      await s.cancel();
    }
    open.clear();
    await sync?.stop();
    sync = null;
    await db.close();
  });

  Future<void> start({FluentTableMode mode = FluentTableMode.onlineOnly, Duration? after, bool push = true, bool pull = true, List<FluentRoute> more = const []}) async {
    sync = await FluentDb.autoSync(
      () => FluentSyncSetup(
        groups: const [],
        stableFor: Duration.zero,
        routes: [FluentRoute.state<Todo>(mode: mode, refreshAfter: after, window: hold, onPull: pull ? onPull : null, onPush: push ? onPush : null), ...more],
      ),
    );
    await db.settle();
  }

  /// What the file has, whatever the mode.
  Future<String> stored() async => (await todos.bookkeeping((ex) => ex.rawQuery('SELECT id, title FROM todos ORDER BY id'), write: false)).map((r) => '${r['id']}=${r['title']}').join(',');
  Future<void> until(FutureOr<bool> Function() done) async {
    for (int i = 0; i < 400; i++) {
      if (await done()) return;
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    fail('it never happened');
  }

  Matcher fails(FluentErrorCode code) => throwsA(isA<FluentSyncException>().having((e) => e.code, 'code', code).having((e) => e.hint, 'hint', isNotEmpty));

  group('reads', () {
    test('every kind of read waits for the server and shows its rows', () async {
      await start();
      final List<Future<Object?> Function()> reads = [
        todos.findAll,
        () => todos.findById(1),
        () => todos.findByIds([1]),
        todos.findFirst,
        todos.count,
        () => todos.exists(1),
        () => todos.findMaps(),
        () => todos.pluck<String>('title'),
        () => todos.max('id'),
        () => todos.rawQuery('SELECT * FROM todos'),
        () => FluentDb.findAll<Todo>(),
      ];
      for (final Future<Object?> Function() read in reads) {
        final int before = pulls;
        await read();
        expect(pulls, before + 1);
      }
      server[1] = 'new';
      expect((await todos.findById(1))!.title, 'new');
    });

    test('reads at the same time are one request, rows younger than refreshAfter are fresh enough', () async {
      await start();
      final int before = pulls;
      await Future.wait([for (int i = 0; i < 20; i++) todos.count()]);
      expect(pulls, before + 1);
      sync!.setRefreshAfter<Todo>(const Duration(minutes: 1));
      await todos.count();
      expect(pulls, before + 1);
      db.clock.advance(const Duration(minutes: 2));
      await todos.count();
      expect(pulls, before + 2);
    });

    test('without the server a read is an error, not old rows', () async {
      server[1] = 'a';
      await start();
      db.network.offline();
      await expectLater(todos.findAll(), fails(FluentErrorCode.offline));
      db.network.serverDown();
      await expectLater(todos.findAll(), throwsA(isA<FluentSyncException>().having((e) => e.code, 'code', FluentErrorCode.syncFailed)));
      db.network.online();
      expect(await todos.count(), 1);
    });

    test('a watch shows nothing before the server answered, then follows, without loading in a circle', () async {
      server[1] = 'a';
      await start();
      db.network.offline();
      final List<Object> seen = [];
      open.add(todos.watch().listen((l) => seen.add([for (final Todo t in l) t.title].join(',')), onError: (Object e) => seen.add((e as FluentException).code)));
      await until(() => seen.isNotEmpty);
      expect(seen, [FluentErrorCode.offline]);
      db.network.online();
      await sync!.syncNow();
      await until(() => seen.length == 2);
      expect(seen.last, 'a');
      final int before = pulls;
      await todos.save(Todo(id: 2, title: 'b'));
      await until(() => seen.last == 'a,b');
      await db.settle();
      expect(pulls, before);
    });

    test('watchValue and watchById wait too, and load once', () async {
      server[1] = 'a';
      await start();
      final int before = pulls;
      final List<Object?> seen = [];
      open.add(todos.watchValue(() => todos.count()).listen(seen.add));
      await until(() => seen.isNotEmpty);
      await db.settle();
      expect((seen.last, pulls), (1, before + 1));
      open.add(todos.watchById(1).listen((t) => seen.add(t?.title)));
      await until(() => seen.last == 'a');
      await db.settle();
      expect(pulls, before + 2);
    });
  });

  group('writes', () {
    test('go to the server first and are stored as sent', () async {
      await start();
      holdPush = Completer<void>();
      final Todo mine = Todo(title: 'x');
      final Future<FluentSaveResult> save = todos.save(mine);
      await until(() => pushed.isNotEmpty);
      expect(await stored(), '', reason: 'the server has not answered');
      // Nothing holds the database meanwhile.
      await FluentDb.save(Basket(name: 'other')).timeout(const Duration(seconds: 2));
      holdPush!.complete();
      await save;
      expect('${await stored()} ${mine.primaryKeyValue} ${await todos.pendingChanges()} $pushed', '1=x 1 0 [1=x]');
      holdPush = null;
      await todos.updateById(1, {'title': 'y'});
      await todos.saveAll([Todo(id: 2, title: 'b'), Todo(id: 3, title: 'c')]);
      await todos.updateWhere(FluentFilter.eq('id', 3), {'title': 'z'});
      await todos.deleteById(2);
      expect(pushed.skip(1), ['1=y', '2=b,3=c', '3=z', '-2']);
      expect('${await stored()} ${await todos.pendingChanges()}', '1=y,3=z 0');
      expect(server, {1: 'y', 3: 'z'});
      await sync!.syncNow();
      expect(pushed.length, 5, reason: 'nothing is sent twice');
    });

    test('without the network: an error, nothing saved, nothing queued, the model without a key', () async {
      await start();
      await todos.save(Todo(id: 1, title: 'a'));
      db.network.offline();
      final Todo mine = Todo(title: 'x');
      await expectLater(todos.save(mine), fails(FluentErrorCode.offline));
      await expectLater(todos.updateById(1, {'title': 'q'}), fails(FluentErrorCode.offline));
      await expectLater(todos.deleteById(1), fails(FluentErrorCode.offline));
      expect('${await stored()} ${await todos.pendingChanges()} ${mine.primaryKeyValue}', '1=a 0 null');
      db.network.online();
      await todos.save(mine);
      expect(await stored(), '1=a,2=x');
    });

    test('a refusal and a failed push keep nothing and say why', () async {
      await start();
      answer = (b) => const FluentPushResult.accepted(reasons: {1: 'too long'});
      await expectLater(todos.save(Todo(id: 1, title: 'x')), throwsA(isA<FluentSyncException>().having((e) => e.message, 'message', contains('too long'))));
      answer = (b) => const FluentPushResult.failed();
      await expectLater(todos.save(Todo(id: 1, title: 'x')), fails(FluentErrorCode.syncFailed));
      expect('${await stored()} ${await todos.pendingChanges()}', ' 0');
      expect(sync!.current.needsAttention, isEmpty);
      answer = null;
      await todos.save(Todo(id: 1, title: 'ok'));
      expect(await stored(), '1=ok', reason: 'a refusal does not pause the table');
    });

    test('when the server took a part, that part comes from the server', () async {
      await start();
      answer = (b) => const FluentPushResult.accepted(rejected: [2]);
      await expectLater(todos.saveAll([Todo(id: 1, title: 'a'), Todo(id: 2, title: 'b')]), fails(FluentErrorCode.syncFailed));
      await until(() async => await stored() == '1=a');
      expect(await todos.pendingChanges(), 0);
    });

    test('a lost answer is an error; the next read shows what the server did', () async {
      await start();
      db.network.loseAnswers(calls: 1);
      await expectLater(todos.save(Todo(id: 5, title: 'x')), fails(FluentErrorCode.offline));
      expect(await stored(), '');
      expect(await todos.count(), 1);
    });

    test("the server's version of the row is stored", () async {
      await start();
      answer = (b) => FluentPushResult.accepted(updated: [for (final Todo t in b.changed) Todo(id: t.id, title: '${t.title}!')]);
      await todos.save(Todo(id: 1, title: 'a'));
      expect('${await stored()} ${await todos.pendingChanges()}', '1=a! 0');
    });

    test('one after the other, in call order', () async {
      await start();
      await Future.wait([for (int i = 1; i <= 10; i++) todos.save(Todo(title: 't$i'))]);
      expect(pushed, [for (int i = 1; i <= 10; i++) '$i=t$i']);
      expect(await todos.count(), 10);
    });

    test('a write that changes nothing asks nobody; its own error is its own', () async {
      await start();
      expect(await todos.updateById(99, {'title': 'x'}), 0);
      await todos.save(Todo(id: 1, title: 'a'));
      await todos.save(Todo(id: 1, title: 'b'), strategy: FluentSaveStrategy.insertOnly);
      await expectLater(todos.updateById(1, {'no_such_column': 1}), throwsA(isA<FluentException>().having((e) => e.code, 'code', isNot(anyOf(FluentErrorCode.syncFailed, FluentErrorCode.offline)))));
      expect(sync!.current.online, isNot(false));
      expect(pushed, ['1=a']);
    });

    test('not in a transaction, and not without onPush', () async {
      await start();
      await expectLater(FluentDb.transaction(() => todos.save(Todo(title: 'x'))), fails(FluentErrorCode.syncFailed));
      expect(await FluentDb.transaction(() => todos.count()).timeout(const Duration(seconds: 5)), 0);
      await sync!.stop();
      await start(push: false);
      await expectLater(todos.save(Todo(title: 'x')), fails(FluentErrorCode.syncFailed));
      expect(await stored(), '');
    });

    test('a failed session: 401 is the error, the next good call ends the pause', () async {
      await start();
      answer = (b) => throw FluentSyncException('token', statusCode: 401);
      await expectLater(todos.save(Todo(id: 1, title: 'x')), throwsA(isA<FluentSyncException>().having((e) => e.statusCode, 'status', 401)));
      await until(() => sync!.current.needsAttention.isNotEmpty);
      answer = null;
      await todos.save(Todo(id: 1, title: 'x'));
      await sync!.syncNow();
      expect(sync!.current.needsAttention, isEmpty);
    });

    test('trash and restore go first too', () async {
      final List<String> got = [];
      await start(more: [
        FluentRoute.state<Note>(mode: FluentTableMode.onlineOnly, window: hold, onPush: (b) async {
          got.add('${b.changed.length}/${b.deleted.length}/${b.deletedKeys.length}');
          return const FluentPushResult.accepted();
        }),
      ]);
      final Notes notes = FluentDb.provider<Notes>();
      final Note n = Note(id: 1, text: 'a');
      await notes.save(n);
      await notes.deleteById(1);
      expect(await notes.count(), 0);
      await notes.trash.restoreById(1);
      await notes.deleteById(1);
      await notes.trash.deleteForeverById(1);
      expect(got, ['1/0/0', '0/1/0', '1/0/0', '0/1/0'], reason: 'the server knows the deletion of a trashed row: emptying the trash is local');
      expect(await notes.pendingChanges(), 0);
      db.network.offline();
      await expectLater(notes.save(n), fails(FluentErrorCode.offline));
    });

    test('what a sync callback writes stays on the device', () async {
      sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], routes: [
        FluentRoute.state<Todo>(mode: FluentTableMode.onlineOnly, window: hold, onPush: onPush, onPull: (r) async {
          await todos.count();
          await todos.save(Todo(id: 8, title: 'inner'));
          return const FluentPullResult(items: []);
        }),
      ]));
      expect(await todos.count().timeout(const Duration(seconds: 5)), 1);
      expect(await todos.pendingChanges(), 1);
    });
  });

  group('switching', () {
    test('the queue of the offline time stays and goes before the next write', () async {
      await start(mode: FluentTableMode.offlineFirst);
      db.network.offline();
      await todos.save(Todo(id: 1, title: 'queued'));
      sync!.setMode<Todo>(FluentTableMode.onlineOnly);
      await expectLater(todos.save(Todo(id: 2, title: 'x')), fails(FluentErrorCode.offline));
      expect('${await stored()} ${await todos.pendingChanges()}', '1=queued 1');
      db.network.online();
      await todos.save(Todo(id: 2, title: 'x'));
      expect(pushed, ['1=queued', '2=x']);
      expect(await todos.pendingChanges(), 0);
      sync!.setMode<Todo>(FluentTableMode.offlineFirst);
      db.network.offline();
      await todos.save(Todo(id: 3, title: 'later'));
      expect(await todos.pendingChanges(), 1);
    });

    test('a watch that waits for the server shows the device rows once the table is offline first', () async {
      server[1] = 'a';
      await start();
      db.network.offline();
      final List<Object> seen = [];
      open.add(todos.watch().listen((l) => seen.add(l.length), onError: (Object e) => seen.add('error')));
      await until(() => seen.isNotEmpty);
      sync!.setMode<Todo>(FluentTableMode.offlineFirst);
      await until(() => seen.length == 2);
      expect(seen, ['error', 1]);
    });

    test('stopping the sync makes the table a plain one', () async {
      await start();
      await sync!.stop();
      db.network.offline();
      await todos.save(Todo(id: 1, title: 'x'));
      expect('${await stored()} ${await todos.count()}', '1=x 1');
    });

    test('rows saved through another table are queued as usual; a parent and its rows arrive', () async {
      final List<String> got = [];
      await db.restart([SyncedBaskets(), SyncedLines(), todos = TodoProvider()]);
      await start(more: [
        FluentRoute.state<Basket>(mode: FluentTableMode.onlineOnly, window: hold, onPush: (b) async {
          got.addAll([for (final Basket x in b.changed) x.name]);
          return const FluentPushResult.accepted();
        }),
        FluentRoute.state<Line>(mode: FluentTableMode.onlineOnly, window: hold, onPush: (b) async {
          got.addAll([for (final Line x in b.changed) x.title]);
          return const FluentPushResult.accepted();
        }),
      ]);
      await FluentDb.save(Basket(name: 'b', lines: [Line(title: 'l')]));
      expect(got, ['b']);
      expect(await FluentDb.provider<SyncedLines>().pendingChanges(), 1);
      await FluentDb.save(Line(title: 'own'));
      expect(got, ['b', 'l', 'own'], reason: 'what waited goes first');
    });

    test('a new row under a parent the server refused is an error, not a row that never leaves', () async {
      final Parents parents = Parents();
      final Children children = Children();
      await db.restart([parents, children]);
      sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], routes: [
        FluentRoute.state<Parent>(window: hold, onPush: (b) async => const FluentPushResult.accepted(rejected: [1])),
        FluentRoute.state<Child>(mode: FluentTableMode.onlineOnly, window: hold, onPush: (b) async => const FluentPushResult.accepted()),
      ]));
      await parents.save(Parent(id: 1));
      await sync!.syncNow();
      await expectLater(children.save(Child(id: 1, parentId: 1)), fails(FluentErrorCode.syncFailed));
      expect(await children.count(), 0);
    });
  });

  test('saves, reads, refresh and syncNow at the same time end, and leave what the server has', () async {
    await start();
    await Future.wait<Object?>([
      for (int i = 1; i <= 15; i++) ...[
        todos.save(Todo(title: 't$i')),
        todos.count(),
        if (i % 3 == 0) todos.refresh(),
        if (i % 5 == 0) sync!.syncNow(),
      ],
    ]).timeout(const Duration(seconds: 15));
    expect(await stored(), [for (final MapEntry<int, String> e in server.entries) '${e.key}=${e.value}'].join(','));
    expect((server.length, await todos.pendingChanges()), (15, 0));
  });

  test('the trash of an online-only table is read and emptied over the same gate, and a pull inside it stores live rows', () async {
    final Notes notes = FluentDb.provider<Notes>();
    int asked = 0;
    await start(more: [
      FluentRoute.state<Note>(mode: FluentTableMode.onlineOnly, window: hold, onPush: (b) async => const FluentPushResult.accepted(), onPull: (r) async {
        asked++;
        return FluentPullResult(items: [Note(id: 1, text: 'server$asked'), Note(id: 2, text: 'b')]);
      }),
    ]);
    asked = 0;
    expect(await notes.trash.count(), 0);
    expect((await notes.withTrash.findById(1))!.text, 'server2');
    expect((await notes.withTrash.count(), asked), (2, 3));
  });

  test('accounts: a mode set before the sign-in holds for the account, and the signed-out one takes no writes to the server', () async {
    await db.close();
    await FluentAccountRegistry.instance.reset();
    final List<String> got = [];
    await FluentDb.init([FluentGroup.account(name: 'user', providers: [TodoProvider.new])], accounts: const FluentAccountsConfig(startAccount: FluentStartAccount.none));
    addTearDown(() async {
      await sync?.stop();
      await FluentDb.close();
      FluentDbInternals.reset();
      await FluentAccountRegistry.instance.reset();
      for (final FileSystemEntity f in Directory(await getDatabasesPath()).listSync()) {
        if (f is File) f.deleteSync();
      }
    });
    sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], routes: const [], stableFor: Duration.zero, accountRoutes: (a) => [
      FluentRoute.state<Todo>(window: hold, refreshAfter: const Duration(hours: 1), onPull: (r) async {
        got.add('${r.account} pull');
        return const FluentPullResult(items: []);
      }, onPush: (b) async {
        got.add('${b.account} push ${b.changed.single.title}');
        return const FluentPushResult.accepted();
      }),
    ]));
    sync!.setMode<Todo>(FluentTableMode.onlineOnly);
    await FluentDb.signIn('a');
    await until(() => got.isNotEmpty);
    await FluentDb.save(Todo(title: 'x'));
    await FluentDb.signIn('b');
    await FluentDb.save(Todo(title: 'y'));
    expect((await FluentDb.refresh<Todo>(account: 'a')).isSuccess, isA<bool>());
    expect((await FluentDb.of('b').refresh<Todo>()).isSuccess, true);
    expect(got.where((g) => g.contains('push')), ['a push x', 'b push y']);
    expect(got.last, 'b pull');
  });
}
