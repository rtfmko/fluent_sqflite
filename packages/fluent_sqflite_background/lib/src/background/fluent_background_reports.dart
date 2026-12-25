// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

import 'package:fluent_sqflite/sync.dart' show FluentCancelToken, FluentSyncSkip;
import 'package:flutter/foundation.dart';

/// When a sync wants the app to be woken.
enum FluentWake {
  /// About every `every`: sends and fetches.
  always,

  /// Only while it has something to send. What it fetches comes along when the app is woken anyway and `every` passed.
  whenPending,
}

/// A background function of an app or a package (`FluentBackgroundSync.addFunction`): a top-level function annotated
/// `@pragma('vm:entry-point')`. It runs in the background isolate, without the app's objects; the token is cancelled
/// when the system ends the run.
typedef FluentBackgroundFunction = Future<void> Function(FluentCancelToken cancel);

/// How one sync or function of a wake-up ended.
enum FluentBackgroundOutcome {
  /// It did its work.
  done,

  /// It failed; a later wake-up tries again.
  failed,

  /// It had nothing to do here: the app syncs itself, no server in reach, not ready, a schema the app migrates first.
  skipped,

  /// The time was over, the system ended the run or the app took the database back, before it was done.
  stopped,
}

/// One background wake-up of the app: who ran, how long, and how it ended. No data, addresses or error texts: every
/// package can read it.
@immutable
class FluentWakeUp {
  /// A wake-up (by the library).
  const FluentWakeUp({required this.startedAt, required this.endedAt, required this.items});

  /// When it started.
  final DateTime startedAt;

  /// When it ended.
  final DateTime endedAt;

  /// What ran, in the order it ended.
  final List<FluentWakeUpItem> items;

  @override
  String toString() => 'FluentWakeUp($startedAt, ${endedAt.difference(startedAt).inMilliseconds} ms, $items)';
}

/// One sync or function of a [FluentWakeUp].
@immutable
class FluentWakeUpItem {
  /// An item (by the library).
  const FluentWakeUpItem({required this.space, required this.function, required this.took, required this.outcome});

  /// The space it belongs to (`''`: the app).
  final String space;

  /// The name of the function; `null` for the sync of the space.
  final String? function;

  /// How long it ran, its pauses included.
  final Duration took;

  /// How it ended.
  final FluentBackgroundOutcome outcome;

  @override
  String toString() => '${space.isEmpty ? 'app' : space}${function == null ? '' : '.$function'}: ${outcome.name} in ${took.inMilliseconds} ms';
}

/// The state of one space's background sync or function (`FluentBackgroundSync.status`).
@immutable
class FluentBackgroundStatus {
  /// A status (by the library).
  const FluentBackgroundStatus({
    required this.function,
    required this.every,
    required this.wake,
    this.lastStartedAt,
    this.lastEndedAt,
    this.lastSuccessAt,
    this.lastOutcome,
    this.sent = 0,
    this.received = 0,
    this.skipped,
    this.unfinished = 0,
    this.pausedUntil,
    this.broken = false,
  });

  /// The name of the function; `null` for the sync.
  final String? function;

  /// How often it wants to run.
  final Duration every;

  /// When it wakes the app (functions: always).
  final FluentWake wake;

  /// When it last started; `null` before its first run.
  final DateTime? lastStartedAt;

  /// When it last ended.
  final DateTime? lastEndedAt;

  /// When it last did its work.
  final DateTime? lastSuccessAt;

  /// How the last run ended.
  final FluentBackgroundOutcome? lastOutcome;

  /// Changes the last run sent.
  final int sent;

  /// Rows the last run received.
  final int received;

  /// Why the last run did nothing, if so.
  final FluentSyncSkip? skipped;

  /// Runs in a row that started and never ended (the process died, or a function had to be stopped).
  final int unfinished;

  /// It is left out until then: it did not end several times in a row.
  final DateTime? pausedUntil;

  /// The function it was registered with cannot be started: it is not top-level, not annotated
  /// `@pragma('vm:entry-point')`, or gone after an app update (until the app starts once and registers it again).
  final bool broken;

  @override
  String toString() => 'FluentBackgroundStatus(${function ?? 'sync'}, every $every, ${wake.name}, last: ${lastOutcome?.name}, sent $sent, received $received)';
}
