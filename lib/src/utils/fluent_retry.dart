// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

// Retry timing shared by `syncWithServer` and `watchRemote`.

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import '../exceptions/exceptions.dart';
import '../interfaces/fluent_exception.dart';

final math.Random _jitter = math.Random();

/// The wait before retry number [attempt] (from 0): [base] doubled per attempt, ±50 % at random, so many devices do
/// not retry at the same moment; never longer than [fluentMaxRetryDelay] (and finite for any attempt).
Duration fluentRetryDelay(Duration base, int attempt) {
  final Duration delay = base * (math.pow(2, attempt.clamp(0, 30)) * (0.5 + _jitter.nextDouble()));
  return delay > fluentMaxRetryDelay ? fluentMaxRetryDelay : delay;
}

/// The longest wait between two retries.
const Duration fluentMaxRetryDelay = Duration(hours: 1);

/// Whether asking again can help: not for client errors (HTTP 4xx) other than 408 (timeout) and 429 (rate limit).
bool fluentRetryCanHelp(Object? error) {
  final int? status = error is FluentSyncException ? error.statusCode : null;
  return status == null || status < 400 || status >= 500 || status == 408 || status == 429;
}

/// Whether [e] says that no answer came: no network, a timeout, a broken connection.
bool fluentIsNoAnswer(Object? e) => e is SocketException || e is TimeoutException || e is HandshakeException || e is TlsException || e is HttpException;

/// [fluentIsNoAnswer] for [error] or what caused it.
bool fluentGotNoAnswer(Object? error) {
  Object? e = error;
  for (int i = 0; i < 8 && e != null; i++) {
    if (fluentIsNoAnswer(e)) return true;
    e = e is FluentException ? e.cause : null;
  }
  return false;
}

/// Whether [error] of a request says nothing about what was asked: no answer came, or one about the caller (401, 403)
/// or the moment (408, 429; with [serverErrors] 5xx too). The same request may work later.
bool fluentAskAgainLater(Object? error, {bool serverErrors = false}) {
  Object? e = error;
  for (int i = 0; i < 8 && e != null; i++) {
    if (e is FluentSyncException && e.statusCode != null) return const {401, 403, 408, 429}.contains(e.statusCode) || (serverErrors && e.statusCode! >= 500);
    if (fluentIsNoAnswer(e)) return true;
    e = e is FluentException ? e.cause : null;
  }
  return false;
}

/// Whether [error] says that the server found the whole request too large (HTTP 413) and applied nothing of it.
bool fluentIsTooLarge(Object? error) {
  Object? e = error;
  for (int i = 0; i < 8 && e != null; i++) {
    if (e is FluentSyncException && e.statusCode != null) return e.statusCode == 413;
    e = e is FluentException ? e.cause : null;
  }
  return false;
}

/// Whether [error] of an upload says that this file will never be taken: it is not on the device, or the server refused it
/// (HTTP 4xx other than the ones of [fluentAskAgainLater]).
bool fluentRefusesFile(Object? error) {
  Object? e = error;
  for (int i = 0; i < 8 && e != null; i++) {
    if (e is FluentException && e.code == FluentErrorCode.fileMissing) return true;
    if (e is FluentSyncException && e.statusCode != null) return e.statusCode! >= 400 && e.statusCode! < 500 && !const {401, 403, 408, 429}.contains(e.statusCode);
    e = e is FluentException ? e.cause : null;
  }
  return false;
}
