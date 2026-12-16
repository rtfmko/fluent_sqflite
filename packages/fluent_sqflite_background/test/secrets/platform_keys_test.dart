// The Dart side of FluentKeyProvider.platform() over a mocked method channel: Android (wrap / unwrap / forget /
// hasKeys natively; 'missing' is a lost key, any other code a passing failure), iOS (a Keychain key, wrapped in Dart;
// 'locked' is passing), other platforms (no provider: passing, with a hint), a plugin that is not registered, the
// store directory from the platform (and its fallback), and the whole chain FluentSecrets.open() → platform provider
// → store, with a lost store file reported on Android.
@Timeout(Duration(seconds: 30))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fluent_sqflite/diagnostics.dart';
import 'package:fluent_sqflite/fluent_sqflite.dart';
// ignore: implementation_imports
import 'package:fluent_sqflite/src/internal.dart' show FluentLog;
import 'package:fluent_sqflite_background/fluent_sqflite_background.dart';
import 'package:fluent_sqflite_background/src/secrets/fluent_platform_keys.dart';
import 'package:fluent_sqflite_background/src/secrets/fluent_secret_crypto.dart';
import 'package:fluent_sqflite_background/src/secrets/fluent_secret_store_core.dart';
import 'package:fluent_sqflite_background/src/secrets/fluent_secrets.dart' show secretsInBackground, secretsResetForTests;
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';

/// The native side, faked in Dart: an Android Keystore (aliases → keys, the same blob layout as the Kotlin code) and
/// an iOS Keychain item. [failWith] answers every call with that error code.
class FakeNative {
  final Map<String, Uint8List> aliases = {};
  Uint8List? keychain;
  String? failWith;
  String directory = '';
  final List<String> calls = [];
  int made = 0;
  bool missNextRead = false;
  static final Uint8List _aad = Uint8List.fromList(utf8.encode('fluent_secrets store key'));

  Future<Object?> handle(MethodCall call) async {
    calls.add(call.method);
    if (failWith != null) throw PlatformException(code: failWith!, message: 'fake $failWith');
    final Map<Object?, Object?> a = (call.arguments as Map<Object?, Object?>?) ?? const {};
    switch (call.method) {
      case 'directory':
        return directory;
      case 'wrap':
        final bool create = a['create']! as bool;
        String? alias;
        if (create) {
          alias = 'fluent_secrets_${made++}';
          aliases[alias] = FluentKeyProvider.randomKey();
        } else if (aliases.isNotEmpty) {
          alias = aliases.keys.last;
        }
        if (alias == null) throw PlatformException(code: 'missing', message: 'no platform key yet');
        final Uint8List name = Uint8List.fromList(utf8.encode(alias));
        return Uint8List.fromList([1, name.length, ...name, ...SecretCrypto.seal(aliases[alias]!, a['key']! as Uint8List, aad: _aad)]);
      case 'unwrap':
        final Uint8List w = a['wrapped']! as Uint8List;
        final String alias = utf8.decode(w.sublist(2, 2 + w[1]));
        final Uint8List? key = aliases[alias];
        if (key == null) throw PlatformException(code: 'missing', message: 'the platform key is gone');
        final Uint8List? open = SecretCrypto.open(key, Uint8List.sublistView(w, 2 + w[1]), aad: _aad);
        if (open == null) throw PlatformException(code: 'missing', message: 'another key');
        return open;
      case 'forget':
        aliases.clear();
        return null;
      case 'forgetExcept':
        final Uint8List w = a['wrapped']! as Uint8List;
        final String keep = utf8.decode(w.sublist(2, 2 + w[1]));
        aliases.removeWhere((String alias, _) => alias != keep);
        return null;
      case 'hasKeys':
        return aliases.isNotEmpty;
      case 'readKey':
        if (missNextRead) {
          missNextRead = false;
          return null;
        }
        return keychain;
      case 'storeKey':
        // As the Swift code: an item already there is never replaced.
        if (keychain != null) throw PlatformException(code: 'unavailable', message: 'Keychain write found a key already there');
        keychain = Uint8List.fromList(a['key']! as Uint8List);
        return null;
      case 'deleteKey':
        keychain = null;
        return null;
    }
    throw MissingPluginException();
  }
}

