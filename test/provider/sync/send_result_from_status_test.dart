// FluentSendResult.fromStatus: a status of the app's own HTTP client (dio, http) becomes the result the engine would
// give the same answer through FluentSend.http: 2xx sent, 408 / 429 / 5xx retried (Retry-After kept, as a route-wide
// wait for 429 / 503), 401 / 403 thrown so the route pauses until sign-in, other 4xx rejected, anything else retried.
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('2xx is sent', () {
    for (final int s in [200, 201, 204, 299]) {
      expect(FluentSendResult.fromStatus(s).kind, FluentSendOutcome.sent, reason: '$s');
    }
  });

  test('408, 429 and 5xx are tried again; Retry-After on 429 / 503 waits for the whole route', () {
    for (final int s in [408, 429, 500, 502, 503, 504]) {
      final FluentSendResult r = FluentSendResult.fromStatus(s);
      expect(r.kind, FluentSendOutcome.retryLater, reason: '$s');
      expect(r, isNot(isA<FluentThrottledResult>()), reason: '$s without Retry-After');
    }
    final FluentSendResult throttled = FluentSendResult.fromStatus(429, retryAfter: const Duration(seconds: 30));
    expect(throttled, isA<FluentThrottledResult>());
    expect(throttled.after, const Duration(seconds: 30));
    expect(FluentSendResult.fromStatus(503, retryAfter: const Duration(seconds: 5)), isA<FluentThrottledResult>());
    final FluentSendResult server = FluentSendResult.fromStatus(500, retryAfter: const Duration(seconds: 7));
    expect(server, isNot(isA<FluentThrottledResult>()));
    expect(server.after, const Duration(seconds: 7));
  });

  test('401 and 403 throw with the status, so the route pauses until sign-in (never dead)', () {
    for (final int s in [401, 403]) {
      expect(() => FluentSendResult.fromStatus(s), throwsA(isA<FluentSyncException>().having((FluentSyncException e) => e.statusCode, 'statusCode', s)));
    }
  });

  test('other 4xx are rejected with the status as the reason; 1xx / 3xx are tried again', () {
    for (final int s in [400, 404, 409, 410, 422]) {
      final FluentSendResult r = FluentSendResult.fromStatus(s);
      expect(r.kind, FluentSendOutcome.rejected, reason: '$s');
      expect(r.reason, contains('$s'));
    }
    for (final int s in [100, 301, 304]) {
      expect(FluentSendResult.fromStatus(s).kind, FluentSendOutcome.retryLater, reason: '$s');
    }
  });
}
