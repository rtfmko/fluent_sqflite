// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../fluent_provider.dart';

/// Columns of the table [holder] that hold the key of a row of the table [target]: a relation's reference columns, or
/// one side of a link table. With [typeColumn], only rows whose [typeColumn] is [typeValue] (a polymorphic reference).
typedef _MoveRef = ({String holder, List<String> columns, String target, String? typeColumn, String? typeValue});

/// What happens to one source row in the target: [key] the stored key values it has there, [found] the key of the
/// target's row it matched (`null`: none, the row is new).
typedef _MovePlan = ({List<Object?> key, List<Object?>? found});

/// `FluentDb.moveAccount` for one account group: copies the rows of the source account's database into the target
/// account's database.
///
/// Responsibilities:
/// * which rows are the same in both accounts: by the server key (`FluentTableConfig.serverKey`), else by the primary
///   key, except a key the database makes (`AUTOINCREMENT`): equal values there are a coincidence, so those rows are
///   always new and get the next free key of the target table; a row that would break a UNIQUE index of the target
///   (another column) is the same row as the one it clashes with, so it is settled like any conflict;
/// * the check before anything is written ([checkGroup]): a row that matches two different rows of the target (by its
///   identity and a UNIQUE index, or by two UNIQUE indexes) cannot be settled and fails the whole move;
/// * references between the moved rows (relations, link tables, polymorphic references, event payloads) follow the
///   new keys, and point to the target's row where the target's row was kept or merged;
/// * moved rows count as unsent in the target (they reach the target account's server), the source's unsent event
///   entries are re-created there (same idempotency key), the source's deletions waiting to be pushed are dropped (the
///   target account's server never had those rows);
/// * the source is read in pages of [_pageSize] rows (keys only are kept for the whole table: the plan of each row, which
///   reads no other columns); rows too big for Android's window are read by key and in chunks ([_FluentBigRows]), a few
///   at a time ([_bigPageSize]);
/// * all of it in one transaction of the target database, which also stores [moveGroup]'s `marker`: a move repeated
///   after a crash between the commit and the deletion of the source changes nothing.
@internal
// ignore: avoid_classes_with_only_static_members
abstract final class FluentAccountMove {
  /// Rows of one table looked up per batch (one platform call each).
  static const int _lookupChunk = 500;

  /// Source rows read per statement.
  static const int _pageSize = 500;

  /// Bytes of event payloads read and written at once (one bigger payload goes alone).
  static const int _entryBytes = 4 * 1024 * 1024;

  /// Rows handed over at once from a page that holds rows too big for one read (each may take many MB).
  static const int _bigPageSize = 16;

  /// The target's providers of the tables the source has, with their references and link tables.
  static ({List<FluentProvider> tables, Map<String, FluentProvider> byTable, List<_MoveRef> refs, Set<String> linkTables}) _shape(List<FluentProvider> from, List<FluentProvider> to) {
    final Set<String> sourceTables = {for (final FluentProvider p in from) p.tableName};
    final List<FluentProvider> tables = [for (final FluentProvider p in to) if (sourceTables.contains(p.tableName)) p];
    final Map<String, FluentProvider> byTable = {for (final FluentProvider p in tables) p.tableName: p};
    final List<_MoveRef> refs = _refsOf(tables);
    return (tables: tables, byTable: byTable, refs: refs, linkTables: {for (final _MoveRef r in refs) if (!byTable.containsKey(r.holder)) r.holder});
  }

  /// The source database, once every call made into it before has run (a write task: it waits for them). The move
  /// reads it on its main connection directly: nothing writes it meanwhile (calls into it fail with accountBusy and it
  /// is out of sync).
  static Future<({Database db, Set<String> tables})> _source(List<FluentProvider> from) async {
    final Set<String> tables = await from.first.bookkeeping(
      (ex) async => {for (final Map<String, Object?> r in await ex.rawQuery("SELECT name FROM sqlite_master WHERE type = 'table'")) r['name']! as String},
      write: true,
    );
    return (db: from.first.db, tables: tables);
  }

