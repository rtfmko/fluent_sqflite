// Account scenarios end to end (dev.6 A13): two accounts through a whole session, five accounts over the open limit,
// switches while calls run, an app killed in the middle of deleting an account, and the app and a background worker
// (another isolate) syncing the same accounts.
@Timeout(Duration(seconds: 90))
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../helpers/platform.dart';

class Note extends FluentStorable {
  Note({this.id, required this.owner, this.text = ''});

  final int? id;
  final String owner;
  final String text;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'owner': owner, 'text': text};
}

class NoteProvider extends FluentProvider<Note> {
  @override
  String get tableName => 'notes';

  @override
  Note get modelSample => Note(owner: '');

  @override
  Note fromCacheJson(Map<String, dynamic> json) => Note(id: json['id'] as int?, owner: json['owner'] as String, text: json['text'] as String? ?? '');
}

class Draft extends FluentStorable {
  Draft({this.id, required this.title});

  final int? id;
  final String title;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title};
}

class DraftProvider extends FluentProvider<Draft> {
  @override
  String get tableName => 'drafts';

  @override
  Draft get modelSample => Draft(title: '');

  @override
  Draft fromCacheJson(Map<String, dynamic> json) => Draft(id: json['id'] as int?, title: json['title'] as String);
}

String fileOf(String dir, String group, String id) => '$dir/${FluentAccountIds.fileName(group, id)}';

List<FluentGroup> twoGroups() => [
  FluentGroup.account(name: 'user', providers: [NoteProvider.new]),
  FluentGroup.account(name: 'drafts', providers: [DraftProvider.new]),
];

// ------------------------------------------------------------------------------------------------- isolates --

/// The isolates below open the files with FFI SQLite; on a phone the test isolate uses the platform's SQLite. Two
/// SQLite builds on one file in one process break each other's POSIX locks (closing one's descriptor drops the other's
/// locks), so these run on the desktop only.
final String? _ffiIsolates = desktopOnly('the isolates open the files with a second SQLite build');

class IsoArgs {
  IsoArgs(this.dir, this.reply, {this.now});

  final String dir;
  final SendPort reply;
  final int? now;
}

final List<String> _isoSent = [];

Future<void> _openFfi(String dir) async {
  sqfliteFfiInit();
  databaseFactoryOrNull = databaseFactoryFfi;
  await databaseFactory.setDatabasesPath(dir);
  FluentDb.setupLogging(enabled: false);
}

FluentSyncSetup isoSetup() => FluentSyncSetup(
  groups: [FluentGroup.account(name: 'user', providers: [NoteProvider.new])],
  routes: const [],
  accountRoutes: (a) => [
    FluentRoute.event<Note>('note', when: (o, n) => n != null, send: FluentSend.one((e) async {
      _isoSent.add(e.key);
      return const FluentSendResult.sent();
    }), window: FluentWindow.immediate),
  ],
  stableFor: Duration.zero,
);

/// A background worker in its own isolate: one `runSync`, then its report.
Future<void> workerMain(IsoArgs a) async {
  await _openFfi(a.dir);
  if (a.now != null) FluentClock.testNow = () => DateTime.fromMillisecondsSinceEpoch(a.now!);
  final FluentSyncRunReport r = await FluentDb.runSync(isoSetup);
  a.reply.send(['done', r.skipped?.name, r.sent, r.errors, _isoSent]);
}

/// An app that signs 'a' out with its data deleted and is killed after the first file is gone.
Future<void> deletingAppMain(IsoArgs a) async {
  await _openFfi(a.dir);
  await FluentDb.init(twoGroups(), accounts: const FluentAccountsConfig(startAccount: FluentStartAccount.none));
  await FluentDb.signIn('a');
  await Note(owner: 'a').save();
  await Draft(title: 'd').save();
  int deleted = 0;
  FluentLifecycleHooks.deleteFile = (String path) async {
    await databaseFactory.deleteDatabase(path);
    if (++deleted == 1) {
      a.reply.send(['one file deleted']);
      await Completer<void>().future; // killed here
    }
  };
  await FluentDb.signOut(data: FluentAccountData.deleteNow);
}

