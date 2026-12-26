// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../fluent_db.dart';

// Owns whose a database file is (the owner mark) and the move of a renamed space's files (`previousName`).

/// The service table with the owner of a file: one row, the name of its space (`''`: the app). The schema sync does not
/// know it, so it is never part of a comparison or a migration.
const String _ownerMark = '__fluent_owner';

extension _FluentSpaceFiles on FluentSpace {
  /// The space stored in the file of [db], `null` without a mark (a file made before 2.0.0-dev.8.4, or by hand).
  Future<String?> _storedOwner(DatabaseExecutor db) async {
    if ((await db.rawQuery("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?", [_ownerMark])).isEmpty) return null;
    return (await db.rawQuery('SELECT "space" FROM "$_ownerMark" LIMIT 1')).firstOrNull?['space'] as String?;
  }

  /// Whether a file marked [owner] is this space's: its name, or the one it had before.
  bool _owns(String owner) => owner == name || owner == previousName;

  /// Refuses a file of another space before the first statement that could change it (`onConfigure`).
  Future<void> _refuseForeignFile(DatabaseExecutor db, String dbName) async {
    final String? owner = await _storedOwner(db);
    if (owner != null && !_owns(owner)) throw _FluentForeignFile(dbName, owner);
  }

  /// Refuses a file another space has open: the platform would hand out the same connection, unchecked, and closing it
  /// here would close it there.
  void _refuseOpenElsewhere(String path, String dbName) {
    if (FluentSpace._named.isEmpty) return;
    for (final FluentSpace s in FluentSpace._all) {
      if (identical(s, this)) continue;
      for (final _FluentProviderIndex index in s._groupedRegistry.values) {
        if (index.all.any((p) => p.dbOrNull?.path == path)) throw _FluentForeignFile(dbName, s.name);
      }
    }
  }

  /// Writes the owner mark into the writable file of [group] when it has none (or the previous name of this space); the
  /// check is repeated in the same transaction, so of two spaces opening one new file the second is refused. An unmarked
  /// file with tables, none of them of [group], is taken too, with an `unknownFile` warning.
  Future<void> _claimFile(Database db, FluentGroup group) async {
    final String dbName = group.dbKey.dbName;
    if (await _storedOwner(db) == name) return;
    bool strange = false;
    Future<void> claim() => db.transaction((txn) async {
      final String? owner = await _storedOwner(txn);
      if (owner == name) return;
      if (owner != null) {
        if (!_owns(owner)) throw _FluentForeignFile(dbName, owner);
        await txn.rawUpdate('UPDATE "$_ownerMark" SET "space" = ?', [name]);
        return;
      }
      strange = await _isStrange(txn, group);
      await txn.execute('CREATE TABLE IF NOT EXISTS "$_ownerMark" ("space" TEXT NOT NULL)');
      await txn.rawInsert('INSERT INTO "$_ownerMark" ("space") VALUES (?)', [name]);
    });
    try {
      await claim();
    } on DatabaseException catch (e) {
      // A full disk: the file opened before this version marked it, so it goes on without a mark until the next start.
      if (((e.getResultCode() ?? 0) & 0xff) != 13) rethrow;
      FluentLog.debug('The owner of "$dbName" could not be written: ${FluentLog.redactError(e)}', tag: 'FluentDb:init');
      return;
    }
    if (!strange) return;
    FluentLog.issue(
      FluentIssueKind.unknownFile,
      'The file of "$dbName" holds tables, but none of this group; it was probably made by something else.',
      database: dbName,
      tag: 'FluentDb:init',
      hint: 'Its tables are left alone and the missing ones are added. If the file belongs to other code, give this group another dbKey or directory.',
    );
  }

  /// Whether the file of [db] has tables of its own, none of which [group] knows.
  Future<bool> _isStrange(DatabaseExecutor db, FluentGroup group) async {
    final Set<String> known = {
      for (final FluentProvider p in group.providerList) ...[p.tableName.toLowerCase(), for (final FluentRelationLink l in p.relationLinks) ?l.linkTable?.toLowerCase()],
    };
    final List<String> tables = [
      for (final Map<String, Object?> row in await db.rawQuery("SELECT name FROM sqlite_master WHERE type = 'table'"))
        if (row['name'] case final String table when !_isServiceTable(table)) table.toLowerCase(),
    ];
    if (tables.isEmpty || tables.any(known.contains)) return false;
    // Its tables may all have been renamed since: a snapshot of this library in the file means the library made it.
    return (await db.rawQuery("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = '__fluent_schema'")).isEmpty;
  }

