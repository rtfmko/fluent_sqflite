// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

import 'dart:async';
import 'dart:convert';
import 'dart:io' show Directory, File, FileSystemEntity, FileSystemEntityType, FileSystemException;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' show basename, dirname, join;
import 'package:sqflite/sqflite.dart';

import '../internal.dart';

/// A record waiting for its files to be deleted ([FluentAccountRegistry.pendingDeletes]).
typedef FluentPendingDelete = ({FluentAccount account, List<String> files});

/// The list of accounts the library knows, kept in the library's system file `fluent_system.db` (table
/// `__fluent_accounts`) next to the databases, so it survives restarts and crashes and the background worker sees
/// the same accounts as the app.
///
/// What it is responsible for:
/// * one record per account id: short hash, the app's meta, the stored state, created / last used / retired times;
/// * at most one active account (a partial UNIQUE index guards it), so `startAccount: last` finds it after a restart;
/// * crash-safe deletes: [markDeleting] stores the files to remove *before* any of them is touched, the record is
///   removed ([remove]) only once they are gone, so a crash in between is finished at the next start
///   ([pendingDeletes]);
/// * no connection held: the file opens on the first call and closes after [idleClose] without calls.
///
/// Stored states are `active`, `closed`, `signed_out` (closed, not synced), `retired`, `retired_keep`, `deleting` and `splitting` (a retired database moving to a drain
/// key, [beginSplit]; read as `deleting`); [FluentAccountState.open] is not stored (whether
/// a database is open is known only to the running app): [get] / [list] report it from their `isOpen` argument.
///
/// Calls of one isolate run one after another, in call order; the app and a background worker in another isolate are
/// kept apart by SQLite (every change is one `BEGIN IMMEDIATE` transaction, `busy_timeout` waits for the other side).
/// Account ids never appear in logs or errors: they show [FluentAccountIds.label].
final class FluentAccountRegistry {
  FluentAccountRegistry._(this.space);

  /// The registry of the space [space]: a file of its own in the folder of the space.
  FluentAccountRegistry.inSpace(this.space);

  /// The registry of this isolate (the app's accounts).
  static final FluentAccountRegistry instance = FluentAccountRegistry._('');

  /// The space its accounts belong to (`''`: the app).
  final String space;

  /// The name its file has for the busy wait and in errors.
  String get _busyKey => space.isEmpty ? 'fluent_system' : '$space/fluent_system';

  /// The full path of this registry's file.
  Future<String> path() async {
    final String app = await pathOf();
    return space.isEmpty ? app : join(dirname(app), space, basename(app));
  }

  /// The registry file, in the default databases folder.
  static const String fileName = 'fluent_system.db';

  /// The table of account records.
  static const String table = '__fluent_accounts';

  /// The table of `moveAccount` calls that did not finish ([beginMove]).
  static const String movesTable = '__fluent_account_moves';

  /// Settings the app stores for the other isolates ([setSetting]), e.g. its `drainFor` for a background worker.
  static const String settingsTable = '__fluent_account_settings';

  /// Deleted accounts whose secrets are not removed yet ([addPendingRemoval]).
  static const String removalsTable = '__fluent_account_removals';

  /// The registry's layout version (`PRAGMA user_version`): 2 added [movesTable]; 3 added [settingsTable],
  /// [removalsTable] and the `drain_sent` column.
  static const int schemaVersion = 3;

  /// How long the file stays open after the last call.
  static const Duration idleClose = Duration(seconds: 30);

  /// The full path of the registry file (tests may point it elsewhere).
  static Future<String> Function() pathOf = _defaultPath;

  static Future<String> _defaultPath() async => join(await getDatabasesPath(), fileName);

  static const String _tag = 'FluentAccounts';

  Database? _db;
  Future<void> _tail = Future<void>.value();
  FluentClockAlarm? _idleAlarm;

  /// Whether the file is open now (tests: it closes by itself after [idleClose]).
  bool get isOpen => _db != null;

  // ---------------------------------------------------------------------------------------------------------------
  // Reads
  // ---------------------------------------------------------------------------------------------------------------

  /// The record of [id], or `null` when the id is unknown. A stored `closed` becomes [FluentAccountState.open] when
  /// [isOpen] says its database is open.
  Future<FluentAccount?> get(String id, {bool Function(String id)? isOpen}) => Future.sync(() {
    FluentAccountIds.check(id);
    return _run('read', (db) async => _read(await db.query(table.quotedIdentifier, where: '"id" = ?', whereArgs: [id]), isOpen).firstOrNull);
  });

