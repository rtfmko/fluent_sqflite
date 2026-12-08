// The secrets store on a device: the app opens it (the first start makes the key), writes a token and shows the
// state; a background run (WorkManager / BGTask through FluentBackgroundSync) reads the same token with the same key.
//
// Every start schedules a probe task 20 s later (also "Run a probe in 20 s"). The probe runs in its own isolate, the
// way the system starts background work, reads the token and writes one line to `probe.log` in the store's
// directory (and to the log, tag `fluent_secrets_probe`): its state, the token, and whether the platform had keys
// before and after (a task must never make one). Android: `adb shell run-as <app id> cat no_backup/probe.log`.
//
// iOS: a one-off task is not a BGTask (workmanager runs it in the app after the delay). The real BGTasks here are the
// periodic ones (BGAppRefresh; identifiers in Info.plist and AppDelegate): the probe `fluent_secrets.probe.periodic`
// and the package's sync `fluent_sqflite.sync.periodic`. On a device: start the app from Xcode, pause, and run
//   e -l objc -- (void)[[BGTaskScheduler sharedScheduler] _simulateLaunchForTaskWithIdentifier:@"fluent_secrets.probe.periodic"]
// then continue. A simulator refuses BGTask requests ("BGTaskScheduler is not available on this platform"); there send
// the app to the background and start a background fetch (the same headless engine) from lldb:
//   e -l objc -- (void)[(id)[[UIApplication sharedApplication] delegate] application:(id)[UIApplication sharedApplication] performFetchWithCompletionHandler:^(NSUInteger r){}]

import 'dart:io';

import 'package:fluent_sqflite/fluent_sqflite.dart';
import 'package:fluent_sqflite_background/fluent_sqflite_background.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:workmanager/workmanager.dart';

/// The task name of the probe.
const String probeTask = 'fluent_secrets.probe';

/// The unique name of the periodic probe; on iOS also its BGTask identifier and the name its runs arrive under.
const String probePeriodic = 'fluent_secrets.probe.periodic';

const MethodChannel _native = MethodChannel('fluent_sqflite_background/secrets');

/// Whether the platform holds a key: Android a Keystore alias (`hasKeys`), iOS the Keychain item (the iOS plugin has no
/// `hasKeys`; called from a background isolate a missing method never answers).
Future<bool> _hasKeys() async =>
    Platform.isAndroid ? await _native.invokeMethod<bool>('hasKeys') ?? false : await _native.invokeMethod<Uint8List>('readKey') != null;

/// The sync setup of the background runs: no databases here, only a log line that the package's sync task ran.
FluentSyncSetup _syncSetup() {
  debugPrint('fluent_sqflite.sync: a background sync run started');
  return FluentSyncSetup(groups: const [], routes: const []);
}

/// The background entry point: the sync tasks of the package (none here) and the probe. An iOS background fetch
/// (`iOSPerformFetch`, the background run a simulator can start: BGTaskScheduler refuses requests there) runs the probe
/// first, then the package's sync. An app without a probe passes the same arguments to
/// `FluentBackgroundSync.handleTasks`.
@pragma('vm:entry-point')
void callbackDispatcher() => Workmanager().executeTask((String task, Map<String, dynamic>? input) async {
  final Stopwatch watch = Stopwatch()..start();
  if (task == Workmanager.iOSBackgroundTask) await FluentBackgroundSync.runTask(probeTask, input, _syncSetup, otherTasks: _probe);
  final bool ok = await FluentBackgroundSync.runTask(task, input, _syncSetup, otherTasks: _probe);
  debugPrint('fluent_secrets_probe: background run $task ended ok=$ok in ${watch.elapsedMilliseconds} ms');
  return ok;
});

Future<bool> _probe(String task, Map<String, dynamic>? input) async {
  if (task != probeTask && task != probePeriodic) return true;
  final bool before = await _hasKeys();
  final String? token = await FluentSecrets.read('token');
  final FluentSecretsState state = await FluentSecrets.state();
  final bool after = await _hasKeys();
  final String dir = (await _native.invokeMethod<String>('directory'))!;
  final String line = 'task=$task ran=${DateTime.now().toIso8601String()} scheduled=${input?['scheduled']} state=${state.name} token=$token keysBefore=$before keysAfter=$after';
  File('$dir/probe.log').writeAsStringSync('$line\n', mode: FileMode.append, flush: true);
  debugPrint('fluent_secrets_probe: $line');
  return true;
}

/// Schedules the probe [delay] from now (replacing one not run yet).
Future<void> scheduleProbe({Duration delay = const Duration(seconds: 20)}) => Workmanager().registerOneOffTask(
  'fluent_secrets.probe.once',
  probeTask,
  initialDelay: delay,
  existingWorkPolicy: ExistingWorkPolicy.replace,
  inputData: {'scheduled': DateTime.now().toIso8601String()},
);

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await FluentSecrets.open();
  if (await FluentSecrets.read('token') == null) await FluentSecrets.write('token', 'device-${DateTime.now().millisecondsSinceEpoch}');
  await FluentBackgroundSync.initialize(callbackDispatcher);
  await scheduleProbe();
  await Workmanager().registerPeriodicTask(probePeriodic, probeTask, frequency: const Duration(minutes: 15), existingWorkPolicy: ExistingPeriodicWorkPolicy.update);
  await FluentBackgroundSync.schedule();
  runApp(const SecretsApp());
}

/// Shows the state of the store and the token.
class SecretsApp extends StatefulWidget {
  /// The app.
  const SecretsApp({super.key});

  @override
  State<SecretsApp> createState() => _SecretsAppState();
}

class _SecretsAppState extends State<SecretsApp> {
  FluentSecretsState? _state;

  @override
  void initState() {
    super.initState();
    FluentSecrets.state().then((FluentSecretsState s) => setState(() => _state = s));
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    home: Scaffold(
      appBar: AppBar(title: const Text('fluent_sqflite secrets')),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('State: ${_state?.name ?? '…'}'),
            const SizedBox(height: 8),
            StreamBuilder<String?>(stream: FluentSecrets.watch('token'), builder: (_, AsyncSnapshot<String?> s) => Text('Token: ${s.data ?? '(none)'}')),
            const SizedBox(height: 16),
            FilledButton(onPressed: () => FluentSecrets.write('token', 'token at ${DateTime.now()}'), child: const Text('Write a token')),
            TextButton(onPressed: FluentSecrets.signOut, child: const Text('Sign out')),
            TextButton(onPressed: scheduleProbe, child: const Text('Run a probe in 20 s')),
          ],
        ),
      ),
    ),
  );
}
