// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

import 'dart:typed_data';

import 'package:fluent_sqflite/fluent_sqflite.dart';

import 'fluent_platform_keys.dart';
import 'fluent_secret_crypto.dart';

/// The key of the secrets store could not be used.
///
/// [missing] true: the key is gone or is another key (final, code `secretsKeyLost`): the store makes a new one and
/// the user signs in again. false: it could not be reached for now (code `secretsUnavailable`): nothing is lost, a
/// later call tries again. A custom [FluentKeyProvider] throws it with `missing: true` only when it knows its key is
/// gone; any other error counts as passing, so nothing is treated as lost by mistake.
class FluentKeyException extends FluentException {
  /// Creates a key error; [missing] says whether the key is gone for good.
  FluentKeyException(super.message, {this.missing = false, super.hint, super.cause, super.stackTrace})
    : super(code: missing ? FluentErrorCode.secretsKeyLost : FluentErrorCode.secretsUnavailable);

  /// Whether the key is gone (or is another key) for good.
  final bool missing;
}

/// Where the key that protects the secrets store comes from.
///
/// The provider never hands out its own key: it wraps and unwraps the store key (32 bytes the store makes). That fits
/// keys that cannot leave the hardware (Android Keystore, Secure Enclave) and services such as Windows DPAPI. A
/// provider that keeps a plain key somewhere uses [FluentKeyProvider.fromKey].
///
/// The store calls [unwrap] once per isolate; making a key ([wrap] with `create: true`) is serialized by the store
/// over isolates and processes, and only the app asks for it — a background task never makes a key.
abstract class FluentKeyProvider {
  /// Base constructor for your own providers.
  const FluentKeyProvider();

  /// The key store of the platform: Android Keystore (the store key is wrapped natively, a new key per store key),
  /// iOS Keychain (`AfterFirstUnlockThisDeviceOnly`, so a background task reads it on a locked phone after the first
  /// unlock). Other platforms have none: pass [FluentKeyProvider.fromKey] there. The default of `FluentSecrets.open`.
  factory FluentKeyProvider.platform() => PlatformKeyProvider();

  /// A fixed key kept in memory: tests and desktop tools. [key] must be 32 bytes ([randomKey]).
  factory FluentKeyProvider.memory(Uint8List key) = _MemoryKeyProvider;

  /// A provider that keeps a plain 32-byte key in a store of your choice (flutter_secure_storage, a server, MDM, ...).
  ///
  /// [read] gives the stored key or null when none was made yet; [store] keeps a new key; [delete] forgets it. The
  /// key is made once (by the app, when [read] gave null) and read back to check that it was kept. Errors of the
  /// callbacks count as passing failures (nothing is treated as lost). [id] is stored with the wrapped key, so a
  /// switch to another provider is noticed.
  factory FluentKeyProvider.fromKey({
    required Future<Uint8List?> Function() read,
    required Future<void> Function(Uint8List key) store,
    required Future<void> Function() delete,
    String id,
  }) = _PlainKeyProvider;

  /// 32 new random bytes from the platform's secure source: a key for [FluentKeyProvider.memory] or your own store.
  static Uint8List randomKey() => SecretCrypto.randomBytes(SecretCrypto.keyLength);

  /// A stable name of this kind of provider, stored with the wrapped key.
  String get id;

  /// Wraps the store key [key]. With [create] the provider may make its own key first (the app only); without it a
  /// provider that has no key throws `FluentKeyException(missing: true)`.
  Future<Uint8List> wrap(Uint8List key, {required bool create});

  /// Unwraps what [wrap] made; throws `FluentKeyException(missing: true)` when its key is gone or is another one.
  Future<Uint8List> unwrap(Uint8List wrapped);

  /// Forgets the provider's key (`FluentSecrets.reset` / `deleteStore` / `rotateKey`).
  Future<void> forget();

  /// Wraps [key] under a new key of the provider (`FluentSecrets.rotateKey()`). A provider that can keep two keys
  /// makes the new one and keeps the old one until [forgetExcept] (nothing is lost if the app dies in between); the
  /// default forgets the old key first, then makes a new one ([forget], then [wrap] with `create: true`).
  Future<Uint8List> replaceKey(Uint8List key) async {
    await forget();
    return wrap(key, create: true);
  }

  /// Forgets every key of the provider except the one [wrapped] was made with: called after a new wrap is stored (a
  /// rotation, a new store key). The default does nothing (providers that keep one key).
  Future<void> forgetExcept(Uint8List wrapped) async {}
}

final Uint8List _wrapAad = Uint8List.fromList('fluent_secrets store key'.codeUnits);