void main() {
  setUpFluentTests();

  final FluentTestClock clock = FluentTestClock();
  late String dir;

  Future<void> init({int maxOpen = 4, Duration? closeIdleAfter = const Duration(minutes: 5), List<FluentGroup>? groups}) => FluentDb.init(
    groups ?? [FluentGroup.account(name: 'user', providers: [NoteProvider.new])],
    accounts: FluentAccountsConfig(startAccount: FluentStartAccount.none, maxOpen: maxOpen, closeIdleAfter: closeIdleAfter),
  );

  Future<void> settle() async {
    for (int i = 0; i < 4; i++) {
      await FluentEngine().whenIdle(const Duration(seconds: 5));
      await FluentDbInternals.readersSettled();
      await FluentDbInternals.accountsSettled(); // an idle close runs as an account operation: wait for it, not for a fixed time
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  /// Waits (at most 3 s) until no more than [n] accounts are open: idle closes run after the idle hook, which a loaded
  /// machine (the full suite) may reach a little later than [settle] returns.
  Future<void> openAtMost(int n) async {
    final DateTime until = DateTime.now().add(const Duration(seconds: 3));
    while (FluentDbInternals.openAccounts.length > n && DateTime.now().isBefore(until)) {
      await settle();
    }
    expect(FluentDbInternals.openAccounts.length, lessThanOrEqualTo(n), reason: 'open: ${FluentDbInternals.openAccounts.length}');
  }

  Future<Set<String>> ownersIn(String id) async => {for (final Note n in await FluentDb.findAll<Note>(account: id)) n.owner};

  setUp(() async {
    clock.set(DateTime(2026, 12, 1, 12));
    FluentLog.forgetIssues();
    await FluentAccountRegistry.instance.reset();
    dir = await getDatabasesPath();
  });

  tearDown(() async {
    await FluentDb.close();
    FluentDbInternals.reset();
    FluentLifecycleHooks.deleteFile = (String path) => databaseFactory.deleteDatabase(path);
    await FluentAccountRegistry.instance.reset();
    clock.reset();
    final Directory d = Directory(dir);
    if (d.existsSync()) {
      for (final FileSystemEntity f in d.listSync()) {
        try {
          if (f is File) f.deleteSync();
        } on FileSystemException {
          // A killed isolate's connection keeps its handle until the process ends (a real kill ends the process).
        }
      }
    }
  });

  test('two accounts through a session: own data, a watch that follows, status, sign-out and back', () async {
    await init();
    final List<List<String>> seen = [];
    final StreamSubscription<List<Note>> watch = FluentDb.watch<Note>().listen((l) => seen.add([for (final Note n in l) n.owner]));
    addTearDown(watch.cancel);
    await FluentDb.signIn('alice');
    await Note(owner: 'alice').save();
    await FluentDb.signIn('bob');
    await Note(owner: 'bob').save();
    await Note(owner: 'bob').save();
    await settle();
    expect(seen.last, ['bob', 'bob']);
    await FluentDb.switchTo('alice');
    await settle();
    expect(seen.last, ['alice']);
    expect(await ownersIn('alice'), {'alice'});
    expect(await ownersIn('bob'), {'bob'});
    expect((await FluentDb.accountStatus('bob')).state, FluentAccountState.open);
    await FluentDb.signOut(data: FluentAccountData.keep);
    await settle();
    expect(seen.last, isEmpty, reason: 'nobody signed in: the old rows leave the screen');
    expect(FluentDb.account, isNull);
    await FluentDb.signIn('alice');
    await settle();
    expect(seen.last, ['alice'], reason: 'kept data comes back');
    await FluentDb.signOut(account: 'bob');
    expect([for (final FluentAccount a in await FluentDb.accounts()) a.id], ['alice']);
    expect(File(fileOf(dir, 'user', 'bob')).existsSync(), isFalse);
  });

  test('five accounts with maxOpen 2: every switch finds its own rows, at most two stay open once idle', () async {
    await init(maxOpen: 2, closeIdleAfter: Duration.zero);
    const List<String> ids = ['u1', 'u2', 'u3', 'u4', 'u5'];
    for (final String id in ids) {
      await FluentDb.signIn(id);
      await Note(owner: id).save();
    }
    for (int round = 0; round < 3; round++) {
      for (final String id in ids) {
        await FluentDb.switchTo(id);
        await Note(owner: id, text: 'r$round').save();
        expect(await FluentDb.count<Note>(), round + 2);
        await openAtMost(2);
        expect(FluentDbInternals.openAccounts, contains(id));
      }
    }
    for (final String id in ids) {
      expect(await ownersIn(id), {id});
    }
    await openAtMost(2);
    await FluentDb.close();
    for (final String id in ids) {
      // Every connection let go of the files (Windows refuses to delete an open file).
      final File f = File(fileOf(dir, 'user', id));
      f.deleteSync();
      expect(f.existsSync(), isFalse);
    }
  });

  test('switches while calls run: each call lands in the account active when it was made', () async {
    await init(maxOpen: 2, closeIdleAfter: Duration.zero);
    const List<String> ids = ['a', 'b', 'c'];
    for (final String id in ids) {
      await FluentDb.signIn(id);
    }
    final List<Future<void>> writes = [];
    final Map<String, int> made = {for (final String id in ids) id: 0};
    for (int i = 0; i < 60; i++) {
      final String id = ids[i % ids.length];
      final Future<void> switched = FluentDb.switchTo(id);
      if (i.isEven) await switched; // half of the switches overlap the calls before them
      final String active = FluentDb.account!;
      made[active] = made[active]! + 1;
      writes.add(Note(owner: active, text: '$i').save());
      writes.add(FluentDb.findAll<Note>().then((_) {}));
    }
    await Future.wait(writes).timeout(const Duration(seconds: 30));
    await settle();
    for (final String id in ids) {
      expect(await ownersIn(id), made[id]! == 0 ? isEmpty : {id}, reason: 'no row of another account in $id');
      expect(await FluentDb.count<Note>(account: id), made[id]);
    }
  });

  test('an app killed in the middle of deleting an account: the next start finishes it', skip: _ffiIsolates, () async {
    final ReceivePort port = ReceivePort();
    final Completer<void> oneGone = Completer<void>();
    port.listen((Object? m) {
      if ((m! as List<Object?>).first == 'one file deleted' && !oneGone.isCompleted) oneGone.complete();
    });
    final Isolate app = await Isolate.spawn(deletingAppMain, IsoArgs(dir, port.sendPort));
    await oneGone.future.timeout(const Duration(seconds: 30));
    app.kill(priority: Isolate.immediate);
    port.close();
    final List<String> files = [fileOf(dir, 'user', 'a'), fileOf(dir, 'drafts', 'a')];
    expect(files.where((f) => File(f).existsSync()), hasLength(1), reason: 'killed after the first file');
    expect((await FluentAccountRegistry.instance.get('a'))?.state, FluentAccountState.deleting);
    await FluentAccountRegistry.instance.closeFile(); // this isolate's view of the file
    await init(groups: twoGroups());
    expect(files.where((f) => File(f).existsSync()), isEmpty);
    expect(await FluentAccountRegistry.instance.get('a'), isNull);
    await FluentDb.signIn('a');
    expect(await FluentDb.count<Note>(), 0, reason: 'a new, empty account');
  });

  group('app and worker at once', () {
    final List<String> appSent = [];

    FluentSyncSetup appSetup() => FluentSyncSetup(
      groups: const [],
      routes: const [],
      accountRoutes: (a) => [
        FluentRoute.event<Note>('note', when: (o, n) => n != null, send: FluentSend.one((e) async {
          appSent.add(e.key);
          return const FluentSendResult.sent();
        }), window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 1000)),
      ],
      stableFor: Duration.zero,
    );

    Future<List<Object?>> worker() async {
      final ReceivePort port = ReceivePort();
      final Completer<List<Object?>> done = Completer<List<Object?>>();
      final Isolate iso = await Isolate.spawn(workerMain, IsoArgs(dir, port.sendPort, now: FluentClock.millis));
      port.listen((Object? m) {
        if (!done.isCompleted) done.complete(m! as List<Object?>);
      });
      try {
        return await done.future.timeout(const Duration(seconds: 30));
      } finally {
        port.close();
        iso.kill();
      }
    }

    setUp(appSent.clear);

    test('while the app syncs the worker touches no account; once the app stopped it sends, and the app never sends again', skip: _ffiIsolates, () async {
      await init();
      final FluentAutoSync sync = await FluentDb.autoSync(appSetup);
      addTearDown(sync.stop);
      await FluentDb.signIn('a');
      await Note(owner: 'a').save();
      await FluentDb.signIn('b');
      await Note(owner: 'b').save();
      await settle();
      expect(appSent, isEmpty, reason: 'the window holds them');
      final List<Object?> busy = await worker();
      expect(busy[1], 'appActive');
      expect(busy[2], 0);
      await sync.stop(); // the app goes to the background: its claim is given back
      final List<Object?> r = await worker();
      expect(r[2], 2, reason: '$r');
      final FluentAutoSync again = await FluentDb.autoSync(appSetup);
      addTearDown(again.stop);
      await again.syncNow();
      expect(appSent, isEmpty, reason: 'the worker sent them; the app does not send them again');
      final List<FluentSyncRunReport> runs = await again.backgroundRuns();
      expect(runs.fold<int>(0, (s, x) => s + x.sent), 2, reason: "the worker's runs are reported to the app");
    });
  });
}
