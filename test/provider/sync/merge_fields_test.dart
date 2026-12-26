// FluentConflictPolicy.mergeFields: a row changed on both sides keeps what each side changed, compared with the last server
// version, which is kept for changed rows only.
@Timeout(Duration(seconds: 60))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../helpers/fuzz.dart';
import '../../helpers/query_counter.dart';
import 'offline_models.dart';
import 'sync_todo_models.dart' show hold;

class Job extends FluentStorable with FluentSoftDeletable {
  Job({this.id, this.title = '', this.note, this.count = 0, this.tags = const {}, this.rate = 0});

  final int? id;
  final String title;
  final String? note;
  final int count;
  final Map<String, Object?> tags;
  final double rate;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title, 'note': note, 'count': count, 'tags': tags, 'rate': rate};
  static Job of(Map<String, dynamic> j) =>
      Job(id: j['id'] as int?, title: j['title'] as String, note: j['note'] as String?, count: j['count'] as int, tags: (j['tags'] as Map).cast(), rate: (j['rate'] as num).toDouble());

  @override
  String toString() => '$title/$note/$count/$tags';
}

class Jobs extends FluentProvider<Job> with FluentSyncable<Job> {
  @override
  String get tableName => 'jobs';
  @override
  Job get modelSample => Job(id: 1, note: '');
  @override
  Job fromJson(Map<String, dynamic> json) => Job.of(json);
}

/// The next version of the app: one more column.
class JobV2 extends Job {
  JobV2({super.id, super.title, super.note, super.count, super.tags, super.rate, this.place = ''});

  final String place;

  @override
  Map<String, dynamic> buildJson() => {...super.buildJson(), 'place': place};
}

class JobsV2 extends FluentProvider<JobV2> with FluentSyncable<JobV2> {
  @override
  String get tableName => 'jobs';
  @override
  JobV2 get modelSample => JobV2(id: 1, note: '');
  @override
  JobV2 fromJson(Map<String, dynamic> j) =>
      JobV2(id: j['id'] as int?, title: j['title'] as String, note: j['note'] as String?, count: j['count'] as int, tags: (j['tags'] as Map).cast(), rate: (j['rate'] as num).toDouble(), place: j['place'] as String? ?? '');
}

/// A table matched with the server by another column than its key.
class CodedJobs extends Jobs {
  @override
  Job get modelSample => CodedJob(id: 1, note: '');
  @override
  Job fromJson(Map<String, dynamic> j) => CodedJob(id: j['id'] as int?, title: j['title'] as String, note: j['note'] as String?, count: j['count'] as int);
}

class CodedJob extends Job {
  CodedJob({super.id, super.title, super.note, super.count});
  @override
  FluentTableConfig get tableConfig => const FluentTableConfig(serverKey: ['title']);
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late Jobs jobs;
  const FluentConflictPolicy<Job> fields = FluentConflictPolicy.mergeFields();

  setUp(() async {
    db = FluentTestDb(persistent: true);
    jobs = Jobs();
    await db.open([jobs]);
  });
  tearDown(() => db.close());

  Future<FluentSyncResult<Job>> pull(List<Job> rows, {FluentConflictPolicy<Job> policy = fields, List<Object> deleted = const []}) async {
    final FluentSyncResult<Job> r = await jobs.syncWithServer(strategy: FluentSyncStrategy.pull, conflicts: policy, onPull: (_) async => FluentPullResult(items: rows, deletedKeys: deleted));
    expect(r.isSuccess, isTrue, reason: '${r.error}');
    return r;
  }

  Future<List<String>> push({List<Job> updated = const [], Future<void> Function()? during, FluentPushResult<Job>? answer}) async {
    final List<String> sent = [];
    await jobs.syncWithServer(
      strategy: FluentSyncStrategy.push,
      conflicts: fields,
      onPush: (b) async {
        sent.addAll([for (final Job j in b.changed) '$j']);
        await during?.call();
        return answer ?? FluentPushResult.accepted(updated: updated);
      },
    );
    return sent;
  }