/// Wraps with AES-GCM under a plain key.
Uint8List _wrapWith(Uint8List kek, Uint8List key) => SecretCrypto.seal(kek, key, aad: _wrapAad);

/// Unwraps with a plain key: another key (or changed bytes) is a missing key.
Uint8List _unwrapWith(Uint8List kek, Uint8List wrapped) {
  final Uint8List? key = SecretCrypto.open(kek, wrapped, aad: _wrapAad);
  if (key == null) {
    throw FluentKeyException(
      'The secrets store was protected by another key than the one the key provider has now.',
      missing: true,
      hint: 'The old key is gone (a reinstall, a reset key store, a provider that made a new key). Sign the user in again; the store makes a new key.',
    );
  }
  return key;
}

final class _MemoryKeyProvider extends FluentKeyProvider {
  _MemoryKeyProvider(Uint8List key) : _key = _checked(key);

  Uint8List? _key;

  static Uint8List _checked(Uint8List key) {
    if (key.length != SecretCrypto.keyLength) {
      throw FluentArgumentException('key', 'must be ${SecretCrypto.keyLength} bytes, got ${key.length}', hint: 'Use FluentKeyProvider.randomKey() to make one.');
    }
    return Uint8List.fromList(key);
  }

  @override
  String get id => 'memory';

  @override
  Future<Uint8List> wrap(Uint8List key, {required bool create}) async {
    if (_key == null) {
      if (!create) throw FluentKeyException('The memory key provider has no key (it was forgotten).', missing: true);
      _key = FluentKeyProvider.randomKey();
    }
    return _wrapWith(_key!, key);
  }

  @override
  Future<Uint8List> unwrap(Uint8List wrapped) async {
    final Uint8List? kek = _key;
    if (kek == null) throw FluentKeyException('The memory key provider has no key (it was forgotten).', missing: true);
    return _unwrapWith(kek, wrapped);
  }

  @override
  Future<void> forget() async => _key = null;
}

final class _PlainKeyProvider extends FluentKeyProvider {
  _PlainKeyProvider({required this.read, required this.store, required this.delete, this.id = 'fromKey'});

  final Future<Uint8List?> Function() read;
  final Future<void> Function(Uint8List key) store;
  final Future<void> Function() delete;

  @override
  final String id;

  /// Runs a callback of the app: its errors become passing failures.
  Future<R> _call<R>(String what, Future<R> Function() f) async {
    try {
      return await f();
    } on FluentKeyException {
      rethrow;
    } catch (e, st) {
      throw FluentKeyException(
        'The key provider failed to $what its key.',
        cause: e,
        stackTrace: st,
        hint: 'Nothing was lost: the store tries again on a later call. Check the storage behind FluentKeyProvider.fromKey (a locked phone, a busy key store).',
      );
    }
  }

  Future<Uint8List?> _readChecked() async {
    final Uint8List? k = await _call('read', read);
    if (k != null && k.length != SecretCrypto.keyLength) {
      throw FluentKeyException(
        'The key provider returned a key of ${k.length} bytes.',
        hint: 'FluentKeyProvider.fromKey must store and read back exactly ${SecretCrypto.keyLength} bytes (FluentKeyProvider.randomKey()); check how the key is encoded (e.g. base64Encode / base64Decode).',
      );
    }
    return k;
  }

  @override
  Future<Uint8List> wrap(Uint8List key, {required bool create}) async {
    Uint8List? kek = await _readChecked();
    if (kek == null) {
      if (!create) throw FluentKeyException('The key provider has no key yet: the app has not opened the secrets store.', missing: true);
      final Uint8List made = FluentKeyProvider.randomKey();
      await _call('store', () => store(made));
      kek = await _readChecked();
      if (kek == null || !SecretCrypto.same(kek, made)) {
        throw FluentKeyException(
          'The key provider did not keep the key it was given.',
          hint: 'FluentKeyProvider.fromKey: read must return what store was given. Check the storage (a failed write, another key name in read and store).',
        );
      }
    }
    return _wrapWith(kek, key);
  }

  @override
  Future<Uint8List> unwrap(Uint8List wrapped) async {
    final Uint8List? kek = await _readChecked();
    if (kek == null) {
      throw FluentKeyException(
        'The key provider has no key, but the secrets store was protected by one.',
        missing: true,
        hint: 'The key was deleted (a reinstall, a cleared key store). Sign the user in again; the store makes a new key.',
      );
    }
    return _unwrapWith(kek, wrapped);
  }

  @override
  Future<void> forget() => _call('delete', delete);
}
