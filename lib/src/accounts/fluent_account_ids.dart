// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

import 'dart:convert';
import 'dart:typed_data';

import '../internal.dart';

/// Turns account ids into what the library may show or store outside the registry: a short hash for logs, issues and
/// file names. An id may be personal data (an e-mail, a phone number), so it never appears there itself.
///
/// The hash is SHA-256 of the id's UTF-8 bytes (implemented here: the library has no crypto dependency); the short
/// form is its first [shortLength] hex digits. The registry keeps the short form UNIQUE, so two ids that share it are
/// refused instead of sharing a file.
// ignore: avoid_classes_with_only_static_members
abstract final class FluentAccountIds {
  /// Hex digits of the short hash (48 bits: a shared prefix is expected only after millions of accounts).
  static const int shortLength = 12;

  /// Fails with [FluentErrorCode.invalidArgument] when [id] cannot be an account id: empty or only white space.
  /// Ids are compared exactly: `'U42'`, `'u42'` and `' u42'` are three accounts.
  /// An id with a NUL character that is not a [drainKey] fails too: NUL separated the parts of a drain key in dev.7 /
  /// dev.8 (see [_legacySeparator]), so no stored id holds one. An SOH character (`\u0001`, [_separator]) passes here:
  /// accounts stored before SOH became the separator may hold one and must still be signed out or removed; only a new
  /// account refuses it ([checkNew]).
  static void check(String id, {String tag = 'FluentAccounts'}) {
    if (id.trim().isNotEmpty && (!id.contains(_legacySeparator) || isDrainKey(id))) return;
    if (id.trim().isNotEmpty) throw _controlCharacter(tag);
    throw FluentLog.raise(
      FluentArgumentException(
        'account id',
        'it is empty${id.isEmpty ? '' : ' (only white space)'}.',
        hint: "Pass the app's user id, e.g. FluentDb.signIn(user.id); a guest can use a fixed id such as 'guest'.",
      ),
      tag: tag,
    );
  }

  /// [check], and fails with [FluentErrorCode.invalidArgument] for an id that holds a NUL or SOH character (also one
  /// shaped like a [drainKey]: those are made by the library, never registered by the app). For ids that become a new
  /// account (`signIn` of an unknown id).
  static void checkNew(String id, {String tag = 'FluentAccounts'}) {
    check(id, tag: tag);
    if (id.contains(_separator) || id.contains(_legacySeparator)) throw _controlCharacter(tag);
  }

  static FluentArgumentException _controlCharacter(String tag) => FluentLog.raise(
    FluentArgumentException('account id', 'it holds a NUL (\\u0000) or SOH (\\u0001) character.', hint: "Pass the app's user id without control characters."),
    tag: tag,
  );

  /// Separates a user id from `drain<generation>` in a [drainKey]. Not NUL: sqflite on iOS cuts a text at the first NUL
  /// (FMDB binds a C string), so a key with a NUL read back as the plain id and clashed with its record.
  static const String _separator = '\u0001';

  /// The separator of dev.7 / dev.8 keys. Still recognised (a database written on desktop or Android holds such keys),
  /// never written.
  static const String _legacySeparator = '\u0000';
  static final RegExp _drainKey = RegExp('[\u0000\u0001]drain([1-9][0-9]*)\$');

  /// The internal key of the [generation]th earlier sign-in of [id] that still sends its changes: a sign-in with
  /// `fresh: true` while [id] was retired moves the retired database to this key (its own files, record and drain),
  /// and [id] starts empty. Never shown to the app: callbacks and entries carry [publicId].
  static String drainKey(String id, int generation) => '$id${_separator}drain$generation';

  /// Whether [key] is a [drainKey].
  static bool isDrainKey(String key) => _drainKey.hasMatch(key);

  /// The app's user id of [key]: [key] itself, or the id a [drainKey] was made from.
  static String publicId(String key) => isDrainKey(key) ? key.substring(0, _drainKey.firstMatch(key)!.start) : key;

  /// The generation of a [drainKey], `0` for a plain id.
  static int generationOf(String key) => int.parse(_drainKey.firstMatch(key)?.group(1) ?? '0');