  static Future<bool> _holdsMarker(DatabaseExecutor ex, String marker) async =>
      (await ex.rawQuery("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?", [_syncMetaTable])).isNotEmpty &&
      (await ex.rawQuery('SELECT 1 FROM $_syncMetaTable WHERE key = ?', [marker])).isNotEmpty;

  /// Checks, without writing, that [moveGroup] can settle every row: fails with a [FluentConstraintException]
  /// ([FluentErrorCode.uniqueViolation]) when a source row matches two different rows of the target. Nothing to check
  /// when the target already holds [marker].
  static Future<void> checkGroup({required List<FluentProvider> from, required List<FluentProvider> to, required String marker}) async {
    final ({List<FluentProvider> tables, Map<String, FluentProvider> byTable, List<_MoveRef> refs, Set<String> linkTables}) shape = _shape(from, to);
    if (shape.tables.isEmpty) return;
    final ({Database db, Set<String> tables}) source = await _source(from);
    await to.first.bookkeeping((ex) async {
      if (await _holdsMarker(ex, marker)) return;
      for (final FluentProvider t in shape.tables) {
        if (source.tables.contains(t.tableName)) await t._planMove(ex, source.db, from.firstWhere((p) => p.tableName == t.tableName));
      }
    }, write: false);
  }

