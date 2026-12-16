// A device probe, not part of the example app: accounts and a real WorkManager run.
//
//   fvm flutter build apk --debug -t lib/accounts_probe.dart
//   adb uninstall dev.fluentsqflite.fluent_sqflite_background_example   # the probe needs a fresh install
//   adb install build/app/outputs/flutter-apk/app-debug.apk
//
// First start: signs accounts in, leaves unsent rows (one account removed, one signed out and still sending), closes
// and schedules the sync task 45 s later. Put the app away then (`adb shell input keyevent KEYCODE_HOME`,
// `adb shell am kill <app id>`, lock the screen); never `am force-stop`, it cancels the job. Start it again once the
// worker ran: it checks what the worker did. Results: logcat, tag `flutter`, lines `accounts_probe:`.
//
// "Sending" is a line in `probe_sent.log` next to the databases, so no server is needed.

import 'dart:io';

import 'package:fluent_sqflite/fluent_sqflite.dart';
import 'package:fluent_sqflite/accounts.dart';
import 'package:fluent_sqflite/diagnostics.dart';
import 'package:fluent_sqflite/schema.dart';
import 'package:fluent_sqflite/sync.dart';
import 'package:fluent_sqflite_background/fluent_sqflite_background.dart';
import 'package:flutter/material.dart';
// ignore: depend_on_referenced_packages (a dev dependency; only this probe needs the path)
import 'package:sqflite/sqflite.dart' show getDatabasesPath;

class Note extends FluentStorable {
  Note({required this.id});

  final String id;

  @override
  Map<String, dynamic> buildJson() => {'id': id};

  @override
  FluentDbColumn get primaryKey => FluentDbColumn(name: 'id', type: FluentDbDataType.text, isPrimaryKey: true);
}

class NoteProvider extends FluentProvider<Note> with FluentSyncable<Note> {
  @override
  String get tableName => 'notes';

  @override
  Note get modelSample => Note(id: '');

  @override
  Note fromJson(Map<String, dynamic> json) => Note(id: json['id'] as String);
}

/// True only in the worker isolate.
bool inWorker = false;

/// The app holds its sends while this is true.
bool holdInApp = false;

/// Accounts the app's sync reported as drained.
final List<String> drained = [];

late String dir;

File get sentLog => File('$dir/probe_sent.log');

void log(String line) => debugPrint('accounts_probe: $line');

FluentSyncSetup probeSetup() => FluentSyncSetup(
  groups: [FluentGroup.account(name: 'user', providers: [NoteProvider.new])],
  routes: const [],
  accountRoutes: (FluentAccount a) => [
    FluentRoute.state<Note>(onPush: (FluentSyncBatch<Note> b) async {
      dir = await getDatabasesPath();
      final String? token = await FluentSecrets.account(b.account!).read('token');
      for (final Note n in b.changed) {
        final String line = '${inWorker ? 'worker' : 'app'} account=${b.account} note=${n.id} token=$token';
        sentLog.writeAsStringSync('$line\n', mode: FileMode.append, flush: true);
        log('sent $line');
      }
      return const FluentPushResult.accepted();
    }, window: FluentWindow.immediate),
  ],
  ready: () => !holdInApp,
  onDrained: (FluentAccount a, FluentDrainReport r) {
    drained.add(a.id);
    log('drained ${a.id}');
  },
  onSyncFinished: (FluentSyncRunReport r) => log('run ${r.runner.name} sent=${r.sent} failed=${r.failed} skipped=${r.skipped?.name} errors=${r.errors}'),
  onError: (FluentSyncError e) => log('error ${e.route}: ${e.error}'),
);

@pragma('vm:entry-point')
void probeDispatcher() {
  inWorker = true;
  FluentDb.setupLogging(level: FluentLogLevel.debug);
  FluentBackgroundSync.handleTasks(probeSetup);
}

int fails = 0;

void check(String what, bool ok, [Object? detail]) {
  if (!ok) fails++;
  log('${ok ? 'PASS' : 'FAIL'} $what${detail == null ? '' : ' ($detail)'}');
}

int accountFiles() => Directory(dir).listSync().where((FileSystemEntity f) => RegExp(r'user_[0-9a-f]{12}.*\.db$').hasMatch(f.path)).length;

Future<String?> tokenOf(String id) => FluentSecrets.account(id).read('token');