  /// Every known account, the most recently used first (then by id).
  Future<List<FluentAccount>> list({bool Function(String id)? isOpen}) =>
      _run('list', (db) async => _read(await db.query(table.quotedIdentifier, orderBy: '"last_used" DESC, "id"'), isOpen));

  /// The id of the stored active account, or `null` (none signed in, or a fresh install).
  Future<String?> activeId() => _run('read', (db) async {
    final List<Map<String, Object?>> rows = await db.query(table.quotedIdentifier, columns: ['"id"'], where: '"state" = ?', whereArgs: [_active]);
    return rows.isEmpty ? null : rows.first['id']! as String;
  });

  /// The accounts whose files were marked for deletion ([markDeleting]) and are not removed yet, with those files.
  Future<List<FluentPendingDelete>> pendingDeletes() => _run('read', (db) async {
    final List<Map<String, Object?>> rows = await db.query(table.quotedIdentifier, where: '"state" = ?', whereArgs: [_deleting], orderBy: '"last_used"');
    return [for (final Map<String, Object?> r in rows) (account: _account(r), files: _files(r['delete_files']))];
  });

  // ---------------------------------------------------------------------------------------------------------------
  // Changes
  // ---------------------------------------------------------------------------------------------------------------

  /// Adds [id] as a closed account when it is unknown; a known account keeps its record and state. [meta], when
  /// given, replaces the stored meta (new or known). Returns the record and whether it was created.
  ///
  /// Fails with [FluentErrorCode.invalidArgument] for an empty id or a [meta] that is not JSON, and when another id
  /// has the same short hash (it would share the file name).
  Future<({FluentAccount account, bool created})> add(String id, {Map<String, Object?>? meta}) => Future.sync(() {
    FluentAccountIds.check(id);
    final String? metaJson = meta == null ? null : _metaJson(meta);
    final String short = FluentAccountIds.short(id);
    return _run('add', (db) => db.transaction((txn) async {
      final List<Map<String, Object?>> known = await txn.query(table.quotedIdentifier, where: '"id" = ?', whereArgs: [id]);
      if (known.isNotEmpty) {
        if (metaJson == null) return (account: _account(known.first), created: false);
        await txn.update(table.quotedIdentifier, {'"meta"': metaJson}, where: '"id" = ?', whereArgs: [id]);
        return (account: _account({...known.first, 'meta': metaJson}), created: false);
      }
      FluentAccountIds.checkNew(id); // a known id may hold SOH (stored before it became the drain-key separator)
      final List<Map<String, Object?>> clash = await txn.query(table.quotedIdentifier, columns: ['"id"'], where: '"hash" = ?', whereArgs: [short]);
      if (clash.isNotEmpty) {
        throw FluentArgumentException(
          'account id',
          '${FluentAccountIds.label(id)} has the same short hash as another known account, so both would use the same files.',
          hint: 'Use another id format for this user (e.g. add a prefix); report it as a bug if it happens with real ids.',
        );
      }
      final int now = FluentClock.millis;
      final Map<String, Object?> record = {'id': id, 'hash': short, 'meta': metaJson, 'state': _closed, 'created_at': now, 'last_used': now};
      await txn.insert(table.quotedIdentifier, record.quotedKeys);
      FluentLog.debug('Registered ${FluentAccountIds.label(id)}.', tag: _tag);
      return (account: _account(record), created: true);
    }));
  });

  /// Makes [id] the stored active account: the account active before becomes closed, [id] becomes active (also from
  /// retired: signing in again takes a retired database back) and its last-used time is now; in one transaction.
  /// Returns the new record, `null` when [id] is unknown; an account being deleted is not activated (its record is
  /// returned unchanged).
  Future<FluentAccount?> activate(String id) => Future.sync(() {
    FluentAccountIds.check(id);
    return _run('activate', (db) => db.transaction((txn) async {
      final List<Map<String, Object?>> rows = await txn.query(table.quotedIdentifier, where: '"id" = ?', whereArgs: [id]);
      if (rows.isEmpty) return null;
      if (rows.first['state'] == _deleting) return _account(rows.first);
      await txn.update(table.quotedIdentifier, {'"state"': _closed}, where: '"state" = ? AND "id" <> ?', whereArgs: [_active, id]);
      final Map<String, Object?> changes = {'state': _active, 'last_used': FluentClock.millis, 'retired_at': null, 'drain_sent': null};
      await txn.update(table.quotedIdentifier, changes.quotedKeys, where: '"id" = ?', whereArgs: [id]);
      return _account({...rows.first, ...changes});
    }));
  });