  /// Moves the rows of the providers [from] (the source account's database) into [to] (the same tables in the target
  /// account's database). [marker] identifies this source (its id and creation time); a target that already holds it
  /// is left as it is. Returns what was written; nothing changes in the source.
  static Future<FluentMoveReport> moveGroup({required List<FluentProvider> from, required List<FluentProvider> to, required String marker, FluentMoveConflicts? conflicts}) async {
    final ({List<FluentProvider> tables, Map<String, FluentProvider> byTable, List<_MoveRef> refs, Set<String> linkTables}) shape = _shape(from, to);
    if (shape.tables.isEmpty) return const FluentMoveReport();
    final List<FluentProvider> tables = shape.tables;
    final Map<String, FluentProvider> byTable = shape.byTable;
    final List<_MoveRef> refs = shape.refs;
    final ({Database db, Set<String> tables}) source = await _source(from);
    final Map<String, FluentProvider> sources = {for (final FluentProvider p in from) p.tableName: p};

    return to.first.bookkeeping((txn) async {
      await txn.execute('CREATE TABLE IF NOT EXISTS $_syncMetaTable (key TEXT PRIMARY KEY, value TEXT)');
      if ((await txn.rawQuery('SELECT 1 FROM $_syncMetaTable WHERE key = ?', [marker])).isNotEmpty) return const FluentMoveReport();
      // Rows go in table by table; a reference may point to a row written later in this transaction.
      await txn.execute('PRAGMA defer_foreign_keys = ON');

      // 1. Every row's key in the target, before anything is written: references of any table can then be rewritten.
      // The plans hold keys only (source key → target key), read page by page.
      // A table that fits one page is read once for the plan and handed to the copy below (the source is blocked now: nothing
      // writes it between the two passes).
      final Map<String, List<Map<String, Object?>>> smallTables = {};
      final Map<String, Map<String, _MovePlan>> plans = {
        for (final FluentProvider t in tables) t.tableName: source.tables.contains(t.tableName) ? await t._planMove(txn, source.db, sources[t.tableName]!, smallTables: smallTables) : <String, _MovePlan>{},
      };

      // The values of [row] (of [holder]) with every reference to a moved row rewritten; [movedRow]: a merged row,
      // whose references are rewritten only where they still hold the moved row's values.
      Map<String, Object?> remapped(String holder, Map<String, Object?> row, {Map<String, Object?>? movedRow}) {
        final Map<String, Object?> out = {...row};
        for (final _MoveRef r in refs) {
          if (r.holder != holder || (r.typeColumn != null && row[r.typeColumn] != r.typeValue)) continue;
          final List<Object?> values = [for (final String c in r.columns) row[c]];
          if (values.contains(null)) continue;
          if (movedRow != null && r.columns.any((c) => movedRow[c] != row[c])) continue; // the rule chose the kept row's reference
          final FluentProvider target = byTable[r.target]!;
          final List<Object?>? key = plans[r.target]![target._valuesKey(target.keyColumnNames.toList(), values)]?.key;
          if (key == null) continue;
          for (int i = 0; i < r.columns.length; i++) {
            out[r.columns[i]] = key[i];
          }
        }
        return out;
      }

      int moved = 0, merged = 0, kept = 0, entries = 0, droppedEntries = 0;
      final Map<String, Map<String, String?>> entryKeys = {}; // table → source row key → target row key (null: dropped)
      final int now = FluentClock.millis;

      // 2. The rows, page by page: new ones inserted as they are (references and key rewritten, unsent in the target),
      // conflicts merged by the app's rule or left to the target's row.
      for (final FluentProvider t in tables) {
        if (!source.tables.contains(t.tableName)) continue;
        final List<String> keys = t.keyColumnNames.toList();
        final Set<String> columns = await _columnsOf(txn, t.tableName);
        final ({String version, String synced, String changed, String mark})? sync = t._syncColumns;
        final FluentStorable Function(FluentStorable moved, FluentStorable kept)? merge = conflicts?.mergeOf(t.modelType);
        final Map<String, String?> rowKeys = entryKeys[t.tableName] = {};
        final Map<String, _MovePlan> plan = plans[t.tableName]!;
        bool wrote = false;
        final List<Map<String, Object?>>? small = smallTables[t.tableName];
        await for (final List<Map<String, Object?>> page in small != null ? Stream.value(small) : _pages(source.db, t.tableName, keys, reader: sources[t.tableName])) {
          // The target's rows a rule merges with, read for this page in one batch.
          final List<List<Object?>> wanted = [
            if (merge != null)
              for (final Map<String, Object?> row in page)
                ?plan[t._valuesKey(keys, [for (final String c in keys) row[c]])]?.found,
          ];
          final Map<String, Map<String, Object?>> foundByKey = {
            for (final Map<String, Object?> r in await t._rowsByStoredKeys(txn, [for (final List<Object?> k in wanted) t.idFromRow({for (int i = 0; i < keys.length; i++) keys[i]: k[i]})!])) t._valuesKey(keys, [for (final String c in keys) r[c]]): r,
          };
          final Batch inserts = txn.batch();
          for (final Map<String, Object?> source in page) {
            final _MovePlan? p = plan[t._valuesKey(keys, [for (final String c in keys) source[c]])];
            if (p == null) continue; // a row the source got after the plan (none: nothing writes it)
            final String sourceKey = t.rowKeyText(t._dartIdOf(source)!);
            final List<Object?>? foundKey = p.found;
            if (foundKey == null) {
              final Map<String, Object?> row = remapped(t.tableName, source)..removeWhere((c, _) => !columns.contains(c));
              for (int i = 0; i < keys.length; i++) {
                row[keys[i]] = p.key[i];
              }
              if (sync != null) {
                final int version = math.max((row[sync.version] as int?) ?? 0, (row[sync.synced] as int?) ?? 0);
                row[sync.version] = version + 1;
                row[sync.synced] = 0;
                row[sync.changed] = now;
                row[sync.mark] = _FluentCrudHelper._newMark();
                // The version of a row of the other account says nothing to the server here.
                if (t._serverVersion case final String version) row[version] = null;
              }
              inserts.insert(t.tableName.quotedIdentifier, row.quotedKeys);
              rowKeys[sourceKey] = t.rowKeyText(t._dartIdOf(row)!);
              moved++;
            } else if (merge != null) {
              final Map<String, Object?> found = foundByKey[t._valuesKey(keys, foundKey)]!;
              final FluentStorable result = merge(t._mapRowsSync([source]).single, t._mapRowsSync([found]).single);
              final Map<String, Object?> row = remapped(t.tableName, t._prepareSqlJson(result), movedRow: source);
              for (final String c in keys) {
                row[c] = found[c];
              }
              await t._writeRows(txn, [row], FluentSaveStrategy.upsert);
              rowKeys[sourceKey] = t.rowKeyText(t._dartIdOf(found)!);
              merged++;
            } else {
              rowKeys[sourceKey] = null;
              kept++;
            }
            wrote = true;
          }
          await inserts.commit(noResult: true);
        }
        if (wrote) {
          t.markRawWrite();
          FluentEngine.touch(t, FluentDbAction.save);
        }
      }

      // 3. Link tables of many-to-many relations: their rows follow the keys (a link the target has already stays).
      for (final String link in shape.linkTables) {
        if (!source.tables.contains(link)) continue;
        await for (final List<Map<String, Object?>> rows in _pages(source.db, link, null)) {
          final Batch inserts = txn.batch();
          for (final Map<String, Object?> r in rows) {
            inserts.rawInsert(
              'INSERT OR IGNORE INTO ${link.quotedIdentifier} (${r.keys.map((c) => c.quotedIdentifier).join(', ')}) VALUES (${List.filled(r.length, '?').join(', ')})',
              remapped(link, r).values.toList(),
            );
          }
          await inserts.commit(noResult: true);
        }
      }

      // 4. Unsent event entries: re-created for the target's rows, in their order, with the same idempotency key.
      if (source.tables.contains(_outboxTable)) {
        if (byTable.isNotEmpty) await FluentLifecycleHooks.beforeUnsent?.call(byTable.values.first.dbName);
        int after = 0;
        final Map<int, int> entryIds = {}; // source entry -> target entry, for the parents they wait for
        while (true) {
          const String unsent = "WHERE kind = 'event' AND status IN ('pending', 'failed', 'sending', 'early') AND id > ?";
          final List<Map<String, Object?>> sizes = await source.db.rawQuery('SELECT id, LENGTH(CAST(payload AS BLOB)) AS bytes FROM $_outboxTable $unsent ORDER BY id LIMIT $_pageSize', [after]);
          if (sizes.isEmpty) break;
          int bytes = 0;
          final int last = sizes.takeWhile((r) => (bytes += r['bytes'] as int? ?? 0) <= _entryBytes).lastOrNull?['id'] as int? ?? sizes.first['id']! as int;
          final List<Map<String, Object?>> page = await FluentOutboxCore.outboxRows(source.db, '$unsent AND id <= ? ORDER BY id', [after, last]);
          after = last;
          final Batch outbox = txn.batch();
          final List<int> written = [];
          for (final Map<String, Object?> e in page) {
            final String table = e['tbl']! as String;
            final FluentProvider? t = byTable[table];
            final String sourceKey = e['row_key']! as String;
            final Map<String, String?> rowKeys = entryKeys[table] ?? const {};
            // A row gone from the source keeps its key only where the key is the row's own (not made by the database).
            final String? rowKey = rowKeys.containsKey(sourceKey) ? rowKeys[sourceKey] : (t == null || t._keyIsMade ? null : sourceKey);
            // An event route the target account does not have (the sync engine knows its routes): nothing would send the
            // entry, and it would count as unsent for the target's sign-out drain.
            // A change recorded before auto sync started has no route yet: the target's routes decide about it.
            final bool early = e['status'] == 'early';
            final bool routeKnown = !early && t != null && FluentOutboxCore.routedDbs.contains(t.dbName);
            if (t == null || rowKey == null || (routeKnown && !(t._captures?.any((c) => c.route == e['route']) ?? false))) {
              droppedEntries++;
              continue;
            }
            String? payload = e['payload'] as String?;
            Map<String, Object?> inTarget(Map<String, Object?> row) {
              final List<String> keys = t.keyColumnNames.toList();
              final List<Object?>? key = plans[table]![t._valuesKey(keys, [for (final String c in keys) row[c]])]?.key;
              final Map<String, Object?> out = remapped(table, row);
              if (key != null) {
                for (int i = 0; i < keys.length; i++) {
                  out[keys[i]] = key[i];
                }
              }
              return out;
            }

            if (payload != null && early) {
              final ({Map<String, Object?>? old, Map<String, Object?>? now}) both = FluentEarlyChanges.rowsOf(payload);
              payload = FluentEarlyChanges.payloadOf(both.old == null ? null : inTarget(both.old!), both.now == null ? null : inTarget(both.now!));
            } else if (payload != null) {
              payload = _encodeStoredRow(inTarget(_decodeStoredRow(payload)));
            }
            outbox.rawInsert(
              "INSERT INTO $_outboxTable (tbl, kind, row_key, route, status, attempts, created_at, entry_key, payload, op) VALUES (?, 'event', ?, ?, ?, 0, ?, ?, ?, ?)",
              [table, rowKey, e['route'], early ? 'early' : 'pending', e['created_at'], e['entry_key'], payload, e['op']],
            );
            written.add(e['id']! as int);
            entries++;
          }
          final List<Object?> ids = await outbox.commit();
          for (int i = 0; i < written.length; i++) {
            entryIds[written[i]] = ids[i]! as int;
          }
        }
        if (entryIds.isNotEmpty && source.tables.contains(_waitsTable)) {
          final Batch waits = txn.batch();
          for (final Map<String, Object?> w in await source.db.rawQuery('SELECT * FROM $_waitsTable')) {
            final int? entry = entryIds[w['entry_id']];
            final String key = w['row_key']! as String;
            final Map<String, String?> rowKeys = entryKeys[w['tbl']] ?? const {};
            final String? parent = rowKeys.containsKey(key) ? rowKeys[key] : key;
            if (entry != null && parent != null) waits.rawInsert('INSERT OR IGNORE INTO $_waitsTable (entry_id, tbl, route, row_key) VALUES (?, ?, ?, ?)', [entry, w['tbl'], w['route'], parent]);
          }
          await waits.commit(noResult: true);
        }
        if (byTable.isNotEmpty && FluentOutboxCore.routedDbs.contains(byTable.values.first.dbName)) await FluentEarlyChanges.convert(txn, byTable.values);
      }
      await txn.insert(_syncMetaTable, {'key': marker, 'value': '$now'});
      return FluentMoveReport(moved: moved, merged: merged, kept: kept, entries: entries, droppedEntries: droppedEntries);
    }, write: true);
  }

