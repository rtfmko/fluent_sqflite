// dev.8.4: one background task for the app and its packages. Who runs, in which order and how many at once; what one
// failing, hanging or slow sync does to the others (nothing); the time of a run; functions; the task that only waits for
// unsent changes; status, summary, cancel; a function that is gone; a damaged list.
@Timeout(Duration(seconds: 30))
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_background/fluent_sqflite_background.dart';
import 'package:fluent_sqflite_background/src/background/fluent_background_list.dart';
import 'package:fluent_sqflite_background/src/background/fluent_background_run.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';

import 'fluent_background_sync_test.dart' show Order, OrderProvider;

/// What the "server" of a space answers; the default takes the change.
final Map<String, Future<FluentSendResult> Function(String status)> server = {};

/// `<space>:<status>` of every change a server took, and of every call.
final List<String> sent = [], called = [];
int inFlight = 0, mostInFlight = 0;

/// The spaces whose changes go on an unmetered network only, and whether the network is one.
final Set<String> heavy = {};
bool unmetered = false;

FluentSyncSetup setupOf(String space) => FluentSyncSetup(
  unmetered: () => unmetered,
  groups: [FluentGroup(dbKey: FluentDbKey('box'), providerList: [OrderProvider()])],
  stableFor: Duration.zero,
  routes: [
    FluentRoute.event<Order>('status', when: (old, now) => now != null, send: FluentSend.one((e) async {
      called.add('$space:${e.model!.status}');
      mostInFlight = ++inFlight > mostInFlight ? inFlight : mostInFlight;
      try {
        final FluentSendResult r = await (server[space]?.call(e.model!.status) ?? Future.value(const FluentSendResult.sent()));
        if (r.kind == FluentSendOutcome.sent) sent.add('$space:${e.model!.status}');
        return r;
      } finally {
        inFlight--;
      }
    }), window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 1000), sendUnmeteredOnly: heavy.contains(space)),
  ],
);

@pragma('vm:entry-point')
FluentSyncSetup appSetup() => setupOf('');
@pragma('vm:entry-point')
FluentSyncSetup setupA() => setupOf('pack_a');
@pragma('vm:entry-point')
FluentSyncSetup setupB() => setupOf('pack_b');
@pragma('vm:entry-point')
FluentSyncSetup setupC() => setupOf('pack_c');
@pragma('vm:entry-point')
FluentSyncSetup setupD() => setupOf('pack_d');
@pragma('vm:entry-point')
FluentSyncSetup setupE() => setupOf('pack_e');
@pragma('vm:entry-point')
FluentSyncSetup brokenSetup() => throw StateError('a bug in the setup');

final List<String> ran = [];
Future<void> Function(FluentCancelToken cancel)? job;

@pragma('vm:entry-point')
Future<void> first(FluentCancelToken cancel) async {
  ran.add('first');
  await job?.call(cancel);
}

@pragma('vm:entry-point')
Future<void> second(FluentCancelToken cancel) async => ran.add('second');

/// Records what the system was asked for.
class FakeWaker implements FluentBackgroundWaker {
  FakeWaker({this.pendingEndsItself = true});

  final List<String> log = [];
  bool set = false;
  Object? failsWith;
  Completer<void>? hangs;

  @override
  final bool pendingEndsItself;

  @override
  Future<void> initialize(void Function() dispatcher) async => log.add('initialize');

  @override
  Future<void> repeat(Duration every, FluentWakeRules rules) async {
    log.add('repeat ${every.inMinutes}${rules.unmeteredOnly ? ' wifi' : ''}');
    set = true;
  }

  @override
  Future<void> waitForPending(Duration after, FluentWakeRules rules) async {
    log.add('pending ${after.inMinutes}${rules.unmeteredOnly ? ' wifi' : ''}${rules.requiresBatteryNotLow ? ' battery' : ''}');
    if (failsWith != null) throw failsWith!;
    await hangs?.future;
    set = true;
  }

  @override
  Future<void> now() async => log.add('now');

  @override
  Future<bool> isSet() async => set;

  @override
  Future<void> cancel() async {
    log.add('cancel');
    set = false;
  }
}

/// Short times for tests of hanging syncs. A sync that failed the last time has only `probe` to show a step: too short for opening a
/// database on a busy machine, so a test whose failed sync has to work in its next run takes the real times for it.
const BackgroundTimes quick = BackgroundTimes(
  usual: Duration(seconds: 2),
  stall: Duration(milliseconds: 400),
  probe: Duration(milliseconds: 150),
  pauses: [Duration(milliseconds: 20), Duration(milliseconds: 40)],
  grace: Duration(milliseconds: 100),
);

/// [quick], for tests where the other run is dead.
const BackgroundTimes quickToBury = BackgroundTimes(silence: Duration(milliseconds: 200), grace: Duration(milliseconds: 100));

