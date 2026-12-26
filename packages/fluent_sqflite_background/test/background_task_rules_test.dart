// dev.8.4 (audit M4, L2). M4: a one-off run (`syncWhenOnline`) that was skipped because the app was syncing, the
// server could not be reached or its time was over is tried again (`false`: WorkManager backs off and starts it again);
// before, it counted as done and was lost. A periodic run comes again by itself, so it still succeeds. L2: a task inside
// the app's isolate (iOS runs one-off tasks there) leaves the store the app opened open, with the app's settings.
@Timeout(Duration(seconds: 60))
library;

import 'dart:async';
import 'dart:io';

import 'package:fluent_sqflite/diagnostics.dart';
import 'package:fluent_sqflite/fluent_sqflite.dart';
import 'package:fluent_sqflite/sync.dart';
import 'package:fluent_sqflite_background/fluent_sqflite_background.dart';
import 'package:fluent_sqflite_background/src/secrets/fluent_secrets.dart' show secretsResetForTests;
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';

import 'fluent_background_sync_test.dart' show OrderProvider, Order;
import 'secrets/secret_test_helpers.dart';

String dbName = 'task_rules';
bool online = true, ready = true;
int calls = 0;
Future<void> Function()? onSend;

FluentSyncSetup syncSetup() => FluentSyncSetup(
  groups: [FluentGroup(dbKey: FluentDbKey(dbName), providerList: [OrderProvider()])],
  reachability: FluentReachability.check(() async => online),
  ready: () => ready,
  routes: [
    FluentRoute.event<Order>('status', when: (old, now) => now != null, send: FluentSend.one((e) async {
      calls++;
      await onSend?.call();
      return const FluentSendResult.sent();
    }), window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 1000)),
  ],
);

const Map<String, dynamic> once = {FluentBackgroundSync.onceMark: true};

