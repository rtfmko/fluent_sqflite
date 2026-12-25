// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

// Public types of the sync engine (auto sync, background workers): what to sync and how to reach the server, and what
// the engine reports back.

import 'dart:async';
import 'dart:io' show HttpDate, Socket;

import 'package:sqflite/sqflite.dart' show DatabaseExecutor;

import '../../accounts/fluent_account.dart';
import '../../core/core.dart';
import '../../core/fluent_sqflite_internal.dart';
import '../../exceptions/exceptions.dart';
import '../../interfaces/interfaces.dart';
import '../../models/models.dart';
import '../../utils/utils.dart';
import '../fluent_syncable.dart';

part 'fluent_sync_reachability.dart';
part 'fluent_sync_routes.dart';
part 'fluent_sync_reports.dart';

/// When a route sends what waits: at the first of [maxItems] entries waiting, nothing new for [quiet], or the oldest
/// waiting [maxWait]. `syncNow()` and the app going to the background send at once.
class FluentWindow {
  /// A window; the defaults send 50 at once, 10 s after the last change, at most 30 s after the first.
  const FluentWindow({this.maxItems = 50, this.quiet = const Duration(seconds: 10), this.maxWait = const Duration(seconds: 30)});

  /// Sends every change at once.
  static const FluentWindow immediate = FluentWindow(maxItems: 1, quiet: Duration.zero, maxWait: Duration.zero);

  /// Entries that make the route send without waiting.
  final int maxItems;

  /// Time without a new change after which the route sends.
  final Duration quiet;

  /// The longest time the oldest waiting change waits.
  final Duration maxWait;
}

/// What a send callback answers for one entry.
class FluentSendResult {
  /// The server took the entry.
  const FluentSendResult.sent() : kind = FluentSendOutcome.sent, after = null, reason = null;

  /// The server could not take it now: tried again [after] (else by the backoff).
  const FluentSendResult.retryLater({this.after}) : kind = FluentSendOutcome.retryLater, reason = null;

  /// The server refused it for good ([reason]): the entry is `dead` (see `FluentAutoSync.retry` / `discard`).
  const FluentSendResult.rejected([this.reason]) : kind = FluentSendOutcome.rejected, after = null;

  /// The result of an HTTP [statusCode] of your own client (dio, http), as [FluentSend.http] decides it: 2xx sent;
  /// 408, 429 and 5xx tried again ([retryAfter] = the `Retry-After` header; on 429 / 503 it holds the whole route);
  /// other 4xx rejected (the entry is `dead`); 1xx / 3xx tried again. 401 / 403 throw a [FluentSyncException] with the
  /// status: the route pauses until the user signs in again (`syncNow()`), and the entry never becomes `dead`.
  factory FluentSendResult.fromStatus(int statusCode, {Duration? retryAfter}) {
    if (statusCode >= 200 && statusCode < 300) return const FluentSendResult.sent();
    if (retryAfter != null && (statusCode == 429 || statusCode == 503)) return FluentThrottledResult(after: retryAfter);
    if (statusCode == 408 || statusCode == 429 || statusCode >= 500) return FluentSendResult.retryLater(after: retryAfter);
    if (statusCode == 401 || statusCode == 403) {
      throw FluentSyncException(
        'HTTP $statusCode',
        statusCode: statusCode,
        hint: 'The server refused the credentials: the route pauses until the user signs in again and syncNow() is called.',
      );
    }
    if (statusCode >= 400) return FluentSendResult.rejected('HTTP $statusCode');
    return FluentSendResult.retryLater(after: retryAfter);
  }

  /// The outcome.
  final FluentSendOutcome kind;

  /// The wait before the next try of a [FluentSendResult.retryLater].
  final Duration? after;

  /// Why the server refused the entry.
  final String? reason;
}

/// A `retryLater` the server's rate limit asked for (429 / 503 with `Retry-After`, [FluentSend.http]): about the route,
/// not about one entry (internal).
class FluentThrottledResult extends FluentSendResult {
  /// The server asked to wait [after].
  const FluentThrottledResult({super.after}) : super.retryLater();
}

/// Outcome of sending one entry.
enum FluentSendOutcome {
  /// The server took it.
  sent,

  /// Try again later.
  retryLater,

  /// Refused for good.
  rejected,
}

/// How an event route sends its entries: one call per entry ([FluentSend.one]) or batches ([FluentSend.batch]).
///
/// A callback that throws counts as "try again later" for every entry of the call: network errors, HTTP 5xx / 408 /
/// 429 back off (the rest of the queue goes on; three in a row stop the route for the run); 401 / 403 (`FluentSyncException.statusCode`) pause the route until `syncNow()`; other 4xx make the
/// entries `dead`.
class FluentSend<T> {
  /// One call per entry, in order: the next entry of a row waits for the answer to the previous one.
  FluentSend.one(Future<FluentSendResult> Function(FluentOutboxEntry<T> entry) send) : _one = send, _batch = null, max = 1;

  /// Up to [max] entries per call; the callback answers one result per entry, in the order given.
  ///
  /// A call that fails as a whole (it throws) names no entry: its entries are tried again one per call, and only an
  /// entry that fails alone counts towards `maxAttempts` / becomes `dead` (one bad entry never takes its batch with it).
  FluentSend.batch(Future<List<FluentSendResult>> Function(List<FluentOutboxEntry<T>> entries) send, {this.max = 50}) : _one = null, _batch = send;

