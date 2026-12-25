// On a device (Android / iPhone), the whole chain: FluentSecrets → the platform provider → the native key store
// (Android Keystore / iOS Keychain) → the store file. The app makes the key; a background isolate (the way a
// WorkManager / BGTaskScheduler task runs) reads it with the same platform key and makes none; a sign-out during a
// refresh drops its value; rotateKey keeps the values and leaves one platform key; a key store wiped (a reinstall)
// is a lost key the app replaces; a store file lost while the platform key stays is reported; deleteStore leaves
// neither the file nor a platform key.
// Run: cd example && flutter test integration_test/secrets_test.dart -d <device>

import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:fluent_sqflite/diagnostics.dart';
import 'package:fluent_sqflite/fluent_sqflite.dart';
import 'package:fluent_sqflite/sync.dart';
import 'package:fluent_sqflite_background/fluent_sqflite_background.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

const MethodChannel _native = MethodChannel('fluent_sqflite_background/secrets');

/// Whether the platform holds a key: Android a Keystore alias (`hasKeys`), iOS the Keychain item (`readKey`; the iOS
/// plugin has no `hasKeys`, the library asks it only on Android).
Future<bool> _hasKeys() async =>
    Platform.isAndroid ? await _native.invokeMethod<bool>('hasKeys') ?? false : await _native.invokeMethod<Uint8List>('readKey') != null;

/// A run in a background isolate gets a limit: a platform call that never answers fails the test instead of hanging it.
const Duration _isolateLimit = Duration(seconds: 30);

/// A background isolate: the plugin over the root isolate's messenger, the store opened as a task's.
Future<({String? token, FluentSecretsState state, bool madeKey})> _task(RootIsolateToken root) async {
  BackgroundIsolateBinaryMessenger.ensureInitialized(root);
  bool madeKey = false;
  // A task never makes a key: hasKeys before and after tells whether one was made.
  final bool before = await _hasKeys();
  final bool ok = await FluentBackgroundSync.runTask('fluent_secrets_probe', null, () => FluentSyncSetup(groups: const [], routes: const []), otherTasks: (_, _) async {
    final String? token = await FluentSecrets.read('token');
    _result = (token: token, state: await FluentSecrets.state());
    return true;
  });
  final bool after = await _hasKeys();
  madeKey = !before && after;
  if (!ok) throw StateError('the task failed');
  return (token: _result!.token, state: _result!.state, madeKey: madeKey);
}

({String? token, FluentSecretsState state})? _result;

