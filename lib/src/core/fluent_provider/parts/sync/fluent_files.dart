// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../../fluent_provider.dart';

/// The records of the kept files, one per file: `ref` is the file's name in the folder ([FluentFileFolder]), `remote`
/// what the server calls it once it has it, `free_at` since when no row refers to it, `gone` 1 when the copy was deleted
/// and only the record is left (an old model saved again still finds the server's name).
const String _filesTable = '__fluent_files';

/// Files of rows: copies next to the database, sent before the row that refers to them.
extension FluentFiles<T extends FluentStorable> on FluentProvider<T> {
  /// Copies the file at [path] into a folder of the library next to the database and returns the text to store in a
  /// text field of the model (or in a list or map stored as JSON). The original is never changed or deleted.
  ///
  /// The copy waits for the network together with its row: a route with `onUpload` sends it first, puts the server's
  /// answer (a URL, an id) into the field, then sends the row. [fileOf] gives the copy for a screen. A copy no row
  /// refers to is deleted after a day or two; one the server has, a day after it was sent.
  ///
  /// Throws a [FluentArgumentException] with [FluentErrorCode.fileMissing] when there is no file at [path].
  /// [account] runs the call in that account's database (see [FluentDb.signIn]); ignored for shared tables.
  ///
  /// ```dart
  /// final String photo = await notes.keepFile(picked.path);
  /// await notes.save(Note(title: 'Receipt', photo: photo));
  /// ```
  Future<String> keepFile(String path, {String? account}) async {
    if (account != null) return (await FluentDbInternals.providerInAccount(this, account) ?? this).keepFile(path);
    final File source = File(path);
    if (!source.existsSync()) {
      throw FluentLog.raise(
        FluentArgumentException('path', 'there is no file at this path.', code: FluentErrorCode.fileMissing, hint: 'Call keepFile right after the file was picked or written: temporary files are deleted by the system.'),
        tag: 'files:$tableName',
      );
    }
    return Future.sync(() async {
      final Database owner = db; // throws the usual error when the database is not open
      final String name = '${_newEntryKey()}${_extensionOf(path)}';
      _FileNames.kept.add(name);
      final File copy = File(join(FluentFileFolder.make(owner).path, name));
      try {
        await _copyFile(source, copy);
        final int length = copy.lengthSync();
        await bookkeeping((ex) async {
          await _ensureFiles(ex);
          await ex.rawInsert('INSERT INTO $_filesTable (ref, length, created_at) VALUES (?, ?, ?)', [name, length, FluentClock.millis]);
        }, write: true);
      } catch (e, st) {
        _FileNames.kept.remove(name);
        for (final File f in [copy, File('${copy.path}$_partSuffix')]) {
          if (f.existsSync()) f.deleteSync();
        }
        if (e is! FileSystemException) rethrow;
        throw _copyFailed(e, st, 'Nothing was kept.');
      }
      return '${_FileNames.scheme}$name';
    });
  }

  /// The local copy behind [value], the text of a field that [keepFile] gave or the server's name that took its place;
  /// `null` when [value] is something else or the copy is not on this device (any more): then load it from the server.
  ///
  /// [account] runs the call in that account's database (see [FluentDb.signIn]); ignored for shared tables.
  ///
  /// ```dart
  /// final File? local = await notes.fileOf(note.photo);
  /// final Widget image = local != null ? Image.file(local) : Image.network(note.photo!);
  /// ```
  Future<File?> fileOf(String? value, {String? account}) async {
    if (account != null) return (await FluentDbInternals.providerInAccount(this, account) ?? this).fileOf(value);
    if (value == null || value.isEmpty) return null;
    final Directory? folder = FluentFileFolder.existing(db);
    if (folder == null) return null;
    String? name = _FileNames.whole(value);
    if (name == null) {
      name = await bookkeeping((ex) async {
        if (!await FluentFilesInternals._hasFiles(ex)) return null;
        final List<Map<String, Object?>> found = await ex.rawQuery('SELECT ref FROM $_filesTable WHERE remote = ? AND gone = 0 LIMIT 1', [value]);
        return found.isEmpty ? null : found.first['ref']! as String;
      }, write: false);
      if (name == null) return null;
    }
    final File file = File(join(folder.path, name));
    return file.existsSync() ? file : null;
  }
}

