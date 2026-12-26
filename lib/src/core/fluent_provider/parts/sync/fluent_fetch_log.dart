// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../../fluent_provider.dart';

/// What changed in the tables of a `watchRemote` while its request runs: the answer is about the time of the request,
/// so storing it must leave alone every row that changed since.
///
/// How it knows:
/// * the library's connection: temporary triggers on the table write the keys of every changed row into a temporary
///   table (saves, raw SQL, cascades, pulls and pushes of the sync alike). They exist only while a request runs;
/// * another connection (a background worker, another isolate): `PRAGMA data_version` says that one wrote, not what.
///   Then [changed] answers `null` and the request is repeated with `compare: true`: a temporary copy of the table is
///   compared then, which names the rows whoever wrote them;
/// * related tables: the change events of the library, by table (their rows are not skipped one by one: an answer that
///   carries models of such a table is asked for again).
///
/// Everything temporary belongs to the main connection and is made and read by write tasks only. Entries are never
/// deleted, only switched off (`off`), so their numbers only grow and a number marks a point in time.
final class _FetchLog {
  _FetchLog(this._provider, this._whereKey);

  /// The logs in use by database.
  static final Map<String, Set<_FetchLog>> _active = {};
  static int _names = 0;
  static int _requests = 0;

  final FluentProvider _provider;

  /// The condition of the query: a full answer (`mirror`, `replace`) makes older ones of the same condition useless.
  final String _whereKey;

  Database? _db;
  String? _name;

  /// The watched tables with the columns that are logged; the first is the provider's own table.
  List<(String, List<String>)> _tables = const [];
  bool _compares = false;
  Object? _version;

  /// Entries after this one are newer than the request of the current page.
  int _mark = 0;

  /// Order of the requests of this process: of the whole load, and of its current page.
  int _loaded = 0;
  int _requested = 0;

  /// A newer full answer of the same query is stored: nothing of this one is wanted any more.
  bool superseded = false;

  StreamSubscription<FluentChangeEvent<dynamic>>? _events;

  /// Tables (`db/table`) that changed since the request, by the change events.
  final Set<String> _touched = {};

  /// The columns logged for the provider's table: its key, then the server key.
  late final List<String> _own = {..._provider.keyColumnNames, ..._provider._serverKey}.toList();

  String get _table => 'temp.${_name!.quotedIdentifier}';
  String _copy(int table) => 'temp.${'${_name!}_copy$table'.quotedIdentifier}';

  /// Starts before the first request of a load. [compare] (a repeated load): also copies the table, and the tables
  /// [also] (name → key columns) that the last answer carried.
  Future<void> start({bool compare = false, Map<String, List<String>> also = const {}}) async {
    unawaited(drop());
    superseded = false;
    _touched.clear();
    if (_provider._links.isNotEmpty) {
      // Not the writes of the own answer, nor of an answer asked for before this one: this one is newer.
      _events = FluentEngine().changeStream.where((e) => switch (FluentEngine.originOf(e)) {
        final _FetchLog other => !identical(other, this) && other._requested > _requested,
        _ => true,
      }).listen((e) => _touched.add('${e.dbName}/${e.table}'));
    }
    _loaded = _requested = ++_requests;
    _mark = 0;
    _compares = compare;
    _tables = [(_provider.tableName, _own), for (final MapEntry<String, List<String>> e in also.entries) if (e.key != _provider.tableName) (e.key, e.value)];
    await _provider._run<void>(FluentDbAction.relationWrite, data: () async {
      final DatabaseExecutor ex = _provider.executor;
      _db = _provider._db;
      // Read first: a write of another connection from here on moves it.
      _version = await _dataVersion(ex);
      final String name = _name = '__fluent_fetch_${++_names}';
      final int width = _tables.map((t) => t.$2.length).reduce(math.max);
      final Batch batch = ex.batch()
        ..execute('CREATE TEMP TABLE ${name.quotedIdentifier} (seq INTEGER PRIMARY KEY, off INTEGER NOT NULL DEFAULT 0, tbl INTEGER NOT NULL, ${[for (int i = 0; i < width; i++) 'c$i'].join(', ')})')
        ..execute('CREATE INDEX temp.${'${name}_key'.quotedIdentifier} ON ${name.quotedIdentifier} (tbl, c0)');
      for (int t = 0; t < _tables.length; t++) {
        final (String table, List<String> columns) = _tables[t];
        final String into = 'INSERT INTO ${name.quotedIdentifier} (tbl, ${_slots(columns)})';
        String of(String row) => columns.map((c) => '$row.${c.quotedIdentifier}').join(', ');
        final String moved = columns.map((c) => 'NEW.${c.quotedIdentifier} IS NOT OLD.${c.quotedIdentifier}').join(' OR ');
        final Map<String, String> bodies = {
          'INSERT': '$into VALUES ($t, ${of('NEW')});',
          'UPDATE': '$into VALUES ($t, ${of('OLD')}); $into SELECT $t, ${of('NEW')} WHERE $moved;',
          'DELETE': '$into VALUES ($t, ${of('OLD')});',
        };
        for (final MapEntry<String, String> e in bodies.entries) {
          batch.execute('CREATE TEMP TRIGGER ${_trigger(name, t, e.key)} AFTER ${e.key} ON main.${table.quotedIdentifier} BEGIN ${e.value} END');
        }
        if (compare) batch.execute('CREATE TEMP TABLE ${'${name}_copy$t'.quotedIdentifier} AS SELECT * FROM main.${table.quotedIdentifier}');
      }
      await batch.apply(noResult: true);
      (_active[_provider.dbName] ??= {}).add(this);
    });
  }

