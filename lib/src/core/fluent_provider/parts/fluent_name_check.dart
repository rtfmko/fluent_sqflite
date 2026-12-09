part of '../fluent_provider.dart';

/// Names a filter compares or `orderBy` sorts by that no table of the database has.
///
/// The SQLite of iOS and Android is built with `DQS=3`: a double-quoted name that is no column is read as a string
/// literal. `FluentFilter.eq('no_such_column', 1)` (written `"no_such_column" = ?`) then matches nothing,
/// `updateWhere` changes 0 rows and `orderBy: '"nope"'` sorts by a constant, all without an error, while the desktop
/// SQLite fails. The provider checks those names when the task runs, so a typo fails the same way everywhere.
///
/// Only names outside the model's columns cost a lookup; a name found in a table is remembered. A name is refused only
/// when no table or view of the database has it (nor is one), so a hand-written subquery on another table still works.
extension _FluentNameCheck<T extends FluentStorable> on FluentProvider<T> {
  static final RegExp _literal = RegExp(r"'(?:[^']|'')*'");

  /// A quoted name that is compared (`"x" = ?`, `"x" IN (...)`, `"x" IS NULL`, `"x" LIKE ?`, ...), not `t."x"` / `"t".x`.
  static final RegExp _compared = RegExp(
    r'(?<![.\w"])"((?:[^"]|"")+)"(?!\s*\.)(?=\s*(?:[=<>!]|IN\b|IS\b|NOT\b|BETWEEN\b|LIKE\b|GLOB\b))',
    caseSensitive: false,
  );

  /// A quoted name in `orderBy` (its terms are columns only, see `_checkedOrderBy`), not table-qualified.
  static final RegExp _quoted = RegExp(r'(?<![.\w"])"((?:[^"]|"")+)"(?!\s*\.)');

  static String _name(RegExpMatch m) => m.group(1)!.replaceAll('""', '"');

  /// Fails with the "no such column" error of SQLite when [task] compares or sorts by a quoted name that no table has;
  /// `null` (no asynchronous step) when every name is a column of the model or was found before. Names are matched in
  /// any case, as SQLite matches them.
  Future<void>? _checkNames(FluentTask task) {
    final TableHelper? h = task.helper;
    if (h == null || h.sql != null) return null; // prebuilt statements (aggregates) name their own results
    final String? where = h.where;
    final String? orderBy = h.orderBy;
    final bool quotedWhere = where != null && where.contains('"');
    final bool quotedOrder = orderBy != null && orderBy.contains('"');
    if (!quotedWhere && !quotedOrder) return null;
    final Set<String> columns = _lowerModelColumns();
    final String clause = '${where ?? ''}\u0000${orderBy ?? ''}';
    if (_clausesChecked.contains(clause)) return null;
    final Map<String, String> names = {
      if (quotedWhere)
        for (final RegExpMatch m in _compared.allMatches(where.replaceAll(_literal, "''"))) _name(m).toLowerCase(): _name(m),
      if (quotedOrder)
        for (final RegExpMatch m in _quoted.allMatches(orderBy)) _name(m).toLowerCase(): _name(m),
    }..removeWhere((lower, _) => columns.contains(lower) || _namesFound.contains(lower));
    if (names.isEmpty) {
      _rememberClause(clause);
      return null;
    }
    return _lookUpNames(task, names).then((_) => _rememberClause(clause));
  }

  void _rememberClause(String clause) {
    if (_clausesChecked.length >= _maxClauses) _clausesChecked.clear();
    _clausesChecked.add(clause);
  }

  /// Checked clause texts kept per provider.
  static const int _maxClauses = 256;

  /// The model's columns in lower case (rebuilt when the column set changes, which also forgets checked clauses).
  Set<String> _lowerModelColumns() {
    final Set<String> columns = tableColumns;
    if (!identical(columns, _lowerColumnsOf)) {
      _lowerColumnsOf = columns;
      _lowerColumns = {for (final String c in columns) c.toLowerCase()};
      _clausesChecked.clear();
    }
    return _lowerColumns!;
  }

  /// Every table, view and column name of a database (lower case), with the `schema_version` it was read at; kept per
  /// connection, so all providers of a database share one lookup.
  static final Expando<({int version, Set<String> names})> _schemaNames = Expando('fluent schema names');

  /// [names]: lower case → as written.
  Future<void> _lookUpNames(FluentTask task, Map<String, String> names) async {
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
