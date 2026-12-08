// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

// The platform key provider and the store's directory (internal, reached through FluentKeyProvider.platform() and
// FluentSecrets.open): Android wraps the store key with a Keystore key natively (a new alias per key, never reused);
// iOS keeps a 32-byte key in the Keychain (AfterFirstUnlockThisDeviceOnly) and wraps in Dart. Other platforms have no
// platform provider: the store is unavailable with a hint to pass one.

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'fluent_key_provider.dart';

/// The channel of the native side (`FluentSecretsPlugin` on Android and iOS).
const MethodChannel secretsChannel = MethodChannel('fluent_sqflite_background/secrets');

const String _hintOther =
    'FluentKeyProvider.platform() works on Android and iOS. On other platforms pass your own provider: '
    'FluentSecrets.open(keyProvider: FluentKeyProvider.fromKey(...), directory: ...).';

/// Runs a native call; a `missing` error is a lost key, anything else a passing failure.
Future<T?> _native<T>(String method, [Object? args]) async {
  try {
    return await secretsChannel.invokeMethod<T>(method, args);
  } on PlatformException catch (e, st) {
    if (e.code == 'missing') {
      throw FluentKeyException(
        'The platform key of the secrets store is gone or is another key.',
        missing: true,
        cause: e,
        stackTrace: st,
        hint: 'The key store was reset (a reinstall, a cleared app, a new phone). Sign the user in again; the store makes a new key.',
      );
    }
    throw FluentKeyException(
      'The platform key store could not be used for now (${e.code}).',
      cause: e,
      stackTrace: st,
      hint: 'Nothing was lost: the next call tries again. On iOS the Keychain cannot be read before the first unlock after a restart.',
    );
  } on MissingPluginException catch (e, st) {
    throw FluentKeyException(
      'The native side of fluent_sqflite_background is not registered in this engine.',
      cause: e,
      stackTrace: st,
      hint: 'Run on Android or iOS with the plugin registered (a full restart after adding the package); in tests use FluentKeyProvider.memory(...).',
    );
  }
}

/// `FluentKeyProvider.platform()`.
final class PlatformKeyProvider extends FluentKeyProvider {
  /// The provider of this platform.
  PlatformKeyProvider();

  late final FluentKeyProvider _keychain = FluentKeyProvider.fromKey(
    read: () => _native<Uint8List>('readKey'),
    store: (Uint8List k) async => _native<void>('storeKey', {'key': k}),
    delete: () async => _native<void>('deleteKey'),
    id: 'platform',
  );

  static bool get _android => !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
  static bool get _ios => !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;

  static Never _other() => throw FluentKeyException('There is no platform key provider on this platform.', hint: _hintOther);

  @override
  String get id => 'platform';

  @override
  Future<Uint8List> wrap(Uint8List key, {required bool create}) async {
    if (_ios) return _keychain.wrap(key, create: create);
    if (!_android) _other();
    final Uint8List? w = await _native<Uint8List>('wrap', {'key': key, 'create': create});
    if (w == null) throw FluentKeyException('The platform key store returned nothing.', hint: 'Nothing was lost: the next call tries again.');
    return w;
  }

  @override
  Future<Uint8List> unwrap(Uint8List wrapped) async {
    if (_ios) return _keychain.unwrap(wrapped);
    if (!_android) _other();
    final Uint8List? k = await _native<Uint8List>('unwrap', {'wrapped': wrapped});
    if (k == null) throw FluentKeyException('The platform key store returned nothing.', hint: 'Nothing was lost: the next call tries again.');
    return k;
  }

  @override
  Future<void> forget() async {
    if (_ios) return _keychain.forget();
    if (!_android) return;
    await _native<void>('forget');
  }

  /// Android keeps both keys until the new wrap is stored (a new alias; [forgetExcept] drops the old one); iOS keeps
  /// one Keychain item, so it forgets the old key first.
  @override
  Future<Uint8List> replaceKey(Uint8List key) => _android ? wrap(key, create: true) : super.replaceKey(key);

  @override
  Future<void> forgetExcept(Uint8List wrapped) async {
    if (_android) await _native<void>('forgetExcept', {'wrapped': wrapped});
  }

  /// Whether this provider made a key before (Android: a Keystore alias exists). A new store with such a key means
  /// the store file was lost (Android deletes a damaged database file); iOS keeps Keychain items over a reinstall, so
  /// there it means nothing and is false.
  Future<bool> hadKeys() async {
    if (!_android) return false;
    try {
      return await _native<bool>('hasKeys') ?? false;
    } on FluentKeyException {
      return false;
    }
  }
}

/// The directory of the store on this platform: Android `noBackupFilesDir`, iOS Application Support excluded from
/// backups; null elsewhere (the caller uses the databases directory or `open(directory:)`). On Android and iOS a
/// failure is a passing [FluentKeyException]: a store in another directory would split the secrets in two (and could
/// be backed up), so the next call tries again.
Future<String?> platformSecretsDirectory() async {
  if (kIsWeb || (defaultTargetPlatform != TargetPlatform.android && defaultTargetPlatform != TargetPlatform.iOS)) return null;
  try {
    final String? dir = await secretsChannel.invokeMethod<String>('directory');
    if (dir != null && dir.isNotEmpty) return dir;
    throw StateError('the platform gave no directory');
  } on Object catch (e, st) {
    throw FluentKeyException(
      'The directory of the secrets store could not be read from the platform.',
      cause: e,
      stackTrace: st,
      hint: 'Nothing was opened; the next call tries again. Check that fluent_sqflite_background is registered in this engine (a full restart after adding it).',
    );
  }
}