  Future<String> row([int id = 1]) async => '${await jobs.findById(id)}';
  Future<int> kept() async => (await jobs.executor.rawQuery("SELECT COUNT(*) AS n FROM __fluent_sync_base WHERE row_key <> ''")).first['n']! as int;

  group('fields', () {
    test('each side changed another field: both stay, the local one is sent, then nothing is kept', () async {
      await pull([Job(id: 1, title: 'a', note: 'n')]);
      expect(await kept(), 0);
      await jobs.updateById(1, {'title': 'mine'});
      expect(await kept(), 1);
      final FluentSyncResult<Job> r = await pull([Job(id: 1, title: 'a', note: 'theirs', count: 3)]);
      expect(r.conflicts, 1);
      expect(await row(), 'mine/theirs/3/{}');
      expect(await push(), ['mine/theirs/3/{}']);
      expect(await kept(), 0);
      expect(await push(), isEmpty);
    });

    for (final (bool serverWins, String expected) in [(false, 'mine/x/0/{}'), (true, 'theirs/x/0/{}')]) {
      test('both changed the same field: ${serverWins ? 'the server' : 'the device'} wins it, other fields stay merged', () async {
        await pull([Job(id: 1, title: 'a', note: 'n')]);
        await jobs.updateById(1, {'title': 'mine', 'note': 'x'});
        await pull([Job(id: 1, title: 'theirs', note: 'n')], policy: FluentConflictPolicy.mergeFields(serverWins: serverWins));
        expect(await row(), expected);
        expect(await push(), [expected]);
      });
    }

    test('nothing of the local change is left: the row counts as sent', () async {
      await pull([Job(id: 1, title: 'a'), Job(id: 2, title: 'a')]);
      await jobs.updateById(1, {'title': 'same'});
      await jobs.updateById(2, {'title': 'mine'});
      await pull([Job(id: 1, title: 'same', count: 5)]);
      await pull([Job(id: 2, title: 'theirs')], policy: const FluentConflictPolicy.mergeFields(serverWins: true));
      expect([await row(), await row(2)], ['same/null/5/{}', 'theirs/null/0/{}']);
      expect(await jobs.pendingSyncCount(), 0);
      expect(await kept(), 0);
    });

    test('a change made back to the server value is no change any more', () async {
      await pull([Job(id: 1, title: 'a')]);
      await jobs.updateById(1, {'title': 'b'});
      await jobs.updateById(1, {'title': 'a'});
      await pull([Job(id: 1, title: 'c')]);
      expect(await row(), 'c/null/0/{}');
      expect(await jobs.pendingSyncCount(), 0);
    });

    test('several pulls: the kept version moves on with the server', () async {
      await pull([Job(id: 1, title: 'a', note: 'n')]);
      await jobs.updateById(1, {'title': 'mine'});
      await pull([Job(id: 1, title: 'a', note: 'n2')]);
      await jobs.updateById(1, {'note': 'my note'});
      await pull([Job(id: 1, title: 'a', note: 'n2', count: 7)]);
      expect(await row(), 'mine/my note/7/{}');
      expect(await kept(), 1);
    });

    test('the same row twice in one answer: the last one counts', () async {
      await pull([Job(id: 1, title: 'a')]);
      await jobs.updateById(1, {'title': 'mine'});
      await pull([Job(id: 1, title: 'a', count: 1), Job(id: 1, title: 'a', count: 2)]);
      expect(await row(), 'mine/null/2/{}');
      expect(await push(), ['mine/null/2/{}']);
    });

    test('null, a value set to null, JSON with its keys in another order, infinity', () async {
      await pull([Job(id: 1, title: 'a', note: 'n', tags: {'a': 1, 'b': 2}), Job(id: 2, title: 'a', rate: double.infinity), Job(id: 3, tags: {'a': 1})]);
      await jobs.updateById(1, {'note': null});
      await pull([Job(id: 1, title: 'b', note: 'n', tags: {'b': 2, 'a': 1})]);
      expect(await row(), startsWith('b/null/0/'));
      await jobs.updateById(2, {'title': 'mine'});
      await pull([Job(id: 2, title: 'a', rate: double.infinity, count: 2)]);
      expect(await row(2), 'mine/null/2/{}');
      // The server only wrote the keys in another order: the local change of the map stays, also when the server wins.
      await pull([Job(id: 3, tags: {'a': 1, 'b': 2})]);
      await jobs.updateById(3, {'tags': {'a': 9, 'b': 2}});
      await pull([Job(id: 3, tags: {'b': 2, 'a': 1})], policy: const FluentConflictPolicy.mergeFields(serverWins: true));
      expect((await jobs.findById(3))!.tags, {'a': 9, 'b': 2});
    });

    test('every way to change a row keeps its server version', () async {
      final Map<String, Future<Object?> Function()> ways = {
        'save': () => jobs.save(Job(id: 1, title: 'mine', note: 'n')),
        'saveAll': () => jobs.saveAll([Job(id: 1, title: 'mine', note: 'n'), Job(id: 9, title: 'new')]),
        'update': () => jobs.update(Job(id: 1, title: 'mine', note: 'n')),
        'updateWhere': () => jobs.updateWhere(FluentFilter.eq('note', 'n'), {'title': 'mine'}),
        'in a transaction': () => FluentDb.transaction<int>(() async {
          await jobs.updateById(1, {'title': 'x'});
          return jobs.updateById(1, {'title': 'mine'});
        }, dbKey: db.key),
      };
      for (final MapEntry<String, Future<Object?> Function()> way in ways.entries) {
        await pull([Job(id: 1, title: 'a', note: 'n')], policy: const FluentConflictPolicy.keepServer());
        await pull(const []);
        await way.value();
        await pull([Job(id: 1, title: 'a', note: 'theirs')]);
        expect(await row(), 'mine/theirs/0/{}', reason: way.key);
      }
    });

    test('a change rolled back keeps nothing', () async {
      await pull([Job(id: 1, title: 'a')]);
      await expectLater(
        FluentDb.transaction(() async {
          await jobs.updateById(1, {'title': 'x'});
          throw const FormatException();
        }, dbKey: db.key),
        throwsA(anything),
      );
      expect(await kept(), 0);
      await pull([Job(id: 1, title: 'b')]);
      expect(await row(), 'b/null/0/{}');
    });
  });