  /// One call per entry for a server that answers "200" (or the object back): the entry is sent when [send] completes;
  /// a thrown error is handled like for [FluentSend.one] (for HTTP errors throw a [FluentSyncException] with the status code).
  ///
  /// ```dart
  /// send: FluentSend.ok((e) => api.post('/orders/${e.model!.id}/status', e.model!.toJson(), idempotencyKey: e.key)),
  /// ```
  FluentSend.ok(Future<void> Function(FluentOutboxEntry<T> entry) send)
    : _one = ((FluentOutboxEntry<T> e) async {
        await send(e);
        return const FluentSendResult.sent();
      }),
      _batch = null,
      max = 1;

  /// One call per entry that answers with an HTTP status: one of [success] sends the entry; a `Retry-After` header on
  /// 429 / 503 sets the next try; any other status is an error of its class (5xx / 408 / 429 later, 401 / 403 pause
  /// the route, other 4xx refuse the entry). No HTTP package is needed: return the status (and headers) of yours.
  ///
  /// ```dart
  /// send: FluentSend.http((e) async {
  ///   final r = await client.post(uri, body: jsonEncode(e.model), headers: {'Idempotency-Key': e.key});
  ///   return FluentHttpResponse(r.statusCode, headers: r.headers);
  /// }, success: {200, 201, 202}),
  /// ```
  FluentSend.http(Future<FluentHttpResponse> Function(FluentOutboxEntry<T> entry) send, {Set<int> success = FluentHttpResponse.defaultSuccess})
    : _one = ((FluentOutboxEntry<T> e) async => (await send(e)).toResult(success)),
      _batch = null,
      max = 1;

  /// Up to [max] entries per call for a server that answers "200" for the whole batch: all are sent when [send]
  /// completes; a thrown error tries them all again later.
  FluentSend.okBatch(Future<void> Function(List<FluentOutboxEntry<T>> entries) send, {this.max = 50})
    : _one = null,
      _batch = ((List<FluentOutboxEntry<T>> b) async {
        await send(b);
        return [for (final FluentOutboxEntry<T> _ in b) const FluentSendResult.sent()];
      });

  final Future<FluentSendResult> Function(FluentOutboxEntry<T> entry)? _one;
  final Future<List<FluentSendResult>> Function(List<FluentOutboxEntry<T>> entries)? _batch;

  /// Entries per call.
  final int max;

  /// Sends [entries] (at most [max]) and returns one result per entry (by the library).
  Future<List<FluentSendResult>> call(List<FluentOutboxEntry<T>> entries) async {
    final Future<List<FluentSendResult>> Function(List<FluentOutboxEntry<T>>)? batch = _batch;
    if (batch != null) return batch(entries);
    return [await _one!(entries.single)];
  }
}

/// The status (and headers) of an HTTP answer, for [FluentSend.http] and state routes.
class FluentHttpResponse {
  /// An answer.
  const FluentHttpResponse(this.statusCode, {this.headers = const {}});

  /// The codes [FluentSend.http] counts as success by default.
  static const Set<int> defaultSuccess = {200, 201, 202, 204};

  /// The HTTP status.
  final int statusCode;

  /// The headers (only `Retry-After` is read, case-insensitive).
  final Map<String, String> headers;

  /// The wait the server asked for in `Retry-After` (seconds or an HTTP date), or `null`; within zero and
  /// [fluentMaxRetryDelay] (a date in the past is no wait, a wait longer than any backoff is cut to it).
  Duration? get retryAfter {
    String? value;
    for (final MapEntry<String, String> h in headers.entries) {
      if (h.key.toLowerCase() == 'retry-after') value = h.value.trim();
    }
    if (value == null) return null;
    final int? seconds = int.tryParse(value);
    // Compared as seconds before a Duration is made: a huge number would overflow its microseconds.
    if (seconds != null) return seconds <= 0 ? Duration.zero : (seconds >= fluentMaxRetryDelay.inSeconds ? fluentMaxRetryDelay : Duration(seconds: seconds));
    try {
      final Duration d = HttpDate.parse(value).difference(FluentClock.now());
      return d.isNegative ? Duration.zero : (d > fluentMaxRetryDelay ? fluentMaxRetryDelay : d);
    } catch (_) {
      return null;
    }
  }

  /// Throws a [FluentSyncException] with the status unless it is one of [success] (in a state route's `onPush`:
  /// `response.ensureSuccess(); return const FluentPushResult.accepted();`).
  void ensureSuccess([Set<int> success = defaultSuccess]) {
    if (!success.contains(statusCode)) {
      throw FluentSyncException('HTTP $statusCode', statusCode: statusCode, hint: 'The server answered $statusCode; the error class of the status decides what happens next.');
    }
  }

  /// The result of one entry (by the library).
  FluentSendResult toResult(Set<int> success) {
    if (success.contains(statusCode)) return const FluentSendResult.sent();
    final Duration? wait = retryAfter;
    if (wait != null && (statusCode == 429 || statusCode == 503)) return FluentThrottledResult(after: wait);
    ensureSuccess(success);
    return const FluentSendResult.sent(); // not reached
  }
}
