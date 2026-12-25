// dev.8.4 (audit of step 1): who may store an answer, and how long a claim holds. An answer that comes after another
// executor took the database is dropped (it may be older than what that one stored); a `syncWithServer` of the app keeps
// the database until it ends, also when auto sync stops meanwhile; a short `leaseFor` takes nobody's claim; a cancelled
// call does not end the wait of another one; a worker that left something to the app says so.
@Timeout(Duration(seconds: 60))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common/sqflite.dart' show Database, OpenDatabaseOptions, databaseFactory;

import '../../helpers/query_counter.dart';
import 'sync_todo_models.dart';

/// A row the server knows by another key.
class Note extends FluentStorable {
  Note({this.id, this.serverId, required this.title});

  final int? id;
  final int? serverId;
  final String title;

  @override
  FluentTableConfig get tableConfig => const FluentTableConfig(serverKey: ['server_id']);

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'server_id': serverId, 'title': title};

  @override
  List<FluentDbColumn> get tableSchema => [FluentDbColumn.integer('server_id'), FluentDbColumn.text('title')];
}

class NoteProvider extends FluentProvider<Note> with FluentSyncable<Note> {
  @override
  String get tableName => 'notes';

  @override
  Note get modelSample => Note(title: '');

  @override
  Note fromJson(Map<String, dynamic> json) => Note(id: json['id'] as int?, serverId: json['server_id'] as int?, title: json['title'] as String);
}