  group('what stays like keepLocal', () {
    test('the default policy keeps the whole local row, and keeps no server version', () async {
      await pull([Job(id: 1, title: 'a')], policy: const FluentConflictPolicy.keepLocal());
      await jobs.updateById(1, {'title': 'mine'});
      await pull([Job(id: 1, title: 'a', count: 5)], policy: const FluentConflictPolicy.keepLocal());
      expect(await row(), 'mine/null/0/{}');
      expect(await jobs.executor.rawQuery("SELECT 1 FROM sqlite_master WHERE name = '__fluent_sync_base'"), isEmpty);
    });

    test('a row changed before the first use stays whole once, later server changes are merged', () async {
      await pull([Job(id: 1, title: 'a')], policy: const FluentConflictPolicy.keepLocal());
      await jobs.updateById(1, {'title': 'mine'});
      await pull([Job(id: 1, title: 'a', count: 5)]);
      expect(await row(), 'mine/null/0/{}');
      await pull([Job(id: 1, title: 'a', count: 5, note: 'late')]);
      expect(await row(), 'mine/late/0/{}');
    });

    test('a new local row under a key the server uses stays whole', () async {
      await pull(const []);
      await jobs.save(Job(id: 1, title: 'mine'));
      await pull([Job(id: 1, title: 'theirs', count: 5)]);
      expect(await row(), 'mine/null/0/{}');
    });

    test('a local deletion wins; a row the server deleted stays when it was changed here', () async {
      await pull([Job(id: 1, title: 'a'), Job(id: 2, title: 'a'), Job(id: 3, title: 'a')]);
      await jobs.deleteById(1);
      await jobs.updateById(2, {'title': 'mine'});
      await jobs.trash.deleteForeverWhere(FluentFilter.eq('id', 1));
      await jobs.deleteById(3);
      await pull([Job(id: 1, title: 'b'), Job(id: 3, title: 'b')], deleted: [2]);
      expect([await row(), await row(2), await row(3)], ['null', 'mine/null/0/{}', 'null']);
    });
  });