  /// The rows of [table] in [db], [_pageSize] at a time: in key order after the last key of the page before when
  /// [keys] are given (stable while rows are read), else by `LIMIT` / `OFFSET` (a link table). Only [columns] when given
  /// (the keys among them). A page with a row too big for the window is read by key through [reader] (the provider of
  /// [table] in [db]) and comes [_bigPageSize] rows at a time.
  /// [last]: the key values to go on after.
  static Stream<List<Map<String, Object?>>> _pages(Database db, String table, List<String>? keys, {List<String>? columns, FluentProvider? reader, List<Object?>? last}) async* {
    String select(List<String>? columns) => 'SELECT ${columns == null ? '*' : columns.quotedAll.join(', ')} FROM ${table.quotedIdentifier}';
    final String from = select(columns);
    if (keys == null) {
      for (int offset = 0;; offset += _pageSize) {
        final List<Map<String, Object?>> page = await db.rawQuery('$from LIMIT $_pageSize OFFSET $offset');
        if (page.isEmpty) return;
        yield [for (final Map<String, Object?> r in page) Map<String, Object?>.of(r)];
        if (page.length < _pageSize) return;
      }
    }
    final String order = keys.map((c) => c.quotedIdentifier).join(', ');
    while (true) {
      // (k1, k2) > (v1, v2) spelled out: row values need SQLite 3.15, older Android phones have less.
      final String? after = last == null
          ? null
          : [
              for (int i = 0; i < keys.length; i++) '(${[for (int j = 0; j < i; j++) '${keys[j].quotedIdentifier} = ?', '${keys[i].quotedIdentifier} > ?'].join(' AND ')})',
            ].join(' OR ');
      final List<Object?> args = last == null ? const [] : [for (int i = 0; i < keys.length; i++) ...last.sublist(0, i + 1)];
      final String tail = '${after == null ? '' : ' WHERE $after'} ORDER BY $order LIMIT $_pageSize';
      List<Map<String, Object?>> page;
      try {
        page = await db.rawQuery('$from$tail', args);
        if (page.isEmpty) return;
        yield [for (final Map<String, Object?> r in page) Map<String, Object?>.of(r)];
      } on DatabaseException catch (e) {
        if (reader == null || !_FluentBigRows.isRowTooBig(e)) rethrow;
        page = await db.rawQuery('${select(keys)}$tail', args);
        // The columns of the file, not of the model: a column the model no longer has is moved too, like in a whole read.
        final List<String> all = columns ?? (await _columnsOf(db, table)).toList();
        for (int i = 0; i < page.length; i += _bigPageSize) {
          final List<Map<String, Object?>> part = page.sublist(i, math.min(i + _bigPageSize, page.length));
          yield [for (final Map<String, Object?> r in await reader._readByKeys(() async => part, e, null, all)) Map<String, Object?>.of(r)];
        }
      }
      if (page.length < _pageSize) return;
      last = [for (final String c in keys) page.last[c]];
    }
  }

