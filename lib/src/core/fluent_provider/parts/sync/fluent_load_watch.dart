// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../../fluent_provider.dart';

// Owns what the reads, writes and watches of a table ask from its state route: which tables are watched now and how fresh
// their rows must be ([FluentLoadWatch]), and the server-first path of an online-only table ([FluentOnlineGate]).

/// Reads and writes of the app that an online-only table passes to its [FluentOnlineGate]. Everything else (clean-up, raw
/// SQL that writes, the bookkeeping of the library) works on the device only.
const Set<FluentDbAction> _onlineReads = {
  FluentDbAction.find,
  FluentDbAction.findById,
  FluentDbAction.count,
  FluentDbAction.exists,
  FluentDbAction.findMaps,
  FluentDbAction.aggregate,
  FluentDbAction.rawQuery,
};
const Set<FluentDbAction> _onlineWrites = {
  FluentDbAction.save,
  FluentDbAction.update,
  FluentDbAction.updateFields,
  FluentDbAction.delete,
  FluentDbAction.hardDelete,
  FluentDbAction.restore,
};

/// The way of an online-only table to the server (set by the sync engine, see `FluentTableMode.onlineOnly`).
@internal
abstract class FluentOnlineGate {
  static final Object _localKey = Object();

  /// Runs [body] with calls that stay on the device: re-reads of a watch, the callbacks of a sync.
  static R locally<R>(R Function() body) => runZoned(body, zoneValues: {_localKey: true});

  /// Whether the caller must not wait for the server: [locally], the library itself, or a task or transaction that holds
  /// the database (the answer could not be stored before it ends).
  static bool get _isLocal => Zone.current[_localKey] != null || Zone.current[FluentEngine.libraryCall] != null || FluentEngine().isInsideTask;

  /// Completes when the rows on the device are fresh enough to be read; fails when the server cannot be asked.
  Future<void> read();

  /// Sends what [body] changes and, once the server took it, runs [body] for good. Nothing stays when it fails.
  Future<R> write<R>(Future<R> Function() body);
}

/// A watch that is listened to now and reads one table.
@internal
class FluentLoadWatch {
  FluentLoadWatch._(this.provider, this.after, this.onLoaded);

  /// The table.
  final FluentProvider provider;

  /// The `refreshAfter:` of the watch, for its own table; `null`: the time of the route counts.
  final Duration? after;

  /// Called after every completed load of the table (and when its mode changes).
  final void Function()? onLoaded;

  static final Map<FluentProvider, List<FluentLoadWatch>> _open = Map.identity();

  /// Whether somebody watches the table of [provider].
  static bool any(FluentProvider provider) => _open.containsKey(provider);

  /// The shortest `refreshAfter:` of the watches of [provider], `null` when none has one.
  static Duration? shortest(FluentProvider provider) {
    Duration? least;
    for (final FluentLoadWatch w in _open[provider] ?? const <FluentLoadWatch>[]) {
      final Duration? after = w.after;
      if (after != null && (least == null || after < least)) least = after;
    }
    return least;
  }

  /// Tells the watches of [provider] that its rows were loaded.
  static void loaded(FluentProvider provider) {
    for (final FluentLoadWatch w in List.of(_open[provider] ?? const <FluentLoadWatch>[])) {
      w.onLoaded?.call();
    }
  }

  /// Opens a watch on [own] (with [after]) and on the [others] its result is loaded from; old rows are loaded again by the
  /// sync engine. The returned call ends it.
  static void Function() open(FluentProvider own, Duration? after, {Iterable<FluentProvider> others = const [], void Function()? onLoaded}) {
    final List<FluentLoadWatch> watches = [
      FluentLoadWatch._(own, after, onLoaded),
      for (final FluentProvider p in others) if (!identical(p, own)) FluentLoadWatch._(p, null, null),
    ];
    for (final FluentLoadWatch w in watches) {
      if (w.provider is! FluentSyncable) continue;
      (_open[w.provider] ??= []).add(w);
      FluentDbInternals.syncOf(FluentDbInternals.spaceOfDb(w.provider.dbName))?.watched(w.provider);
    }
    return () {
      for (final FluentLoadWatch w in watches) {
        final List<FluentLoadWatch>? open = _open[w.provider];
        if (open == null) continue;
        open.remove(w);
        if (open.isEmpty) _open.remove(w.provider);
      }
    };
  }
}