  /// Clears the stored active account (it becomes closed): nobody is signed in at the next start. Returns the id that
  /// was active, or `null`.
  Future<String?> deactivate() => _run('deactivate', (db) => db.transaction((txn) async {
    final List<Map<String, Object?>> rows = await txn.query(table.quotedIdentifier, columns: ['"id"'], where: '"state" = ?', whereArgs: [_active]);
    if (rows.isEmpty) return null;
    await txn.update(table.quotedIdentifier, {'"state"': _closed}, where: '"state" = ?', whereArgs: [_active]);
    return rows.first['id']! as String;
  }));

  /// Sets the last-used time of [id] to now. Returns whether the id is known.
  Future<bool> touch(String id) => _change(id, 'touch', {'last_used': FluentClock.millis});

  /// Replaces the stored meta of [id]. Returns whether the id is known. Fails like [add] for a meta that is not JSON.
  Future<bool> setMeta(String id, Map<String, Object?> meta) => Future.sync(() => _change(id, 'meta', {'meta': _metaJson(meta)}));

  /// Marks [id] retired (signed out, its unsent changes still draining) from now; an active account stops being
  /// active. Returns whether the id is known and not being deleted.
  /// [keep]: its data stays once the drain ends (`FluentAccountData.sendAndKeep`).
  Future<bool> retire(String id, {bool keep = false}) => _change(id, 'retire', {'state': keep ? _retiredKeep : _retired, 'retired_at': FluentClock.millis, 'drain_sent': 0}, notIn: const [_deleting]);

  /// Marks [id] closed (known, not active, not retired). [signedOut]: its user signed out and the data was kept, so nothing
  /// of it is sent until [activate]. Returns whether the id is known and not being deleted.
  Future<bool> markClosed(String id, {bool signedOut = false}) => _change(id, 'close', {'state': signedOut ? _signedOut : _closed, 'retired_at': null}, notIn: const [_deleting]);

  /// The accounts whose data stays after a sign-out: those still draining ([retire] with `keep`) and those closed
  /// ([markClosed] with `signedOut`). [FluentAccount.state] shows them as retired and closed.
  Future<({Set<String> draining, Set<String> signedOut})> keptIds() => _run('read', (db) async {
    final List<Map<String, Object?>> rows = await db.query(table.quotedIdentifier, columns: ['"id"', '"state"'], where: '"state" IN (?, ?)', whereArgs: [_retiredKeep, _signedOut]);
    Set<String> of(String state) => {for (final Map<String, Object?> r in rows) if (r['state'] == state) r['id']! as String};
    return (draining: of(_retiredKeep), signedOut: of(_signedOut));
  });

  /// Marks [id] for deletion and stores [files], the database files to remove (each with its `-wal`, `-shm` and
  /// `-journal`); files of an earlier mark are kept. The moves it takes part in end with the same write ([endMove]). Call
  /// it before deleting any file: a crash after this point is finished from [pendingDeletes]. Returns whether the id is
  /// known.
  Future<bool> markDeleting(String id, Iterable<String> files) => Future.sync(() {
    FluentAccountIds.check(id);
    final List<String> list = files.toList();
    return _run('markDeleting', (db) => db.transaction((txn) async {
      final List<Map<String, Object?>> rows = await txn.query(table.quotedIdentifier, columns: ['"delete_files"'], where: '"id" = ?', whereArgs: [id]);
      if (rows.isEmpty) return false;
      final List<String> all = {..._files(rows.first['delete_files']), ...list}.toList();
      await txn.update(table.quotedIdentifier, {'"state"': _deleting, '"delete_files"': jsonEncode(all)}, where: '"id" = ?', whereArgs: [id]);
      await txn.delete(movesTable.quotedIdentifier, where: '"source" = ? OR "target" = ?', whereArgs: [id, id]);
      FluentLog.debug('${FluentAccountIds.label(id)} marked for deletion (${all.length} file(s)).', tag: _tag);
      return true;
    }));
  });