  /// The references between [providers]' tables that hold a key (a reference to another column keeps its value).
  /// A column set two relations describe (both sides of one relation) is listed once.
  static List<_MoveRef> _refsOf(List<FluentProvider> providers) {
    final Map<String, _MoveRef> refs = {};
    void add(String holder, List<String> columns, FluentProvider target, List<String> referenced, {String? typeColumn, String? typeValue}) {
      if (columns.isEmpty || !listEquals(referenced, target.keyColumnNames.toList())) return;
      refs['$holder|${columns.join(',')}|${typeValue ?? ''}'] = (holder: holder, columns: columns, target: target.tableName, typeColumn: typeColumn, typeValue: typeValue);
    }

    for (final FluentProvider p in providers) {
      for (final FluentRelationLink l in p.relationLinks) {
        switch (l.type) {
          case FluentRelationType.oneOf:
            for (final MapEntry<String, List<String>> e in l.targetColumns.entries) {
              final FluentProvider? target = l.targets[e.key];
              if (target != null) add(l.owner.tableName, e.value, target, target.keyColumnNames.toList(), typeColumn: l.typeColumn, typeValue: e.key);
            }
          case FluentRelationType.manyToMany:
            if (l.linkTable == null) continue;
            add(l.linkTable!, l.linkOwnerColumns, l.owner, l.owner.keyColumnNames.toList());
            add(l.linkTable!, l.linkTargetColumns, l.target, l.target.keyColumnNames.toList());
          default:
            if (l.isOwned) {
              add(l.target.tableName, l.foreignKeys, l.owner, l.referencedColumns, typeColumn: l.typeColumn, typeValue: l.typeValue);
            } else {
              add(l.owner.tableName, l.foreignKeys, l.target, l.referencedColumns);
            }
        }
      }
    }
    return refs.values.toList();
  }