  /// A request is sent again after a failure: what changed before it is in its answer.
  Future<void> renew() => _provider._run<void>(FluentDbAction.relationWrite, data: () async {
    if (_name != null) await nextRequest(_provider.executor);
  });

  /// The next request comes after everything stored until now ([ex]: the transaction that stored the last page).
  Future<void> nextRequest(DatabaseExecutor ex) async {
    _mark = await _last(ex);
    _touched.clear();
    _requested = ++_requests;
  }

  /// The server keys (as `_valuesKey`) of the rows that changed since the request of the current page, or since the
  /// start of the load with [sinceStart]. `null` when that is not known, or when a table of [carried] (the related
  /// models of the answer, `db/table`) changed: the answer cannot be stored. Asked inside the storing transaction.
  Future<Set<String>?> changed(DatabaseExecutor ex, Set<String> Function() carried, {bool sinceStart = false}) async {
    if (_name == null || !identical(_db, _provider._db)) return null;
    // A rebuild of the table drops its triggers, a rollback of the transaction that made the log the log itself.
    final int alive = Sqflite.firstIntValue(await ex.rawQuery("SELECT COUNT(*) FROM sqlite_temp_master WHERE type = 'trigger' AND name GLOB ?", ['${_name!}_t*'])) ?? 0;
    if (alive != _tables.length * 3) return null;
    final Object? version = await _dataVersion(ex);
    if (version != _version) {
      if (!_compares) return null;
      final Set<String> others = await _compare(ex);
      if (_provider._links.isNotEmpty) {
        final Set<String> tables = carried();
        final Set<String> compared = {for (final (String table, _) in _tables) '${_provider.dbName}/$table'};
        if (tables.any((t) => others.contains(t) || !compared.contains(t))) return null;
      }
      _version = version;
    }
    if (_touched.isNotEmpty && carried().any(_touched.contains)) return null;
    final List<String> columns = _provider._serverKey;
    final String slots = [for (final String c in columns) 'c${_own.indexOf(c)}'].join(', ');
    final List<Map<String, Object?>> rows = await ex.rawQuery('SELECT DISTINCT $slots FROM $_table WHERE seq > ? AND tbl = 0 AND off = 0', [sinceStart ? 0 : _mark]);
    return {
      for (final Map<String, Object?> r in rows)
        if (!r.values.contains(null)) _provider._valuesKey(columns, r.values.toList()),
    };
  }

