// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of 'fluent_sync_engine.dart';

/// What a background run learns from one worker sync ([FluentSyncEngine.runWorker]) while it runs.
class FluentWorkerWatch {
  /// [onMoved] is called with `true` when something was sent or received, with `false` when the databases are open and
  /// when a server answered anything else.
  FluentWorkerWatch({this.onMoved, this.again = false});

  /// See [FluentWorkerWatch.new].
  final void Function(bool progress)? onMoved;

  /// The sync ran in this wake-up already: entries that failed keep their own backoff (a server that is down for a
  /// minute must not use up their attempts).
  final bool again;

  /// The app took a database back: this run is over, the app sends the rest.
  bool gaveWay = false;

  /// The longest wait a server asked for (`Retry-After`) or a failed entry has before its next try, if any.
  Duration? retryAfter;

  /// The sync is alive; [progress]: something was sent or received.
  void moved({bool progress = false}) => onMoved?.call(progress);

  /// A try before [d] is over is of no use.
  void wait(Duration d) {
    if (d > (retryAfter ?? Duration.zero)) retryAfter = d;
  }
}

/// The way from a background isolate to the open app: which tables changed (change events do not cross isolates, and
/// SQLite tells other connections nothing), and that a run is about to end. Every isolate that opened its databases as
/// an app (the app itself, a second Flutter engine, a handler of the app's own) registers a port under a name of its
/// own ([nameOf], `IsolateNameServer`); a run in another isolate sends to all of them, and to nobody when the app is not
/// running. A signal that gets lost costs nothing but time: the app also looks when it resumes.
// ignore: avoid_classes_with_only_static_members (a namespace)
abstract final class FluentBackgroundLink {
  /// The name of the first port, and the start of the others.
  @visibleForTesting
  static const String portName = 'fluent_sqflite.app';

  /// How many isolates can listen at a time. The name of an engine that ended stays taken (nothing in the process tells);
  /// it is given up when a new one finds no free name ([_dropEnded]).
  @visibleForTesting
  static const int maxApps = 16;

  /// The name of port [i].
  @visibleForTesting
  static String nameOf(int i) => i == 0 ? portName : '$portName.$i';

  /// How long an isolate may take to say that it is still there.
  @visibleForTesting
  static Duration answerWithin = const Duration(seconds: 5);

  /// This isolate runs a background task: it never takes the app's place.
  static bool inTask = false;

  /// Called in the app when a background run says that it is about to end (the background package).
  static void Function()? onRunEnds;

  static RawReceivePort? _port;

  /// The app's isolate listens from now on (`FluentDb.init`, once): not a background task, not an isolate the app
  /// started. The others that listen stay.
  static void listen() {
    if (_port != null || inTask || RootIsolateToken.instance == null) return;
    final RawReceivePort port = _port = RawReceivePort(_onMessage, 'fluent_sqflite.app')..keepIsolateAlive = false;
    if (_register(port.sendPort)) return;
    unawaited(_dropEnded().then((_) {
      if (identical(_port, port) && !_register(port.sendPort)) FluentLog.debug('Every place for open apps is taken: this one refreshes its screens when it resumes.', tag: 'sync:signal');
    }));
  }

  /// Takes the first free name; `false` when there is none. The name server refuses a taken one, so two never share it.
  static bool _register(SendPort port) {
    for (int i = 0; i < maxApps; i++) {
      if (IsolateNameServer.registerPortWithName(port, nameOf(i))) return true;
    }
    return false;
  }

  /// Asks every registered isolate for an answer and frees the names of those that give none.
  static Future<void> _dropEnded() async {
    final List<SendPort?> asked = [for (int i = 0; i < maxApps; i++) IsolateNameServer.lookupPortByName(nameOf(i))];
    final Set<Object?> alive = {};
    final RawReceivePort answers = RawReceivePort(alive.add, 'fluent_sqflite.app.answers');
    for (int i = 0; i < maxApps; i++) {
      asked[i]?.send([answers.sendPort, i]);
    }
    await Future<void>.delayed(answerWithin);
    answers.close();
    for (int i = 0; i < maxApps; i++) {
      if (!alive.contains(i)) _release(asked[i], i);
    }
  }