  /// The SHA-256 hash of [id] as 64 lowercase hex digits.
  static String hash(String id) => _hex(_sha256(utf8.encode(id)));

  /// The first [shortLength] hex digits of [hash]: what file names and logs use.
  static String short(String id) => hash(id).substring(0, shortLength);

  /// The file name of [group]'s database for [id]: `<group>_<short hash>.db`.
  static String fileName(String group, String id) => '${group}_${short(id)}.db';

  /// How logs, issues and errors name the account: `account #<short hash>`; with `FluentLog.showSqlArguments` on
  /// (debugging) the id is shown too.
  /// A [drainKey] is named after its user id, with the generation: `account #<short hash> (earlier sign-in 1)`.
  static String label(String id) {
    if (isDrainKey(id)) return '${label(publicId(id))} (earlier sign-in ${generationOf(id)})';
    return FluentLog.showSqlArguments ? 'account "$id" (#${short(id)})' : 'account #${short(id)}';
  }

  static String _hex(Uint8List bytes) => [for (final int b in bytes) b.toRadixString(16).padLeft(2, '0')].join();

  // SHA-256 (FIPS 180-4): round constants, the first 32 bits of the fractional parts of the cube roots of the first
  // 64 primes.
  static const List<int> _k = [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5, //
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
  ];

  static const int _mask = 0xffffffff;

  static int _rotr(int x, int n) => ((x >> n) | (x << (32 - n))) & _mask;

  /// The SHA-256 digest of [message] (32 bytes).
  static Uint8List _sha256(List<int> message) {
    // Padding: 0x80, zeros, then the message length in bits as a 64-bit big-endian number; a multiple of 64 bytes.
    final int bitLength = message.length * 8;
    final int padded = ((message.length + 9 + 63) ~/ 64) * 64;
    final Uint8List data = Uint8List(padded)..setAll(0, message);
    data[message.length] = 0x80;
    final ByteData view = ByteData.sublistView(data);
    view.setUint32(padded - 8, (bitLength ~/ 0x100000000) & _mask);
    view.setUint32(padded - 4, bitLength & _mask);

    final List<int> h = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19];
    final List<int> w = List<int>.filled(64, 0);
    for (int chunk = 0; chunk < padded; chunk += 64) {
      for (int i = 0; i < 16; i++) {
        w[i] = view.getUint32(chunk + i * 4);
      }
      for (int i = 16; i < 64; i++) {
        final int s0 = _rotr(w[i - 15], 7) ^ _rotr(w[i - 15], 18) ^ (w[i - 15] >> 3);
        final int s1 = _rotr(w[i - 2], 17) ^ _rotr(w[i - 2], 19) ^ (w[i - 2] >> 10);
        w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & _mask;
      }
      int a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7];
      for (int i = 0; i < 64; i++) {
        final int s1 = _rotr(e, 6) ^ _rotr(e, 11) ^ _rotr(e, 25);
        final int ch = (e & f) ^ ((~e & _mask) & g);
        final int t1 = (hh + s1 + ch + _k[i] + w[i]) & _mask;
        final int s0 = _rotr(a, 2) ^ _rotr(a, 13) ^ _rotr(a, 22);
        final int maj = (a & b) ^ (a & c) ^ (b & c);
        final int t2 = (s0 + maj) & _mask;
        hh = g;
        g = f;
        f = e;
        e = (d + t1) & _mask;
        d = c;
        c = b;
        b = a;
        a = (t1 + t2) & _mask;
      }
      h[0] = (h[0] + a) & _mask;
      h[1] = (h[1] + b) & _mask;
      h[2] = (h[2] + c) & _mask;
      h[3] = (h[3] + d) & _mask;
      h[4] = (h[4] + e) & _mask;
      h[5] = (h[5] + f) & _mask;
      h[6] = (h[6] + g) & _mask;
      h[7] = (h[7] + hh) & _mask;
    }
    final Uint8List out = Uint8List(32);
    final ByteData outView = ByteData.sublistView(out);
    for (int i = 0; i < 8; i++) {
      outView.setUint32(i * 4, h[i]);
    }
    return out;
  }
}