/// The text that stands for a kept file in a field.
// ignore: avoid_classes_with_only_static_members (a namespace)
abstract final class _FileNames {
  static const String scheme = 'fluent-file:';

  /// Names are made by the library ([_newEntryKey]): only this form is ever used in a path.
  static final RegExp _pattern = RegExp('$scheme([0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}(?:\\.[a-z0-9]{1,10})?)');

  /// Files kept in this run of the app: a form may still hold their names, so no clean-up takes them.
  static final Set<String> kept = {};

  /// Uploads that run now, by database file and name: two routes with the same file send it once.
  static final Map<String, Future<void>> uploading = {};

  /// The name when [value] is nothing but one file.
  static String? whole(String value) {
    if (!value.startsWith(scheme)) return null;
    final Match? m = _pattern.matchAsPrefix(value);
    return m != null && m.end == value.length ? m.group(1) : null;
  }

  /// The names in [values], in order.
  static Set<String> inValues(Iterable<Object?> values) => {
    for (final Object? v in values)
      if (v is String && v.contains(scheme))
        for (final Match m in _pattern.allMatches(v)) m.group(1)!,
  };

  /// [text] with the names of [remotes] replaced by what the server calls them; inside a longer text (a list stored as
  /// JSON) with the escapes of a JSON string.
  static String replaced(String text, Map<String, String> remotes) {
    if (whole(text) case final String name) return remotes[name] ?? text;
    return text.replaceAllMapped(_pattern, (m) {
      final String? remote = remotes[m.group(1)];
      if (remote == null) return m.group(0)!;
      final String quoted = jsonEncode(remote);
      return quoted.substring(1, quoted.length - 1);
    });
  }
}

/// The end of the name of a copy that is not complete yet.
const String _partSuffix = '.part';

/// `.jpg` of `a/b.JPG`; empty for none, or one that is no plain extension.
String _extensionOf(String path) => RegExp(r'\.[a-z0-9]{1,10}$').firstMatch(path.toLowerCase())?.group(0) ?? '';

/// Copies [from] to [to] so that a file with the final name is always complete, also after a crash or a power cut.
Future<void> _copyFile(File from, File to) async {
  final File part = await from.copy('${to.path}$_partSuffix');
  final RandomAccessFile written = await part.open(mode: FileMode.append);
  try {
    await written.flush();
  } finally {
    await written.close();
  }
  await part.rename(to.path);
}

/// What the sync and the maintenance do with kept files.
@internal
extension FluentFilesInternals<T extends FluentStorable> on FluentProvider<T> {
  /// How long a copy stays that nobody needs: after it was kept, after it was sent, after no row refers to it.
  static const Duration spare = Duration(days: 1);

  /// How long the server's name of a sent file is remembered after its copy went.
  static const Duration _remember = Duration(days: 90);

  /// Databases whose file table exists (committed).
  static final Expando<bool> _ready = Expando<bool>('files');

  /// Creates the table with the first file: databases without files never get it.
  Future<void> _ensureFiles(DatabaseExecutor ex) async {
    final Database owner = ex.database;
    if (_ready[owner] ?? false) return;
    await ex.execute('CREATE TABLE IF NOT EXISTS $_filesTable (ref TEXT PRIMARY KEY, length INTEGER NOT NULL, created_at INTEGER NOT NULL, remote TEXT, uploaded_at INTEGER, free_at INTEGER, gone INTEGER NOT NULL DEFAULT 0)');
    await ex.execute('CREATE INDEX IF NOT EXISTS __fluent_files_remote ON $_filesTable (remote)');
    FluentTransactionScope.whenCommitted(dbName, () => _ready[owner] = true);
  }

  static Future<bool> _hasFiles(DatabaseExecutor ex) async =>
      (_ready[ex.database] ?? false) || (await ex.rawQuery("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = '$_filesTable'")).isNotEmpty;

  /// A new run of the app begins (`FluentDbInternals.reset`): it holds no form with a file kept before, and
  /// no upload runs.
  static void forgetKept() {
    _FileNames.kept.clear();
    _FileNames.uploading.clear();
  }

