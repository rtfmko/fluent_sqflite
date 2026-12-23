// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of 'fluent_sync_types.dart';

// Owns `FluentReachability`: how the engine learns that the server can be reached.

/// How the engine learns whether the server can be reached. Without a plugin Dart cannot hear the system's network
/// changes, so the engine asks only when something waits, and only in the foreground.
abstract class FluentReachability {
  const FluentReachability._();

  /// Reachable when a TCP connection to [host]:[port] opens within [timeout] (DNS + TCP; nothing is sent).
  const factory FluentReachability.host(String host, {int port, Duration timeout}) = _HostReachability;

  /// The app decides (its own `/health` call, auth included); an exception counts as unreachable.
  const factory FluentReachability.check(Future<bool> Function() check) = _CheckReachability;

  /// The app tells (e.g. its own connectivity plugin); the last value counts, `true` before the first.
  factory FluentReachability.stream(Stream<bool> online) = _StreamReachability;

  /// Whether the server can be reached now (by the library).
  Future<bool> probe();
}

class _HostReachability extends FluentReachability {
  const _HostReachability(this.host, {this.port = 443, this.timeout = const Duration(seconds: 5)}) : super._();

  final String host;
  final int port;
  final Duration timeout;

  @override
  Future<bool> probe() async {
    try {
      final Socket s = await Socket.connect(host, port, timeout: timeout);
      s.destroy();
      return true;
    } catch (_) {
      return false;
    }
  }
}

class _CheckReachability extends FluentReachability {
  const _CheckReachability(this.check) : super._();

  final Future<bool> Function() check;

  @override
  Future<bool> probe() async {
    try {
      return await check();
    } catch (_) {
      return false;
    }
  }
}

class _StreamReachability extends FluentReachability {
  _StreamReachability(this.online) : super._();

  final Stream<bool> online;
  bool _last = true;

  /// The app's stream, listened to only while an engine listens to [changes] (from its start to its stop): a stopped
  /// auto sync or an ended worker run leaves no subscription behind.
  StreamSubscription<bool>? _sub; // ignore: cancel_subscriptions (cancelled in _drop, when the last listener goes)
  late final StreamController<bool> _changes = StreamController<bool>.broadcast(sync: true, onListen: _listen, onCancel: _drop);

  /// Values as they come (the engine syncs when it turns `true`).
  Stream<bool> get changes => _changes.stream;

  void _listen() {
    try {
      _sub = online.listen((bool v) {
        _last = v;
        _changes.add(v);
      }, onError: (Object _) {});
    } on StateError catch (e) {
      // A single-subscription stream listened to before (a stopped auto sync started again with the same setup):
      // it cannot be listened to again, so reachability is not known and counts as reachable.
      _last = true;
      FluentLog.issue(
        FluentIssueKind.configFallback,
        'FluentReachability.stream cannot be listened to again (${e.message}); the server counts as reachable.',
        subject: 'reachability',
        tag: 'sync:setup',
        hint: 'Pass a broadcast stream (stream.asBroadcastStream()), or make the stream inside the FluentDb.autoSync builder.',
      );
    }
  }

  void _drop() {
    final StreamSubscription<bool>? sub = _sub;
    _sub = null;
    _last = true; // nothing heard any more: unknown again, `true` until the next listener hears a value
    unawaited(sub?.cancel().catchError((Object _) {}));
  }

  @override
  Future<bool> probe() async => _last;
}

/// The values the engine reads from a [FluentReachability.stream] (by the library).
Stream<bool>? fluentReachabilityChanges(FluentReachability? r) => r is _StreamReachability ? r.changes : null;