  /// The drain keys ([FluentAccountIds.drainKey]) of [id] the registry holds, in any state.
  ///
  /// Reads only the ids that start with [id] and a separator (NUL of dev.7 / dev.8 keys, or SOH): a range of the
  /// primary key (`id < key < id || char(2)`, byte order), not the whole registry. Called by sign-outs that delete,
  /// `removeAccount` and fresh sign-ins only (rare, one registry read each), so nothing is cached.
  Future<List<String>> drainKeysOf(String id) => Future.sync(() {
    FluentAccountIds.check(id);
    return _run('read', (db) async => [
      for (final Map<String, Object?> r in await db.rawQuery(
        'SELECT "id" FROM ${table.quotedIdentifier} WHERE "id" > ? AND "id" < ? || char(2)',
        [id, id],
      ))
        if (FluentAccountIds.isDrainKey(r['id']! as String) && FluentAccountIds.publicId(r['id']! as String) == id) r['id']! as String,
    ]);
  });

  /// Whether an earlier sign-in of [id] ([drainKeysOf]) still has changes to send: its deletion has not begun.
  Future<bool> stillSends(String id) async {
    for (final String key in await drainKeysOf(id)) {
      final FluentAccount? a = await get(key);
      if (a != null && a.state != FluentAccountState.deleting) return true;
    }
    return (await pendingSplits()).any((String key) => FluentAccountIds.publicId(key) == id);
  }

  /// Starts moving the retired database of [id] to [key] (a sign-in with `fresh: true`): adds [key]'s record, a copy of
  /// [id]'s (meta, times, retired time) in the state `splitting`, which reads as [FluentAccountState.deleting] (busy:
  /// nobody opens or syncs it). Call it before any file is renamed: a crash after this point is finished from
  /// [pendingSplits]. Returns whether [id] is retired (else nothing changes).
  Future<bool> beginSplit(String id, String key) => Future.sync(() {
    FluentAccountIds.check(id);
    FluentAccountIds.check(key);
    return _run('split', (db) => db.transaction((txn) async {
      final List<Map<String, Object?>> rows = await txn.query(table.quotedIdentifier, where: '"id" = ? AND "state" IN (?, ?)', whereArgs: [id, _retired, _retiredKeep]);
      if (rows.isEmpty) return false;
      final Map<String, Object?> record = {...rows.first, 'id': key, 'hash': FluentAccountIds.short(key), 'state': _splitting, 'delete_files': null};
      await txn.insert(table.quotedIdentifier, record.quotedKeys);
      return true;
    }));
  });

  /// Ends a split ([beginSplit]) once [key]'s files are in place: [key] becomes retired (it drains on its own) and [id]
  /// a new, closed account (created now: another source for `moveAccount`); in one transaction.
  Future<void> finishSplit(String id, String key) => Future.sync(() {
    FluentAccountIds.check(id);
    FluentAccountIds.check(key);
    return _run('split', (db) => db.transaction((txn) async {
      await txn.update(table.quotedIdentifier, {'"state"': _retired}, where: '"id" = ? AND "state" = ?', whereArgs: [key, _splitting]);
      final int now = FluentClock.millis;
      final Map<String, Object?> fresh = {'state': _closed, 'retired_at': null, 'created_at': now, 'last_used': now, 'drain_sent': null};
      await txn.update(table.quotedIdentifier, fresh.quotedKeys, where: '"id" = ? AND "state" IN (?, ?)', whereArgs: [id, _retired, _retiredKeep]);
    }));
  });

  /// Undoes a split ([beginSplit]) that did not move any file: [key]'s record goes, [id] stays retired.
  Future<void> dropSplit(String key) => Future.sync(() {
    FluentAccountIds.check(key);
    return _run('split', (db) => db.delete(table.quotedIdentifier, where: '"id" = ? AND "state" = ?', whereArgs: [key, _splitting]));
  });

  /// The drain keys of splits a crash interrupted ([beginSplit] without [finishSplit] or [dropSplit]).
  Future<List<String>> pendingSplits() => _run('read', (db) async => [
    for (final Map<String, Object?> r in await db.query(table.quotedIdentifier, columns: ['"id"'], where: '"state" = ?', whereArgs: [_splitting])) r['id']! as String,
  ]);