  /// The error of a copy the device refused; [state] says what is left of it.
  FluentException _copyFailed(FileSystemException e, StackTrace st, String state) => FluentLog.raise(
    FluentEngineException('A file for "$tableName" could not be copied: ${FluentLog.redactError(e)}', hint: 'Usually no free space on the device, or a file the app may not read. $state', cause: e, stackTrace: st),
    tag: 'files:$tableName',
  );

  /// The names of the files in the stored [row].
  static Set<String> namesIn(Map<String, Object?> row) => _FileNames.inValues(row.values);

  /// Whether the stored text of an outbox entry names a file.
  static bool inPayload(Object? payload) => payload is String && _FileNames.inValues([payload]).isNotEmpty;

  Future<Map<String, String>> _remotesOf(DatabaseExecutor ex, Set<String> names) async {
    if (names.isEmpty || !await _hasFiles(ex)) return const {};
    final Map<String, String> out = {};
    final List<String> all = names.toList();
    for (int i = 0; i < all.length; i += _maxParamsPerChunk) {
      final List<String> chunk = all.sublist(i, math.min(i + _maxParamsPerChunk, all.length));
      for (final Map<String, Object?> r in await ex.rawQuery('SELECT ref, remote FROM $_filesTable WHERE remote IS NOT NULL AND ref IN (${List.filled(chunk.length, '?').join(', ')})', chunk)) {
        out[r['ref']! as String] = r['remote']! as String;
      }
    }
    return out;
  }

  /// Puts the server's names into the row with the primary key [id] for its files the server has, and returns the names of
  /// the others. It is no change of the row: its version and the key of its change stay, and no event entry is made.
  Future<Set<String>> resolveFiles(Object id) => bookkeeping((ex) async {
    final Map<String, Object?>? row = (await _wholeRows(ex, keyFilter(id))).firstOrNull;
    if (row == null) return const {};
    final Set<String> names = namesIn(row);
    final Map<String, String> remotes = await _remotesOf(ex, names);
    if (remotes.isEmpty) return names;
    final Map<String, Object?> set = {
      for (final MapEntry<String, Object?> e in row.entries)
        if (e.value case final String text when _FileNames.inValues([text]).any(remotes.containsKey)) e.key: _FileNames.replaced(text, remotes),
    };
    final FluentFilter where = keyFilter(id);
    await ex.rawUpdate('UPDATE ${tableName.quotedIdentifier} SET ${set.keys.map((c) => '${c.quotedIdentifier} = ?').join(', ')} WHERE ${where.whereClause}', [...set.values, ...?_sqlArgs(where.whereArgs)]);
    FluentEngine.touch(this, FluentDbAction.update);
    return names.difference(remotes.keys.toSet());
  }, write: true);

  /// The stored [payload] of an outbox entry with the server's names, and the names of the files the server lacks.
  Future<({String payload, Set<String> open})> resolvePayload(String payload) async {
    final Map<String, Object?> row = _decodeStoredRow(payload);
    final Set<String> names = namesIn(row);
    final Map<String, String> remotes = await bookkeeping((ex) => _remotesOf(ex, names), write: false);
    if (remotes.isEmpty) return (payload: payload, open: names);
    return (
      payload: _encodeStoredRow({for (final MapEntry<String, Object?> e in row.entries) e.key: e.value is String ? _FileNames.replaced(e.value! as String, remotes) : e.value}),
      open: names.difference(remotes.keys.toSet()),
    );
  }