  static Future<Set<String>> _columnsOf(DatabaseExecutor ex, String table) async => {
    for (final Map<String, Object?> c in await ex.rawQuery('PRAGMA table_info(${table.quotedIdentifier})')) c['name']! as String,
  };
}

extension _FluentAccountMoveRows<T extends FluentStorable> on FluentProvider<T> {
  /// Whether the key is made by the database (one `AUTOINCREMENT` column): equal keys in two databases are not the
  /// same row.
  bool get _keyIsMade => primaryKeyColumns.length == 1 && primaryKeyColumns.single.isAutoIncrement;

  /// The plan of every row of this table in the source [source] (`FluentAccountMove`, step 1), by its stored key
  /// ([_valuesKey]): the target's row it matches (the same server key, the same primary key where the key is not made
  /// by the database, or the same values of a UNIQUE index of the target), else a new row, with the next free key when
  /// the database makes it (in the source's key order). Reads [txn] (the target) and the source in pages. Fails with
  /// [FluentErrorCode.uniqueViolation] when a row matches two different rows of the target: no rule can settle that.
  ///
  /// Only the columns that say which rows are the same are read (a row may hold values too big for one read). [reader]:
  /// the provider of this table in the source. [smallTables]: a table that fits one page is read whole and kept there (by
  /// table name) for the caller to copy from, instead of being read again.
  Future<Map<String, _MovePlan>> _planMove(DatabaseExecutor txn, Database source, FluentProvider reader, {Map<String, List<Map<String, Object?>>>? smallTables}) async {
    final List<String> keys = keyColumnNames.toList();
    final bool made = _keyIsMade;
    final List<String> identity = _serverKey;
    final bool byIdentity = !(made && listEquals(identity, keys));
    final List<List<String>> uniques = [
      for (final List<String> u in await _uniqueIndexes(txn))
        if (!listEquals(u, identity) && !(made && listEquals(u, keys))) u,
    ];
    int next = made ? await _lastKey(txn) : 0;
    // FluentSingle: the target's object is the one the source's object meets, whatever its key.
    final List<Map<String, Object?>> only = _single ? await txn.query(tableName.quotedIdentifier, columns: keys.quotedAll, limit: 1) : const [];
    final Map<String, _MovePlan> plans = {};
    final List<String> needed = {...keys, if (byIdentity) ...identity, for (final List<String> u in uniques) ...u}.toList();
    Stream<List<Map<String, Object?>>> pages() async* {
      List<Object?>? last;
      if (smallTables != null) {
        try {
          final List<Map<String, Object?>> read = await source.query(tableName.quotedIdentifier, orderBy: keys.quotedAll.join(', '), limit: FluentAccountMove._pageSize);
          final List<Map<String, Object?>> first = [for (final Map<String, Object?> r in read) Map<String, Object?>.of(r)];
          if (first.length < FluentAccountMove._pageSize) smallTables[tableName] = first;
          yield first;
          if (first.length < FluentAccountMove._pageSize) return;
          last = [for (final String c in keys) first.last[c]];
        } on DatabaseException catch (e) {
          if (!_FluentBigRows.isRowTooBig(e)) rethrow; // not kept: the copy reads its pages itself
        }
      }
      yield* FluentAccountMove._pages(source, tableName, keys, columns: needed, reader: reader, last: last);
    }

    await for (final List<Map<String, Object?>> page in pages()) {
      final List<List<Map<String, Object?>?>> matches = [
        if (byIdentity) await _keysWithSame(txn, identity, page),
        for (final List<String> u in uniques) await _keysWithSame(txn, u, page),
      ];
      for (int i = 0; i < page.length; i++) {
        List<Object?>? found;
        for (final List<Map<String, Object?>?> m in matches) {
          final Map<String, Object?>? hit = m[i];
          if (hit == null) continue;
          final List<Object?> k = [for (final String c in keys) hit[c]];
          if (found != null && _valuesKey(keys, found) != _valuesKey(keys, k)) {
            throw FluentLog.raise(
              FluentConstraintException(
                'A row of "$tableName" in the account being moved matches two different rows of the target account (by ${[identity, ...uniques].map((c) => c.join(', ')).join(' / ')}), so it cannot be settled.',
                code: FluentErrorCode.uniqueViolation,
                hint: 'Nothing was moved. Change or delete one of those rows in either account (UNIQUE columns of "$tableName"), then move again.',
              ),
              tag: 'FluentAccounts:move',
            );
          }
          found = k;
        }
        if (only.isNotEmpty) found ??= [for (final String c in keys) only.first[c]];
        final List<Object?> sourceKey = [for (final String c in keys) page[i][c]];
        plans[_valuesKey(keys, sourceKey)] = (key: found ?? (made ? [++next] : sourceKey), found: found);
      }
    }
    return plans;
  }