  group('pushes', () {
    test('an edit during the push is compared with what was sent', () async {
      await pull([Job(id: 1, title: 'a', note: 'n')]);
      await jobs.updateById(1, {'title': 'one'});
      expect(await push(during: () => jobs.updateById(1, {'note': 'two'})), ['one/n/0/{}']);
      // Another device changed the title the server got from here.
      await pull([Job(id: 1, title: 'other', note: 'n')]);
      expect(await row(), 'other/two/0/{}');
      expect(await push(), ['other/two/0/{}']);
    });

    test('the answer of the server to a push counts as its version', () async {
      await pull([Job(id: 1, title: 'a')]);
      await jobs.updateById(1, {'title': 'one'});
      await push(updated: [Job(id: 1, title: 'ONE', count: 1)], during: () => jobs.updateById(1, {'note': 'two'}));
      await pull([Job(id: 1, title: 'ONE', count: 2)]);
      expect(await row(), 'ONE/two/2/{}');
      // The edit made during the push is newer than the answer, also when the server wins otherwise.
      await push();
      await jobs.updateById(1, {'title': 'sent'});
      await push(updated: [Job(id: 1, title: 'SENT', note: 'two')], during: () => jobs.updateById(1, {'title': 'edited'}));
      expect(await row(), 'edited/two/0/{}');
      expect(await jobs.pendingSyncCount(), 1);
    });

    test('a new row edited during its first push is merged from then on', () async {
      await pull(const []);
      await jobs.save(Job(id: 1, title: 'new'));
      await push(during: () => jobs.updateById(1, {'note': 'mine'}));
      await pull([Job(id: 1, title: 'theirs')]);
      expect(await row(), 'theirs/mine/0/{}');
    });

    test('the answer got lost: the pull brings the sent change back, nothing is sent twice', () async {
      await pull([Job(id: 1, title: 'a')]);
      await jobs.updateById(1, {'title': 'one'});
      await push(answer: const FluentPushResult.failed('no answer'));
      await pull([Job(id: 1, title: 'one', count: 1)]);
      expect(await row(), 'one/null/1/{}');
      expect(await push(), isEmpty);
    });

    test('a refused row waits, and goes again when the merge changed it', () async {
      await pull([Job(id: 1, title: 'a')]);
      await jobs.updateById(1, {'title': 'bad'});
      await push(answer: const FluentPushResult.accepted(rejected: [1]));
      await pull([Job(id: 1, title: 'a')]);
      expect(await push(), isEmpty);
      await pull([Job(id: 1, title: 'a', count: 2)]);
      expect(await push(), ['bad/null/2/{}']);
    });
  });