  /// Sends the file [name] of the row [rowKey] with [onUpload] and stores the server's name for it. Returns `false` when
  /// another call sent it. The answer is stored also when nobody waits for it any more (a cancelled sync).
  ///
  /// Fails with [FluentErrorCode.fileMissing] when the copy is not there or not complete, else with the error of [onUpload].
  /// [through] makes the call (the zone and the network of the caller).
  Future<bool> uploadFile(String name, Object rowKey, Future<String> Function(FluentUpload upload) onUpload, Future<String> Function(Future<String> Function() call) through) async {
    final String key = '${db.path}|$name';
    final Future<void>? running = _FileNames.uploading[key];
    if (running != null) {
      await running;
      return false;
    }
    Future<bool> send() async {
      final Map<String, Object?>? record = await bookkeeping((ex) async => await _hasFiles(ex) ? (await ex.rawQuery('SELECT length, remote FROM $_filesTable WHERE ref = ?', [name])).firstOrNull : null, write: false);
      if (record?['remote'] != null) return false;
      final Directory? folder = FluentFileFolder.existing(db);
      final File? file = folder == null ? null : File(join(folder.path, name));
      if (record == null || file == null || !file.existsSync() || file.lengthSync() != record['length']) {
        throw FluentSyncException(
          'A file of a row of "$tableName" is not on this device (any more)',
          code: FluentErrorCode.fileMissing,
          hint: 'The row is not sent with a name nobody can open: put a new file (keepFile) or null into the field and save. Files are not part of a database backup.',
        );
      }
      final String remote = await through(() => onUpload(FluentUpload(file: file, length: record['length']! as int, key: name.split('.').first, table: tableName, rowKey: rowKey, account: account)));
      if (remote.trim().isEmpty || remote.contains(_FileNames.scheme)) {
        throw FluentSyncException('onUpload of "$tableName" returned no name of the file on the server', hint: "Return what the row should hold from now on: the URL or the id from the server's answer.");
      }
      await bookkeeping((ex) => ex.rawUpdate('UPDATE $_filesTable SET remote = ?, uploaded_at = ? WHERE ref = ?', [remote, FluentClock.millis, name]), write: true);
      _FileNames.kept.remove(name);
      return true;
    }

    final Future<bool> sending = send();
    final Future<void> ended = sending.then((_) {});
    ended.ignore(); // the caller below hears of an error
    _FileNames.uploading[key] = ended;
    try {
      return await sending;
    } finally {
      _FileNames.uploading.remove(key)?.ignore();
    }
  }

  /// Deletes the copies nobody needs (the app's maintenance, once per database; this provider stands for all of them):
  ///
  /// * a copy that no table and no waiting outbox entry names, a day after it was kept and a day after that was first
  ///   seen (a row deleted and saved again, "undo", keeps its photo);
  /// * the same for one the server has: its row holds the server's name since;
  /// * files without a record (a crash, a rolled back transaction), after a day.
  ///
  /// Names in use are looked up in every table of the file, whether a provider is registered for it or not. When that fails,
  /// nothing is deleted. [all]: `FluentDb.clear` emptied the database, every file without a record goes now.
  Future<void> purgeFiles({bool all = false}) async {
    final Directory? folder = FluentFileFolder.existing(db);
    if (folder == null) return;
    final int now = FluentClock.millis;
    final int old = now - spare.inMilliseconds;
    final int forget = now - _remember.inMilliseconds;
    Future<List<Map<String, Object?>>> due(DatabaseExecutor ex) async => !await _hasFiles(ex)
        ? const []
        : [
            for (final Map<String, Object?> r in await ex.rawQuery('SELECT ref, remote, uploaded_at, free_at, gone FROM $_filesTable WHERE created_at < ? AND (remote IS NULL OR uploaded_at < ?) AND (gone = 0 OR uploaded_at < ?)', [old, old, forget]))
              if (!_FileNames.kept.contains(r['ref'])) r,
          ];
    if (all) {
      _FileNames.kept.clear();
    } else {
      // Read first: most runs find nothing to do and take no write lock.
      final bool work = await bookkeeping((ex) async {
        final List<Map<String, Object?>> found = await due(ex);
        if (found.isEmpty) return false;
        final Set<String> used = await _usedFiles(ex);
        return found.any((r) => !used.contains(r['ref']) || r['free_at'] != null);
      }, write: false);
      if (work) {
        await bookkeeping((ex) async {
          final List<Map<String, Object?>> found = await due(ex);
          final Set<String> used = await _usedFiles(ex);
          for (final Map<String, Object?> r in found) {
            final Object ref = r['ref']!;
            final int? freeAt = r['free_at'] as int?;
            if (used.contains(ref)) {
              if (freeAt != null) await ex.rawUpdate('UPDATE $_filesTable SET free_at = NULL WHERE ref = ?', [ref]);
            } else if (freeAt == null) {
              await ex.rawUpdate('UPDATE $_filesTable SET free_at = ? WHERE ref = ?', [now, ref]);
            } else if (freeAt < old) {
              if (r['remote'] == null || r['gone'] == 1) {
                await ex.rawDelete('DELETE FROM $_filesTable WHERE ref = ?', [ref]);
              } else {
                await ex.rawUpdate('UPDATE $_filesTable SET gone = 1 WHERE ref = ?', [ref]);
              }
            }
          }
        }, write: true);
      }
    }
    // The files themselves after the commit: one that stays behind a crash has no record and goes with a later run.
    final Map<String, bool> gone = await bookkeeping((ex) async => {
      if (await _hasFiles(ex))
        for (final Map<String, Object?> r in await ex.rawQuery('SELECT ref, gone FROM $_filesTable')) r['ref']! as String: r['gone'] == 1,
    }, write: false);
    for (final File f in folder.listSync().whereType<File>()) {
      final String name = basename(f.path);
      if (gone[name] == false || _FileNames.kept.contains(name.replaceAll(_partSuffix, ''))) continue;
      try {
        if (all || (gone[name] ?? false) || f.lastModifiedSync().millisecondsSinceEpoch < old) f.deleteSync();
      } on FileSystemException catch (e) {
        FluentLog.debug('A file nobody needs was not deleted: ${FluentLog.redactError(e)}', tag: 'files:$tableName'); // the next run tries again
      }
    }
  }