  /// Matches the rows of the table that did not change since the request.
  FluentFilter get untouched {
    final List<String> keys = _provider.keyColumnNames.toList();
    final String same = [for (final String k in keys) '__l.c${_own.indexOf(k)} = ${_provider.tableName.quotedIdentifier}.${k.quotedIdentifier}'].join(' AND ');
    return FluentFilter('NOT EXISTS (SELECT 1 FROM $_table __l WHERE __l.tbl = 0 AND $same AND __l.seq > $_mark AND __l.off = 0)');
  }

  /// Runs [store] (the writes of this answer): for requests sent after this one they are not changes, their answers
  /// are newer. [last]: no request follows, so nothing has to be logged any more (the own rows would be, one by one).
  /// [full]: the answer is the whole result of its query, so an older answer of it is not wanted any more.
  Future<void> storing(DatabaseExecutor ex, Future<void> Function() store, {required bool last, required bool full}) async {
    if (last) {
      final Batch batch = ex.batch();
      _dropTriggers(batch, _name!, _tables.length);
      await batch.commit(noResult: true);
    }
    await _unlogged(ex, [for (final _FetchLog l in _of(_provider.dbName)) if (!identical(l, this) && l._requested > _requested) l], store);
    if (!full) return;
    for (final _FetchLog l in _of(_provider.dbName)) {
      if (l._loaded < _loaded && l._whereKey == _whereKey && l._provider.tableName == _provider.tableName) {
        FluentTransactionScope.whenCommitted(_provider.dbName, () => l.superseded = true);
      }
    }
  }

  /// Runs [write], which writes only bookkeeping into rows of [dbName]: no change for any answer.
  static Future<void> unnoticed(DatabaseExecutor ex, String dbName, Future<void> Function() write) => _unlogged(ex, _of(dbName), write);

  /// Runs [write]; what it changes does not count for [logs].
  static Future<void> _unlogged(DatabaseExecutor ex, List<_FetchLog> logs, Future<void> Function() write) async {
    final List<int> before = [for (final _FetchLog l in logs) await l._last(ex)];
    await write();
    for (int i = 0; i < logs.length; i++) {
      if (logs[i]._name != null) await ex.execute('UPDATE ${logs[i]._table} SET off = 1 WHERE seq > ${before[i]}');
    }
  }

  /// Ends the log (it may be started again).
  Future<void> drop() {
    unawaited(_events?.cancel());
    _events = null;
    _active[_provider.dbName]?.remove(this);
    final String? name = _name;
    _name = null;
    if (name == null || !identical(_db, _provider._db) || !(_db?.isOpen ?? false)) return Future<void>.value(); // gone with its connection
    final int tables = _tables.length;
    final bool copies = _compares;
    // Outside the caller's zone: inside its transaction a rollback would bring the triggers back. The errors stay
    // inside too (they do not cross into the zone of a caller that catches uncaught errors).
    return Zone.root.run(() => _provider._run<void>(FluentDbAction.relationWrite, data: () {
      // The triggers first: one without its table would fail every write.
      final Batch batch = _provider.executor.batch();
      _dropTriggers(batch, name, tables);
      for (int t = 0; copies && t < tables; t++) {
        batch.execute('DROP TABLE IF EXISTS temp.${'${name}_copy$t'.quotedIdentifier}');
      }
      batch.execute('DROP TABLE IF EXISTS temp.${name.quotedIdentifier}');
      return batch.apply(noResult: true);
    }).then<void>((_) {}, onError: (Object e) => FluentLog.debug('The change log of a watchRemote was not dropped: $e', tag: 'sync:${_provider.tableName}')));
  }

  /// Runs [reset], which removes cached rows of [dbName] on purpose (a clear, expired rows): no change that an answer
  /// must respect, and what changed in these rows before does not count any more.
  static Future<R> forgetting<R>(DatabaseExecutor ex, String dbName, Future<R> Function() reset) async {
    final List<_FetchLog> logs = _of(dbName);
    if (logs.isEmpty) return reset();
    final List<int> before = [for (final _FetchLog l in logs) await l._last(ex)];
    final R result = await reset();
    for (int i = 0; i < logs.length; i++) {
      final _FetchLog l = logs[i];
      if (l._name == null) continue;
      final String same = [for (int k = 0; k < l._provider.keyColumnNames.length; k++) '__n.c$k = ${l._name!.quotedIdentifier}.c$k'].join(' AND ');
      await ex.execute('UPDATE ${l._table} SET off = 1 WHERE tbl = 0 AND off = 0 AND EXISTS (SELECT 1 FROM ${l._table} __n WHERE __n.tbl = 0 AND $same AND __n.seq > ${before[i]})');
      await ex.execute('UPDATE ${l._table} SET off = 1 WHERE seq > ${before[i]}');
    }
    return result;
  }