  static bool _isServiceTable(String table) => table.startsWith('sqlite_') || table.startsWith('__fluent') || table == 'android_metadata';

  /// Whether the damaged file of [group] may be deleted (`resetOnSchemaError`): not when it is, or may be, another
  /// space's. The owner is read once more, since the damage may have been found before it was asked. When it cannot be
  /// read, the folder decides: one that carries the name of another space, or holds a file of one.
  Future<bool> _mayDeleteFile(FluentGroup group) async {
    final String path = await group.resolvePath();
    Future<String?> ownerOf(String file) async {
      Database? db;
      try {
        db = await databaseFactory.openDatabase(file, options: OpenDatabaseOptions(readOnly: true, singleInstance: false));
        return await _storedOwner(db);
      } on DatabaseException {
        return null;
      } finally {
        await db?.close();
      }
    }

    final String? owner = await ownerOf(path);
    if (owner != null) return _owns(owner);
    final Directory folder = File(path).parent;
    if (name.isNotEmpty && basename(folder.path) == name) return true; // its own folder
    if (FluentSpace._named.containsKey(basename(folder.path))) return false;
    for (final String file in _mainFilesIn(folder)) {
      if (join(folder.path, file) == path || !File(join(folder.path, file)).existsSync()) continue;
      final String? other = await ownerOf(join(folder.path, file));
      if (other != null && !_owns(other)) return false;
    }
    return true;
  }

  /// Runs [open], which opens the file at [path], alone among all spaces: two at once would get the same connection from
  /// the platform, and the one that is refused would close it for the other.
  static Future<Database> _alone(String path, Future<Database> Function() open) async {
    while (_openingFiles[path] != null) {
      await _openingFiles[path];
    }
    final Completer<void> done = Completer<void>();
    _openingFiles[path] = done.future;
    try {
      return await open();
    } finally {
      _openingFiles.remove(path)?.ignore();
      done.complete();
    }
  }

  static final Map<String, Future<void>> _openingFiles = {};

  // ---------------------------------------------------------------------------------------------------------------
  // previousName
  // ---------------------------------------------------------------------------------------------------------------

  /// Before the first open of [init]: brings the files kept under [previousName] to their place in this space.
  ///
  /// Each step is one rename, and every start looks at what is left at the old place, so a crash at any point is
  /// continued by the next start. A renamed package has a folder, which moves whole (accounts, their registry and every
  /// `-wal` included). A package that used `FluentDb.init` itself (`''`) shares its folder with the app: only the files
  /// of [groups] / [accountGroups] move, and only those with no table but its own ([_tablesOf]). A background worker moves nothing: it fails
  /// with `migrationRefused` while something waits to be moved, so it never opens an old or half moved file.
  Future<void> _takePreviousFiles(Iterable<FluentGroup> groups, Iterable<FluentAccountGroup> accountGroups) async {
    final String? previous = previousName;
    if (previous == null) return;
    final FluentSpace? holder = previous.isEmpty ? FluentSpace.app : FluentSpace._named[previous];
    final Set<String> bases = {
      await _baseOf(null),
      for (final FluentGroup g in [...groups, ...accountGroups])
        if (!g.inMemory) await _baseOf(g.directory),
    };
    try {
      for (final String base in bases) {
        if (previous.isNotEmpty) {
          await _takeFolder(join(base, previous), join(base, name), holder);
        } else {
          await _takeAppFiles(base, join(base, name), groups, accountGroups);
        }
      }
    } on FileSystemException catch (e, st) {
      // Opening now would start empty next to the old data.
      throw FluentLog.raise(
        FluentConfigException(
          'The files of ${previous.isEmpty ? 'this package' : 'the space "$previous"'} could not be moved to the space "$name": ${FluentLog.redactError(e)}',
          hint: 'Nothing was opened and no data is lost; the next start goes on where this one stopped. Check free disk space, and that nothing else holds the files.',
          cause: e,
          stackTrace: st,
        ),
        tag: 'FluentSpace:move',
      );
    }
  }