  /// Frees name [i] when [port] still has it.
  static void _release(SendPort? port, int i) {
    if (port != null && IsolateNameServer.lookupPortByName(nameOf(i)) == port) IsolateNameServer.removePortNameMapping(nameOf(i));
  }

  /// One sync of a background run ([FluentSyncEngine.runWorker]).
  static Future<FluentSyncRunReport> sync(FluentSyncSetup Function() setup, {required FluentSpace space, required FluentWorkerWatch watch, Duration? budget, FluentCancelToken? cancel}) =>
      FluentSyncEngine.runWorker(setup, budget: budget, cancel: cancel, space: space, watch: watch);

  /// The databases of [setup] for app code of a background run ([FluentSyncEngine.openForTask]).
  static Future<Future<void> Function()> open(FluentSyncSetup Function() setup, {required FluentSpace space}) => FluentSyncEngine.openForTask(setup, space: space);

  /// Stops listening (tests).
  @visibleForTesting
  static void stopListening() {
    final RawReceivePort? port = _port;
    if (port == null) return;
    for (int i = 0; i < maxApps; i++) {
      _release(port.sendPort, i);
    }
    port.close();
    _port = null;
  }

  static void _onMessage(Object? message) {
    if (message == null) return onRunEnds?.call();
    if (message case [final SendPort asks, final int name]) return asks.send(name); // see [_dropEnded]
    if (message is! Map) return;
    message.forEach((Object? db, Object? tables) {
      if (db is String && tables is List) unawaited(tablesChanged(db, tables.cast<String>()));
    });
  }

  /// Another isolate changed [tables] of the database [db]: their watches read again, and a running auto sync looks for
  /// what is to be sent (it listens to the same events). Nothing when [db] is not open here.
  @visibleForTesting
  static Future<void> tablesChanged(String db, List<String> tables) async {
    try {
      final List<FluentProvider> open = FluentDbInternals.providersOf(db);
      if (open.isEmpty) return;
      await _FluentSyncEngineTriggers._dataVersion(open.first); // notes the foreign commit
      for (final FluentProvider p in open) {
        if (tables.contains(p.tableName)) FluentEngine().broadcastSystemAction(FluentDbAction.save, p);
      }
    } catch (e, st) {
      FluentLog.report(e, stackTrace: st, tag: 'sync:signal');
    }
  }

  /// In a background isolate: sends the tables changed from now on to the app, together for changes close to each other.
  /// Returns the call that sends what is left and ends it; its `true` tells the app that the run ends now. In an
  /// isolate that listens itself nothing is sent: its own watches see the changes, like those of any call of the app.
  static Future<void> Function({bool runEnds}) forward() {
    if (_port != null) {
      return ({bool runEnds = false}) async {
        if (runEnds) onRunEnds?.call();
      };
    }
    final Map<String, Set<String>> changed = {};
    Timer? timer;
    void flush() {
      timer = null;
      if (changed.isEmpty) return;
      _send({for (final MapEntry<String, Set<String>> e in changed.entries) e.key: e.value.toList()});
      changed.clear();
    }

    final StreamSubscription<FluentChangeEvent<dynamic>> sub = FluentEngine().changeStream.listen((e) {
      (changed[e.dbName] ??= {}).add(e.table);
      timer ??= Timer(const Duration(milliseconds: 50), flush);
    });
    return ({bool runEnds = false}) async {
      await Future<void>.delayed(Duration.zero); // events of the last write are delivered
      await sub.cancel();
      timer?.cancel();
      flush();
      if (runEnds) _send(null);
    };
  }

  static void _send(Object? message) {
    for (int i = 0; i < maxApps; i++) {
      IsolateNameServer.lookupPortByName(nameOf(i))?.send(message);
    }
  }

  /// [_send] for tests.
  @visibleForTesting
  static void debugSend(Object? message) => _send(message);
}