  group('storage', () {
    test('a change made after a restart, before any sync, is merged; also with a column added by the update', () async {
      await pull([Job(id: 1, title: 'a', note: 'n'), Job(id: 2, title: 'a')]);
      await jobs.updateById(2, {'title': 'before'});
      final JobsV2 next = JobsV2();
      await db.restart([next]);
      await next.updateById(1, {'title': 'mine'});
      final FluentSyncResult<JobV2> r = await next.syncWithServer(
        strategy: FluentSyncStrategy.pull,
        conflicts: const FluentConflictPolicy.mergeFields(),
        onPull: (_) async => FluentPullResult(items: [JobV2(id: 1, title: 'a', note: 'theirs', place: 'p'), JobV2(id: 2, title: 'a', count: 4, place: 'p')]),
      );
      expect(r.isSuccess, isTrue, reason: '${r.error}');
      expect('${await next.findById(1)}', 'mine/theirs/0/{}');
      expect((await next.findById(1))!.place, 'p');
      expect('${await next.findById(2)}', 'before/null/4/{}');
    });

    test('deleting, clearing and dropping changes leave no kept version', () async {
      await pull([Job(id: 1), Job(id: 2), Job(id: 3)]);
      await jobs.updateAll([Job(id: 1, title: 'x'), Job(id: 2, title: 'x'), Job(id: 3, title: 'x')]);
      expect(await kept(), 3);
      await jobs.trash.deleteForeverById(1);
      await jobs.deleteById(1);
      await jobs.trash.deleteForeverById(1);
      expect(await kept(), 2);
      await jobs.forgetPendingChanges();
      await pull(const []);
      expect(await kept(), 0);
      await jobs.updateById(2, {'title': 'y'});
      await jobs.clearTable();
      expect(await kept(), 0);
      await pull([Job(id: 1, title: 'a')]);
      await jobs.updateById(1, {'title': 'y'});
      expect(await kept(), 1, reason: 'the table still keeps versions');
    });

    test('auto sync with another policy turns it off', () async {
      await pull([Job(id: 1, title: 'a')]);
      await jobs.updateById(1, {'title': 'mine'});
      final FluentAutoSync sync = await FluentDb.autoSync(() => FluentSyncSetup(groups: const [], stableFor: Duration.zero, routes: [FluentRoute.state<Job>(onPull: (_) async => const FluentPullResult(), window: hold)]));
      expect(await kept(), 0);
      await jobs.save(Job(id: 2));
      await jobs.updateById(1, {'title': 'again'});
      expect(await kept(), 0);
      await sync.stop();
    });

    test('a worker merges with what the app kept; without the table of the app it makes none and keeps the local row', () async {
      addTearDown(() => FluentLifecycleHooks.workerMode = false);
      await pull([Job(id: 1, title: 'a')], policy: const FluentConflictPolicy.keepLocal());
      FluentLifecycleHooks.workerMode = true;
      await jobs.updateById(1, {'title': 'mine'});
      await pull([Job(id: 1, title: 'a', count: 1)]);
      expect(await row(), 'mine/null/0/{}');
      expect(await jobs.executor.rawQuery("SELECT 1 FROM sqlite_master WHERE name = '__fluent_sync_base'"), isEmpty);
      FluentLifecycleHooks.workerMode = false;
      await pull([Job(id: 1, title: 'a', count: 1)]);
      FluentLifecycleHooks.workerMode = true;
      await pull([Job(id: 1, title: 'a', count: 1, note: 'n')]);
      expect(await row(), 'mine/n/0/{}');
    });

    test('another server key than the primary key', () async {
      final CodedJobs coded = CodedJobs();
      await db.close();
      db = FluentTestDb(persistent: true);
      await db.open([coded]);
      jobs = coded;
      await pull([CodedJob(id: 1, title: 'k', note: 'n')]);
      await jobs.updateById(1, {'note': 'mine'});
      await pull([CodedJob(title: 'k', note: 'n', count: 3)]);
      expect(await row(), 'k/mine/3/{}');
    });

    test('a table that does not merge pays nothing; one that does pays when a row changes first', () async {
      final QueryCounter counter = await QueryCounter.install();
      addTearDown(counter.uninstall);
      await db.restart([jobs = Jobs()]);
      Future<List<String>> cost(Future<Object?> Function() body) async {
        counter.reset();
        await body();
        return [...counter.statements, ...counter.batchStatements];
      }

      await pull([Job(id: 1), Job(id: 2)], policy: const FluentConflictPolicy.keepLocal());
      await jobs.updateById(1, {'title': 'warm'});
      final List<String> plain = await cost(() => jobs.updateById(2, {'title': 'x'}));
      expect(plain.where((s) => s.contains('__fluent_sync_base')), isEmpty);
      await pull([for (int i = 3; i < 303; i++) Job(id: i)]);
      final List<String> first = await cost(() => jobs.updateWhere(FluentFilter.gt('id', 2), {'title': 'x'}));
      expect(first.where((s) => s.contains('INSERT OR REPLACE INTO __fluent_sync_base')), hasLength(300));
      expect(first.length, lessThan(300 + 12));
      final List<String> again = await cost(() => jobs.updateWhere(FluentFilter.gt('id', 2), {'title': 'y'}));
      expect(again.length, lessThanOrEqualTo(plain.length + 3), reason: again.join('\n'));
      expect(await kept(), 300);
      // The merge of a page: a few reads, one write per changed row.
      final List<String> merge = await cost(() => pull([for (int i = 3; i < 303; i++) Job(id: i, count: 1)]));
      expect(merge.where((s) => s.toUpperCase().startsWith('QUERY')).length, lessThan(30), reason: '${merge.length} statements');
      expect(await row(302), 'y/null/1/{}');
    });
  });

