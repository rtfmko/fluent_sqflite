// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

import 'dart:async';

import 'package:flutter/foundation.dart' show internal;

/// Where every call of the app's network callbacks (`send`, `onPush`, `onPull`, `fetch`) passes, so that tests can play
/// a missing network (`FluentTestDb.network`). Without one it is a plain call.
@internal
abstract class FluentNetworkGate {
  /// The gate of a test; `null` in apps.
  static FluentNetworkGate? test;

  /// Makes [call], or fails like a broken network does.
  static Future<R> pass<R>(Future<R> Function() call) => test?.through(call) ?? call();

  /// Whether the server can be reached: [probe], unless the test has no network.
  static Future<bool> reachable(Future<bool> Function() probe) => (test?.isOffline ?? false) ? Future<bool>.value(false) : probe();

  /// Whether the network costs nothing: [check], unless the test is on mobile data.
  static Future<bool> unmetered(FutureOr<bool> Function() check) async => !(test?.isMetered ?? false) && await check();

  /// Whether no call gets out.
  bool get isOffline;

  /// Whether the network costs money.
  bool get isMetered;

  /// See [pass].
  Future<R> through<R>(Future<R> Function() call);
}