Future<String> _storePath() async {
  final String dir = (await _native.invokeMethod<String>('directory'))!;
  return '$dir/${FluentSecrets.fileName}';
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  final List<FluentIssue> issues = [];
  StreamSubscription<FluentIssue>? listener;

  setUp(() async {
    await FluentSecrets.deleteWholeStore();
    issues.clear();
    listener = FluentDb.onIssue().listen(issues.add);
  });

  tearDown(() async {
    await listener?.cancel();
    await FluentSecrets.deleteWholeStore();
  });

  testWidgets('the platform key works: write, close, read again, rotate, delete', (WidgetTester tester) async {
    expect(Platform.isAndroid || Platform.isIOS, isTrue);
    expect(await FluentSecrets.open(), FluentSecretsState.ready);
    await FluentSecrets.write('token', 'device');
    await FluentSecrets.close();
    expect(await FluentSecrets.read('token'), 'device', reason: 'unwrapped again with the platform key');
    await FluentSecrets.rotateKey();
    await FluentSecrets.close();
    expect(await FluentSecrets.read('token'), 'device', reason: 'the rotated key opens the store');
    expect(await _hasKeys(), isTrue, reason: 'one key left: Android one alias, iOS the one Keychain item');
    await FluentSecrets.deleteStore();
    expect(File(await _storePath()).existsSync(), isFalse);
    expect(await _hasKeys(), isFalse, reason: 'deleteStore forgets the platform key');
    expect(await FluentSecrets.read('token'), isNull);
  });

  testWidgets('secrets of a package: the calls of the app and of the package clear only their own', (WidgetTester tester) async {
    await FluentSecrets.open();
    final FluentSpace pack = FluentSpace('secrets_pack');
    await FluentSecrets.write('k', 'app');
    await FluentSecrets.account('main', space: pack).write('k', 'pack');
    await FluentSecrets.deleteStore();
    expect(await FluentSecrets.read('k'), isNull);
    await FluentSecrets.close();
    expect(await FluentSecrets.account('main', space: pack).read('k'), 'pack', reason: 'the file and the platform key stay');
    await FluentSecrets.write('k', 'app');
    await FluentSecrets.reset(space: pack);
    expect(await FluentSecrets.account('main', space: pack).read('k'), isNull);
    expect(await FluentSecrets.read('k'), 'app');
    await FluentSecrets.deleteWholeStore();
    expect(await _hasKeys(), isFalse);
    expect(File(await _storePath()).existsSync(), isFalse);
  });

  testWidgets('a background isolate reads what the app wrote with the same platform key and makes none', (WidgetTester tester) async {
    expect(await FluentSecrets.open(), FluentSecretsState.ready);
    await FluentSecrets.write('token', 'from the app');
    final RootIsolateToken root = RootIsolateToken.instance!;
    final ({String? token, FluentSecretsState state, bool madeKey}) r = await Isolate.run(() => _task(root)).timeout(_isolateLimit);
    expect(r.state, FluentSecretsState.ready);
    expect(r.token, 'from the app');
    expect(r.madeKey, isFalse);
    expect(await FluentSecrets.read('token'), 'from the app', reason: 'the app store still works after the task');
  });

  testWidgets('a background isolate before the app ever opened the store reads null and makes no key', (WidgetTester tester) async {
    await FluentSecrets.close();
    final RootIsolateToken root = RootIsolateToken.instance!;
    final ({String? token, FluentSecretsState state, bool madeKey}) r = await Isolate.run(() => _task(root)).timeout(_isolateLimit);
    expect(r.token, isNull);
    expect(r.state, FluentSecretsState.noKey);
    expect(r.madeKey, isFalse);
  });

  testWidgets('a sign-out during a refresh drops the fetched token', (WidgetTester tester) async {
    await FluentSecrets.open();
    final FluentSecretStore me = FluentSecrets.account('user');
    await me.write('token', 'old');
    final String? fresh = await me.refresh('token', stale: 'old', fetch: (_) async {
      await me.signOut();
      return 'new';
    });
    expect(fresh, isNull);
    expect(await me.read('token'), isNull);
  });

  testWidgets('a key store wiped (a reinstall) is a lost key: the app makes a new one and goes on', (WidgetTester tester) async {
    await FluentSecrets.open();
    await FluentSecrets.write('token', 'before');
    await FluentSecrets.close();
    if (Platform.isAndroid) {
      await _native.invokeMethod<void>('forget');
    } else {
      await _native.invokeMethod<void>('deleteKey');
    }
    expect(await FluentSecrets.open(), FluentSecretsState.ready);
    expect(await FluentSecrets.read('token'), isNull);
    await FluentSecrets.write('token', 'after');
    await FluentSecrets.close();
    expect(await FluentSecrets.read('token'), 'after');
    await tester.pump();
    expect(issues.map((FluentIssue i) => i.kind), contains(FluentIssueKind.secretsKeyLost));
  });

  testWidgets('iOS: storeKey never replaces a Keychain key that is there (a read that missed it must not lose it)', (WidgetTester tester) async {
    if (!Platform.isIOS) return;
    await FluentSecrets.close();
    await _native.invokeMethod<void>('deleteKey');
    final Uint8List first = FluentKeyProvider.randomKey(), second = FluentKeyProvider.randomKey();
    await _native.invokeMethod<void>('storeKey', {'key': first});
    await expectLater(
      _native.invokeMethod<void>('storeKey', {'key': second}),
      throwsA(isA<PlatformException>().having((PlatformException e) => e.code, 'code', 'unavailable')),
    );
    expect(await _native.invokeMethod<Uint8List>('readKey'), first);
    await _native.invokeMethod<void>('deleteKey');
    expect(await _native.invokeMethod<Uint8List>('readKey'), isNull);
  });

  testWidgets('iOS: the store directory is the platform one and survives a second lookup', (WidgetTester tester) async {
    if (!Platform.isIOS) return;
    final String dir = (await _native.invokeMethod<String>('directory'))!;
    expect(dir, endsWith('/fluent_secrets'));
    expect(Directory(dir).existsSync(), isTrue);
    expect(await _native.invokeMethod<String>('directory'), dir);
  });

  testWidgets('Android: a store file lost while its platform key stays is reported', (WidgetTester tester) async {
    if (!Platform.isAndroid) return;
    await FluentSecrets.open();
    await FluentSecrets.write('token', 't');
    await FluentSecrets.close();
    final String path = await _storePath();
    for (final String s in ['', '-wal', '-shm']) {
      final File f = File('$path$s');
      if (f.existsSync()) f.deleteSync();
    }
    expect(await FluentSecrets.open(), FluentSecretsState.ready);
    await tester.pump();
    expect(issues.where((FluentIssue i) => i.kind == FluentIssueKind.secretsKeyLost && i.title.contains('file was lost')), hasLength(1));
  });
}