void main() {
  setUpFluentTests();

  late String dir;

  setUp(() async {
    online = ready = true;
    calls = 0;
    onSend = null;
    final int now = DateTime.now().microsecondsSinceEpoch;
    dbName = 'task_rules_$now';
    dir = '${await databaseFactory.getDatabasesPath()}/task_rules_$now';
    await Directory(dir).create(recursive: true);
  });

  tearDown(() async {
    await secretsResetForTests();
    await FluentDb.close();
  });

  /// The app writes and goes away (nothing sent yet).
  Future<void> appWrites() async {
    final FluentAutoSync app = await FluentDb.autoSync(syncSetup);
    await FluentDb.providerOf<Order>().saveAll([Order(id: 1, status: 'new'), Order(id: 2, status: 'paid')]);
    await app.stop();
    await FluentDb.close();
  }

  Future<bool> run(Map<String, dynamic>? data, {FluentBackgroundBudget budget = const FluentBackgroundBudget(), FluentKeyProvider? keys}) =>
      FluentBackgroundSync.runTask(FluentBackgroundSync.taskName, data, syncSetup, budget: budget, keyProvider: keys, secretsDirectory: dir);

  group('a skipped one-off run is tried again (M4)', () {
    test('offline: false until the server answers, then the changes are sent once', () async {
      await appWrites();
      online = false;
      expect(await run(once), isFalse);
      expect(await run(once), isFalse);
      expect(calls, 0);
      online = true;
      expect(await run(once), isTrue);
      expect(calls, 2);
      expect(await run(once), isTrue, reason: 'nothing left is a success');
      expect(calls, 2);
    });

    test('the app is syncing: false; once it went away the run syncs', () async {
      await appWrites();
      final String path = '${await databaseFactory.getDatabasesPath()}/$dbName.db';
      Future<void> claim(int until) async {
        final Database raw = await databaseFactory.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
        await raw.rawUpdate("UPDATE __fluent_sync_owner SET owner = 'app-x', kind = 'app', alive_until = ?", [until]);
        await raw.close();
      }

      await claim(DateTime.now().millisecondsSinceEpoch + 60000);
      expect(await run(once), isFalse);
      expect(await run(null), isTrue, reason: 'a periodic run comes again');
      expect(calls, 0);
      await claim(0);
      expect(await run(once), isTrue);
      expect(calls, 2);
    });

    for (final Map<String, dynamic>? data in [once, null]) {
      test('the app takes the database back halfway: ${data == null ? 'a periodic run succeeds' : 'false'}; the next run sends the rest', () async {
        final String path = '${await databaseFactory.getDatabasesPath()}/$dbName.db';
        await appWrites();
        onSend = () async {
          final Database raw = await databaseFactory.openDatabase(path, options: OpenDatabaseOptions(singleInstance: false));
          await raw.rawUpdate('UPDATE __fluent_sync_owner SET wanted = 1');
          await raw.close();
        };
        expect(await run(data), data == null);
        expect(calls, 1);
        onSend = null;
        expect(await run(once), isTrue);
        expect(calls, 2);
      });
    }

    test('no time left before the first call: false', () async {
      await appWrites();
      const FluentBackgroundBudget none = FluentBackgroundBudget(ios: Duration.zero, android: Duration.zero, other: Duration.zero);
      expect(await run(once, budget: none), isFalse);
      expect(await run(null, budget: none), isTrue);
    });

    test('what only the app can change is not tried again: `ready` says no, a file the app never prepared', () async {
      expect(await run(once), isTrue, reason: 'schemaOutdated / no file');
      await appWrites();
      ready = false;
      expect(await run(once), isTrue);
      expect(calls, 0);
    });

    test('offline for a periodic run, a task of an older version (no mark) and other input data: a success, as before', () async {
      await appWrites();
      online = false;
      expect(await run(null), isTrue);
      expect(await run(const {}), isTrue);
      expect(await run(const {FluentBackgroundSync.onceMark: false, 'x': 1}), isTrue);
    });
  });

  group('a task in the app\'s isolate and the store the app opened (L2)', () {
    test('stays open during and after the run, with the provider and the rights of the app', () async {
      final CountingProvider keys = newProvider();
      await FluentSecrets.open(keyProvider: keys, directory: dir);
      await FluentSecrets.write('token', 'T');
      await appWrites();
      final int unwraps = keys.unwraps;
      final List<String?> read = [];
      onSend = () async => read.add(await FluentSecrets.read('token'));
      expect(await run(once, keys: newProvider()), isTrue);
      expect(read, ['T', 'T']);
      expect(keys.unwraps, unwraps, reason: 'never closed, so never opened again');
      expect(await FluentSecrets.state(), FluentSecretsState.ready);
      await FluentSecrets.reset(); // app only: works
      expect(await FluentSecrets.read('token'), isNull);
      await FluentSecrets.write('token', 'T2');
      expect(await FluentSecrets.read('token'), 'T2');
    });

    test('a call of the app during the run is not refused, a watch goes on', () async {
      await FluentSecrets.open(keyProvider: newProvider(), directory: dir);
      await FluentSecrets.write('token', 'a');
      final List<String?> seen = [];
      final StreamSubscription<String?> sub = FluentSecrets.watch('token').listen(seen.add);
      await appWrites();
      final Completer<void> inCall = Completer<void>(), go = Completer<void>();
      onSend = () async {
        if (!inCall.isCompleted) inCall.complete();
        await go.future;
      };
      final Future<bool> task = run(once);
      await inCall.future;
      await FluentSecrets.write('token', 'b');
      await FluentSecrets.rotateKey();
      go.complete();
      expect(await task, isTrue);
      await FluentSecrets.write('token', 'c');
      await pumpEventQueue();
      expect(await FluentSecrets.read('token'), 'c');
      expect(seen.last, 'c');
      await sub.cancel();
    });

    test('the code of the task still cannot reset the store', () async {
      final List<FluentIssue> issues = [];
      final StreamSubscription<FluentIssue> sub = FluentDb.onIssue().listen(issues.add);
      await FluentSecrets.open(keyProvider: newProvider(), directory: dir);
      await FluentSecrets.write('token', 'a');
      await appWrites();
      onSend = FluentSecrets.reset;
      expect(await run(once), isTrue);
      expect(await FluentSecrets.read('token'), 'a');
      await pumpEventQueue();
      expect(issues.map((i) => i.kind), contains(FluentIssueKind.ignoredCall));
      await sub.cancel();
    });

    test('the app opens the store for the first time while a task runs: it gets a key and keeps its settings', () async {
      await appWrites();
      final CountingProvider keys = newProvider();
      final List<String?> read = [];
      final Completer<void> inCall = Completer<void>(), go = Completer<void>();
      onSend = () async {
        read.add(await FluentSecrets.read('token')); // the task opens the store: no key yet
        if (!inCall.isCompleted) inCall.complete();
        await go.future;
      };
      final Future<bool> task = run(once, keys: keys);
      await inCall.future;
      expect(await FluentSecrets.open(keyProvider: keys, directory: dir), FluentSecretsState.ready);
      await FluentSecrets.write('token', 'T');
      go.complete();
      expect(await task, isTrue);
      expect(read, [null, 'T']);
      expect(await FluentSecrets.read('token'), 'T', reason: 'the end of the task does not take the settings of the app away');
      await FluentSecrets.reset();
      expect(await FluentSecrets.read('token'), isNull, reason: 'the app has its rights');
    });

    test('a store the app did not open is the task\'s own: closed when the run ends, also when it throws', () async {
      final CountingProvider keys = newProvider();
      await FluentSecrets.open(keyProvider: keys, directory: dir);
      await FluentSecrets.write('token', 'T');
      await appWrites();
      await secretsResetForTests(); // another isolate
      onSend = () async => expect(await FluentSecrets.read('token'), 'T');
      expect(await run(once, keys: keys), isTrue);
      expect(calls, 2);
      await expectLater(
        FluentBackgroundSync.runTask('other', null, syncSetup, keyProvider: keys, secretsDirectory: dir, otherTasks: (_, _) async {
          await FluentSecrets.read('token');
          throw StateError('app code');
        }),
        throwsStateError,
      );
      await Directory(dir).delete(recursive: true); // Windows refuses while a file in it is open
    });
  });

  group('isUnmetered', () {
    const MethodChannel channel = MethodChannel('fluent_sqflite_background/network');
    TestDefaultBinaryMessenger messenger() => TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;

    Future<bool> ask(TargetPlatform platform, [Future<Object?> Function()? answer]) async {
      debugDefaultTargetPlatformOverride = platform;
      messenger().setMockMethodCallHandler(channel, answer == null ? null : (call) => call.method == 'unmetered' ? answer() : null);
      try {
        return await FluentBackgroundSync.isUnmetered();
      } finally {
        debugDefaultTargetPlatformOverride = null;
        messenger().setMockMethodCallHandler(channel, null);
      }
    }

    test('on Android and iOS the system answers', () async {
      for (final TargetPlatform p in [TargetPlatform.android, TargetPlatform.iOS]) {
        expect(await ask(p, () async => true), isTrue);
        expect(await ask(p, () async => false), isFalse);
      }
    });

    test('a system that cannot be asked counts as metered', () async {
      expect(await ask(TargetPlatform.android), isFalse); // no plugin
      expect(await ask(TargetPlatform.android, () async => throw PlatformException(code: 'unavailable')), isFalse);
      expect(await ask(TargetPlatform.iOS, () async => null), isFalse);
    });

    test('the desktop is not asked', () async {
      expect(await ask(TargetPlatform.macOS, () async => false), isTrue);
      expect(await ask(TargetPlatform.windows), isTrue);
    });
  });

  test('a task that waits for an unmetered network has its own name, and cancel removes it too', () async {
    final TestDefaultBinaryMessenger messenger = TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
    final List<String> sent = [];
    for (final String call in ['registerOneOffTask', 'cancelByUniqueName']) {
      final String channel = 'dev.flutter.pigeon.workmanager_platform_interface.WorkmanagerHostApi.$call';
      messenger.setMockMessageHandler(channel, (message) async {
        sent.add('$call ${String.fromCharCodes(message!.buffer.asUint8List(message.offsetInBytes, message.lengthInBytes))}');
        return const StandardMessageCodec().encodeMessage(<Object?>[null]);
      });
      addTearDown(() => messenger.setMockMessageHandler(channel, null));
    }
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    const FluentWorkmanagerWaker waker = FluentWorkmanagerWaker();
    await waker.waitForPending(const Duration(minutes: 15), const FluentWakeRules(unmeteredOnly: true));
    await waker.waitForPending(const Duration(minutes: 15), const FluentWakeRules());
    await waker.cancel();
    expect(sent[0], allOf(contains(FluentBackgroundSync.unmeteredName), contains('unmetered')));
    expect(sent[1], allOf(contains(FluentBackgroundSync.pendingName), isNot(contains(FluentBackgroundSync.unmeteredName))));
    expect(sent.join(), contains('cancelByUniqueName'));
    expect(sent.skip(2).join(), allOf(contains(FluentBackgroundSync.unmeteredName), contains(FluentBackgroundSync.pendingName), contains(FluentBackgroundSync.periodicName)));
    debugDefaultTargetPlatformOverride = null;
  }, skip: Platform.isLinux || Platform.isWindows);

  test('syncWhenOnline marks its task, a periodic one has no mark', () async {
    final TestDefaultBinaryMessenger messenger = TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
    final Map<String, String> sent = {};
    for (final String call in ['registerOneOffTask', 'registerPeriodicTask', 'cancelByUniqueName']) {
      final String channel = 'dev.flutter.pigeon.workmanager_platform_interface.WorkmanagerHostApi.$call';
      messenger.setMockMessageHandler(channel, (message) async {
        sent[call] = String.fromCharCodes(message!.buffer.asUint8List(message.offsetInBytes, message.lengthInBytes));
        return const StandardMessageCodec().encodeMessage(<Object?>[null]);
      });
      addTearDown(() => messenger.setMockMessageHandler(channel, null));
    }
    await FluentBackgroundSync.syncWhenOnline();
    await FluentBackgroundSync.schedule();
    expect(sent['registerOneOffTask'], contains(FluentBackgroundSync.onceMark));
    expect(sent['registerPeriodicTask'], isNot(contains(FluentBackgroundSync.onceMark)));
  }, skip: Platform.isLinux || Platform.isWindows); // workmanager sends nothing there
}
