// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

// Owns what the library knows about the SQLite it runs on.

import 'package:sqflite/sqflite.dart';

/// `sqlite_version()` of a database factory's SQLite, asked once by the schema sync: every connection one factory opens
/// runs the same library.
final Expando<String> fluentSqliteVersions = Expando<String>('sqlite version');

/// Whether the SQLite of the current factory is at least 3.[minor]; `false` while its version is not known, so a caller
/// falls back to SQL every version takes.
bool fluentSqliteAtLeast(int minor) {
  final List<String> parts = (fluentSqliteVersions[databaseFactory] ?? '').split('.');
  if (parts.length < 2) return false;
  final int major = int.tryParse(parts[0]) ?? 0;
  return major > 3 || (major == 3 && (int.tryParse(parts[1]) ?? 0) >= minor);
}