Future<void> prepare() async {
  holdInApp = true;
  final FluentAutoSync sync = await FluentDb.autoSync(probeSetup);
  Future<void> signIn(String id) async {
    await FluentDb.signIn(id);
    await FluentSecrets.account(id).write('token', 'token-$id');
    await Note(id: '$id-1').save();
  }

  await signIn('gone');
  await FluentDb.removeAccount('gone');
  check('a removed account has no secrets', await tokenOf('gone') == null);
  await signIn('a');
  await signIn('c');
  await FluentDb.signOut(); // unsent rows: retired
  await signIn('b'); // the last active one
  final Map<String, FluentAccountState> states = {for (final FluentAccount x in await FluentDb.accounts()) x.id: x.state};
  check('accounts a, b and a retired c', states.length == 3 && states['c'] == FluentAccountState.retired && states['b'] == FluentAccountState.active, states);
  check('nothing sent by the app', !sentLog.existsSync());
  await sync.stop();
  await FluentDb.close();
  await FluentBackgroundSync.syncWhenOnline(delay: const Duration(seconds: 45));
  File('$dir/probe_phase').writeAsStringSync('prepared', flush: true);
}

Future<void> verify() async {
  final List<String> before = sentLog.existsSync() ? sentLog.readAsLinesSync() : const [];
  final List<String> order = [for (final String l in before) l.split(' ').take(2).join(' ')];
  check('the worker sent b (last active), c (retired), a', order.join(', ') == 'worker account=b, worker account=c, worker account=a', order);
  check('the worker read every token', before.length == 3 && before.every((String l) => RegExp(r'account=(\w) .*token=token-\1$').hasMatch(l)), before);
  check('the worker deleted no file', accountFiles() == 3, accountFiles());
  check('the retired account keeps its token until the app deletes it', await tokenOf('c') == 'token-c');

  final FluentAutoSync sync = await FluentDb.autoSync(probeSetup);
  final Stopwatch wait = Stopwatch()..start();
  while (!drained.contains('c') && wait.elapsed < const Duration(seconds: 30)) {
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }
  check('the app ends the drain of c', drained.contains('c'));
  await Future<void>.delayed(const Duration(seconds: 2)); // the files and the secrets of c go after the callback
  final List<String> ids = [for (final FluentAccount x in await FluentDb.accounts()) x.id]..sort();
  check('c is gone, a and b stay', ids.join() == 'ab', ids);
  check('files of c deleted, two left', accountFiles() == 2, accountFiles());
  check('secrets of c gone', await tokenOf('c') == null);
  check('secrets of a and b stay', await tokenOf('a') == 'token-a' && await tokenOf('b') == 'token-b');
  for (final String id in ['a', 'b']) {
    final int rows = await FluentDb.count<Note>(account: id);
    final int pending = await FluentDb.pendingChanges<Note>(account: id);
    check('account $id keeps its row, nothing pending', rows == 1 && pending == 0, 'rows=$rows pending=$pending');
  }
  // A closed account's runs are read once its database opens (the counts above open a).
  await Future<void>.delayed(const Duration(seconds: 1));
  final List<FluentSyncRunReport> runs = await sync.backgroundRuns();
  final int sent = runs.where((FluentSyncRunReport r) => r.runner == FluentSyncRunner.worker).fold(0, (int n, FluentSyncRunReport r) => n + r.sent);
  check('the app sees the worker runs', sent == 3, 'runs=${runs.length} sent=$sent');
  check('nothing sent twice', sentLog.readAsLinesSync().length == 3);
  await sync.stop();
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  FluentDb.setupLogging(level: FluentLogLevel.debug);
  dir = await getDatabasesPath();
  Directory(dir).createSync(recursive: true);
  runApp(const MaterialApp(home: Scaffold(body: Center(child: Text('accounts probe: see logcat')))));
  await FluentSecrets.open();
  await FluentBackgroundSync.initialize(probeDispatcher);
  final bool second = File('$dir/probe_phase').existsSync();
  log('start ${second ? 'verify' : 'prepare'}');
  try {
    await (second ? verify() : prepare());
  } catch (e, s) {
    check('no exception', false, '$e\n$s');
  }
  log('${second ? 'VERIFY' : 'PREPARE'} DONE fails=$fails');
}