  /// The names of files in any table of the database: rows, archived and unknown columns, waiting outbox entries.
  static Future<Set<String>> _usedFiles(DatabaseExecutor ex) async {
    final Set<String> used = {};
    final List<Map<String, Object?>> tables = await ex.rawQuery(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite!_%' ESCAPE '!' AND name <> '$_filesTable' AND sql NOT LIKE 'CREATE VIRTUAL%'",
    );
    for (final Map<String, Object?> t in tables) {
      final String table = t['name']! as String;
      final List<String> columns = [for (final Map<String, Object?> c in await ex.rawQuery('PRAGMA table_info(${table.quotedIdentifier})')) (c['name']! as String).quotedIdentifier];
      if (columns.isEmpty) continue;
      final String entries = table == _outboxTable ? " AND status NOT IN ('sent', 'discarded')" : '';
      // Few columns at a time: a long OR passes the depth limit of old SQLite.
      for (int i = 0; i < columns.length; i += 100) {
        final List<String> part = columns.sublist(i, math.min(i + 100, columns.length));
        String has(String c) => "INSTR($c, '${_FileNames.scheme}') > 0";
        for (final Map<String, Object?> row in await ex.rawQuery(
          'SELECT ${[for (int n = 0; n < part.length; n++) 'CASE WHEN ${has(part[n])} THEN CAST(${part[n]} AS TEXT) END AS c$n'].join(', ')} FROM ${table.quotedIdentifier} WHERE (${part.map(has).join(' OR ')})$entries',
        )) {
          used.addAll(_FileNames.inValues(row.values));
        }
      }
    }
    return used;
  }

  /// `FluentDb.moveAccount`: copies the files of [from]'s database (the source account) into this one's, before the rows
  /// that name them arrive. Can be repeated; the source keeps its own until it is deleted.
  Future<void> takeFilesOf(FluentProvider<FluentStorable> from) async {
    final Directory? folder = FluentFileFolder.existing(from.db);
    if (folder == null) return;
    final List<Map<String, Object?>> records = await from.bookkeeping((ex) async => await _hasFiles(ex) ? await ex.rawQuery('SELECT ref, length, remote, uploaded_at, gone FROM $_filesTable') : const [], write: false);
    if (records.isEmpty) return;
    try {
      final Directory target = FluentFileFolder.make(db);
      for (final Map<String, Object?> r in records) {
        final String name = r['ref']! as String;
        final File source = File(join(folder.path, name));
        final File copy = File(join(target.path, name));
        if (r['gone'] == 0 && source.existsSync() && !copy.existsSync()) await _copyFile(source, copy);
      }
    } on FileSystemException catch (e, st) {
      throw _copyFailed(e, st, 'The files of the other account are untouched; call moveAccount again.');
    }
    await bookkeeping((ex) async {
      await _ensureFiles(ex);
      final Batch rows = ex.batch();
      for (final Map<String, Object?> r in records) {
        rows.rawInsert('INSERT OR IGNORE INTO $_filesTable (ref, length, created_at, remote, uploaded_at, gone) VALUES (?, ?, ?, ?, ?, ?)', [r['ref'], r['length'], FluentClock.millis, r['remote'], r['uploaded_at'], r['gone']]);
      }
      await rows.commit(noResult: true);
    }, write: true);
  }
}