  test('a reference is one field: the row takes the new parent, and the parent is stored', () async {
    await db.close();
    db = FluentTestDb();
    final Leaves leaves = Leaves();
    await db.open([leaves]);
    Future<void> pullLeaves(List<Leaf> rows, {bool serverWins = false}) async {
      final FluentSyncResult<Leaf> r = await leaves.syncWithServer(strategy: FluentSyncStrategy.pull, conflicts: FluentConflictPolicy.mergeFields(serverWins: serverWins), onPull: (_) async => FluentPullResult(items: rows));
      expect(r.isSuccess, isTrue, reason: '${r.error}');
    }

    Future<Object?> parent() async => (await leaves.executor.rawQuery('SELECT parent_id FROM leaves WHERE id = 3')).first['parent_id'];
    await pullLeaves([Leaf(id: 1, name: 'p1'), Leaf(id: 3, name: 'c', parent: Leaf(id: 1, name: 'p1'))]);
    expect(await parent(), 1);
    await leaves.updateById(3, {'name': 'mine'});
    await pullLeaves([Leaf(id: 3, name: 'c', parent: Leaf(id: 2, name: 'p2'))]);
    expect((await leaves.findById(3))!.name, 'mine');
    expect(await parent(), 2);
    expect((await leaves.findById(2))!.name, 'p2');
    // Not loaded: the reference stays, and a local change of it is still to be sent.
    await leaves.updateById(3, {'name': 'c', 'parent_id': 1});
    await pullLeaves([Leaf(id: 3, name: 'theirs')], serverWins: true);
    expect(await parent(), 1);
    expect((await leaves.findById(3))!.name, 'theirs');
    expect(await leaves.pendingSyncCount(), 1);
  });

  test('a merge is no local change for event routes', () async {
    final List<String> sent = [];
    final FluentAutoSync sync = await FluentDb.autoSync(
      () => FluentSyncSetup(
        groups: const [],
        stableFor: Duration.zero,
        routes: [
          FluentRoute.state<Job>(onPull: (_) async => FluentPullResult(items: [Job(id: 1, title: 'a', count: 5)]), window: hold, conflicts: fields),
          FluentRoute.event<Job>(
            'log',
            when: (o, n) => true,
            window: hold,
            send: FluentSend.one((e) async {
              sent.add('${e.model}');
              return const FluentSendResult.sent();
            }),
          ),
        ],
      ),
    );
    await jobs.refresh();
    await jobs.updateById(1, {'title': 'mine'});
    await jobs.refresh();
    expect(await row(), 'mine/null/5/{}');
    await sync.syncNow();
    expect(sent, ['mine/null/5/{}']);
    expect((await sync.stats()).routes.first.conflicts, greaterThan(0));
    await sync.stop();
  });