  /// The column lists of the target table's UNIQUE indexes (also the `UNIQUE` of a column), without partial indexes
  /// and indexes on expressions (not comparable by value).
  Future<List<List<String>>> _uniqueIndexes(DatabaseExecutor ex) async {
    final List<List<String>> out = [];
    for (final Map<String, Object?> index in await ex.rawQuery('PRAGMA index_list(${tableName.quotedIdentifier})')) {
      if (index['unique'] != 1 || index['partial'] == 1) continue;
      final List<Map<String, Object?>> info = await ex.rawQuery('PRAGMA index_info(${(index['name']! as String).quotedIdentifier})');
      final List<String?> columns = [for (final Map<String, Object?> c in info) c['name'] as String?];
      if (columns.isEmpty || columns.contains(null)) continue;
      out.add(columns.cast<String>());
    }
    return out;
  }

  /// For each of [rows], the key of the stored row with the same values in [columns] (`null`: none, or a value is empty).
  Future<List<Map<String, Object?>?>> _keysWithSame(DatabaseExecutor ex, List<String> columns, List<Map<String, Object?>> rows) async {
    final List<Map<String, Object?>?> out = List.filled(rows.length, null);
    final String where = columns.map((c) => '${c.quotedIdentifier} = ?').join(' AND ');
    for (int start = 0; start < rows.length; start += FluentAccountMove._lookupChunk) {
      final Batch lookups = ex.batch();
      final List<int> asked = [];
      for (int i = start; i < math.min(start + FluentAccountMove._lookupChunk, rows.length); i++) {
        final List<Object?> values = [for (final String c in columns) rows[i][c]];
        if (values.contains(null)) continue;
        lookups.query(tableName.quotedIdentifier, columns: keyColumnNames.quotedAll, where: where, whereArgs: values, limit: 1);
        asked.add(i);
      }
      if (asked.isEmpty) continue;
      final List<Object?> results = await lookups.commit();
      for (int j = 0; j < asked.length; j++) {
        final List<Object?> hit = results[j]! as List<Object?>;
        if (hit.isNotEmpty) out[asked[j]] = Map<String, Object?>.of(hit.first! as Map<String, Object?>);
      }
    }
    return out;
  }

  /// The highest key this table has used: its largest key or the `AUTOINCREMENT` counter, whichever is higher (a key
  /// of a deleted row is never given again).
  Future<int> _lastKey(DatabaseExecutor ex) async {
    final int max = Sqflite.firstIntValue(await ex.rawQuery('SELECT MAX(${keyColumnNames.single.quotedIdentifier}) FROM ${tableName.quotedIdentifier}')) ?? 0;
    int seq = 0;
    try {
      seq = Sqflite.firstIntValue(await ex.rawQuery('SELECT seq FROM sqlite_sequence WHERE name = ?', [tableName])) ?? 0;
    } catch (_) {
      // no sqlite_sequence yet: nothing was inserted into an AUTOINCREMENT table
    }
    return math.max(max, seq);
  }
}
