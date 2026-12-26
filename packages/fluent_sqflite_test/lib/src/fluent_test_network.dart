// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

// The gate of the network callbacks is an internal of the library; see fluent_test_db.dart.
// ignore_for_file: implementation_imports, invalid_use_of_internal_member

import 'dart:async';
import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';

enum _Network { online, offline, serverDown, answersLost }

/// The network a test pretends to have (`FluentTestDb.network`): it stands between the library and the callbacks of the
/// app (`send` and `onPush` / `onPull` of sync routes, the callbacks of `syncWithServer`, `fetch` of `watchRemote`), so
/// the fake server of the test needs no code for failures.
///
/// ```dart
/// db.network.offline();
/// await notes.save(Note(id: 1, text: 'written in a tunnel'));
/// await sync.syncNow(); // nothing gets out
/// db.network.online();
/// await sync.syncNow(); // sent
/// ```
///
/// [offline], [serverDown] and [loseAnswers] last until [online] is called, or for the next `calls` calls. Closing the
/// test database brings the network back.
class FluentTestNetwork implements FluentNetworkGate {
  _Network _state = _Network.online;
  int? _left;
  int _reached = 0;
  int _failed = 0;
  bool _metered = false;

  /// Calls that reached the callbacks of the app (with [loseAnswers] too: the server did its work).
  int get reached => _reached;

  /// Calls that failed because of this network.
  int get failed => _failed;

  /// No network: a call fails with a [SocketException] and never reaches the server; a reachability check says no.
  void offline({int? calls}) => _set(_Network.offline, calls);

  /// The server answers every call with HTTP 503 and does nothing.
  void serverDown({int? calls}) => _set(_Network.serverDown, calls);

  /// The server gets every call and does its work, but the answer is lost on the way back (a [TimeoutException]): the
  /// library has to send the same change again, with the same key.
  void loseAnswers({int? calls}) => _set(_Network.answersLost, calls);

  /// The network works.
  void online() => _set(_Network.online, null);

  /// The network costs money (mobile data) until [wifi]: routes with `sendUnmeteredOnly` hold their changes, whatever
  /// `FluentSyncSetup.unmetered` says. Independent of [offline] and [online].
  void mobileData() {
    _metered = true;
    FluentNetworkGate.test = this;
  }

  /// The network costs nothing again: `FluentSyncSetup.unmetered` decides.
  void wifi() => _metered = false;

  void _set(_Network state, int? calls) {
    _state = calls != null && calls <= 0 ? _Network.online : state;
    _left = calls;
    FluentNetworkGate.test = this;
  }

  /// Back to a working network, with the counters at 0 (by `FluentTestDb`).
  void reset() {
    online();
    wifi();
    _reached = _failed = 0;
    FluentNetworkGate.test = null;
  }

  @override
  bool get isOffline => _state == _Network.offline;

  @override
  bool get isMetered => _metered;

  @override
  Future<R> through<R>(Future<R> Function() call) async {
    final _Network now = _state;
    if (now != _Network.online) {
      _failed++;
      final int? left = _left;
      if (left != null && (_left = left - 1) == 0) online();
    }
    switch (now) {
      case _Network.offline:
        throw const SocketException('no network (FluentTestNetwork.offline)');
      case _Network.serverDown:
        throw FluentSyncException('The server is down (FluentTestNetwork.serverDown)', statusCode: 503);
      case _Network.answersLost:
        _reached++;
        await call();
        throw TimeoutException('the answer was lost (FluentTestNetwork.loseAnswers)');
      case _Network.online:
        _reached++;
        return call();
    }
  }
}