  /// Stores that the data of [source] is being moved into [target] (`moveAccount`), before the first account group is
  /// written: a move a crash or an error interrupted between groups is finished later ([pendingMoves]); [source] stays
  /// blocked until then. [rules]: the call had `onConflict` rules (only the app can give them again).
  Future<void> beginMove(String source, String target, {required bool rules}) => Future.sync(() {
    FluentAccountIds.check(source);
    FluentAccountIds.check(target);
    return _run('move', (db) => db.rawInsert('INSERT OR REPLACE INTO ${movesTable.quotedIdentifier} ("source", "target", "rules") VALUES (?, ?, ?)', [source, target, if (rules) 1 else 0]));
  });

  /// Forgets the moves [id] takes part in, as source or target (the move finished, or one of them was deleted).
  Future<void> endMove(String id) => Future.sync(() {
    FluentAccountIds.check(id);
    return _run('move', (db) => db.delete(movesTable.quotedIdentifier, where: '"source" = ? OR "target" = ?', whereArgs: [id, id]));
  });

  /// The moves that did not finish ([beginMove]), oldest first.
  Future<List<({String source, String target, bool rules})>> pendingMoves() => _run('read', (db) async => [
    for (final Map<String, Object?> r in await db.query(movesTable.quotedIdentifier, orderBy: 'rowid'))
      (source: r['source']! as String, target: r['target']! as String, rules: r['rules'] == 1),
  ]);

  /// Forgets [id] (its files are gone, or it never had any). Returns whether it was known.
  Future<bool> remove(String id) => Future.sync(() {
    FluentAccountIds.check(id);
    return _run('remove', (db) async {
      final int n = await db.delete(table.quotedIdentifier, where: '"id" = ?', whereArgs: [id]);
      if (n > 0) FluentLog.debug('${FluentAccountIds.label(id)} removed from the registry.', tag: _tag);
      return n > 0;
    });
  });

  /// Adds [sent] changes to what the retired [id] sent since its sign-out (by the app or a background worker).
  Future<void> addDrainSent(String id, int sent) => Future.sync(() {
    FluentAccountIds.check(id);
    return _run('drain', (db) => db.rawUpdate('UPDATE ${table.quotedIdentifier} SET "drain_sent" = COALESCE("drain_sent", 0) + ? WHERE "id" = ?', [sent, id]));
  });

  /// The changes the retired [id] sent since its sign-out ([addDrainSent]); 0 when unknown.
  Future<int> drainSent(String id) => Future.sync(() {
    FluentAccountIds.check(id);
    return _run('read', (db) async {
      final List<Map<String, Object?>> rows = await db.query(table.quotedIdentifier, columns: ['"drain_sent"'], where: '"id" = ?', whereArgs: [id]);
      return (rows.firstOrNull?['drain_sent'] as int?) ?? 0;
    });
  });

  /// Stores [value] under [key] for the other isolates.
  Future<void> setSetting(String key, String value) =>
      _run('setting', (db) => db.rawInsert('INSERT OR REPLACE INTO ${settingsTable.quotedIdentifier} ("key", "value") VALUES (?, ?)', [key, value]));

  /// The value stored under [key] ([setSetting]), or `null`.
  Future<String?> setting(String key) => _run('read', (db) async {
    final List<Map<String, Object?>> rows = await db.query(settingsTable.quotedIdentifier, columns: ['"value"'], where: '"key" = ?', whereArgs: [key]);
    return rows.firstOrNull?['value'] as String?;
  });

  /// Notes that the secrets of the deleted account [id] still have to be removed.
  Future<void> addPendingRemoval(String id) => Future.sync(() {
    FluentAccountIds.check(id);
    return _run('removal', (db) => db.rawInsert('INSERT OR IGNORE INTO ${removalsTable.quotedIdentifier} ("id") VALUES (?)', [id]));
  });

  /// Forgets the pending removal of [id] ([addPendingRemoval]).
  Future<void> dropPendingRemoval(String id) => Future.sync(() {
    FluentAccountIds.check(id);
    return _run('removal', (db) => db.delete(removalsTable.quotedIdentifier, where: '"id" = ?', whereArgs: [id]));
  });

  /// The deleted accounts whose secrets are not removed yet.
  Future<List<String>> pendingRemovals() => _run('read', (db) async => [
    for (final Map<String, Object?> r in await db.query(removalsTable.quotedIdentifier)) r['id']! as String,
  ]);

  /// Whether the registry file exists (reading it creates it otherwise).
  Future<bool> exists() async => _db != null || await databaseFactory.databaseExists(await path());

