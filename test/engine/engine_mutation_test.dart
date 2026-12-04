// Engine behaviour (write groups, clearing a database, committed reads, cleanup) found missing by mutation testing.
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/faults.dart';
import '../helpers/guarantees.dart';
import '../helpers/query_counter.dart';
import '../helpers/relation_models.dart';
import '../helpers/schema_models.dart';
import 'package:sqflite/sqflite.dart' show Sqflite;

const Duration _limit = Duration(seconds: 5);

/// A model that records the zone value of the code that builds its row (it runs inside the task).
class Probe extends FluentStorable {
  Probe({this.id, this.table = ''});

  final int? id;
  final String table;

  static final Map<String, Set<Object?>> seen = {};

  @override
  Map<String, dynamic> buildJson() {
    (seen[table] ??= {}).add(Zone.current[#probe]);
    return {'id': id};
  }
}

class ProbeProvider extends FluentProvider<Probe> {
  ProbeProvider(this.table);

  final String table;

  @override
  String get tableName => table;

  @override
  Probe get modelSample => Probe(table: table);

  @override
  Probe fromCacheJson(Map<String, dynamic> json) => Probe(id: json['id'] as int?, table: table);
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  int counter = 0;

  tearDown(() async {
    FluentDb.resumeQueue();
    await db.close();
  });

  group('write groups', () {
    late CommentProvider comments;
    late PersonProvider people;

    Future<void> open() async {
      db = FluentTestDb(name: 'eg_${counter++}_${DateTime.now().microsecondsSinceEpoch}', persistent: true);
      final List<FluentProvider> providers = relationProviders();
      comments = providers.whereType<CommentProvider>().single;
      people = providers.whereType<PersonProvider>().single;
      await db.open(providers);
      await comments.saveAll([for (int i = 1; i <= 300; i++) Comment(id: i, text: 't$i', likes: i % 5)]);
      await people.saveAll([for (int i = 1; i <= 20; i++) Person(id: i, name: 'p$i')]);
    }

    int begins(QueryCounter c) => c.statements.where((s) => s.contains('BEGIN')).length;

    /// Runs [calls] queued behind a pause, so they are all waiting when the queue opens.
    Future<List<T>> queued<T>(List<Future<T> Function()> calls) async {
      await FluentDb.pauseQueue(dbKey: db.key);
      final List<Future<T>> started = [for (final Future<T> Function() c in calls) c()];
      FluentDb.resumeQueue(dbKey: db.key);
      return Future.wait(started).timeout(_limit);
    }

    test('a group has at most 64 calls: 200 queued deletes need at least four transactions, and each call gets its own count', () async {
      final QueryCounter counter = await QueryCounter.install();
      try {
        await open();
        counter.reset();
        final List<int> results = await queued([for (int i = 1; i <= 200; i++) () => comments.deleteById(i % 2 == 0 ? i : 1000 + i)]);
        expect(results, [for (int i = 1; i <= 200; i++) i % 2 == 0 ? 1 : 0]);
        expect(begins(counter), inInclusiveRange(4, 8), reason: counter.statements.where((s) => s.contains('BEGIN')).join('\n'));
      } finally {
        counter.uninstall();
      }
    });

    test('a single save between deletes of other tables stays in the group (one transaction), in call order', () async {
      final QueryCounter counter = await QueryCounter.install();
      try {
        await open();
        counter.reset();
        final List<Object?> r = await queued<Object?>([
          () => comments.deleteById(1),
          () => people.save(Person(id: 100, name: 'one save')),
          () => comments.deleteById(2),
          () => comments.updateById(3, {'likes': 33}),
        ]);
        expect(r[0], 1);
        expect(r[2], 1);
        expect(r[3], 1);
        expect(begins(counter), 1, reason: 'one transaction for the four calls:\n${counter.statements.join('\n')}');
        expect((await people.findById(100))?.name, 'one save');
        expect((await comments.findById(3))?.likes, 33);
      } finally {
        counter.uninstall();
      }
    });

    test('a call of a group runs in the zone of its caller, not in the zone of whoever opened the queue', () async {
      await open();
      final ProbeProvider pa = ProbeProvider('probe_a');
      final ProbeProvider pb = ProbeProvider('probe_b');
      // Two more tables in the open database: restart with them.
      await db.restart([...relationProviders(), pa, pb]);
      Probe.seen.clear();
      final CommentProvider cs = FluentDb.provider<CommentProvider>();
      await FluentDb.pauseQueue(dbKey: db.key);
      final List<Future<Object?>> calls = [
        cs.deleteById(1),
        runZoned(() => pa.save(Probe(id: 1, table: 'probe_a')), zoneValues: {#probe: 'A'}),
        runZoned(() => pb.save(Probe(id: 1, table: 'probe_b')), zoneValues: {#probe: 'B'}),
        cs.deleteById(2),
      ];
      FluentDb.resumeQueue(dbKey: db.key);
      await Future.wait(calls).timeout(_limit);
      expect(Probe.seen['probe_a'], {'A'});
      expect(Probe.seen['probe_b'], {'B'});
    });

    test('a delete in a group publishes the events of the tables it cascaded into, and the model learns its deletion time after the commit', () async {
      await open();
      final ArticleProvider articles = FluentDb.provider<ArticleProvider>();
      await articles.save(Article(title: 'with comments', comments: [Comment(text: 'c1'), Comment(text: 'c2')]));
      final Article article = (await articles.findFirst(where: FluentFilter.eq('title', 'with comments')))!;
      final Comment single = Comment(id: 250, text: 't250');
      final Comment loaded = (await comments.findById(250))!;
      expect(loaded.deletedAt, isNull);
      expect(single.id, 250);
      final List<FluentChangeEvent<dynamic>> events = [];
      final StreamSubscription<FluentChangeEvent<dynamic>> sub = FluentEngine().changeStream.listen(events.add);
      final List<Object?> r = await queued<Object?>([
        () => people.deleteById(5),
        () => articles.deleteById(article.id),
        () => comments.delete(loaded),
      ]);
      await db.settle();
      await sub.cancel();
      expect(r[0], 1);
      expect(loaded.deletedAt, isNotNull, reason: 'the soft deleted model carries its deletion time once the group committed');
      expect({for (final FluentChangeEvent<dynamic> e in events) e.table}, containsAll(['people', 'articles', 'comments']));
      expect(events.where((e) => e.table == 'comments').length, greaterThanOrEqualTo(2), reason: 'the cascade and the soft delete each announce');
    });

    test('a save of a graph in a group announces the rows it wrote into other tables, after the commit', () async {
      await open();
      final ArticleProvider articles = FluentDb.provider<ArticleProvider>();
      final List<FluentChangeEvent<dynamic>> events = [];
      final StreamSubscription<FluentChangeEvent<dynamic>> sub = FluentEngine().changeStream.listen(events.add);
      final List<Object?> r = await queued<Object?>([
        () => people.deleteById(6),
        () => articles.save(Article(title: 'graph', comments: [Comment(text: 'g1'), Comment(text: 'g2')], tags: [Tag(label: 'x')])),
        () => people.deleteById(7),
      ]);
      await db.settle();
      await sub.cancel();
      expect(r[0], 1);
      expect({for (final FluentChangeEvent<dynamic> e in events) e.table}, containsAll(['people', 'articles', 'comments', 'tags']));
      expect(await comments.count(where: FluentFilter.eq('text', 'g1')), 1);
    });

    test('grouped writes are measured: the cost model has an entry for the delete', () async {
      await open();
      FluentDb.forgetQueryStats(dbKey: db.key);
      await queued<Object?>([() => comments.deleteById(1), () => people.deleteById(1), () => comments.deleteById(2)]);
      await db.settle();
      final Set<String> actions = {for (final FluentQueryCost c in FluentDb.queryStats(dbKey: db.key).queries) c.action};
      expect(actions, contains('delete'));
    });

    test('a failing call in a group fails alone, takes nothing of its own with it, and publishes nothing', () async {
      await open();
      final List<FluentChangeEvent<dynamic>> events = [];
      final StreamSubscription<FluentChangeEvent<dynamic>> sub = FluentEngine().changeStream.listen(events.add);
      await FluentDb.pauseQueue(dbKey: db.key);
      final Future<int> a = comments.deleteById(10);
      final Future<int> bad = comments.updateWhere(FluentFilter.eq('no_such_column', 1), {'likes': 1});
      final Future<int> c = comments.deleteById(11);
      final Future<int> d = people.deleteById(1);
      FluentDb.resumeQueue(dbKey: db.key);
      await expectLater(bad.timeout(_limit), throwsA(isA<FluentException>()));
      expect(await a, 1);
      expect(await c, 1);
      expect(await d, 1);
      await db.settle();
      await sub.cancel();
      expect(events.where((e) => e.table == 'comments').map((e) => e.kind).toSet(), {FluentChangeKind.delete}, reason: 'the failed update announces nothing');
      expect(await comments.findByIds([10, 11]), isEmpty);
      expect(await people.findById(1), isNull);
      expect(FluentEngine().stats.queued, 0);
    });

    test('a group whose commit fails runs its calls one by one: every caller still gets its result and the events', () async {
      final FaultyDatabaseFactory faults = await FaultyDatabaseFactory.install();
      try {
        await open();
        final List<FluentChangeEvent<dynamic>> events = [];
        final StreamSubscription<FluentChangeEvent<dynamic>> sub = FluentEngine().changeStream.listen(events.add);
        final ArticleProvider articles = FluentDb.provider<ArticleProvider>();
        await articles.save(Article(title: 'cascade', comments: [Comment(text: 'k1'), Comment(text: 'k2')]));
        final Article article = (await articles.findFirst(where: FluentFilter.eq('title', 'cascade')))!;
        FluentDb.forgetQueryStats(dbKey: db.key);
        events.clear();
        faults.failNth(0, where: (c) => c.isCommit && (c.sql ?? '').trim().toUpperCase().startsWith('COMMIT'));
        final int splitBefore = FluentDb.engineStats().splitBatches;
        final List<Object?> r = await queued<Object?>([
          () => comments.deleteById(20),
          () => people.deleteById(2),
          () => comments.updateById(21, {'likes': 21}),
          () => articles.deleteById(article.id),
        ]);
        expect(r, [1, 1, 1, 1]);
        expect({for (final FluentQueryCost c in FluentDb.queryStats(dbKey: db.key).queries) c.action}, contains('delete'), reason: 'the calls run one by one are measured');
        expect(faults.injected, hasLength(1));
        expect(FluentDb.engineStats().splitBatches, splitBefore + 1);
        await db.settle();
        await sub.cancel();
        expect(events.where((e) => e.table == 'people'), isNotEmpty, reason: 'the retry publishes the change of every call');
        expect(events.where((e) => e.table == 'comments' && e.kind == FluentChangeKind.delete).length, greaterThanOrEqualTo(2), reason: 'the delete of the call and the cascade of the article');
        expect(await comments.count(where: FluentFilter.eq('text', 'k1')), 0, reason: 'the cascade ran');
        expect(await comments.findById(20), isNull);
        expect(await people.findById(2), isNull);
        expect((await comments.findById(21))?.likes, 21);
        faults.heal();
        await expectIntegrity(comments.db);
      } finally {
        faults.heal();
        faults.uninstall();
      }
    });
  });

  group('FluentDb.clear', () {
    late DynamicProvider items;

    Future<void> open({bool persistent = false}) async {
      db = FluentTestDb(name: 'ec_${counter++}_${DateTime.now().microsecondsSinceEpoch}', persistent: persistent);
      items = DynamicProvider('cl_items', () => [FluentDbColumn.primary(), FluentDbColumn.text('t')]);
      await db.open([items]);
      await items.db.execute('CREATE TABLE cl_parent (id INTEGER PRIMARY KEY)');
      await items.db.execute('CREATE TABLE cl_child (id INTEGER PRIMARY KEY, pid INTEGER REFERENCES cl_parent(id))');
      await items.db.execute('INSERT INTO cl_parent (id) VALUES (1)');
      await items.db.execute('INSERT INTO cl_child (id, pid) VALUES (1, 1)');
      await items.save(items.row({'t': 'x'}));
    }

    Future<int> countOf(String table) async => Sqflite.firstIntValue(await items.db.rawQuery('SELECT COUNT(*) FROM $table'))!;

    test('a parent that waits for its children is emptied on the next pass without a retry warning', () async {
      await open();
      await FluentDb.clear(dbKey: db.key);
      await db.settle();
      expect(await countOf('cl_parent'), 0);
      expect(await countOf('cl_child'), 0);
      expect(await items.count(), 0);
      expect(db.issues.where((i) => i.kind == FluentIssueKind.clearRetried), isEmpty, reason: 'waiting for a restricting key is expected, not a failure');
    });

    test('a refused delete is a typed constraint error that names what refused it, and nothing is cleared', () async {
      await open();
      await items.db.execute("CREATE TRIGGER cl_no_check BEFORE DELETE ON cl_items BEGIN SELECT RAISE(ABORT, 'CHECK constraint failed: not now'); END");
      await expectLater(
        FluentDb.clear(dbKey: db.key),
        throwsA(isA<FluentConstraintException>().having((e) => e.code, 'code', FluentErrorCode.checkViolation)),
      );
      expect(await countOf('cl_parent'), 1, reason: 'one transaction: nothing of it stays');
      expect(await items.count(), 1);
    });

    test('a foreign key that refuses the delete is a foreignKeyViolation', () async {
      db = FluentTestDb(name: 'ec_fk_${counter++}');
      items = DynamicProvider('cl_items', () => [FluentDbColumn.primary(), FluentDbColumn.text('t')]);
      await db.open([items]);
      // The child comes first: the last refusal of the pass is the key of the parent.
      await items.db.execute('CREATE TABLE cl_child (id INTEGER PRIMARY KEY, pid INTEGER REFERENCES cl_parent(id))');
      await items.db.execute('CREATE TABLE cl_parent (id INTEGER PRIMARY KEY)');
      await items.db.execute('INSERT INTO cl_parent (id) VALUES (1)');
      await items.db.execute('INSERT INTO cl_child (id, pid) VALUES (1, 1)');
      await items.db.execute("CREATE TRIGGER cl_keep_child BEFORE DELETE ON cl_child BEGIN SELECT RAISE(ABORT, 'keep'); END");
      await expectLater(
        FluentDb.clear(dbKey: db.key),
        throwsA(isA<FluentConstraintException>().having((e) => e.code, 'code', FluentErrorCode.foreignKeyViolation)),
      );
      expect(await countOf('cl_parent'), 1);
    });

    test('a failing disk is a query error with the hint to call clear again once the cause is gone', () async {
      final FaultyDatabaseFactory faults = await FaultyDatabaseFactory.install();
      try {
        await open();
        faults.failWhere((c) => c.isWrite && c.matches('DELETE FROM "cl_items"'));
        Object? error;
        try {
          await FluentDb.clear(dbKey: db.key);
        } catch (e) {
          error = e;
        }
        expect(error, isA<FluentQueryException>());
        expect((error! as FluentException).hint, contains('Nothing was cleared'));
        faults.heal();
        expect(await items.count(), 1, reason: 'nothing was cleared');
        await FluentDb.clear(dbKey: db.key);
        expect(await items.count(), 0);
      } finally {
        faults.heal();
        faults.uninstall();
      }
    });

    test('a clear forgets the measured costs of the database, also inside a transaction (after the commit)', () async {
      await open();
      for (int i = 0; i < 3; i++) {
        await items.find(where: FluentFilter.eq('t', 'x'));
      }
      expect(FluentDb.queryStats(dbKey: db.key).queries, isNotEmpty);
      await FluentDb.transaction(() => FluentDb.clear(dbKey: db.key), dbKey: db.key);
      await db.settle();
      expect(FluentDb.queryStats(dbKey: db.key).queries.where((c) => c.action == 'find'), isEmpty);
      for (int i = 0; i < 3; i++) {
        await items.find(where: FluentFilter.eq('t', 'x'));
      }
      expect(FluentDb.queryStats(dbKey: db.key).queries, isNotEmpty);
      await FluentDb.clear(dbKey: db.key);
      await db.settle();
      expect(FluentDb.queryStats(dbKey: db.key).queries.where((c) => c.action == 'find'), isEmpty, reason: 'outside a transaction too');
    });
  });

  group('merged calls', () {
    late DynamicProvider users;

    Future<void> open({bool persistent = false}) async {
      db = FluentTestDb(name: 'em_${counter++}_${DateTime.now().microsecondsSinceEpoch}', persistent: persistent);
      users = DynamicProvider('mg_users', () => [FluentDbColumn.integer('id'), FluentDbColumn.text('email', isUnique: true), FluentDbColumn.text('n')]);
      await db.open([users]);
    }

    DynamicModel u(int id, String email) => users.row({'id': id, 'email': email, 'n': 'n$id'});

    Future<List<T>> queued<T>(List<Future<T> Function()> calls) async {
      await FluentDb.pauseQueue(dbKey: db.key);
      final List<Future<T>> started = [for (final Future<T> Function() c in calls) c()];
      FluentDb.resumeQueue(dbKey: db.key);
      return Future.wait(started).timeout(_limit);
    }

    test('merged saves: every call gets its own outcomes and its own event with its items and tag', () async {
      await open();
      final List<FluentChangeEvent<dynamic>> events = [];
      final StreamSubscription<FluentChangeEvent<dynamic>> sub = FluentEngine().changeStream.listen(events.add);
      final int mergedBefore = FluentDb.engineStats().mergedSaves;
      final List<FluentSaveResult> r = await queued([
        () => users.saveAll([u(1, 'a'), u(2, 'b')], tag: 'first'),
        () => users.save(u(3, 'c'), tag: 'second'),
        () => users.saveAll([u(4, 'd'), u(5, 'e'), u(6, 'f')], tag: 'third'),
      ]);
      await db.settle();
      await sub.cancel();
      expect([for (final FluentSaveResult x in r) x.outcomes.length], [2, 1, 3]);
      expect(r.every((x) => x.inserted == x.outcomes.length), isTrue);
      expect(FluentDb.engineStats().mergedSaves - mergedBefore, 3);
      final List<FluentChangeEvent<dynamic>> mine = events.where((e) => e.table == 'mg_users').toList();
      expect([for (final FluentChangeEvent<dynamic> e in mine) (e.tag, e.items.length)], [('first', 2), ('second', 1), ('third', 3)]);
    });

    test('a merged call that changes nothing publishes nothing; an insert-only save of an existing row is skipped, silently', () async {
      await open();
      await users.save(u(1, 'a'));
      final List<FluentChangeEvent<dynamic>> events = [];
      final StreamSubscription<FluentChangeEvent<dynamic>> sub = FluentEngine().changeStream.listen(events.add);
      final FluentSaveResult r = await users.save(u(1, 'a'), strategy: FluentSaveStrategy.insertOnly);
      expect(r.outcomes, [FluentRowOutcome.skipped]);
      expect(await users.deleteById(999), 0);
      await db.settle();
      await sub.cancel();
      expect(events.where((e) => e.table == 'mg_users'), isEmpty);
    });

    test('a failing call in merged saves fails alone; the others are written, announced and measured', () async {
      await open();
      await users.save(u(1, 'taken'));
      FluentDb.forgetQueryStats(dbKey: db.key);
      final List<FluentChangeEvent<dynamic>> events = [];
      final StreamSubscription<FluentChangeEvent<dynamic>> sub = FluentEngine().changeStream.listen(events.add);
      final int before = FluentDb.engineStats().splitBatches;
      await FluentDb.pauseQueue(dbKey: db.key);
      final Future<FluentSaveResult> a = users.save(u(2, 'ok1'), tag: 'a');
      final Future<FluentSaveResult> bad = users.save(u(3, 'taken'), tag: 'bad');
      final Future<FluentSaveResult> c = users.save(u(4, 'ok2'), tag: 'c');
      FluentDb.resumeQueue(dbKey: db.key);
      await expectLater(bad.timeout(_limit), throwsA(isA<FluentConstraintException>()));
      expect((await a).inserted, 1);
      expect((await c).inserted, 1);
      await db.settle();
      await sub.cancel();
      expect(FluentDb.engineStats().splitBatches, before + 1);
      expect({for (final FluentChangeEvent<dynamic> e in events.where((e) => e.table == 'mg_users')) e.tag}, {'a', 'c'});
      expect(await users.findById(3), isNull);
      expect(FluentDb.queryStats(dbKey: db.key).queries.where((q) => q.action == 'save').fold<int>(0, (n, q) => n + q.samples), greaterThanOrEqualTo(2), reason: 'the two calls that worked were measured one by one');
    });

    test('lookups of one table share a query and every caller gets its own row or null', () async {
      await open();
      await users.saveAll([for (int i = 1; i <= 6; i++) u(i, 'e$i')]);
      final int before = FluentDb.engineStats().batchedLookups;
      final List<DynamicModel?> r = await queued([for (final int id in [3, 99, 1, 3, 6]) () => users.findById(id)]);
      expect([for (final DynamicModel? m in r) m?['id']], [3, null, 1, 3, 6]);
      expect(FluentDb.engineStats().batchedLookups - before, 4, reason: 'the two lookups of row 3 are one read');
    });

    test('lookups that load different things are answered by different queries, each caller still gets its own row', () async {
      await open();
      await users.saveAll([for (int i = 1; i <= 6; i++) u(i, 'e$i')]);
      final int before = FluentDb.engineStats().batchedLookups;
      final List<DynamicModel?> r = await queued([
        () => users.findById(1),
        () => users.findById(3, relations: FluentLoad.none),
        () => users.findById(2),
        () => users.findById(4, relations: FluentLoad.none),
        () => users.findById(5, maxDepth: 2),
      ]);
      expect([for (final DynamicModel? m in r) m?['id']], [1, 3, 2, 4, 5]);
      expect(FluentDb.engineStats().batchedLookups - before, 4, reason: 'two pairs share a query, the lookup of another depth runs alone');
    });
  });

  group('shutdown', () {
    late DynamicProvider items;

    Future<void> open() async {
      db = FluentTestDb(name: 'es_${counter++}_${DateTime.now().microsecondsSinceEpoch}');
      items = DynamicProvider('sd_items', () => [FluentDbColumn.primary(), FluentDbColumn.text('t')]);
      await db.open([items]);
    }

    test('a drain time that passes with nothing waiting reports nothing', () async {
      await open();
      final Completer<void> started = Completer<void>();
      final Completer<void> release = Completer<void>();
      final Future<void> tx = FluentDb.transaction(() async {
        started.complete();
        await release.future;
      }, dbKey: db.key);
      await started.future;
      final Future<void> shut = FluentEngine().shutdown(drainTimeout: const Duration(milliseconds: 20));
      await Future<void>.delayed(const Duration(milliseconds: 60));
      release.complete();
      await tx.timeout(_limit);
      await shut.timeout(_limit);
      expect(db.issues.where((i) => i.kind == FluentIssueKind.shutdownTimeout), isEmpty);
    });
  });

  group('transaction watchdog', () {
    late DynamicProvider items;

    Future<void> open() async {
      db = FluentTestDb(name: 'ew_${counter++}_${DateTime.now().microsecondsSinceEpoch}');
      items = DynamicProvider('wd_items', () => [FluentDbColumn.primary(), FluentDbColumn.text('t')]);
      await db.open([items], fluentConfig: const FluentConfig(transactionWatchdog: Duration(milliseconds: 20)));
      await items.save(items.row({'t': 'seed'}));
    }

    Future<(Completer<void>, Future<void>)> hold() async {
      final Completer<void> started = Completer<void>();
      final Completer<void> release = Completer<void>();
      final Future<void> tx = FluentDb.transaction(() async {
        started.complete();
        await release.future;
      }, dbKey: db.key);
      await started.future;
      return (release, tx);
    }

    Iterable<FluentIssue> watchdog() => db.issues.where((i) => i.kind == FluentIssueKind.transactionWatchdog);

    test('a waiting read is let into a transaction that waits for something else, and the slow transaction is reported once', () async {
      await open();
      final int adoptedBefore = FluentDb.engineStats().adoptedReads;
      final int completedBefore = FluentDb.engineStats().completed;
      final (Completer<void> release, Future<void> tx) = await hold();
      final Future<List<DynamicModel>> read = Zone.root.run(() => items.findAll());
      expect(await read.timeout(_limit), hasLength(1), reason: 'the read ran inside the transaction, which is waiting');
      expect(FluentDb.engineStats().adoptedReads, adoptedBefore + 1);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      release.complete();
      await tx.timeout(_limit);
      await db.settle();
      expect(watchdog(), hasLength(1), reason: 'the transaction is reported once however long it runs');
      expect(watchdog().single.title, contains('1 call(s) wait for it'));
      expect(watchdog().single.title, contains('read(s) run inside it'));
      expect(watchdog().single.title, isNot(contains('write(s) keep waiting')));
      expect(FluentEngine().stats.activeReads, 0);
      expect(FluentEngine().stats.queued, 0);
      expect(FluentDb.engineStats().completed - completedBefore, 2, reason: 'the transaction and the read it took in are both counted');
    });

    test('a write that waits is reported, never let in; a read behind that write waits for it', () async {
      await open();
      final int adoptedBefore = FluentDb.engineStats().adoptedReads;
      final (Completer<void> release, Future<void> tx) = await hold();
      final Future<FluentSaveResult> write = Zone.root.run(() => items.save(items.row({'t': 'later'})));
      final Future<List<DynamicModel>> read = Zone.root.run(() => items.findAll(orderBy: 'id'));
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(FluentDb.engineStats().adoptedReads, adoptedBefore, reason: 'a read never passes a queued write');
      expect(FluentEngine().stats.queued, 2);
      release.complete();
      await tx.timeout(_limit);
      await write.timeout(_limit);
      expect((await read.timeout(_limit)).map((r) => r['t']), ['seed', 'later'], reason: 'the read ran after the write');
      expect(watchdog(), hasLength(1));
      expect(watchdog().single.title, contains('1 write(s) keep waiting'));
      expect(watchdog().single.title, isNot(contains('read(s) run inside it')));
    });
  });

  group('reads that see committed data only', () {
    late DynamicProvider items;

    Future<void> open() async {
      db = FluentTestDb(name: 'ec2_${counter++}_${DateTime.now().microsecondsSinceEpoch}');
      items = DynamicProvider('cr_items', () => [FluentDbColumn.primary(), FluentDbColumn.text('t')]);
      await db.open([items], fluentConfig: const FluentConfig(transactionWatchdog: Duration(milliseconds: 20), committedReadTimeout: Duration(milliseconds: 60)));
    }

    FluentTask committedRead(void Function() onRun) => FluentTask(
      action: FluentDbAction.relationRead,
      table: 'cr_items',
      dbName: db.name,
      committedOnly: true,
      data: () async {
        onRun();
        return 42;
      },
    );

    test('while no write is running it is not refused, however long it waits (a paused queue is not a transaction)', () async {
      await open();
      await FluentDb.pauseQueue(dbKey: db.key);
      int runs = 0;
      final Future<Object?> read = FluentEngine().dispatch(committedRead(() => runs++));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(runs, 0);
      FluentDb.resumeQueue(dbKey: db.key);
      expect(await read.timeout(_limit), 42);
      expect(runs, 1);
    });
  });

  group('collapsed reads', () {
    test('an identical read of a lower priority that joins a waiting one never lowers it', () async {
      db = FluentTestDb(name: 'ecol_${counter++}_${DateTime.now().microsecondsSinceEpoch}');
      final DynamicProvider items = DynamicProvider('col_items', () => [FluentDbColumn.primary(), FluentDbColumn.text('t')]);
      await db.open([items]);
      await items.saveAll([items.row({'t': 'a'}), items.row({'t': 'b'})]);
      final List<String> order = [];
      await FluentDb.pauseQueue(dbKey: db.key);
      final Future<Object?> high = items.find(where: FluentFilter.eq('t', 'a'), policy: const ExecutionPolicy(priority: 10)).then((_) => order.add('high'));
      final Future<Object?> other = items.find(where: FluentFilter.eq('t', 'b')).then((_) => order.add('other'));
      final Future<Object?> low = items.find(where: FluentFilter.eq('t', 'a'), policy: ExecutionPolicy.background).then((_) => order.add('low'));
      FluentDb.resumeQueue(dbKey: db.key);
      await Future.wait([low, other, high]).timeout(_limit);
      expect(order.indexOf('other'), 2, reason: 'the high read stays ahead: $order');
    });
  });

  group('calls made while the scheduler starts tasks', () {
    test('a read called from inside a start hook still waits for the write of its database that was taken in the same pass', () async {
      final DynamicProvider a = DynamicProvider('re_a', () => [FluentDbColumn.primary(), FluentDbColumn.text('t')]);
      final DynamicProvider b = DynamicProvider('re_b', () => [FluentDbColumn.primary(), FluentDbColumn.text('t')]);
      final FluentDbKey keyA = FluentDbKey('re_a_${DateTime.now().microsecondsSinceEpoch}');
      final FluentDbKey keyB = FluentDbKey('re_b_${DateTime.now().microsecondsSinceEpoch}');
      await FluentDb.init([
        FluentGroup(dbKey: keyA, providerList: [a], inMemory: true),
        FluentGroup(dbKey: keyB, providerList: [b], inMemory: true),
      ]);
      db = FluentTestDb(name: 're_dummy');
      Future<List<DynamicModel>>? readOfB;
      bool fired = false;
      FluentEngine.observerProbe = (String hook) {
        if (hook == 'onStart' && !fired) {
          fired = true;
          readOfB = b.findAll();
        }
      };
      try {
        await FluentDb.pauseQueue();
        final Future<FluentSaveResult> writeA = a.save(a.row({'t': 'a'}));
        final Future<FluentSaveResult> writeB = b.save(b.row({'t': 'b'}));
        FluentDb.resumeQueue();
        await Future.wait([writeA, writeB]).timeout(_limit);
        expect(fired, isTrue);
        expect((await readOfB!.timeout(_limit)).map((r) => r['t']), ['b'], reason: 'called after the write of B, so it sees it');
      } finally {
        FluentEngine.observerProbe = null;
        FluentDb.resumeQueue();
        await FluentDb.close();
        FluentDbInternals.reset();
      }
    });
  });
}
