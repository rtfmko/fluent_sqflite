// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

import 'dart:io' show File;

/// A file of a row on its way to the server, given to `onUpload` (`FluentRoute.state`, `FluentRoute.event`,
/// `syncWithServer`). The callback sends it and returns what the field holds from then on: the URL or the id the server
/// gave the file.
///
/// ```dart
/// onUpload: (FluentUpload f) async {
///   final http.StreamedResponse r = await api.put('/files/${f.key}', body: f.file.openRead(), length: f.length);
///   if (r.statusCode >= 400) throw FluentSyncException('upload', statusCode: r.statusCode, hint: 'The server did not take the photo.');
///   return '$host/files/${f.key}';
/// }
/// ```
class FluentUpload {
  /// An upload (by the library).
  const FluentUpload({required this.file, required this.length, required this.key, required this.table, required this.rowKey, this.account});

  /// The copy on the device: read it, never move or delete it.
  final File file;

  /// Its size in bytes.
  final int length;

  /// The idempotency key of the file: the same for every try, also after a lost answer or a restart. A server that has a
  /// file of this key already answers with it and stores nothing.
  final String key;

  /// The table of the row.
  final String table;

  /// The primary key of the row (a `FluentKey` when it has several columns).
  final Object rowKey;

  /// The id of the account whose row it is, to send the file with that account's token; `null` when it is no account
  /// database.
  final String? account;

  /// Never shows the path or the key.
  @override
  String toString() => 'FluentUpload($table, $length bytes)';
}