void main() {
  setUpFluentTests();

  late FluentTestDb db;
  late TodoProvider todos;
  late NoteProvider notes;
  late String path;

  Future<void> open() async {
    db = FluentTestDb(persistent: true);
    db.clock.set(DateTime.utc(2026, 12, 9, 12));
    todos = TodoProvider();
    notes = NoteProvider();
    await db.open([OrderProvider(), todos, notes]);
    path = todos.db.path;
  }

  setUp(open);
  tearDown(() => db.close());

  Future<R> outside<R>(Future<R> Function(Database raw) body) async {
    final Database raw = await databaseFactory.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
    try {
      return await body(raw);
    } finally {
      await raw.close();
    }
  }

  Future<Map<String, Object?>> claim() => outside((raw) async => (await raw.rawQuery('SELECT * FROM __fluent_sync_owner')).single);
  Future<int> heldFor() async => ((await claim())['alive_until']! as int) - FluentClock.millis;
  Future<void> claimBy(String owner, String kind, Duration hold) =>
      outside((raw) => raw.rawUpdate('UPDATE __fluent_sync_owner SET owner = ?, kind = ?, alive_until = ?, wanted = 0 WHERE id = 1', [owner, kind, FluentClock.millis + hold.inMilliseconds]));

  FluentRoute event() => FluentRoute.event<Order>('orders', when: (o, n) => true, window: hold, send: FluentSend.one((e) async => const FluentSendResult.sent()));
  Future<FluentAutoSync> autoSync([List<FluentRoute>? routes]) => FluentDb.autoSync(() => FluentSyncSetup(groups: const [], routes: routes ?? [event()], stableFor: Duration.zero));

  /// The app ran auto sync once: the file has the sync tables.
  Future<void> once() async {
    final FluentAutoSync s = await autoSync();
    await s.syncNow();
    await s.stop();
  }

  Future<FluentSyncRunReport> work(List<FluentRoute> routes, {Duration leaseFor = const Duration(minutes: 5)}) =>
      FluentDb.runSync(() => FluentSyncSetup(groups: const [], routes: routes, leaseFor: leaseFor, leaseRenewEvery: leaseFor ~/ 2));

  Future<FluentSyncResult<Todo>> push(Future<FluentPushResult<Todo>> Function(FluentSyncBatch<Todo> b) onPush, {FluentCancelToken? cancel}) =>
      todos.syncWithServer(strategy: FluentSyncStrategy.push, onPush: onPush, cancel: cancel);

  /// Another executor of [kind] takes the database, stores a newer row 1 and moves the pull on; [free]: and is done.
  Future<void> takenBy(String kind, {bool free = false}) async {
    await claimBy('$kind-x', kind, free ? Duration.zero : const Duration(minutes: 5));
    await outside((raw) async {
      await raw.rawUpdate("UPDATE todos SET title = 'newer', synced_version = sync_version WHERE id = 1");
      await raw.rawInsert('INSERT OR REPLACE INTO __fluent_sync_state (tbl, last_pull) VALUES (?, ?)', ['todos', FluentClock.millis + 60000]);
    });
  }

  FluentPullResult<Todo> older() => FluentPullResult(items: [Todo(id: 1, title: 'older')], serverTime: FluentClock.now());

  group('a late answer of an executor that lost the database is not stored', () {
    setUp(() async {
      await once();
      await todos.save(Todo(id: 1, title: 'a'));
    });

    for (final bool free in [false, true]) {
      final String when = free ? 'the app is done already' : 'the app still syncs';
      test('a worker, a page of a pull ($when): neither its rows nor its time', () async {
        await push((b) async => const FluentPushResult.accepted());
        final int newer = FluentClock.millis + 60000;
        final FluentSyncRunReport r = await work([
          FluentRoute.state<Todo>(onPull: (q) async {
            await takenBy('app', free: free);
            return older();
          }),
        ]);
        expect((await todos.findById(1))!.title, 'newer');
        expect((await todos.lastPull())!.millisecondsSinceEpoch, newer);
        expect((r.pulled, r.errors.length, r.retryLater), (0, 0, true));
        expect((await claim())['owner'], 'app-x', reason: 'not taken back');
      });

      test('a worker, the `updated` of a push ($when)', () async {
        await work([
          FluentRoute.state<Todo>(onPush: (b) async {
            await takenBy('app', free: free);
            return FluentPushResult.accepted(updated: [Todo(id: 1, title: 'older')]);
          }),
        ]);
        expect((await todos.findById(1))!.title, 'newer');
        expect(await todos.pendingSyncCount(), 0);
      });

      test('auto sync of the app, frozen past its claim, a worker synced meanwhile (${free ? 'done' : 'still there'}); the next run asks again', () async {
        await push((b) async => const FluentPushResult.accepted());
        int asked = 0;
        final FluentAutoSync s = await autoSync([
          FluentRoute.state<Todo>(onPull: (q) async {
            if (asked++ > 0) return FluentPullResult(items: [Todo(id: 1, title: 'newest')], serverTime: FluentClock.now());
            await takenBy('worker', free: free);
            return older();
          }),
        ]);
        if (asked == 0) await s.syncNow();
        expect((await todos.findById(1))!.title, isNot('older'));
        await claimBy('worker-x', 'worker', Duration.zero);
        await s.syncNow();
        expect((await todos.findById(1))!.title, 'newest');
        await s.stop();
      });
    }

    test('syncWithServer of the app: it fails with the reason and stores nothing; a retry takes the database back', () async {
      await push((b) async => const FluentPushResult.accepted());
      int asked = 0;
      Future<FluentSyncResult<Todo>> pull({int retries = 0}) => todos.syncWithServer(
        strategy: FluentSyncStrategy.pull,
        retries: retries,
        retryDelay: Duration.zero,
        onPull: (q) async {
          if (asked++ > 0) return FluentPullResult(items: [Todo(id: 1, title: 'newest')], serverTime: FluentClock.now());
          await takenBy('worker', free: true);
          return older();
        },
      );
      final FluentSyncResult<Todo> r = await pull();
      expect((r.isSuccess, r.isCancelled, r.pulled), (false, false, 0));
      expect(r.errorMessage, contains('took this database over'));
      expect((await todos.findById(1))!.title, 'newer');
      asked = 0;
      expect((await pull(retries: 1)).isSuccess, isTrue);
      expect((await todos.findById(1))!.title, 'newest');
      expect((await claim())['kind'], 'app');
      expect(await heldFor(), lessThanOrEqualTo(0));
    });

    test('a worker does not take back what the app took and gave back: its renewal leaves the claim alone', () async {
      await push((b) async => const FluentPushResult.accepted());
      await work([
        FluentRoute.state<Todo>(onPull: (q) async {
          await takenBy('app', free: true);
          for (int i = 0; i < 3; i++) {
            db.clock.advance(const Duration(seconds: 21));
            await Future<void>.delayed(const Duration(milliseconds: 40));
          }
          return older();
        }),
      ]);
      expect((await todos.findById(1))!.title, 'newer');
      expect((await claim())['owner'], 'app-x');
    });

    for (final bool byCall in [false, true]) {
      test('the app took the database back from the worker before its old answer came (${byCall ? 'a syncWithServer' : 'the renewal of auto sync'}): dropped too', () async {
        await push((b) async => const FluentPushResult.accepted());
        await notes.save(Note(id: 1, title: 'n'));
        final Completer<void> inCall = Completer(), go = Completer();
        final FluentAutoSync s = await autoSync([
          FluentRoute.state<Todo>(onPull: (q) async {
            if (inCall.isCompleted) return const FluentPullResult(items: []);
            inCall.complete();
            await go.future;
            return older();
          }),
        ]);
        final Future<void> run = s.syncNow();
        await inCall.future;
        await takenBy('worker', free: !byCall);
        db.clock.advance(const Duration(minutes: 2, seconds: 1)); // the renewal: it takes a free claim, else it learns of the loss
        await Future<void>.delayed(const Duration(milliseconds: 100));
        if (byCall) {
          expect((await claim())['kind'], 'worker');
          await claimBy('worker-x', 'worker', Duration.zero);
          await notes.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (b) async => const FluentPushResult.accepted());
        }
        expect((await claim())['kind'], 'app');
        go.complete();
        await run;
        expect((await todos.findById(1))!.title, 'newer');
        await s.stop();
      });
    }

    test('a claim that only ran out, with nobody taking it, is still ours: the answer is stored', () async {
      await push((b) async => const FluentPushResult.accepted());
      final FluentSyncRunReport r = await work([
        FluentRoute.state<Todo>(onPull: (q) async {
          db.clock.advance(const Duration(minutes: 30));
          return older();
        }),
      ]);
      expect(r.pulled, 1);
      expect((await todos.findById(1))!.title, 'older');
    });

    test('the pages before the loss stay, with their cursor; the one after is asked again', () async {
      await push((b) async => const FluentPushResult.accepted());
      final List<Object?> cursors = [];
      Future<FluentPullResult<Todo>> page(FluentPullRequest q, {bool lose = false}) async {
        cursors.add(q.cursor);
        if (q.cursor == null) return FluentPullResult(items: [Todo(id: 10, title: 'p0')], hasMore: true, cursor: 'c1', serverTime: FluentClock.now());
        if (lose) await claimBy('app-x', 'app', Duration.zero);
        return FluentPullResult(items: [Todo(id: 11, title: 'p1')]);
      }

      expect((await work([FluentRoute.state<Todo>(onPull: (q) => page(q, lose: true))])).pulled, 1);
      expect(await todos.findById(11), isNull);
      expect((await work([FluentRoute.state<Todo>(onPull: page)])).pulled, 1);
      expect(cursors, [null, 'c1', 'c1']);
      expect(await todos.count(), 3);
    });

    test('the server key of a pushed row is kept all the same: nobody sends the row again', () async {
      await notes.save(Note(id: 1, title: 'mine'));
      await work([
        FluentRoute.state<Note>(onPush: (b) async {
          await claimBy('app-x', 'app', Duration.zero);
          return FluentPushResult.accepted(updated: [Note(id: 1, serverId: 77, title: 'older')]);
        }),
      ]);
      final Note n = (await notes.findById(1))!;
      expect((n.serverId, n.title), (77, 'mine'));
      expect(await notes.pendingSyncCount(), 0);
    });

    test('the question costs one read per stored page', () async {
      await db.close();
      final QueryCounter counter = await QueryCounter.install();
      addTearDown(counter.uninstall);
      await open();
      await once();
      counter.reset();
      await work([FluentRoute.state<Todo>(onPull: (q) async => FluentPullResult(items: [Todo(id: q.page + 1, title: 'x')], hasMore: q.page < 4, cursor: 'c${q.page + 1}'))]);
      expect(counter.statements.where((s) => s.contains('SELECT 1 FROM __fluent_sync_owner')), hasLength(5));
    });
  });

  group('auto sync gives the database back while syncWithServer sends', () {
    late FluentAutoSync s;
    late Completer<void> go, started;
    late TestWidgetsFlutterBinding binding;

    setUp(() async {
      binding = TestWidgetsFlutterBinding.ensureInitialized(); // before auto sync: it listens to the app's life cycle
      s = await autoSync();
      await s.syncNow();
      await todos.save(Todo(id: 1, title: 'a'));
      await notes.save(Note(id: 1, title: 'a'));
      go = Completer();
      started = Completer();
    });

    Future<FluentPushResult<T>> slow<T extends FluentStorable>() async {
      if (!started.isCompleted) started.complete();
      await go.future;
      return const FluentPushResult.accepted();
    }

    void lifecycle(List<AppLifecycleState> states) => states.forEach(binding.handleAppLifecycleStateChanged);

    test('the app goes to the background: the claim stays until the call ends', () async {
      final Future<Object?> run = push((b) => slow());
      await started.future;
      lifecycle([AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      final int during = await heldFor();
      go.complete();
      await run;
      final int after = await heldFor();
      lifecycle([AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]);
      await s.stop();
      expect(during, greaterThan(0));
      expect(after, lessThanOrEqualTo(0));
    });

    test('stop() with two calls: a worker finds the database taken until the last one ends', () async {
      final Future<Object?> first = push((b) => slow());
      await started.future;
      final Completer<void> goSecond = Completer();
      final Future<Object?> second = notes.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (b) async {
        await goSecond.future;
        return const FluentPushResult.accepted();
      });
      await s.stop();
      int sent = 0;
      Future<FluentSyncRunReport> worker() => work([
        FluentRoute.state<Todo>(onPush: (b) async {
          sent++;
          return const FluentPushResult.accepted();
        }),
      ]);
      expect((await worker()).skipped, FluentSyncSkip.appActive);
      go.complete();
      await first;
      expect(await heldFor(), greaterThan(0), reason: 'the second call still sends');
      goSecond.complete();
      await second;
      expect(await heldFor(), lessThanOrEqualTo(0));
      expect((await worker()).skipped, isNull);
      expect(sent, 0, reason: 'the first call sent it');
    });

    test('the claim passed on is renewed: a call longer than 5 minutes keeps it', () async {
      final Future<Object?> run = push((b) => slow());
      await started.future;
      await s.stop();
      for (int i = 0; i < 4; i++) {
        db.clock.advance(const Duration(minutes: 3));
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(await heldFor(), greaterThan(0));
      go.complete();
      await run;
    });

    test('the call ends first: stop() frees the claim; auto sync started during a call and stopped again passes it on too', () async {
      await push((b) async => const FluentPushResult.accepted());
      await s.stop();
      expect(await heldFor(), lessThanOrEqualTo(0));
      await todos.save(Todo(id: 2, title: 'b'));
      final Future<Object?> run = push((b) => slow());
      await started.future;
      s = await autoSync();
      await s.syncNow();
      await s.stop();
      expect(await heldFor(), greaterThan(0));
      go.complete();
      await run;
      expect(await heldFor(), lessThanOrEqualTo(0));
    });
  });

  test('a call that starts while the last one gives the claim back takes it again after that', () async {
    await once();
    final FluentManualClaim first = (await FluentManualClaim.take(todos))!;
    final Future<void> releasing = first.release();
    final FluentManualClaim second = (await FluentManualClaim.take(notes))!;
    await releasing;
    expect(await heldFor(), greaterThan(0));
    await second.release();
    expect(await heldFor(), lessThanOrEqualTo(0));
  });

  test('a call cancelled at any moment while it takes the claim does not free the claim of the next one', () async {
    await once();
    for (int us = 0; us < 3000; us += 60) {
      final FluentCancelToken cancel = FluentCancelToken();
      final Future<FluentManualClaim?> taking = FluentManualClaim.take(todos, cancel: cancel);
      final Stopwatch watch = Stopwatch()..start();
      while (watch.elapsedMicroseconds < us) {
        await Future<void>.delayed(Duration.zero);
      }
      cancel.cancel();
      final Future<void> releasing = (await taking)!.release();
      final FluentManualClaim next = (await FluentManualClaim.take(notes))!;
      await releasing;
      final List<Map<String, Object?>> row = await todos.db.rawQuery('SELECT alive_until FROM __fluent_sync_owner');
      expect(row.single['alive_until'], greaterThan(FluentClock.millis), reason: 'cancelled after $us us');
      await next.release();
    }
    expect(await heldFor(), lessThanOrEqualTo(0));
  });

  group('how long a claim holds does not depend on leaseFor', () {
    // (the worker's leaseFor, how far ahead the claim ends, whether it holds)
    for (final (Duration lease, Duration ahead, bool holds) in const [
      (Duration(seconds: 30), Duration(minutes: 5), true), // a syncWithServer of the app
      (Duration(minutes: 2), Duration(minutes: 5), true),
      (Duration(minutes: 5), Duration(minutes: 5), true),
      (Duration(minutes: 2), Duration(minutes: 10), true), // a sign-out
      (Duration(minutes: 2), Duration(minutes: 20), true),
      (Duration(minutes: 2), Duration(minutes: 20, milliseconds: 1), false), // written by a clock that went back
      (Duration(minutes: 15), Duration(minutes: 30), true),
      (Duration(minutes: 15), Duration(minutes: 30, milliseconds: 1), false),
    ]) {
      test('leaseFor ${lease.inSeconds} s, a claim of ${ahead.inMilliseconds} ms ${holds ? 'holds' : 'is free'}', () async {
        await once();
        await todos.save(Todo(id: 1, title: 'a'));
        await claimBy('manual-x', 'app', ahead);
        int calls = 0;
        final FluentSyncRunReport r = await work([
          FluentRoute.state<Todo>(onPush: (b) async {
            calls++;
            return const FluentPushResult.accepted();
          }),
        ], leaseFor: lease);
        expect((calls, r.skipped), holds ? (0, FluentSyncSkip.appActive) : (1, null));
      });
    }
  });

  group('cancelled calls that share the wait for a worker', () {
    setUp(() async {
      await once();
      await todos.save(Todo(id: 1, title: 'a'));
      await notes.save(Note(id: 1, title: 'a'));
      await claimBy('worker-x', 'worker', const Duration(minutes: 1));
    });

    Future<FluentSyncResult<Note>> pushNotes(Future<void> Function() during, {FluentCancelToken? cancel}) => notes.syncWithServer(strategy: FluentSyncStrategy.push, cancel: cancel, onPush: (b) async {
      await during();
      return const FluentPushResult.accepted();
    });

    for (final bool firstCancels in [true, false]) {
      test('the ${firstCancels ? 'first' : 'second'} one is cancelled: it ends at once, the other waits for the worker', () async {
        final FluentCancelToken cancel = FluentCancelToken();
        final Stopwatch watch = Stopwatch()..start();
        final List<Object?> owners = [];
        Future<void> look() async => owners.add((await claim())['owner']);
        final Future<Object?> a = push((b) async {
          await look();
          return const FluentPushResult.accepted();
        }, cancel: firstCancels ? cancel : null);
        final Future<Object?> b = pushNotes(look, cancel: firstCancels ? null : cancel);
        Timer(const Duration(milliseconds: 100), cancel.cancel);
        final FluentSyncResult<Object?> gone = await (firstCancels ? a : b) as FluentSyncResult<Object?>;
        expect(gone.isCancelled, isTrue);
        expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
        expect((await (firstCancels ? b : a) as FluentSyncResult<Object?>).isSuccess, isTrue);
        expect(owners.single, isNot('worker-x'), reason: 'not sent next to the worker');
        expect(await heldFor(), lessThanOrEqualTo(0));
      });
    }

    test('both are cancelled: the worker keeps the database, nothing takes it later', () async {
      final FluentCancelToken c1 = FluentCancelToken(), c2 = FluentCancelToken();
      final Future<FluentSyncResult<Todo>> a = push((b) => fail('cancelled'), cancel: c1);
      final Future<FluentSyncResult<Note>> b = pushNotes(() => fail('cancelled'), cancel: c2);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      c1.cancel();
      c2.cancel();
      expect(((await a).isCancelled, (await b).isCancelled), (true, true));
      await Future<void>.delayed(const Duration(milliseconds: 3300));
      expect((await claim())['owner'], 'worker-x');
    });

    test('a call made right after the cancelled one waits for itself', () async {
      final FluentCancelToken cancel = FluentCancelToken();
      final Future<FluentSyncResult<Todo>> a = push((b) => fail('cancelled'), cancel: cancel);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      cancel.cancel();
      await a;
      Object? owner;
      expect((await push((b) async {
        owner = (await claim())['owner'];
        return const FluentPushResult.accepted();
      })).isSuccess, isTrue);
      expect(owner, startsWith('manual-'));
      expect(await heldFor(), lessThanOrEqualTo(0));
    });
  });

  group('the report of a worker that gave the database up', () {
    Future<FluentSyncRunReport> run({int? askAfter}) {
      int calls = 0;
      return work([
        FluentRoute.state<Todo>(batchSize: 1, onPush: (b) async {
          if (++calls == askAfter) await outside((raw) => raw.rawUpdate('UPDATE __fluent_sync_owner SET wanted = 1'));
          return const FluentPushResult.accepted();
        }),
      ]);
    }

    setUp(() async {
      await once();
      await todos.saveAll([Todo(id: 1, title: 'a'), Todo(id: 2, title: 'a')]);
    });

    test('with rows left: retryLater, no error, not skipped', () async {
      final FluentSyncRunReport r = await run(askAfter: 1);
      expect((r.sent, r.skipped, r.errors.length, r.retryLater), (1, null, 0, true));
      expect(await todos.pendingSyncCount(), 1);
    });

    test('nothing taken: no retry', () async {
      final FluentSyncRunReport r = await run();
      expect((r.sent, r.skipped, r.errors.length, r.retryLater), (2, null, 0, false));
    });
  });
}
