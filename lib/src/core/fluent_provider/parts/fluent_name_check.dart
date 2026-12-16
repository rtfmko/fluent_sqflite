part of '../fluent_provider.dart';

/// Names a filter compares or `orderBy` sorts by that no table of the database has.
///
/// The SQLite of iOS and Android is built with `DQS=3`: a double-quoted name that is no column is read as a string
/// literal. `FluentFilter.eq('no_such_column', 1)` (written `"no_such_column" = ?`) then matches nothing,
/// `updateWhere` changes 0 rows and `orderBy: '"nope"'` sorts by a constant, all without an error, while the desktop
/// SQLite fails. The provider checks those names when the task runs, so a typo fails the same way everywhere.
///
/// The table's own columns are read from the database (`PRAGMA table_info`), never taken from the model: a column the
/// table lost while the model still declares it (dropped by hand, an older file) must fail too. They are read once (one
/// statement) at the first quoted clause after [refreshSchema]; only names outside them cost a lookup of the database,
/// and a name found there is remembered. A name is refused only when no table or view of the database has it (nor is
/// one), so a hand-written subquery on another table still works.
/// [refreshSchema] forgets what was read (schema sync, `planMigrations` and restarts call it).
extension _FluentNameCheck<T extends FluentStorable> on FluentProvider<T> {
  static final RegExp _literal = RegExp(r"'(?:[^']|'')*'");

  /// A quoted name that is compared (`"x" = ?`, `"x" IN (...)`, `"x" IS NULL`, `"x" LIKE ?`, ...), not `t."x"` / `"t".x`.
  static final RegExp _compared = RegExp(
    r'(?<![.\w"])"((?:[^"]|"")+)"(?!\s*\.)(?=\s*(?:[=<>!]|IN\b|IS\b|NOT\b|BETWEEN\b|LIKE\b|GLOB\b))',
    caseSensitive: false,
  );

  /// A quoted name in `orderBy` (its terms are columns only, see `_checkedOrderBy`), not table-qualified.
  static final RegExp _quoted = RegExp(r'(?<![.\w"])"((?:[^"]|"")+)"(?!\s*\.)');

  /// The right side of `FluentFilter.compareColumns`.
  static final RegExp _marked = RegExp(r'/\*col\*/"((?:[^"]|"")+)"');

  static String _name(RegExpMatch m) => m.group(1)!.replaceAll('""', '"');

  /// Fails with the "no such column" error of SQLite when [task] compares or sorts by a quoted name that no table has;
  /// `null` (no asynchronous step) when every name is a column of the table or was found before. Names are matched in
  /// any case, as SQLite matches them.
  Future<void>? _checkNames(FluentTask task) {
    final TableHelper? h = task.helper;
    if (h == null || h.sql != null) return null; // prebuilt statements (aggregates) name their own results
    final String? where = h.where;
    final String? orderBy = h.orderBy;
    final bool quotedWhere = where != null && where.contains('"');
    final bool quotedOrder = orderBy != null && orderBy.contains('"');
    if (!quotedWhere && !quotedOrder) return null;
    final String clause = '${where ?? ''}\u0000${orderBy ?? ''}';
    if (_clausesChecked.contains(clause)) return null;
    final Set<String>? columns = _tableColumnsLower;
    if (columns == null) return _readTableColumns().then((_) => _checkNames(task) ?? Future<void>.value());
    final Map<String, String> names = {
      if (quotedWhere)
        for (final RegExp pattern in [_compared, _marked])
          for (final RegExpMatch m in pattern.allMatches(where.replaceAll(_literal, "''"))) _name(m).toLowerCase(): _name(m),
      if (quotedOrder)
        for (final RegExpMatch m in _quoted.allMatches(orderBy)) _name(m).toLowerCase(): _name(m),
    }..removeWhere((lower, _) => columns.contains(lower) || _namesFound.contains(lower));
    if (names.isEmpty) {
      _rememberClause(clause);
      return null;
    }
    return _lookUpNames(task, names).then((_) {
      if (_tableColumnsLower!.isNotEmpty) _rememberClause(clause); // a missing table is checked again once it exists
    });
  }

  void _rememberClause(String clause) {
    if (_clausesChecked.length >= _maxClauses) _clausesChecked.clear();
    _clausesChecked.add(clause);
  }

  /// Checked clause texts kept per provider.
  static const int _maxClauses = 256;

  /// Reads the columns the table has now (none while it does not exist) into `_tableColumnsLower`.
  Future<void> _readTableColumns() async {
    _tableColumnsLower = {
      for (final Map<String, Object?> c in await executor.rawQuery('PRAGMA table_info(${tableName.quotedIdentifier})')) (c['name']! as String).toLowerCase(),
    };
  }

  /// Forgets the table's columns and the checked clauses and names (see [refreshSchema]).
  void _forgetCheckedNames() {
    _tableColumnsLower = null;
    _clausesChecked.clear();
    _namesFound.clear();
  }

  /// Every table, view and column name of a database (lower case), with the `schema_version` it was read at; kept per
  /// connection, so all providers of a database share one lookup.
  static final Expando<({int version, Set<String> names})> _schemaNames = Expando('fluent schema names');

  /// [names]: lower case → as written, none of them a column the table had when its columns were read.
  Future<void> _lookUpNames(FluentTask task, Map<String, String> names) async {
    // A column the model declares but the table lacks is refused even when another table has that name: the model is
    // stale (the column was dropped outside the library, or the file is older), and a subquery naming it is far rarer.
    final Set<String> declared = {for (final String c in tableColumns) c.toLowerCase()};
    if (names.keys.any(declared.contains)) {
      await _readTableColumns(); // the column may have come back since the columns were read
      // No table at all: the statement fails with SQLite's "no such table" (DQS does not change that), the better error.
      if (_tableColumnsLower!.isEmpty) return;
      for (final MapEntry<String, String> n in names.entries) {
        if (declared.contains(n.key) && !_tableColumnsLower!.contains(n.key)) {
          throw FluentLog.raise(_noSuchColumn(task.action.name, n.value, stale: true), tag: '$tableName:${task.action.name}');
        }
      }
      names = {...names}..removeWhere((lower, _) => _tableColumnsLower!.contains(lower));
      if (names.isEmpty) return;
    }
    final DatabaseExecutor ex = executor;
    final Object key = _db ?? ex;
    final int version = ((await ex.rawQuery('PRAGMA schema_version')).first.values.first as num?)?.toInt() ?? -1;
    ({int version, Set<String> names})? known = _schemaNames[key];
    if (known == null || known.version != version) {
      final Set<String> all = {};
      for (final Map<String, Object?> t in await ex.rawQuery("SELECT name FROM sqlite_master WHERE type IN ('table', 'view')")) {
        final String table = t['name']! as String;
        all.add(table.toLowerCase());
        for (final Map<String, Object?> c in await ex.rawQuery('PRAGMA table_info(${table.quotedIdentifier})')) {
          all.add((c['name']! as String).toLowerCase());
        }
      }
      _schemaNames[key] = known = (version: version, names: all);
    }
    for (final MapEntry<String, String> n in names.entries) {
      if (known.names.contains(n.key)) {
        _namesFound.add(n.key);
        continue;
      }
      throw FluentLog.raise(_noSuchColumn(task.action.name, n.value), tag: '$tableName:${task.action.name}');
    }
  }
}