  /// The server deleted the rows with the server [keys] (Dart values) of [provider]'s table, or just heard of their
  /// deletion: an answer asked for before may still have them, and no local row changes that a trigger would see.
  static Future<void> note(DatabaseExecutor ex, FluentProvider provider, List<Object> keys) async {
    if (keys.isEmpty) return;
    final Object? self = Zone.current[FluentEngine.originKey];
    for (final _FetchLog l in _of(provider.dbName)) {
      if (identical(l, self) || l._provider.tableName != provider.tableName) continue;
      final List<String> columns = provider._serverKey;
      final String slots = [for (final String c in columns) 'c${l._own.indexOf(c)}'].join(', ');
      final Batch batch = ex.batch();
      for (final Object key in keys) {
        final List<Object?> values = provider._args(_tupleFilter(columns, columns, [key])) ?? const [];
        if (values.length == columns.length) batch.execute('INSERT INTO ${l._table} (tbl, $slots) VALUES (0, ${List.filled(values.length, '?').join(', ')})', values);
      }
      await batch.commit(noResult: true);
    }
  }

  /// The usable logs of [dbName].
  static List<_FetchLog> _of(String dbName) => [for (final _FetchLog l in _active[dbName] ?? const <_FetchLog>{}) if (l._name != null && identical(l._db, l._provider._db)) l];

  /// Logs the rows another connection changed: they differ from the copy, and no trigger saw them. The tables with such
  /// rows (`db/table`).
  Future<Set<String>> _compare(DatabaseExecutor ex) async {
    final Set<String> found = {};
    for (int t = 0; t < _tables.length; t++) {
      final (String table, List<String> columns) = _tables[t];
      final String now = 'SELECT * FROM main.${table.quotedIdentifier}';
      final String then = 'SELECT * FROM ${_copy(t)}';
      final int keys = t == 0 ? _provider.keyColumnNames.length : columns.length;
      final String same = [for (int k = 0; k < keys; k++) '__l.c$k = __d.${columns[k].quotedIdentifier}'].join(' AND ');
      final int logged = await ex.rawUpdate(
        'INSERT INTO $_table (tbl, ${_slots(columns)}) SELECT DISTINCT $t, ${columns.map((c) => '__d.${c.quotedIdentifier}').join(', ')} '
        'FROM (SELECT * FROM ($now EXCEPT $then) UNION ALL SELECT * FROM ($then EXCEPT $now)) __d '
        'WHERE NOT EXISTS (SELECT 1 FROM $_table __l WHERE __l.tbl = $t AND $same)',
      );
      if (logged > 0) found.add('${_provider.dbName}/$table');
    }
    return found;
  }

  Future<int> _last(DatabaseExecutor ex) async => Sqflite.firstIntValue(await ex.rawQuery('SELECT MAX(seq) FROM $_table')) ?? 0;

  static Future<Object?> _dataVersion(DatabaseExecutor ex) async => (await ex.rawQuery('PRAGMA data_version')).first.values.first;

  static void _dropTriggers(Batch batch, String name, int tables) {
    for (int t = 0; t < tables; t++) {
      for (final String event in const ['INSERT', 'UPDATE', 'DELETE']) {
        batch.execute('DROP TRIGGER IF EXISTS temp.${_trigger(name, t, event)}');
      }
    }
  }

  static String _slots(List<String> columns) => [for (int i = 0; i < columns.length; i++) 'c$i'].join(', ');

  static String _trigger(String name, int table, String event) => '${name}_t${table}_${event.toLowerCase()}'.quotedIdentifier;
}