  /// The file of [group] a plan reads: its own, or the one [previousName] kept while [init] has not moved it yet.
  Future<String> _planPath(FluentGroup group) async {
    final String path = await group.resolvePath();
    final String? previous = previousName;
    if (previous == null || group.inMemory || File(path).existsSync()) return path;
    final String base = await _baseOf(group.directory);
    final String old = join(base, previous, basename(path));
    if (!File(old).existsSync() || (previous.isEmpty && !(await _tablesOf(old, group)).own)) return path;
    return old;
  }

  /// The folder [directory] of a group stands for (`null`: the databases folder).
  Future<String> _baseOf(String? directory) async => dirname(await FluentLifecycleHooks.databasePath(directory, 'x'));

  Never _refuseWorkerMove() => throw FluentSchemaException(
    'The files of the space "$name" still wait at their previous place; a background worker never moves them.',
    code: FluentErrorCode.migrationRefused,
    hint: 'The app moves them on its next start; the worker syncs after that.',
  );

  /// Moves the folder [from] of the previous space to [to]: whole when [to] does not exist, else file by file.
  Future<void> _takeFolder(String from, String to, FluentSpace? holder) async {
    final Directory old = Directory(from);
    if (!old.existsSync()) return;
    if (FluentLifecycleHooks.workerMode) _refuseWorkerMove();
    if (holder != null && holder._isInitialized) return _reportKept('the space "${holder.name}" is open in this run');
    if (!Directory(to).existsSync()) {
      old.renameSync(to);
      FluentLog.info('The files of the previous space moved to "$name".', tag: 'FluentSpace:move');
      return;
    }
    for (final String file in _mainFilesIn(old)) {
      _takeFile(join(from, file), join(to, file));
    }
    if (old.listSync().isEmpty) old.deleteSync();
  }

  /// The database files of [folder], also those of which only a side file or the folder of kept files is left (a crash in
  /// the middle of a move).
  Set<String> _mainFilesIn(Directory folder) => {
    for (final FileSystemEntity e in folder.existsSync() ? folder.listSync() : const <FileSystemEntity>[])
      if (e is File) ?_mainFile.firstMatch(basename(e.path))?.group(1) else if (e is Directory && e.path.endsWith('.db${FluentFileFolder.suffix}')) basename(e.path).replaceFirst(RegExp('${FluentFileFolder.suffix}\$'), ''),
  };

  static final RegExp _mainFile = RegExp(r'^(.+\.db)(?:-wal|-shm|-journal)?$');

  /// Moves one database file with its side files; continues a move a crash cut. A file at both places stays.
  void _takeFile(String from, String to) {
    _FluentDbAccounts._finishRename(from, to);
    if (!File(from).existsSync()) return;
    if (File(to).existsSync()) return _reportKept('"${basename(to)}" exists at the new place already');
    _FluentDbAccounts._renameDb(from, to);
  }

  void _reportKept(String why) => FluentLog.issue(
    FluentIssueKind.previousFilesKept,
    'Files of the previous name of the space "$name" stayed where they are: $why.',
    subject: name,
    tag: 'FluentSpace:move',
    hint: 'The space uses its own files; the old ones are untouched. Set previousName from the first version that has the new name, and do not open the old space next to it.',
  );

  /// Moves the files this package made in the app's folder [base] with `FluentDb.init` to [to].
  Future<void> _takeAppFiles(String base, String to, Iterable<FluentGroup> groups, Iterable<FluentAccountGroup> accountGroups) async {
    final List<(String, FluentGroup)> found = [];
    final Set<String> files = _mainFilesIn(Directory(base));
    for (final FluentGroup g in groups) {
      final String file = '${g.outOfSpace().dbKey.dbName}.db';
      if (!g.inMemory && await _baseOf(g.directory) == base && files.contains(file)) found.add((file, g));
    }
    for (final FluentAccountGroup g in accountGroups) {
      if (g.inMemory || await _baseOf(g.directory) != base) continue;
      found.addAll([for (final String file in files) if (g.ownsDbName(basenameWithoutExtension(file))) (file, g)]);
    }
    bool accountsMoved = false;
    for (final (String file, FluentGroup group) in found) {
      final String from = join(base, file);
      final String target = join(to, file);
      if (File(from).existsSync()) {
        if (File(target).existsSync()) continue; // the app's own file of that name: this package has its file already
        if (FluentLifecycleHooks.workerMode) _refuseWorkerMove();
        if (FluentSpace.app._groupedRegistry.containsKey(basenameWithoutExtension(file))) {
          _reportKept('the app has "$file" open');
          continue;
        }
        final ({bool own, bool some}) held = await _tablesOf(from, group);
        if (!held.own) {
          if (held.some) _reportKept('"$file" has tables of this package and others, so it may be the app\'s');
          continue;
        }
      } else if (!File(target).existsSync()) {
        continue; // a side file without its database
      } else if (FluentLifecycleHooks.workerMode) {
        _refuseWorkerMove(); // a move that was cut
      }
      Directory(to).createSync(recursive: true);
      _takeFile(from, target);
      accountsMoved = accountsMoved || group is FluentAccountGroup;
    }
    if (accountGroups.isEmpty || FluentLifecycleHooks.workerMode || base != await _baseOf(null)) return;
    await _takeAppRegistry(accountGroups, accountsMoved: accountsMoved);
  }