void main() {
  setUpFluentTests();

  late FakeWaker waker;
  final Map<String, FluentSpace> spaces = {};
  final Map<String, FluentSyncSetup Function()> setups = {'pack_a': setupA, 'pack_b': setupB, 'pack_c': setupC, 'pack_d': setupD, 'pack_e': setupE};
  FluentSpace space(String name) => name.isEmpty ? FluentSpace.app : spaces[name] ??= FluentSpace(name);

  Future<void> clean() async {
    for (final FluentSpace s in spaces.values) {
      await s.close();
    }
    spaces.clear();
    await FluentDb.close();
    FluentDbInternals.reset();
    final Directory dir = Directory(await getDatabasesPath()); // the temporary folder of this file
    if (dir.existsSync()) {
      for (final FileSystemEntity f in dir.listSync()) {
        f.deleteSync(recursive: true);
      }
    }
    FluentBackgroundSync.resetForTests();
    BackgroundTimes.current = const BackgroundTimes();
  }

  setUp(() async {
    await clean();
    server.clear();
    sent.clear();
    called.clear();
    ran.clear();
    heavy.clear();
    unmetered = false;
    job = null;
    inFlight = mostInFlight = 0;
    BackgroundTimes.current = quick;
    FluentBackgroundSync.waker = waker = FakeWaker();
  });
  tearDown(() async {
    await clean();
    FluentClock.testNow = null;
    expect(FluentLifecycleHooks.workerMode, isFalse);
  });

  Future<void> until(bool Function() done) async {
    while (!done()) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  /// The space writes [statuses] and goes away: nothing is sent yet.
  Future<void> writes(String name, [List<String> statuses = const ['x']]) async {
    final FluentSpace s = space(name);
    final FluentAutoSync auto = await s.autoSync(name.isEmpty ? appSetup : setups[name]!);
    for (final String status in statuses) {
      await s.save(Order(status: status));
    }
    await auto.stop();
    await s.close();
  }

  Future<void> register(String name, {FluentWake wake = FluentWake.always, Duration every = const Duration(minutes: 15), bool untilDone = false}) =>
      FluentBackgroundSync.register(name.isEmpty ? appSetup : setups[name]!, space: space(name), wake: wake, every: every, untilDone: untilDone);

  Future<bool> run({String? kind, FluentSyncSetup Function()? setup, List<String> order = const [], int atOnce = 4, FluentCancelToken? cancel, FluentBackgroundBudget budget = const FluentBackgroundBudget()}) =>
      FluentBackgroundSync.runTask(FluentBackgroundSync.taskName, kind == null ? null : {FluentBackgroundSync.kindMark: kind}, setup, order: order, atOnce: atOnce, cancel: cancel, budget: budget);

  Future<FluentBackgroundStatus?> status(String name, {String? function}) => FluentBackgroundSync.status(space: space(name), function: function);

  group('several syncs in one run', () {
    test('the app and two packages, one of them with nothing to do', () async {
      await writes('', ['app']);
      await writes('pack_a', ['a1', 'a2']);
      await register('pack_a');
      await register('pack_b'); // never opened its database: no file
      expect(await run(setup: appSetup), isTrue);
      expect(sent, unorderedEquals([':app', 'pack_a:a1', 'pack_a:a2']));
      final FluentBackgroundStatus a = (await status('pack_a'))!;
      expect((a.sent, a.lastOutcome, a.unfinished), (2, FluentBackgroundOutcome.done, 0));
      expect((await status('pack_b'))!.lastOutcome, FluentBackgroundOutcome.skipped);
      expect((await FluentBackgroundSync.wakeUps()).single.items.map((i) => i.space), unorderedEquals(['', 'pack_a', 'pack_b']));
    });

    test('without registrations and without a setup: nothing happens, no summary', () async {
      expect(await run(), isTrue);
      expect(await FluentBackgroundSync.wakeUps(), isEmpty);
    });

    test('not due and nothing to send: no database is opened, no summary; a change or the passed period makes it due', () async {
      await writes('pack_a');
      await register('pack_a');
      expect(await run(), isTrue);
      expect(await FluentBackgroundSync.wakeUps(), hasLength(1));
      expect(await run(), isTrue);
      expect(await FluentBackgroundSync.wakeUps(), hasLength(1), reason: 'left at once');
      await writes('pack_a', ['new']);
      expect(await run(), isTrue);
      expect(sent, ['pack_a:x', 'pack_a:new']);
      final DateTime now = DateTime.now();
      FluentClock.testNow = () => now.add(const Duration(minutes: 13));
      await run();
      expect(await FluentBackgroundSync.wakeUps(), hasLength(2));
      FluentClock.testNow = () => now.add(const Duration(minutes: 14)); // the system comes a little early
      await run();
      expect(await FluentBackgroundSync.wakeUps(), hasLength(3));
    });

    test('at most atOnce at the same time, all of them in the end', () async {
      for (final String s in setups.keys) {
        await writes(s);
        await register(s);
        server[s] = (_) => Future.delayed(const Duration(milliseconds: 60), () => const FluentSendResult.sent());
      }
      await run(atOnce: 2);
      expect(sent, hasLength(5));
      expect(mostInFlight, 2);
      expect((await status('pack_e'))!.lastOutcome, FluentBackgroundOutcome.done);
    });

    test('the app first, then the order the app gave, then who waited longest', () async {
      for (final String s in ['', 'pack_a', 'pack_b', 'pack_c']) {
        await writes(s);
        await register(s);
      }
      final DateTime now = DateTime.now();
      const BackgroundList list = BackgroundList();
      final List<BackgroundEntry> entries = await list.entries();
      for (final (String name, int minutesAgo) in [('pack_a', 10), ('pack_b', 60), ('pack_c', 5)]) {
        FluentClock.testNow = () => now.subtract(Duration(minutes: minutesAgo));
        await list.ended(entries.firstWhere((e) => e.space == name), FluentBackgroundOutcome.done);
      }
      FluentClock.testNow = null;
      await run(atOnce: 1, order: ['pack_c', 'unknown']);
      expect(sent, [':x', 'pack_c:x', 'pack_b:x', 'pack_a:x']);
    });

    test('the order inside one database is kept', () async {
      await writes('pack_a', ['1', '2', '3', '4']);
      await register('pack_a');
      await run();
      expect(sent, ['pack_a:1', 'pack_a:2', 'pack_a:3', 'pack_a:4']);
    });
  });

  group('one bad sync takes nothing from the others', () {
    test('a setup that throws', () async {
      await writes('pack_a');
      await FluentBackgroundSync.register(brokenSetup, space: space('pack_b'));
      await register('pack_a');
      expect(await run(), isFalse, reason: 'a later try may work');
      expect(sent, ['pack_a:x']);
      expect((await status('pack_b'))!.lastOutcome, FluentBackgroundOutcome.failed);
    });

    test('servers that never answer give their places to the next ones, and the run ends', () async {
      for (final String s in setups.keys) {
        await writes(s);
        await register(s);
      }
      server['pack_a'] = server['pack_b'] = (_) => Completer<FluentSendResult>().future;
      final Stopwatch took = Stopwatch()..start();
      await run(atOnce: 2);
      expect(sent, unorderedEquals(['pack_c:x', 'pack_d:x', 'pack_e:x']));
      expect(took.elapsed, lessThan(const Duration(seconds: 5)));
      expect((await status('pack_a'))!.lastOutcome, FluentBackgroundOutcome.stopped);
    });

    test('a call that answers after its place was given away still counts', () async {
      await writes('pack_a');
      await writes('pack_b');
      await register('pack_a');
      await register('pack_b');
      server['pack_a'] = (_) => Future.delayed(const Duration(milliseconds: 900), () => const FluentSendResult.sent());
      expect(await run(atOnce: 1), isTrue);
      expect(sent, ['pack_b:x', 'pack_a:x']);
      expect((await status('pack_a'))!.lastOutcome, FluentBackgroundOutcome.done);
    });

    test('after a run without success it gets a short try, and the run ends when only such syncs hang', () async {
      await writes('pack_a');
      await register('pack_a');
      server['pack_a'] = (_) => Completer<FluentSendResult>().future;
      BackgroundTimes.current = const BackgroundTimes(usual: Duration(seconds: 15), stall: Duration(seconds: 10), probe: Duration(milliseconds: 150));
      await const BackgroundList().ended((await const BackgroundList().entries()).single, FluentBackgroundOutcome.failed);
      final Stopwatch took = Stopwatch()..start();
      await run();
      expect(took.elapsed, lessThan(const Duration(seconds: 5)));
      expect((await status('pack_a'))!.lastOutcome, FluentBackgroundOutcome.stopped);
      server.clear();
      BackgroundTimes.current = const BackgroundTimes(); // see [quick]
      await run();
      expect(sent, ['pack_a:x']);
    });

    test('a sync that took the process down goes alone at the end; the second time it rests, then comes back', () async {
      BackgroundTimes.current = const BackgroundTimes(); // see [quick]
      const BackgroundList list = BackgroundList();
      await writes('pack_a');
      await writes('pack_b');
      await register('pack_a');
      await register('pack_b');
      final BackgroundEntry a = (await list.entries()).first;
      await list.started(a); // and never ended
      server['pack_b'] = (_) => Future.delayed(const Duration(milliseconds: 100), () => const FluentSendResult.sent());
      await run();
      expect(sent, ['pack_b:x', 'pack_a:x']);
      expect((await status('pack_a'))!.unfinished, 0);

      await writes('pack_a', ['y']);
      await list.started(a);
      await list.started(a);
      expect((await status('pack_a'))!.pausedUntil, isNotNull);
      await run();
      expect(sent, hasLength(2), reason: 'it rests');
      final DateTime now = DateTime.now();
      FluentClock.testNow = () => now.add(const Duration(minutes: 31));
      await run();
      expect(sent.last, 'pack_a:y');
    });
  });

  test('the app takes a database back halfway: this sync stops, it is no failure and not tried again in the run', () async {
    await writes('pack_a', ['1', '2']);
    await register('pack_a');
    server['pack_a'] = (_) async {
      final Database raw = await openDatabase('${await getDatabasesPath()}/pack_a/box.db', singleInstance: false);
      await raw.rawUpdate('UPDATE __fluent_sync_owner SET wanted = 1');
      await raw.close();
      return const FluentSendResult.sent();
    };
    await run();
    expect(called, ['pack_a:1']);
    expect((await status('pack_a'))!.lastOutcome, FluentBackgroundOutcome.stopped);
    server.clear();
    BackgroundTimes.current = const BackgroundTimes(); // see [quick]
    await run();
    expect(sent, ['pack_a:1', 'pack_a:2']);
  });

  group('tries within one run', () {
    test('a server that comes back: the entry goes after its own wait', () async {
      BackgroundTimes.current = const BackgroundTimes(pauses: [Duration(milliseconds: 20)]);
      await writes('pack_a');
      await register('pack_a');
      int n = 0;
      server['pack_a'] = (_) async => ++n == 1 ? const FluentSendResult.retryLater(after: Duration(milliseconds: 300)) : const FluentSendResult.sent();
      final Stopwatch took = Stopwatch()..start();
      expect(await run(), isTrue);
      expect(called, hasLength(2));
      expect(took.elapsed, greaterThan(const Duration(milliseconds: 300)));
      expect((await status('pack_a'))!.lastOutcome, FluentBackgroundOutcome.done);
    });

    test('a wait past the end of the run is left to the next one', () async {
      await writes('pack_a');
      await register('pack_a');
      server['pack_a'] = (_) async => const FluentSendResult.retryLater(after: Duration(minutes: 3));
      final Stopwatch took = Stopwatch()..start();
      expect(await run(), isFalse);
      expect(called, hasLength(1));
      expect(took.elapsed, lessThan(const Duration(seconds: 2)));
    });

    test('it stops trying after the pauses; with untilDone it goes on', () async {
      BackgroundTimes.current = BackgroundTimes(usual: quick.usual, pauses: quick.pauses, grace: quick.grace); // see [quick]
      for (final bool untilDone in [false, true]) {
        called.clear();
        await writes('pack_a', ['$untilDone']);
        await register('pack_a', untilDone: untilDone);
        server['pack_a'] = (_) async => FluentSendResult.retryLater(after: Duration(milliseconds: called.length > 7 ? 60000 : 1));
        await run();
        expect(called.length, untilDone ? greaterThan(6) : lessThan(7));
        server.clear();
        await run();
      }
    });

    test('untilDone holds only its own place', () async {
      await writes('pack_a');
      await writes('pack_b');
      await register('pack_a', untilDone: true);
      await register('pack_b');
      server['pack_a'] = (_) => Completer<FluentSendResult>().future;
      await run(atOnce: 2);
      expect(sent, ['pack_b:x']);
    });
  });

  group('the time of a run', () {
    test('longer than usual while something is sent, never past the budget', () async {
      BackgroundTimes.current = const BackgroundTimes(usual: Duration(milliseconds: 300), stall: Duration(milliseconds: 400), grace: Duration(milliseconds: 100));
      final List<String> many = [for (int i = 0; i < 40; i++) '$i'];
      await writes('pack_a', many);
      await register('pack_a');
      server['pack_a'] = (_) => Future.delayed(const Duration(milliseconds: 50), () => const FluentSendResult.sent());
      const Duration all = Duration(milliseconds: 1500);
      final Stopwatch took = Stopwatch()..start();
      await run(budget: const FluentBackgroundBudget(ios: all, android: all, other: all));
      expect(sent.length, inInclusiveRange(8, 30));
      expect(took.elapsed, lessThan(const Duration(milliseconds: 2500)));
      await run();
      expect(sent, [for (final String s in many) 'pack_a:$s'], reason: 'the rest, in order, each once');
    });

    test('the system stops the task: everything ends, nothing is lost', () async {
      await writes('pack_a');
      await writes('pack_b');
      await register('pack_a');
      await register('pack_b');
      server['pack_a'] = server['pack_b'] = (_) => Completer<FluentSendResult>().future;
      final FluentCancelToken stop = FluentCancelToken();
      final Future<bool> task = run(cancel: stop);
      await until(() => called.length == 2);
      final Stopwatch took = Stopwatch()..start();
      stop.cancel();
      await task;
      expect(took.elapsed, lessThan(const Duration(seconds: 4)));
      expect(space('pack_a').isOpen(), isFalse);
      server.clear();
      await run();
      expect(sent, unorderedEquals(['pack_a:x', 'pack_b:x']));
    });

    test('stopped before it began: no call', () async {
      await writes('pack_a');
      await register('pack_a');
      await run(cancel: FluentCancelToken()..cancel());
      expect(called, isEmpty);
    });

    test('a zero budget starts nothing', () async {
      await writes('pack_a');
      await register('pack_a');
      await run(budget: const FluentBackgroundBudget(ios: Duration.zero, android: Duration.zero, other: Duration.zero));
      expect(called, isEmpty);
    });
  });

  group('background functions', () {
    test('run by their period, with the databases of the space open; what they leave is sent in the same wake-up', () async {
      await writes('pack_a', ['before']);
      await register('pack_a');
      await FluentBackgroundSync.addFunction('refresh', first, space: space('pack_a'), every: const Duration(hours: 1));
      job = (_) => space('pack_a').save(Order(status: 'from the function'));
      expect(await run(), isTrue);
      expect(ran, ['first']);
      expect(sent, ['pack_a:before', 'pack_a:from the function']);
      expect(space('pack_a').isOpen(), isFalse);
      final FluentBackgroundStatus s = (await status('pack_a', function: 'refresh'))!;
      expect((s.function, s.lastOutcome, s.every), ('refresh', FluentBackgroundOutcome.done, const Duration(hours: 1)));
      await run();
      expect(ran, ['first'], reason: 'its hour has not passed');
    });

    test('a function longer than the usual time of a run: what it leaves is still sent', () async {
      BackgroundTimes.current = const BackgroundTimes(usual: Duration(milliseconds: 300), stall: Duration(milliseconds: 400), grace: Duration(milliseconds: 100));
      await writes('pack_a', ['before']);
      await register('pack_a');
      await FluentBackgroundSync.addFunction('long', first, space: space('pack_a'), every: const Duration(hours: 1));
      job = (_) async {
        await Future<void>.delayed(const Duration(milliseconds: 1200));
        await space('pack_a').save(Order(status: 'late'));
      };
      await run();
      expect(sent, ['pack_a:before', 'pack_a:late']);
    });

    test('without a sync of the space it runs without databases', () async {
      await FluentBackgroundSync.addFunction('ping', first, space: space('pack_a'), every: const Duration(hours: 1));
      await run();
      expect(ran, ['first']);
    });

    test('one that has to be stopped each time rests, longer each time; one good run ends that', () async {
      const FluentBackgroundBudget short = FluentBackgroundBudget(ios: Duration(milliseconds: 300), android: Duration(milliseconds: 300), other: Duration(milliseconds: 300));
      await FluentBackgroundSync.addFunction('f', first, space: FluentSpace.app, every: const Duration(hours: 1));
      job = (_) => Completer<void>().future;
      await run(budget: short);
      expect((await status('', function: 'f'))!.pausedUntil, isNull);
      await run(budget: short);
      final FluentBackgroundStatus s = (await status('', function: 'f'))!;
      expect((s.unfinished, s.lastOutcome), (2, FluentBackgroundOutcome.stopped));
      expect(s.pausedUntil!.difference(s.lastStartedAt!), const Duration(minutes: 30));
      await run(budget: short);
      expect(ran, hasLength(2), reason: 'it rests');
      final DateTime now = DateTime.now();
      FluentClock.testNow = () => now.add(const Duration(minutes: 31));
      job = null;
      await run();
      expect(ran, hasLength(3));
      expect((await status('', function: 'f'))!.unfinished, 0);
    });

    test('one that throws is reported, the next ones and the task are fine', () async {
      await FluentBackgroundSync.addFunction('a', first, space: FluentSpace.app, every: const Duration(hours: 1));
      await FluentBackgroundSync.addFunction('b', second, space: FluentSpace.app, every: const Duration(hours: 1));
      job = (_) async => throw StateError('bug');
      expect(await run(), isTrue);
      expect(ran, ['first', 'second']);
      expect((await status('', function: 'a'))!.lastOutcome, FluentBackgroundOutcome.failed);
      job = null;
      await run();
      expect(ran, ['first', 'second', 'first'], reason: 'a failed one is due again, the other is not');
    });

    test('it runs while the app is open, in the open database; the sync leaves the open app alone', () async {
      final FluentAutoSync auto = await space('pack_a').autoSync(setupA);
      await register('pack_a');
      await FluentBackgroundSync.addFunction('refresh', first, space: space('pack_a'), every: const Duration(hours: 1));
      job = (_) => space('pack_a').save(Order(status: 'f'));
      await run();
      expect(space('pack_a').isOpen(), isTrue);
      expect(await space('pack_a').count<Order>(), 1);
      expect((await status('pack_a'))!.skipped, FluentSyncSkip.appActive);
      await auto.stop();
    });

    test('its token is cancelled when the system ends the run; one that ignores it does not hold the task', () async {
      await FluentBackgroundSync.addFunction('long', first, space: FluentSpace.app, every: const Duration(hours: 1));
      bool told = false;
      job = (cancel) async {
        await cancel.whenCancelled;
        told = true;
        await Completer<void>().future;
      };
      final FluentCancelToken stop = FluentCancelToken();
      final Future<bool> task = run(cancel: stop);
      await until(() => ran.isNotEmpty);
      stop.cancel();
      await task;
      expect(told, isTrue);
      expect((await status('', function: 'long'))!.lastOutcome, FluentBackgroundOutcome.stopped);
    });

    test('a sync that hangs does not keep the functions of its space waiting', () async {
      await writes('pack_a');
      await register('pack_a');
      await FluentBackgroundSync.addFunction('f', first, space: space('pack_a'), every: const Duration(hours: 1));
      server['pack_a'] = (_) => Completer<FluentSendResult>().future;
      await run();
      expect(ran, ['first']);
    });

    test('closures, instance methods and an empty name are refused', () async {
      await expectLater(FluentBackgroundSync.addFunction('x', (_) async {}, space: FluentSpace.app, every: const Duration(hours: 1)), throwsA(isA<FluentConfigException>()));
      await expectLater(FluentBackgroundSync.register(() => setupOf('x'), space: FluentSpace.app), throwsA(isA<FluentConfigException>()));
      await expectLater(FluentBackgroundSync.addFunction('', first, space: FluentSpace.app, every: const Duration(hours: 1)), throwsA(isA<FluentArgumentException>()));
      expect(await const BackgroundList().entries(), isEmpty);
    });
  });

  test('the list is read while another connection writes it: the app asks for a status in the middle of a run', () async {
    await register('pack_a');
    final Database other = await openDatabase('${await getDatabasesPath()}/fluent_background.db', singleInstance: false);
    addTearDown(other.close);
    await other.transaction((txn) async {
      await txn.rawUpdate('UPDATE entries SET sent = 5');
      final Stopwatch took = Stopwatch()..start();
      expect((await status('pack_a'))!.sent, 0); // the last committed state
      expect(took.elapsed, lessThan(const Duration(seconds: 1)));
    }, exclusive: true);
    expect((await status('pack_a'))!.sent, 5);
  });

  group('one run at a time', () {
    test('a second one waits and does not repeat what the first did', () async {
      await FluentBackgroundSync.addFunction('f', first, space: FluentSpace.app, every: const Duration(hours: 1));
      final Completer<void> go = Completer<void>();
      job = (_) => go.future;
      bool secondEnded = false;
      final Future<bool> a = run();
      await until(() => ran.isNotEmpty);
      final Future<bool> b = run().whenComplete(() => secondEnded = true);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(secondEnded, isFalse);
      go.complete();
      expect(await a, isTrue);
      expect(await b, isTrue);
      expect(ran, ['first']);
    });

    test('a waiting one that is stopped ends at once', () async {
      await FluentBackgroundSync.addFunction('f', first, space: FluentSpace.app, every: const Duration(hours: 1));
      final Completer<void> go = Completer<void>();
      job = (_) => go.future;
      final Future<bool> a = run();
      await until(() => ran.isNotEmpty);
      final FluentCancelToken stop = FluentCancelToken();
      final Future<bool> b = run(cancel: stop);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      stop.cancel();
      await b;
      go.complete();
      await a;
    });

    test('the name of a killed run does not block the next one', () async {
      BackgroundTimes.current = quickToBury;
      final ReceivePort dead = ReceivePort();
      IsolateNameServer.registerPortWithName(dead.sendPort, 'fluent_sqflite.run');
      dead.close();
      await writes('pack_a');
      await register('pack_a');
      await run();
      expect(sent, ['pack_a:x']);
    });

    test('a run killed while another waits for it does not hold that one', () async {
      BackgroundTimes.current = quickToBury;
      final ReceivePort other = ReceivePort(); // answers once, then dies
      other.listen((Object? m) {
        (m! as SendPort).send(true);
        other.close();
      });
      IsolateNameServer.registerPortWithName(other.sendPort, 'fluent_sqflite.run');
      await writes('pack_a');
      await register('pack_a');
      await run();
      expect(sent, ['pack_a:x']);
    });

    test('flush inside a background function does not wait for its own run', () async {
      await FluentBackgroundSync.addFunction('f', first, space: FluentSpace.app, every: const Duration(hours: 1));
      job = (_) => FluentBackgroundSync.flush();
      final Stopwatch took = Stopwatch()..start();
      await run();
      expect(took.elapsed, lessThan(const Duration(seconds: 1)));
      expect((await status('', function: 'f'))!.lastOutcome, FluentBackgroundOutcome.done);
    });
  });

  group('other tasks and wake-ups', () {
    test('after a task of the app what waits is sent, and nothing else runs', () async {
      await writes('pack_a');
      await register('pack_a');
      await register('pack_b');
      await FluentBackgroundSync.addFunction('f', first, space: FluentSpace.app, every: const Duration(hours: 1));
      expect(await FluentBackgroundSync.runTask('mine', null, null, otherTasks: (_, _) async => true), isTrue);
      expect(sent, ['pack_a:x']);
      expect(ran, isEmpty);
      expect(await status('pack_b').then((s) => s!.lastStartedAt), isNull);
    });

    test('flush runs what is due; false while something is left', () async {
      await writes('pack_a');
      await register('pack_a');
      server['pack_a'] = (_) async => const FluentSendResult.retryLater(after: Duration(minutes: 1));
      expect(await FluentBackgroundSync.flush(), isFalse);
      server.clear();
      expect(await FluentBackgroundSync.flush(), isTrue);
      expect(sent, ['pack_a:x']);
    });

    test('runNow asks the system, and its run does everything, due or not', () async {
      await register('pack_a');
      await writes('pack_a');
      await FluentBackgroundSync.addFunction('f', first, space: FluentSpace.app, every: const Duration(hours: 1));
      await run();
      await FluentBackgroundSync.runNow();
      expect(waker.log.last, 'now');
      expect(await run(kind: 'now'), isTrue);
      expect(ran, ['first', 'first']);
      expect((await FluentBackgroundSync.wakeUps()).first.items, hasLength(2));
    });
  });

  group('the task in the system', () {
    test('nothing before the app is ready; then the shortest period, set again only when it changed', () async {
      await register('pack_a', every: const Duration(minutes: 60));
      expect(waker.log, isEmpty);
      await FluentBackgroundSync.initialize();
      expect(waker.log, ['initialize', 'repeat 60']);
      await register('pack_a', every: const Duration(minutes: 60));
      expect(waker.log, hasLength(2));
      await register('pack_b', every: const Duration(minutes: 30));
      expect(waker.log.last, 'repeat 30');
      await register('pack_c', wake: FluentWake.whenPending);
      expect(waker.log, hasLength(3), reason: 'it rides along');
      waker.set = false; // lost by the system
      await register('pack_b', every: const Duration(minutes: 30));
      expect(waker.log, hasLength(4));
      await FluentBackgroundSync.schedule(unmeteredOnly: true);
      expect(waker.log.last, 'repeat 15 wifi');
    });

    test('by the clock and for unsent changes: both tasks, where the system keeps two', () async {
      await FluentBackgroundSync.initialize();
      waker.log.clear();
      await FluentBackgroundSync.addFunction('daily', first, space: FluentSpace.app, every: const Duration(hours: 24));
      await register('pack_a', wake: FluentWake.whenPending);
      expect(waker.log, ['repeat 1440']);
      await register('pack_b', every: const Duration(hours: 20)); // goes by the clock: its changes set nothing
      waker.log.clear();
      await writes('pack_b');
      expect(waker.log, isEmpty);
      await writes('pack_a');
      expect(waker.log, ['pending 15']);
      expect(await run(kind: 'pending'), isTrue);
      expect(waker.log, hasLength(1), reason: 'the one by the clock stays');
    });

    test('by the clock and for unsent changes with one task (iOS): it comes sooner while something waits', () async {
      FluentBackgroundSync.waker = waker = FakeWaker(pendingEndsItself: false);
      await FluentBackgroundSync.initialize();
      await FluentBackgroundSync.addFunction('daily', first, space: FluentSpace.app, every: const Duration(hours: 24));
      await register('pack_a', wake: FluentWake.whenPending);
      waker.log.clear();
      await writes('pack_a');
      expect(waker.log, ['repeat 15']);
      server['pack_a'] = (_) async => const FluentSendResult.retryLater(after: Duration(minutes: 1));
      await run();
      expect(waker.log, ['repeat 15'], reason: 'still something to send');
      server.clear();
      await run();
      expect(waker.log, ['repeat 15', 'repeat 1440']);
    });

    test('a list that cannot be read: registering changes nothing in the system, schedule still sets the task', () async {
      await FluentBackgroundSync.initialize();
      await register('pack_a');
      waker.log.clear();
      final String path = await BackgroundList.path();
      for (final String s in ['', '-wal', '-shm']) {
        if (File('$path$s').existsSync()) File('$path$s').deleteSync();
      }
      await Directory(path).create();
      await register('pack_b');
      await FluentBackgroundSync.addFunction('f', first, space: FluentSpace.app, every: const Duration(hours: 1));
      expect(waker.log, isEmpty);
      await FluentBackgroundSync.schedule(every: const Duration(minutes: 20));
      expect(waker.log, ['repeat 20']);
      await Directory(path).delete();
    });

    test('cancel ends the part of the app, `all` everything; remove one entry', () async {
      await FluentBackgroundSync.initialize();
      await register('');
      await register('pack_a', every: const Duration(minutes: 60));
      await FluentBackgroundSync.addFunction('f', first, space: space('pack_a'), every: const Duration(minutes: 20));
      await FluentBackgroundSync.remove(space: space('pack_a'), function: 'f');
      expect(await status('pack_a', function: 'f'), isNull);
      await FluentBackgroundSync.remove(space: FluentSpace.app);
      expect(await status(''), isNull);
      expect(waker.log.last, 'repeat 60');
      await FluentBackgroundSync.remove(space: space('pack_a'));
      expect(waker.log.last, 'cancel');
    });
  });

  group('woken only while something waits', () {
    Future<void> ready() async {
      await FluentBackgroundSync.initialize();
      waker.log.clear();
    }

    test('the first unsent change sets the task before it is committed, the next ones do nothing', () async {
      await ready();
      await register('pack_a', wake: FluentWake.whenPending, every: const Duration(minutes: 20));
      expect(waker.log, isEmpty);
      await writes('pack_a', ['1', '2']);
      expect(waker.log, ['pending 20']);
    });

    test('changes left by an earlier run set it at the start', () async {
      await writes('pack_a');
      await ready();
      await register('pack_a', wake: FluentWake.whenPending);
      expect(waker.log, ['pending 15']);
    });

    for (final bool hangs in [false, true]) {
      test('a system that ${hangs ? 'hangs' : 'refuses'} never fails the write', () async {
        await ready();
        await register('pack_a', wake: FluentWake.whenPending);
        if (hangs) {
          waker.hangs = Completer<void>();
        } else {
          waker.failsWith = StateError('no');
        }
        final FluentAutoSync auto = await space('pack_a').autoSync(setupA);
        final Stopwatch took = Stopwatch()..start();
        await space('pack_a').save(Order(status: '1'));
        expect(waker.log, ['pending 15'], reason: 'the write asked the system');
        expect(took.elapsedMilliseconds, hangs ? inInclusiveRange(1900, 4000) : lessThan(1000));
        expect(await space('pack_a').count<Order>(), 1);
        await auto.stop();
      });
    }

    test('the task is not done while something it could send waits, and done after', () async {
      await writes('pack_a');
      await register('pack_a', wake: FluentWake.whenPending);
      server['pack_a'] = (_) async => const FluentSendResult.retryLater(after: Duration(minutes: 1));
      expect(await run(kind: 'pending'), isFalse);
      server.clear();
      expect(await run(kind: 'pending'), isTrue);
      expect(waker.log, isEmpty, reason: 'it ends by itself');
    });

    test('a refused change does not wake the app for ever', () async {
      await writes('pack_a');
      await register('pack_a', wake: FluentWake.whenPending);
      server['pack_a'] = (_) => throw FluentSyncException('sign in', statusCode: 401);
      expect(await run(kind: 'pending'), isTrue);
    });

    test('where the task does not end by itself (iOS) the run cancels it, but only when nothing waits', () async {
      FluentBackgroundSync.waker = waker = FakeWaker(pendingEndsItself: false);
      await writes('pack_a');
      await register('pack_a', wake: FluentWake.whenPending);
      server['pack_a'] = (_) async => const FluentSendResult.retryLater(after: Duration(minutes: 1));
      await run();
      expect(waker.log, isEmpty);
      server.clear();
      await run();
      expect(waker.log, ['cancel']);
    });

    group('changes for an unmetered network (sendUnmeteredOnly)', () {
      Future<void> registerHeavy() async {
        heavy.add('pack_a');
        await writes('pack_a');
        await register('pack_a', wake: FluentWake.whenPending);
      }

      test('only they are left: the task succeeds and one that waits for an unmetered network is set', () async {
        await registerHeavy();
        expect(await run(kind: 'pending'), isTrue);
        expect(sent, isEmpty);
        expect(waker.log, ['pending 15 wifi']);
        expect((await status('pack_a'))!.lastOutcome, FluentBackgroundOutcome.done);
      });

      test('that task sends them on an unmetered network and sets nothing', () async {
        await registerHeavy();
        unmetered = true;
        expect(await run(kind: 'unmetered'), isTrue);
        expect(sent, ['pack_a:x']);
        expect(waker.log, isEmpty);
      });

      test('that task on a network the app calls metered is tried again', () async {
        await registerHeavy();
        expect(await run(kind: 'unmetered'), isFalse);
      });

      test('something else waits too: no task for an unmetered network, the usual one is tried again', () async {
        await registerHeavy();
        await writes('pack_b');
        await register('pack_b', wake: FluentWake.whenPending);
        server['pack_b'] = (_) async => const FluentSendResult.retryLater(after: Duration(minutes: 1));
        expect(await run(kind: 'pending'), isFalse);
        expect(waker.log, isEmpty);
      });

      test('the battery rule of the app stays on it', () async {
        await registerHeavy();
        await const BackgroundList().setRules(const FluentWakeRules(requiresBatteryNotLow: true));
        await run(kind: 'pending');
        expect(waker.log, ['pending 15 wifi battery']);
      });

      test('a run that ends while only they wait: the open app does not set the usual task again, a new write does', () async {
        await ready();
        await registerHeavy();
        await run(kind: 'pending');
        final List<String> before = [...waker.log];
        FluentBackgroundLink.onRunEnds!();
        await Future<void>.delayed(const Duration(seconds: 4)); // the app looks 3 s after the run ended
        expect(waker.log, before, reason: 'else it would wake a worker again and again for changes it cannot send');
        await writes('pack_a', ['y']);
        await until(() => waker.log.length > before.length);
        expect(waker.log.last, 'pending 15');
      });

      test('where one task does everything (iOS) it stays while they wait, and is cancelled once they went', () async {
        FluentBackgroundSync.waker = waker = FakeWaker(pendingEndsItself: false);
        await registerHeavy();
        await run();
        expect(waker.log, isEmpty);
        unmetered = true;
        await run();
        expect(sent, ['pack_a:x']);
        expect(waker.log, ['cancel']);
      });
    });

    test('a write while a run ends sets the task once the run is over', () async {
      await ready();
      await register('pack_a', wake: FluentWake.whenPending);
      await writes('pack_a', ['1']);
      expect(waker.log, hasLength(1));
      FluentBackgroundLink.onRunEnds!();
      await writes('pack_a', ['2']);
      await until(() => waker.log.length == 2);
      expect(waker.log.last, 'pending 15');
    });
  });

  group('the list', () {
    test('a function that is gone after an update is left out, the others work', () async {
      await writes('pack_a');
      await register('pack_a');
      const BackgroundList list = BackgroundList();
      await list.put(space: 'pack_b', handle: 123456789, every: const Duration(minutes: 15));
      await list.put(space: 'pack_a', function: 'gone', handle: 987654321, every: const Duration(minutes: 15));
      expect(await run(), isTrue);
      expect(sent, ['pack_a:x']);
      expect((await list.entries()).where((e) => e.space == 'pack_b').single.status.broken, isFalse, reason: 'the next start registers it again');
    });

    test('a function whose lookup ended the isolate is not looked up again until it is registered anew', () async {
      await writes('pack_a');
      await register('pack_a');
      const BackgroundList list = BackgroundList();
      for (int i = 0; i < BackgroundEntry.maxLostLookUps; i++) {
        expect((await status('pack_a'))!.broken, isFalse);
        await list.lookingUp((await list.entries()).single);
      }
      await run();
      expect(called, isEmpty);
      expect((await status('pack_a'))!.broken, isTrue);
      await register('pack_a'); // the same build: the same function
      expect((await status('pack_a'))!.broken, isTrue);
      await FluentBackgroundSync.register(setupB, space: space('pack_a')); // an update: another handle
      expect((await status('pack_a'))!.broken, isFalse);
      await register('pack_a');
      await run();
      expect(called, ['pack_a:x']);
    });

    test('a damaged file starts empty, and registering works again', () async {
      await register('pack_a');
      await File(await BackgroundList.path()).writeAsBytes(List.filled(8192, 7));
      expect(await run(), isTrue);
      await writes('pack_a');
      await register('pack_a');
      expect(await run(), isTrue);
      expect(sent, ['pack_a:x']);
    });

    test('a list that cannot be opened: the app\'s own sync still runs', () async {
      await writes('');
      await Directory(await BackgroundList.path()).create();
      expect(await run(setup: appSetup), isTrue);
      expect(sent, [':x']);
      await Directory(await BackgroundList.path()).delete();
    });

    test('the summary keeps the last 20 and holds no data', () async {
      await register('pack_a');
      server['pack_a'] = (_) => throw StateError('secret-token');
      await writes('pack_a', ['private']);
      for (int i = 0; i < 22; i++) {
        await const BackgroundList().addWakeUp(FluentWakeUp(startedAt: DateTime(2026), endedAt: DateTime(2026), items: const []));
      }
      await run();
      final List<FluentWakeUp> l = await FluentBackgroundSync.wakeUps();
      expect(l, hasLength(20));
      expect(l.first.items.single.outcome, FluentBackgroundOutcome.failed);
      final String raw = String.fromCharCodes(await File(await BackgroundList.path()).readAsBytes());
      expect(raw, isNot(contains('secret-token')));
      expect(raw, isNot(contains('private')));
    });
  });

  group('found by the audit of dev.8.4', () {
    Future<void> ready() async {
      await FluentBackgroundSync.initialize();
      waker.log.clear();
    }

    test('a task that finds nothing to do tells the app that it ended: the next change sets it again', () async {
      await ready();
      await register('pack_b', wake: FluentWake.whenPending); // the more frequent one
      await register('pack_a', wake: FluentWake.whenPending, every: const Duration(hours: 6));
      await writes('pack_b', ['b']);
      await writes('pack_a', ['0']);
      expect(await run(kind: 'pending'), isTrue); // both synced a moment ago
      await Future<void>.delayed(const Duration(milliseconds: 3200)); // the app looked again
      waker.log.clear();
      await writes('pack_a', ['1']);
      expect(waker.log, ['pending 15']);
      // The open app sends it itself; the system then starts the task (early, or as a try again).
      final FluentAutoSync auto = await space('pack_a').autoSync(setupA);
      await auto.syncNow();
      await auto.stop();
      await space('pack_a').close();
      expect(sent.last, 'pack_a:1');
      expect(await run(kind: 'pending'), isTrue);
      waker.log.clear();
      await writes('pack_a', ['2']);
      await Future<void>.delayed(const Duration(milliseconds: 3300));
      expect(waker.log, isNotEmpty, reason: 'the task ended; without a new one the change waits for the next start');
    });

    test('a list that cannot be read does not take the task away', () async {
      await ready();
      await register('pack_a');
      expect(waker.set, isTrue);
      final String path = await BackgroundList.path();
      for (final String s in ['', '-wal', '-shm']) {
        if (File('$path$s').existsSync()) File('$path$s').renameSync('$path.kept$s');
      }
      await Directory(path).create();
      waker.log.clear();
      await register('pack_a');
      await Directory(path).delete();
      expect(waker.log, isNot(contains('cancel')));
      expect(waker.set, isTrue);
    });

    test('schedule() sets the task also when the list cannot be written', () async {
      await FluentBackgroundSync.initialize();
      waker.log.clear();
      final String path = await BackgroundList.path();
      for (final String s in ['', '-wal', '-shm']) {
        if (File('$path$s').existsSync()) File('$path$s').deleteSync();
      }
      await Directory(path).create();
      await FluentBackgroundSync.schedule(every: const Duration(minutes: 30));
      await Directory(path).delete();
      expect(waker.log, contains('repeat 30'));
    });

    test('whenPending every 15 min next to a function once a day: a change is not left for a day', () async {
      await ready();
      await FluentBackgroundSync.addFunction('daily', first, space: FluentSpace.app, every: const Duration(hours: 24));
      await register('pack_a', wake: FluentWake.whenPending);
      waker.log.clear();
      await writes('pack_a', ['x']);
      expect(waker.log.where((l) => l == 'pending 15' || l == 'repeat 15'), isNotEmpty);
    });

    test('killed once between the two notes of the first look-up: registered again at the next start it works', () async {
      await writes('pack_a');
      await register('pack_a');
      const BackgroundList list = BackgroundList();
      await list.lookingUp((await list.entries()).single); // the system killed the process here
      await register('pack_a'); // the next start of the app, the same build
      await run();
      expect(called, ['pack_a:x']);
    });

    test('a function that hangs in a transaction does not hold the end of the run', () async {
      await writes('pack_a');
      await register('pack_a');
      await FluentBackgroundSync.addFunction('f', first, space: space('pack_a'), every: const Duration(hours: 1));
      final Completer<void> server = Completer<void>();
      job = (_) => space('pack_a').transaction(() async {
        await space('pack_a').save(Order(status: 'in tx'));
        await server.future;
      });
      final FluentCancelToken stop = FluentCancelToken();
      final Future<bool> running = run(cancel: stop);
      await until(() => ran.isNotEmpty);
      stop.cancel();
      final bool ended = await running.then((_) => true).timeout(const Duration(seconds: 4), onTimeout: () => false);
      server.complete();
      await running;
      expect(ended, isTrue, reason: 'about 3 s after the stop (here 0.1 s)');
    });

    test('a function that always hangs does not starve the next one of its space', () async {
      await writes('pack_a');
      await register('pack_a');
      await FluentBackgroundSync.addFunction('a_hangs', first, space: space('pack_a'), every: const Duration(hours: 1));
      await FluentBackgroundSync.addFunction('b_next', second, space: space('pack_a'), every: const Duration(hours: 1));
      job = (_) => Completer<void>().future;
      for (int i = 0; i < 3; i++) {
        await run(budget: const FluentBackgroundBudget(ios: Duration(milliseconds: 700), android: Duration(milliseconds: 700), other: Duration(milliseconds: 700)));
      }
      expect(ran, contains('second'));
    });

    test('an isolate that is busy for over a second keeps its turn', () async {
      await writes('pack_a');
      await register('pack_a');
      await FluentBackgroundSync.addFunction('f', first, space: space('pack_a'), every: const Duration(hours: 1));
      // The other run: an isolate that has the name and computes for 2.5 s without a pause.
      final ReceivePort up = ReceivePort();
      final Isolate other = await Isolate.spawn(_busyRun, up.sendPort);
      final StreamIterator<Object?> it = StreamIterator(up);
      await it.moveNext();
      final SendPort name = it.current! as SendPort;
      IsolateNameServer.removePortNameMapping('fluent_sqflite.run');
      IsolateNameServer.registerPortWithName(name, 'fluent_sqflite.run');
      final Stopwatch s = Stopwatch()..start();
      int began = 0;
      job = (_) async => began = s.elapsedMilliseconds;
      await run(budget: const FluentBackgroundBudget(ios: Duration(seconds: 4), android: Duration(seconds: 4), other: Duration(seconds: 4)));
      other.kill(priority: Isolate.immediate);
      up.close();
      IsolateNameServer.removePortNameMapping('fluent_sqflite.run');
      expect(ran.isEmpty || began > 2500, isTrue, reason: 'began after $began ms next to a living run that is busy until 2600 ms');
    });

    for (final int atOnce in [1, 4]) {
      test('atOnce $atOnce and a long function: the last sync still gets a place', () async {
      for (final String s in ['pack_a', 'pack_b', 'pack_c']) {
        await writes(s);
        await register(s);
      }
      server['pack_a'] = (_) => Completer<FluentSendResult>().future;
      await FluentBackgroundSync.addFunction('f', first, space: space('pack_c'), every: const Duration(hours: 1));
      BackgroundTimes.current = const BackgroundTimes(usual: Duration(milliseconds: 200), stall: Duration(milliseconds: 400), probe: Duration(milliseconds: 150), pauses: [Duration(milliseconds: 20)], grace: Duration(milliseconds: 100));
      job = (_) async {
        await Future<void>.delayed(const Duration(milliseconds: 900));
        await space('pack_c').save(Order(status: 'late'));
      };
      await run(atOnce: atOnce);
      expect(sent, contains('pack_c:late'), reason: 'ran $ran, called $called');
    });
    }
  });
}

@pragma('vm:entry-point')
void _busyRun(SendPort up) {
  final ReceivePort port = ReceivePort();
  port.listen((Object? m) => (m! as SendPort).send(true));
  up.send(port.sendPort);
  Timer(const Duration(milliseconds: 100), () {
    final Stopwatch s = Stopwatch()..start();
    while (s.elapsedMilliseconds < 2500) {}
  });
}