  /// Deletes the registry file, unless it still holds work to finish (a record, a move, a secrets removal). Returns
  /// whether it is gone.
  Future<bool> deleteIfEmpty() => _locked(() async {
    final String path = await this.path();
    if (_db == null && !await databaseFactory.databaseExists(path)) return true;
    final Database db = _db ??= await _openWhole();
    for (final String t in [table, movesTable, removalsTable]) {
      if ((await db.rawQuery('SELECT 1 FROM ${t.quotedIdentifier} LIMIT 1')).isNotEmpty) return false;
    }
    await _closeNow();
    final Directory folder = File(path).parent;
    final String aside = '${basename(path)}.corrupt-';
    return (await deleteFiles([
      path,
      for (final FileSystemEntity f in folder.listSync()) if (basename(f.path).startsWith(aside)) f.path,
    ])).isEmpty;
  });

  /// Writes a copy of the file to [target] (its folder is made); it appears there complete or not at all.
  Future<void> copyTo(String target) => _locked(() async {
    await (_db ??= await _openWhole()).rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
    await _closeNow();
    await Directory(dirname(target)).create(recursive: true);
    final File copy = await File(await path()).copy('$target.partial');
    await copy.rename(target);
  });

  /// Closes the file now (it also closes by itself after [idleClose]); the next call opens it again.
  Future<void> closeFile() => _locked(_closeNow);

  /// Deletes the registry file of earlier versions: up to 2.0.0-dev.5 `fluent_system.db` held only query
  /// measurements. A file that holds the account table is kept, and so is the file while this registry has it open.
  /// Returns whether a file was deleted.
  Future<bool> deleteLegacyFile() => _locked(() async {
    if (_db != null) return false;
    final String path = await this.path();
    if (!await databaseFactory.databaseExists(path)) return false;
    final Database db = await FluentLifecycleHooks.openConnection(path, readOnly: true, busyKey: _busyKey);
    final bool holdsAccounts;
    try {
      holdsAccounts = (await db.rawQuery("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?", [table])).isNotEmpty;
    } finally {
      await db.close();
    }
    if (holdsAccounts) return false;
    return (await deleteFiles([path])).isEmpty;
  });

  /// Deletes the database files [paths], each with its `-wal`, `-shm` and `-journal` (iOS keeps them after the
  /// database is deleted) and the files of its rows. Every file is tried; returns the paths of the files that are still there. The caller makes
  /// sure no connection has them open (on Windows an open file cannot be deleted).
  static Future<List<String>> deleteFiles(Iterable<String> paths) async {
    final List<String> left = [];
    for (final String path in paths) {
      try {
        await FluentLifecycleHooks.deleteFile(path);
      } catch (e) {
        FluentLog.debug('Account file not deleted: ${FluentLog.redactError(e)}', tag: _tag);
      }
      for (final String file in [path, '$path-wal', '$path-shm', '$path-journal']) {
        try {
          final File f = File(file);
          if (f.existsSync()) f.deleteSync();
        } on FileSystemException catch (e) {
          FluentLog.debug('Account file not deleted: ${FluentLog.redactError(e)}', tag: _tag);
        }
        if (FileSystemEntity.typeSync(file) != FileSystemEntityType.notFound) left.add(file);
      }
      if (!FluentFileFolder.deleteOf(path)) left.add('$path${FluentFileFolder.suffix}');
    }
    return left;
  }

  /// The `busy_timeout` of the registry's connection in milliseconds (tests).
  @visibleForTesting
  Future<int> busyTimeout() => _run('read', (db) async => (await db.rawQuery('PRAGMA busy_timeout')).first.values.first! as int);

  /// Closes the file and forgets the state of this isolate (tests).
  @visibleForTesting
  Future<void> reset() async {
    await closeFile();
    _tail = Future<void>.value();
    pathOf = _defaultPath;
  }

  // ---------------------------------------------------------------------------------------------------------------
  // Internals
  // ---------------------------------------------------------------------------------------------------------------

  static const String _active = 'active';
  static const String _closed = 'closed';
  static const String _retired = 'retired';

  /// Retired and signed out accounts whose data stays. Versions before 2.0.0-dev.8.4 do not know them and read them as
  /// closed: nothing is deleted there.
  static const String _retiredKeep = 'retired_keep';
  static const String _signedOut = 'signed_out';
  static const String _deleting = 'deleting';
  static const String _splitting = 'splitting';

