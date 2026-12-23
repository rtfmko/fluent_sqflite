// Background databases (accounts that are not the active one, FluentEngine.setBackground): while a foreground
// database has work, they start one task at a time together and after the foreground ones; aging, calls from inside a
// running task and moving back to the foreground let them go; the order inside each database never changes.
@Timeout(Duration(seconds: 20))
library;

import 'dart:async';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import '../db/_helpers.dart';

void main() {
  setUpFluentTests();

  late FluentTestDb base;
  late GadgetProvider fg;
  late GadgetProvider bgA;
  late GadgetProvider bgB;
  final FluentDbKey keyA = FluentDbKey('bg_a');
  final FluentDbKey keyB = FluentDbKey('bg_b');
  final List<Completer<void>> releases = [];

  setUp(() async {
    base = FluentTestDb(name: 'bg_base_${DateTime.now().microsecondsSinceEpoch}');
    fg = GadgetProvider();
    await base.open([fg]);
    bgA = GadgetProvider('items');
    bgB = GadgetProvider('items');
    await FluentDbInternals.openDatabase(FluentGroup(dbKey: keyA, providerList: [bgA], inMemory: true));
    await FluentDbInternals.openDatabase(FluentGroup(dbKey: keyB, providerList: [bgB], inMemory: true));
    FluentEngine.backgroundAgingMs = 60000; // no aging unless a test asks for it
    releases.clear();
  });

  tearDown(() async {
    for (final Completer<void> r in releases) {
      if (!r.isCompleted) r.complete();
    }
    FluentEngine.backgroundAgingMs = 2000;
    FluentEngine.clock = null;
    FluentLog.forgetIssues();
    await base.close();
  });

  /// Starts a transaction on [key] (the base database when `null`) that holds it until the returned completer
  /// completes; returns once the transaction runs.
  Future<(Completer<void>, Future<void>)> hold([FluentDbKey? key]) async {
    final Completer<void> started = Completer<void>();
    final Completer<void> release = Completer<void>();
    releases.add(release);
    final Future<void> done = FluentDb.transaction(dbKey: key ?? base.key, () async {
      started.complete();
      await release.future;
    });
    await started.future.timeout(const Duration(seconds: 5));
    return (release, done);
  }

  /// Whether [f] completed after the event queue ran. Only for calls expected to be held: a call that should run is
  /// awaited itself, the database may answer later than the event queue runs (a phone).
  Future<bool> completes(Future<Object?> f) async {
    bool done = false;
    unawaited(f.then((_) => done = true, onError: (Object _) => done = true));
    await pumpEventQueue();
    return done;
  }

  test('no database is background by default: databases run side by side', () async {
    expect(FluentEngine().isBackground(bgA.dbName), isFalse);
    await hold();
    await hold(keyA);
    expect(await bgB.count().timeout(const Duration(seconds: 5)), 0, reason: 'two busy databases never hold a third one');
  });

  test('a background database waits while the foreground is busy and another background task runs', () async {
    FluentEngine().setBackground(bgA.dbName, background: true);
    FluentEngine().setBackground(bgB.dbName, background: true);
    expect(FluentEngine().isBackground(bgA.dbName), isTrue);
    final (Completer<void> releaseFg, Future<void> fgDone) = await hold();
    final (Completer<void> releaseA, Future<void> aDone) = await hold(keyA); // takes the one background slot
    final int holdsBefore = FluentEngine().debugBackgroundHolds;

    final Future<int> count = bgB.count();
    expect(await completes(count), isFalse, reason: 'the slot is taken while the foreground is busy');
    expect(FluentEngine().debugBackgroundHolds, greaterThan(holdsBefore));
    expect(await completes(fg.count()), isFalse, reason: 'the foreground read waits behind its own transaction only');

    releaseA.complete();
    await aDone;
    expect(await count.timeout(const Duration(seconds: 5)), 0, reason: 'the freed slot goes to the waiting database');
    releaseFg.complete();
    await fgDone;
  });

  test('a free slot lets one background task start; the next one waits for it', () async {
    FluentEngine().setBackground(bgA.dbName, background: true);
    FluentEngine().setBackground(bgB.dbName, background: true);
    await hold();
    final (Completer<void> releaseA, Future<void> aDone) = await hold(keyA);
    expect(await completes(bgB.count()), isFalse);
    releaseA.complete();
    await aDone;
    // B gets the slot; A's next call waits for it.
    final (Completer<void> releaseB, Future<void> bDone) = await hold(keyB);
    final Future<int> aCount = bgA.count();
    expect(await completes(aCount), isFalse);
    releaseB.complete();
    await bDone;
    expect(await aCount.timeout(const Duration(seconds: 5)), 0);
  });

  test('with an idle foreground, background databases run side by side', () async {
    FluentEngine().setBackground(bgA.dbName, background: true);
    FluentEngine().setBackground(bgB.dbName, background: true);
    await hold(keyA);
    expect(await bgB.count().timeout(const Duration(seconds: 5)), 0);
  });

  test('a held database starts once the foreground ends', () async {
    FluentEngine().setBackground(bgA.dbName, background: true);
    FluentEngine().setBackground(bgB.dbName, background: true);
    final (Completer<void> releaseFg, Future<void> fgDone) = await hold();
    await hold(keyA);
    final Future<int> count = bgB.count();
    expect(await completes(count), isFalse);
    releaseFg.complete();
    await fgDone;
    expect(await count.timeout(const Duration(seconds: 5)), 0, reason: 'nothing of the foreground is queued or running');
  });

  test('aging: a held call starts after backgroundAgingMs even while everything else stays busy', () async {
    FluentEngine.backgroundAgingMs = 50;
    FluentEngine().setBackground(bgA.dbName, background: true);
    FluentEngine().setBackground(bgB.dbName, background: true);
    await hold();
    await hold(keyA);
    // No other call is made: only the wake timer can start it.
    expect(await bgB.count().timeout(const Duration(seconds: 5)), 0);
  });

  test('aging by the engine clock: the next scheduler pass starts a call that waited long enough', () async {
    int now = 0;
    FluentEngine.clock = () => now;
    FluentEngine().setBackground(bgA.dbName, background: true);
    FluentEngine().setBackground(bgB.dbName, background: true);
    await hold();
    await hold(keyA);
    final Future<int> count = bgB.count();
    now = 59999;
    FluentEngine().setBackground('unrelated', background: true); // a pass, one ms too early
    expect(await completes(count), isFalse);
    now = 60000;
    FluentEngine().setBackground('unrelated', background: false);
    expect(await count.timeout(const Duration(seconds: 5)), 0);
  });

  test('moving a held database to the foreground starts it at once', () async {
    FluentEngine().setBackground(bgA.dbName, background: true);
    FluentEngine().setBackground(bgB.dbName, background: true);
    await hold();
    await hold(keyA);
    final Future<int> count = bgB.count();
    expect(await completes(count), isFalse);
    FluentEngine().setBackground(bgB.dbName, background: false);
    expect(await count.timeout(const Duration(seconds: 5)), 0);
    expect(FluentEngine().isBackground(bgB.dbName), isFalse);
  });

  test('a call made from inside a foreground transaction is not held (it would hold the transaction)', () async {
    FluentEngine().setBackground(bgA.dbName, background: true);
    FluentEngine().setBackground(bgB.dbName, background: true);
    await hold(keyA);
    final int n = await FluentDb.transaction(dbKey: base.key, () async {
      await fg.save(Gadget(name: 'fg'));
      return bgB.count();
    }).timeout(const Duration(seconds: 5));
    expect(n, 0);
    expect(await fg.count(), 1);
  });

  test('order inside a held background database is kept: a read between two writes sees the first only', () async {
    FluentEngine().setBackground(bgA.dbName, background: true);
    FluentEngine().setBackground(bgB.dbName, background: true);
    await hold();
    final (Completer<void> releaseA, Future<void> aDone) = await hold(keyA);
    final Future<void> w1 = bgB.save(Gadget(id: 1, name: 'one'));
    final Future<int> read = bgB.count();
    final Future<void> w2 = bgB.save(Gadget(id: 2, name: 'two'));
    final Future<int> read2 = bgB.count();
    expect(await completes(w1), isFalse);
    releaseA.complete();
    await aDone;
    await Future.wait([w1, w2]).timeout(const Duration(seconds: 5));
    expect(await read, 1);
    expect(await read2, 2);
  });

  test('the time a call was held is left out of the queue-wait hint; a foreground wait still raises it', () async {
    int now = 0;
    FluentEngine.clock = () => now;
    FluentEngine().setBackground(bgA.dbName, background: true);
    FluentEngine().setBackground(bgB.dbName, background: true);
    final (Completer<void> releaseFg, Future<void> fgDone) = await hold();
    await hold(keyA);
    final Future<int> held = bgB.count();
    final Future<int> fgRead = fg.count(); // waits behind the foreground transaction
    expect(await completes(held), isFalse);
    FluentLog.forgetIssues();
    now = 60000;
    FluentEngine().setBackground('unrelated', background: true); // a pass: the held call is aged and starts
    expect(await held.timeout(const Duration(seconds: 5)), 0);
    expect(FluentLog.shownHints.where((h) => h.kind == FluentIssueKind.queueWait && h.database == bgB.dbName), isEmpty, reason: 'held by design');
    releaseFg.complete();
    await fgDone;
    await fgRead;
    expect(FluentLog.shownHints.where((h) => h.kind == FluentIssueKind.queueWait && h.database == fg.dbName), isNotEmpty, reason: 'a real wait still counts');
  });

  test('closing a background database forgets the mark; reopening starts in the foreground', () async {
    FluentEngine().setBackground(bgA.dbName, background: true);
    await FluentDbInternals.closeDatabase(keyA);
    expect(FluentEngine().isBackground(bgA.dbName), isFalse);
    final GadgetProvider again = GadgetProvider('items');
    await FluentDbInternals.openDatabase(FluentGroup(dbKey: keyA, providerList: [again], inMemory: true));
    expect(FluentEngine().isBackground(again.dbName), isFalse);
  });

  test('closing a database while its calls are held runs them (aging within the drain)', () async {
    FluentEngine.backgroundAgingMs = 50;
    FluentEngine().setBackground(bgA.dbName, background: true);
    FluentEngine().setBackground(bgB.dbName, background: true);
    await hold();
    await hold(keyA);
    final Future<void> w = bgB.save(Gadget(name: 'late'));
    expect(await completes(w), isFalse);
    await FluentDbInternals.closeDatabase(keyB).timeout(const Duration(seconds: 5));
    await w; // ran before the close, never cancelled
  });

  test('shutdown clears the marks and fails held calls that never started', () async {
    FluentEngine().setBackground(bgA.dbName, background: true);
    FluentEngine().setBackground(bgB.dbName, background: true);
    final (Completer<void> releaseFg, Future<void> fgDone) = await hold();
    final (Completer<void> releaseA, Future<void> aDone) = await hold(keyA);
    final Future<Object?> held = bgB.count().then<Object?>((v) => v, onError: (Object e) => e);
    expect(await completes(held), isFalse);
    final Future<void> closing = base.close();
    await pumpEventQueue();
    releaseFg.complete();
    releaseA.complete();
    await Future.wait([fgDone, aDone, closing]).timeout(const Duration(seconds: 10));
    expect(await held, anyOf(0, isA<FluentCancelledException>()), reason: 'it ran during the drain or failed unstarted');
    expect(FluentEngine().isBackground(bgB.dbName), isFalse);
    base = FluentTestDb(name: 'bg_base_reopen_${DateTime.now().microsecondsSinceEpoch}');
    await base.open([GadgetProvider()]);
  });

  test('marking twice or unmarking an unmarked database changes nothing', () async {
    FluentEngine().setBackground(bgA.dbName, background: false);
    expect(FluentEngine().isBackground(bgA.dbName), isFalse);
    FluentEngine().setBackground(bgA.dbName, background: true);
    FluentEngine().setBackground(bgA.dbName, background: true);
    expect(FluentEngine().isBackground(bgA.dbName), isTrue);
    FluentEngine().setBackground(bgA.dbName, background: false);
    expect(FluentEngine().isBackground(bgA.dbName), isFalse);
    expect(await bgA.count(), 0);
  });
}