  test('random edits on both sides give what a three-way merge gives', () async {
    const List<String> names = ['title', 'note', 'count'];
    for (final int seed in fuzzSeeds(base: 77000)) {
      await db.close();
      db = FluentTestDb(persistent: true);
      jobs = Jobs();
      await db.open([jobs]);
      final Map<int, Map<String, Object?>> server = {for (int i = 1; i <= 3; i++) i: {'title': 't', 'note': 'n', 'count': 0}};
      final Map<int, Map<String, Object?>> local = {}, base = {};
      final Set<int> dirty = {};
      Job job(int id, Map<String, Object?> m) => Job(id: id, title: m['title']! as String, note: m['note'] as String?, count: m['count']! as int);
      Object? value(FluentFuzz f, String name) => name == 'count' ? f.intIn(0, 3) : (name == 'note' && f.chance(0.3) ? null : f.pick(const ['x', 'y', 'z']));
      void receive(int id, Map<String, Object?> theirs, bool serverWins) {
        if (!dirty.contains(id)) {
          local[id] = Map.of(theirs);
        } else {
          final Map<String, Object?> b = base[id]!, mine = local[id]!;
          for (final String n in names) {
            if (mine[n] == b[n] || (serverWins && theirs[n] != b[n])) mine[n] = theirs[n];
          }
          if (names.every((n) => mine[n] == theirs[n])) dirty.remove(id);
        }
        base[id] = Map.of(theirs);
      }

      Future<void> editLocal(int id, Map<String, Object?> set, bool whole) async {
        local[id]!.addAll(set);
        dirty.add(id);
        whole ? await jobs.save(job(id, local[id]!)) : await jobs.updateById(id, set);
      }

      Future<void> fullPull(bool serverWins) async {
        await pull([for (final MapEntry<int, Map<String, Object?>> e in server.entries) job(e.key, e.value)], policy: FluentConflictPolicy.mergeFields(serverWins: serverWins));
        server.forEach((id, m) => receive(id, m, serverWins));
      }

      await fullPull(false);
      await runSequence(
        seed: seed,
        steps: 25,
        next: (f, _) {
          final int id = f.intIn(1, 3);
          Map<String, Object?> some() => {for (final String n in f.subset(names)) n: value(f, n)};
          final Map<String, Object?> set = some();
          final bool flag = f.chance(0.4);
          return switch (f.weighted({'local': 6, 'server': 5, 'pull': 3, 'push': 2, 'live': 3, 'restart': 1})) {
            'local' => FuzzOp('local $id $set', () async => set.isEmpty ? null : await editLocal(id, set, flag)),
            'server' => FuzzOp('server $id $set', () async => server[id]!.addAll(set)),
            'pull' => FuzzOp('pull serverWins: $flag', () => fullPull(flag)),
            'live' => FuzzOp('live $id', () async {
              expect((await jobs.applyLive(items: [job(id, server[id]!)], conflicts: fields)).isSuccess, isTrue);
              receive(id, server[id]!, false);
            }),
            'push' => FuzzOp('push, during it $id $set', () async {
              await push(
                during: () async {
                  for (final int d in dirty) {
                    server[d] = Map.of(local[d]!);
                    base[d] = Map.of(local[d]!);
                  }
                  dirty.clear();
                  if (flag && set.isNotEmpty) await editLocal(id, set, false);
                },
              );
            }),
            _ => FuzzOp('restart', () async => db.restart([jobs = Jobs()])),
          };
        },
        check: (_) async {
          for (final MapEntry<int, Map<String, Object?>> e in local.entries) {
            expect(await row(e.key), '${job(e.key, e.value)}', reason: 'row ${e.key}');
          }
          expect(await jobs.pendingSyncCount(), dirty.length, reason: 'waiting: $dirty');
          expect(await kept(), dirty.length, reason: 'kept versions');
        },
      );
    }
  });
}