  /// Runs [body] after every earlier call of this isolate (call order), never two at once. [body] must not call
  /// [_locked] itself (it would wait for itself).
  Future<T> _locked<T>(Future<T> Function() body) {
    final Future<T> result = _tail.then((_) => body());
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  /// Runs [body] on the open file (opened when closed), in call order; the file closes [idleClose] after the last
  /// call. A SQLite failure becomes a [FluentEngineException] (logged once); a [FluentException] passes as it is.
  Future<T> _run<T>(String op, Future<T> Function(Database db) body) => _locked(() async {
    _idleAlarm?.cancel();
    try {
      final Database db = _db ??= await _openWhole();
      try {
        return await body(db);
      } on DatabaseException catch (e) {
        if (!TableHelper.isCorrupt(e) || FluentLifecycleHooks.workerMode) rethrow;
        await _setAside(e); // damage behind the first page
        return await body(_db = await _open());
      }
    } on FluentException catch (e) {
      throw FluentLog.raise(e, tag: _tag);
    } on DatabaseException catch (e, st) {
      throw FluentLog.raise(
        FluentEngineException(
          'The account registry could not $op: ${FluentLog.redactError(e)}',
          hint: 'The file is fluent_system.db in the databases folder; check free disk space and that no other code locks it.',
          cause: e,
          stackTrace: st,
        ),
        tag: _tag,
      );
    } finally {
      if (_db != null) _idleAlarm = FluentClockAlarm(FluentClock.millis + idleClose.inMilliseconds, _onIdle, tag: _tag);
    }
  });

  void _onIdle() => unawaited(_locked(_closeNow));

  Future<void> _closeNow() async {
    _idleAlarm?.cancel();
    _idleAlarm = null;
    final Database? db = _db;
    _db = null;
    if (db != null && db.isOpen) await db.close();
  }

  /// [_open]; a damaged file is set aside and a new one made (the app only: a worker fails, and the app repairs it).
  Future<Database> _openWhole() async {
    try {
      return await _open();
    } catch (e) {
      if (!TableHelper.isCorrupt(e) || FluentLifecycleHooks.workerMode) rethrow;
      await _setAside(e);
      return _open();
    }
  }

  /// Renames the damaged file and its side files, so the app can start: the list of accounts is lost, their databases are
  /// not (their names come from the ids).
  Future<void> _setAside(Object error) async {
    await _closeNow();
    final String path = await this.path();
    final String aside = '$path.corrupt-${FluentClock.millis}';
    for (final String part in ['', '-wal', '-shm', '-journal']) {
      final File f = File('$path$part');
      if (f.existsSync()) f.renameSync('$aside$part');
    }
    FluentLog.issue(
      FluentIssueKind.accountsRecreated,
      'The list of accounts ($fileName) was damaged; it was set aside and a new one was made. Nobody is signed in.',
      database: _busyKey,
      tag: _tag,
      hint: 'Sign the user in again with the same id: the databases of the accounts are untouched and are found by it. Changes of '
          'signed-out users wait until they sign in again. The damaged file is kept as $fileName.corrupt-<time>.',
      error: error,
    );
  }

  /// Opens the file (created when missing) and makes sure the account table is there.
  Future<Database> _open() async {
    final String path = await this.path();
    if (space.isNotEmpty) await Directory(dirname(path)).create(recursive: true);
    // Android's default error handler deletes a damaged file and starts an empty one: refuse it first.
    await FluentLifecycleHooks.refuseDamagedFile(path, _busyKey);
    // A call waits for another connection (a background worker) writing the file like every connection of the library
    // (FluentBusyWait: without a limit, warned after a while, stopped by FluentDb.close).
    final Database db = await FluentLifecycleHooks.openConnection(path, busyKey: _busyKey);
    try {
      await db.rawQuery('PRAGMA secure_delete = ON'); // no ids and names of removed users in free pages
      final int version = (await db.rawQuery('PRAGMA user_version')).first.values.first! as int;
      if (version < schemaVersion) {
        await db.transaction((txn) async {
          // IF NOT EXISTS: another isolate may have created it between the version read and this transaction.
          await txn.execute(
            'CREATE TABLE IF NOT EXISTS ${table.quotedIdentifier} ('
            '"id" TEXT NOT NULL PRIMARY KEY, '
            '"hash" TEXT NOT NULL UNIQUE, '
            '"meta" TEXT, '
            '"state" TEXT NOT NULL, '
            '"created_at" INTEGER NOT NULL, '
            '"last_used" INTEGER NOT NULL, '
            '"retired_at" INTEGER, '
            '"delete_files" TEXT)',
          );
          if (!(await txn.rawQuery('PRAGMA table_info(${table.quotedIdentifier})')).any((c) => c['name'] == 'drain_sent')) {
            await txn.execute('ALTER TABLE ${table.quotedIdentifier} ADD COLUMN "drain_sent" INTEGER');
          }
          await txn.execute('CREATE TABLE IF NOT EXISTS ${settingsTable.quotedIdentifier} ("key" TEXT NOT NULL PRIMARY KEY, "value" TEXT NOT NULL)');
          await txn.execute('CREATE TABLE IF NOT EXISTS ${removalsTable.quotedIdentifier} ("id" TEXT NOT NULL PRIMARY KEY)');
          // At most one active account, whoever writes.
          await txn.execute('CREATE UNIQUE INDEX IF NOT EXISTS "${table}_active" ON ${table.quotedIdentifier} ("state") WHERE "state" = \'$_active\'');
          await txn.execute(
            'CREATE TABLE IF NOT EXISTS ${movesTable.quotedIdentifier} ("source" TEXT NOT NULL PRIMARY KEY, "target" TEXT NOT NULL, "rules" INTEGER NOT NULL)',
          );
          await txn.execute('PRAGMA user_version = $schemaVersion');
        });
      }
      // A newer version may have added columns: this one reads the columns it knows.
    } catch (_) {
      await db.close();
      rethrow;
    }
    return db;
  }

  /// Updates the record of [id] with [changes] unless its state is in [notIn]. Returns whether a record changed.
  Future<bool> _change(String id, String op, Map<String, Object?> changes, {List<String> notIn = const []}) => Future.sync(() {
    FluentAccountIds.check(id);
    return _run(op, (db) async {
      final String guard = notIn.isEmpty ? '' : ' AND "state" NOT IN (${List.filled(notIn.length, '?').join(', ')})';
      return await db.update(table.quotedIdentifier, changes.quotedKeys, where: '"id" = ?$guard', whereArgs: [id, ...notIn]) > 0;
    });
  });

  static String _metaJson(Map<String, Object?> meta) {
    try {
      return jsonEncode(meta);
    } on JsonUnsupportedObjectError catch (e) {
      throw FluentLog.raise(
        FluentArgumentException('account meta', 'a value is not JSON (${e.unsupportedObject.runtimeType}).', cause: e, hint: 'Use strings, numbers, booleans, null, lists and maps only.'),
        tag: _tag,
      );
    }
  }

  static List<FluentAccount> _read(List<Map<String, Object?>> rows, bool Function(String id)? isOpen) => [
    for (final Map<String, Object?> r in rows)
      if (isOpen != null && (r['state'] == _closed || r['state'] == _signedOut) && isOpen(r['id']! as String)) _account(r).withState(FluentAccountState.open) else _account(r),
  ];

  static FluentAccount _account(Map<String, Object?> r) {
    final Object? meta = r['meta'] == null ? null : jsonDecode(r['meta']! as String);
    final int? retired = r['retired_at'] as int?;
    return FluentAccount(
      id: r['id']! as String,
      state: _stateOf(r['state']! as String),
      meta: meta is Map<String, Object?> ? Map<String, Object?>.unmodifiable(meta) : const {},
      createdAt: DateTime.fromMillisecondsSinceEpoch(r['created_at']! as int),
      lastUsed: DateTime.fromMillisecondsSinceEpoch(r['last_used']! as int),
      retiredAt: retired == null ? null : DateTime.fromMillisecondsSinceEpoch(retired),
    );
  }

  /// A stored state; one this version does not know (written by a newer one) reads as closed.
  static FluentAccountState _stateOf(String s) => switch (s) {
    _active => FluentAccountState.active,
    _retired || _retiredKeep => FluentAccountState.retired,
    _deleting || _splitting => FluentAccountState.deleting, // splitting: busy, like a deletion
    _ => FluentAccountState.closed,
  };

  static List<String> _files(Object? json) => json == null ? <String>[] : (jsonDecode(json as String) as List<Object?>).cast<String>();
}
