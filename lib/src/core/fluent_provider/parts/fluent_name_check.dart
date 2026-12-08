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
  /// `null` (no asynchronous step) when every name is a column of the model or was found before.
  Future<void>? _checkNames(FluentTask task) {
    final TableHelper? h = task.helper;
    if (h == null || h.sql != null) return null; // prebuilt statements (aggregates) name their own results
    final String? where = h.where;
    final String? orderBy = h.orderBy;
    final Set<String> names = {
      if (where != null && where.contains('"')) ..._compared.allMatches(where.replaceAll(_literal, "''")).map(_name),
      if (orderBy != null && orderBy.contains('"')) ..._quoted.allMatches(orderBy).map(_name),
    }..removeWhere((n) => tableColumns.contains(n) || _namesFound.contains(n));
    return names.isEmpty ? null : _lookUpNames(task, names);
  }

  Future<void> _lookUpNames(FluentTask task, Set<String> names) async {
    final DatabaseExecutor ex = executor;
    final Set<String> known = {};
    for (final Map<String, Object?> t in await ex.rawQuery("SELECT name FROM sqlite_master WHERE type IN ('table', 'view')")) {
      final String table = t['name']! as String;
      known.add(table);
      for (final Map<String, Object?> c in await ex.rawQuery('PRAGMA table_info(${table.quotedIdentifier})')) {
        known.add(c['name']! as String);
      }
    }
    for (final String n in names) {
      if (known.contains(n)) {
        _namesFound.add(n);
        continue;
      }
      throw FluentLog.raise(_noSuchColumn(task.action.name, n), tag: '$tableName:${task.action.name}');
    }
  }
}
