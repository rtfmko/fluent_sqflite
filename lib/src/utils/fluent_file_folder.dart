// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

// The folder that holds the files of a database (`FluentProvider.keepFile`), next to the database file. Only paths and
// files here; the records of the files are in the database (`parts/sync/fluent_files.dart`).

import 'dart:io';

import 'package:sqflite/sqflite.dart';

/// The folder of kept files of each database, and how it follows the database file (renames, deletions).
// ignore: avoid_classes_with_only_static_members (a namespace)
abstract final class FluentFileFolder {
  /// What the folder's name adds to the path of the database file.
  static const String suffix = '-files';

  /// Folders of databases in memory: temporary ones, gone when the database closes.
  static final Expando<Directory> _ofMemory = Expando('fluentMemoryFiles');

  /// The folder of [db] when it exists.
  static Directory? existing(Database db) {
    final Directory? folder = db.path == inMemoryDatabasePath ? _ofMemory[db] : Directory('${db.path}$suffix');
    return folder != null && folder.existsSync() ? folder : null;
  }

  /// The folder of [db], made when it is missing.
  static Directory make(Database db) {
    if (db.path == inMemoryDatabasePath) return _ofMemory[db] ??= Directory.systemTemp.createTempSync('fluent_files_');
    return Directory('${db.path}$suffix')..createSync(recursive: true);
  }

  /// [db] was closed: the files of a database in memory go with it.
  static void closed(Database db) {
    final Directory? folder = _ofMemory[db];
    if (folder == null) return;
    _ofMemory[db] = null;
    _delete(folder);
  }

  /// The files of the database file at [from] follow it to [to]. A folder at both places (a move a crash cut) is put
  /// together: names of files are unique.
  static void move(String from, String to) {
    final Directory old = Directory('$from$suffix');
    if (!old.existsSync()) return;
    final Directory target = Directory('$to$suffix');
    if (!target.existsSync()) {
      old.renameSync(target.path);
      return;
    }
    for (final File f in old.listSync().whereType<File>()) {
      f.renameSync('${target.path}${Platform.pathSeparator}${f.uri.pathSegments.last}');
    }
    _delete(old);
  }

  /// Deletes the files of the database file at [path]; returns whether nothing is left.
  static bool deleteOf(String path) => _delete(Directory('$path$suffix'));

  static bool _delete(Directory folder) {
    try {
      if (folder.existsSync()) folder.deleteSync(recursive: true);
    } on FileSystemException {
      // still there: the caller hears of it
    }
    return !folder.existsSync();
  }
}