  /// The account list of a package that kept its accounts with `FluentDb.init`: copied, since the app may keep accounts
  /// in the same file; done last, and again while the copy is missing, so a crash before it is made up for.
  Future<void> _takeAppRegistry(Iterable<FluentAccountGroup> accountGroups, {required bool accountsMoved}) async {
    final String target = await _registry.path();
    if (File(target).existsSync()) return;
    final FluentAccountRegistry old = FluentAccountRegistry.instance;
    if (!accountsMoved && !_mainFilesIn(File(target).parent).any((f) => accountGroups.any((g) => g.ownsDbName(basenameWithoutExtension(f))))) return;
    if (!await old.exists()) return;
    await old.copyTo(target);
  }

  /// Looks into the unopened file at [path], which may be this package's or the app's: `own` when every table of it is
  /// one of [group] (link tables included, as its schema snapshot lists them), `some` when only a part is. The owner mark
  /// does not tell them apart: both opened the file with `FluentDb`.
  Future<({bool own, bool some})> _tablesOf(String path, FluentGroup group) async {
    const ({bool own, bool some}) no = (own: false, some: false);
    Database? db;
    try {
      db = await _openOwnConnection(path, fullCheck: false);
      final String? owner = await _storedOwner(db);
      if (owner != null && !_owns(owner)) return no;
      final Set<String> known = {for (final FluentProvider p in group.providerList) p.tableName.toLowerCase()};
      final Set<String> all = {for (final Map<String, Object?> row in await db.rawQuery("SELECT name FROM sqlite_master WHERE type = 'table'")) '${row['name']}'.toLowerCase()};
      final Set<String> tables = {for (final String t in all) if (!_isServiceTable(t)) t};
      final bool some = tables.any(known.contains);
      if (some && all.contains(fluentSchemaTable)) {
        for (final Map<String, Object?> row in await db.rawQuery('SELECT "table_name", "snapshot" FROM ${fluentSchemaTable.quotedIdentifier}')) {
          if (!known.contains('${row['table_name']}'.toLowerCase())) continue;
          final Object? relations = (jsonDecode('${row['snapshot']}') as Map<String, Object?>)['relations'];
          if (relations is! Map<String, Object?>) continue;
          tables.removeAll([for (final Object? r in relations.values) if ('$r'.split('|') case ['link', final String table, ...]) table.toLowerCase()]);
        }
      }
      return (own: some && tables.every(known.contains), some: some);
    } catch (e) {
      if (!TableHelper.isCorrupt(e)) rethrow;
      return (own: false, some: true); // damaged: whose it is cannot be told
    } finally {
      await db?.close();
    }
  }
}

/// The file belongs to another space: refused before anything is changed, and never deleted by `resetOnSchemaError`.
class _FluentForeignFile extends FluentConfigException {
  _FluentForeignFile(String dbName, String owner)
    : super(
        'The file of database "$dbName" belongs to ${owner.isEmpty ? 'the app' : 'the space "$owner"'}; it was not opened or changed.',
        code: FluentErrorCode.foreignDatabase,
        hint: 'Two places use one file, or it was copied. Give the group a directory of its own${owner.isEmpty ? '' : '; a package renamed from "$owner" takes its files over with previousName'}.',
      );
}