TypeMatcher<FluentKeyException> missing(bool m) => isA<FluentKeyException>().having((FluentKeyException e) => e.missing, 'missing', m);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpFluentTests();

  late FakeNative native;
  final List<FluentIssue> issues = [];
  StreamSubscription<FluentIssue>? listener;
  final Uint8List storeKey = FluentKeyProvider.randomKey();

  void mock(Future<Object?> Function(MethodCall)? handler) =>
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(secretsChannel, handler);

  setUp(() {
    native = FakeNative();
    mock(native.handle);
    SecretStoreCore.retryPauses = const [Duration(milliseconds: 1), Duration(milliseconds: 1), Duration(milliseconds: 1)];
    FluentLog.forgetIssues();
    issues.clear();
    listener = FluentDb.onIssue().listen(issues.add);
  });

  tearDown(() async {
    debugDefaultTargetPlatformOverride = null;
    mock(null);
    await listener?.cancel();
    await secretsResetForTests();
    SecretStoreCore.retryPauses = SecretStoreCore.defaultRetryPauses;
  });

  group('Android', () {
    setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.android);

    test('wrap makes a key only when asked; unwrap gives the key back; forget removes every key', () async {
      final FluentKeyProvider p = FluentKeyProvider.platform();
      expect(p.id, 'platform');
      await expectLater(p.wrap(storeKey, create: false), throwsA(missing(true)), reason: 'a task never makes a key');
      final Uint8List w = await p.wrap(storeKey, create: true);
      expect(native.aliases, hasLength(1));
      expect(await p.unwrap(w), storeKey);
      expect(await (p as PlatformKeyProvider).hadKeys(), isTrue);
      await p.forget();
      expect(native.aliases, isEmpty);
      await expectLater(p.unwrap(w), throwsA(missing(true)));
      expect(await p.hadKeys(), isFalse);
    });

    test('every create makes a new alias (never reused)', () async {
      final FluentKeyProvider p = FluentKeyProvider.platform();
      final Uint8List a = await p.wrap(storeKey, create: true), b = await p.wrap(storeKey, create: true);
      expect(native.aliases, hasLength(2));
      expect(await p.unwrap(a), storeKey);
      expect(await p.unwrap(b), storeKey);
    });

    test('"missing" is a lost key; any other code a passing failure with the native error as cause', () async {
      final FluentKeyProvider p = FluentKeyProvider.platform();
      final Uint8List w = await p.wrap(storeKey, create: true);
      native.failWith = 'unavailable';
      await expectLater(p.unwrap(w), throwsA(missing(false).having((FluentKeyException e) => e.cause, 'cause', isA<PlatformException>())));
      native.failWith = 'missing';
      await expectLater(p.unwrap(w), throwsA(missing(true)));
      expect(await (p as PlatformKeyProvider).hadKeys(), isFalse, reason: 'hadKeys never throws');
    });

    test('a plugin that is not registered is a passing failure with a hint, never a lost key', () async {
      mock(null);
      final FluentKeyProvider p = FluentKeyProvider.platform();
      await expectLater(p.unwrap(Uint8List(40)), throwsA(missing(false).having((FluentKeyException e) => e.hint, 'hint', contains('registered'))));
      await expectLater(p.wrap(storeKey, create: true), throwsA(missing(false)));
    });

    test('a native answer of null is a passing failure', () async {
      mock((MethodCall c) async => null);
      await expectLater(FluentKeyProvider.platform().wrap(storeKey, create: true), throwsA(missing(false)));
      await expectLater(FluentKeyProvider.platform().unwrap(Uint8List(40)), throwsA(missing(false)));
    });

    test('the directory comes from the platform; a failure is passing, never another directory', () async {
      native.directory = '/data/no_backup';
      expect(await platformSecretsDirectory(), '/data/no_backup');
      native.failWith = 'unavailable';
      await expectLater(platformSecretsDirectory(), throwsA(missing(false)));
      native.failWith = null;
      native.directory = '';
      await expectLater(platformSecretsDirectory(), throwsA(missing(false)));
    });

    test('a rotation makes the new alias before the old one goes; the old one is dropped once the wrap is stored', () async {
      final FluentKeyProvider p = FluentKeyProvider.platform();
      final Uint8List old = await p.wrap(storeKey, create: true);
      final Uint8List fresh = await p.replaceKey(storeKey);
      expect(native.aliases, hasLength(2), reason: 'both keys until the new wrap is stored');
      expect(await p.unwrap(old), storeKey);
      await p.forgetExcept(fresh);
      expect(native.aliases, hasLength(1));
      expect(await p.unwrap(fresh), storeKey);
      await expectLater(p.unwrap(old), throwsA(missing(true)));
    });
  });

  group('iOS', () {
    setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.iOS);

    test('the Keychain key is made once and kept; the store key is wrapped in Dart; forget deletes the item', () async {
      final FluentKeyProvider p = FluentKeyProvider.platform();
      await expectLater(p.wrap(storeKey, create: false), throwsA(missing(true)));
      final Uint8List w = await p.wrap(storeKey, create: true);
      expect(native.keychain, hasLength(32));
      final Uint8List kept = native.keychain!;
      await p.wrap(storeKey, create: true);
      expect(native.keychain, kept, reason: 'an existing key is never replaced');
      expect(await p.unwrap(w), storeKey);
      expect(native.calls, isNot(contains('wrap')), reason: 'iOS wraps in Dart');
      expect(await (p as PlatformKeyProvider).hadKeys(), isFalse, reason: 'Keychain items outlive a reinstall: means nothing');
      await p.forget();
      expect(native.keychain, isNull);
      await expectLater(p.unwrap(w), throwsA(missing(true)));
    });

    test('a read that misses a Keychain key that is there never replaces it: passing, the next call reads it', () async {
      final FluentKeyProvider p = FluentKeyProvider.platform();
      final Uint8List w = await p.wrap(storeKey, create: true);
      final Uint8List kept = native.keychain!;
      native.missNextRead = true;
      await expectLater(p.wrap(storeKey, create: true), throwsA(missing(false)));
      expect(native.keychain, kept);
      expect(await p.unwrap(w), storeKey);
    });

    test('a locked Keychain is a passing failure', () async {
      final FluentKeyProvider p = FluentKeyProvider.platform();
      final Uint8List w = await p.wrap(storeKey, create: true);
      native.failWith = 'locked';
      await expectLater(p.unwrap(w), throwsA(missing(false)));
    });
  });

  group('other platforms', () {
    setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.windows);

    test('no platform provider: a passing failure with a hint to pass one; no channel call', () async {
      final FluentKeyProvider p = FluentKeyProvider.platform();
      await expectLater(p.wrap(storeKey, create: true), throwsA(missing(false).having((FluentKeyException e) => e.hint, 'hint', contains('fromKey'))));
      await expectLater(p.unwrap(Uint8List(40)), throwsA(missing(false)));
      await p.forget();
      expect(await (p as PlatformKeyProvider).hadKeys(), isFalse);
      expect(await platformSecretsDirectory(), isNull);
      expect(native.calls, isEmpty);
    });

    test('FluentSecrets.open() without a provider is unavailable (a warning), never lost', () async {
      final String dir = '${await databaseFactory.getDatabasesPath()}/platform_none_${DateTime.now().microsecondsSinceEpoch}';
      expect(await FluentSecrets.open(directory: dir), FluentSecretsState.unavailable);
      await pumpEventQueue();
      expect(issues.map((FluentIssue i) => i.kind), contains(FluentIssueKind.secretsUnavailable));
    });
  });

  group('the chain: FluentSecrets → platform provider → store', () {
    late String dir;

    setUp(() async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      dir = '${await databaseFactory.getDatabasesPath()}/platform_chain_${DateTime.now().microsecondsSinceEpoch}';
      native.directory = dir;
    });

    test('the app opens with the defaults (key and directory from the platform); a task reads what it wrote', () async {
      expect(await FluentSecrets.open(), FluentSecretsState.ready);
      await FluentSecrets.write('token', 't');
      expect(File('$dir/${FluentSecrets.fileName}').existsSync(), isTrue);
      expect(native.calls, containsAllInOrder(['directory', 'wrap']));
      await secretsResetForTests();
      native.calls.clear();
      secretsInBackground();
      expect(await FluentSecrets.read('token'), 't');
      expect(native.calls.where((String c) => c == 'unwrap'), hasLength(1));
      expect(native.calls, isNot(contains('wrap')), reason: 'a task makes no key');
    });

    test('a Keystore wiped (a reinstall) is a lost key: the app makes a new one, the old secrets read null', () async {
      await FluentSecrets.open();
      await FluentSecrets.write('token', 't');
      await secretsResetForTests();
      native.aliases.clear();
      expect(await FluentSecrets.open(), FluentSecretsState.ready);
      expect(await FluentSecrets.read('token'), isNull);
      await pumpEventQueue();
      expect(issues.map((FluentIssue i) => i.kind), contains(FluentIssueKind.secretsKeyLost));
    });

    test('a new store file while the Keystore holds a key of ours is reported as a lost store', () async {
      await FluentSecrets.open();
      await FluentSecrets.write('token', 't');
      await secretsResetForTests();
      for (final String s in ['', '-wal', '-shm']) {
        final File f = File('$dir/${FluentSecrets.fileName}$s');
        if (f.existsSync()) f.deleteSync();
      }
      expect(await FluentSecrets.open(), FluentSecretsState.ready);
      await pumpEventQueue();
      expect(issues.where((FluentIssue i) => i.kind == FluentIssueKind.secretsKeyLost && i.title.contains('file was lost')), hasLength(1));
    });

    test('a call before open() reads null and makes no key; open() makes it', () async {
      expect(await FluentSecrets.read('token'), isNull);
      expect(native.calls, isNot(contains('wrap')), reason: 'a call before open() must not make a key with the defaults');
      expect(await FluentSecrets.open(), FluentSecretsState.ready);
      expect(native.calls, contains('wrap'));
      await FluentSecrets.write('token', 't');
      expect(await FluentSecrets.read('token'), 't');
    });

    test('rotateKey() keeps the old key until the new wrap is stored, then drops it; the values stay', () async {
      await FluentSecrets.open();
      await FluentSecrets.write('token', 't');
      final List<String> before = [...native.aliases.keys];
      await FluentSecrets.rotateKey();
      expect(native.aliases.keys, hasLength(1));
      expect(native.aliases.keys.single, isNot(before.single));
      expect(native.calls, isNot(contains('forget')), reason: 'never every key at once');
      await secretsResetForTests();
      expect(await FluentSecrets.open(), FluentSecretsState.ready);
      expect(await FluentSecrets.read('token'), 't');
    });

    test('aliases left by failed tries are dropped once a store key is made', () async {
      native.aliases['fluent_secrets_orphan'] = FluentKeyProvider.randomKey();
      expect(await FluentSecrets.open(), FluentSecretsState.ready);
      expect(native.aliases.keys, isNot(contains('fluent_secrets_orphan')));
      expect(native.aliases, hasLength(1));
    });

    test('a first start (no key, no file) reports nothing', () async {
      expect(await FluentSecrets.open(), FluentSecretsState.ready);
      await pumpEventQueue();
      expect(issues, isEmpty);
    });
  });
}
