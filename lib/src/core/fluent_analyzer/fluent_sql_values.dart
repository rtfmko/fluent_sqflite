// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../fluent_sqflite_internal.dart';

/// The string literals of a raw SQL text, found by a scan that skips quoted identifiers and comments.
class _SqlText {
  _SqlText._(this.sql);

  /// Scans [sql]; `null` when it holds no `'` (the common case costs one `contains`).
  static _SqlText? of(String sql) {
    if (!sql.contains("'")) return null;
    final _SqlText t = _SqlText._(sql);
    t._scan();
    return t;
  }

  final String sql;

  /// The literals: start (the opening quote), end (after the closing quote) and the value.
  final List<(int, int, String)> literals = [];

  /// The comments: start, end.
  final List<(int, int)> comments = [];

  /// Positions of `;` outside literals, identifiers and comments that more SQL follows.
  final List<int> statementBreaks = [];

  void _scan() {
    // The last character that is not white space: a `;` before it has more SQL after it (one look, not a copy of the
    // rest of the text per `;`, which was quadratic on long scripts).
    int last = sql.length - 1;
    while (last >= 0 && sql.codeUnitAt(last) <= 32) {
      last--;
    }
    int i = 0;
    while (i < sql.length) {
      final String c = sql[i];
      if (c == "'") {
        final StringBuffer v = StringBuffer();
        int j = i + 1;
        while (j < sql.length) {
          if (sql[j] == "'") {
            if (j + 1 < sql.length && sql[j + 1] == "'") {
              v.write("'");
              j += 2;
              continue;
            }
            break;
          }
          v.write(sql[j]);
          j++;
        }
        if (j >= sql.length) return; // unterminated: SQLite refuses the statement
        literals.add((i, j + 1, v.toString()));
        i = j + 1;
      } else if (c == '"' || c == '`' || c == '[') {
        final int end = sql.indexOf(c == '[' ? ']' : c, i + 1);
        if (end < 0) return;
        i = end + 1;
      } else if (c == '-' && i + 1 < sql.length && sql[i + 1] == '-') {
        final int end = sql.indexOf('\n', i);
        comments.add((i, end < 0 ? sql.length : end));
        if (end < 0) return;
        i = end + 1;
      } else if (c == '/' && i + 1 < sql.length && sql[i + 1] == '*') {
        final int end = sql.indexOf('*/', i + 2);
        comments.add((i, end < 0 ? sql.length : end + 2));
        if (end < 0) return;
        i = end + 2;
      } else {
        if (c == ';' && i < last) statementBreaks.add(i);
        i++;
      }
    }
  }

  /// [sql] with every literal replaced by [mark].
  String skeleton([String mark = '?']) {
    final StringBuffer sb = StringBuffer();
    int pos = 0;
    for (final (int start, int end, String _) in literals) {
      sb
        ..write(sql.substring(pos, start))
        ..write(mark);
      pos = end;
    }
    return (sb..write(sql.substring(pos))).toString();
  }

  static final RegExp _orTexts = RegExp(r'\bOR\s+\x00(\d+)\x00\s*=\s*\x00(\d+)\x00', caseSensitive: false);

  /// What makes [sql] look like an injection (`null`: nothing): an always-true comparison of texts after `OR`
  /// (`' OR 'a' = 'a`), a comment right after a text that holds a quote (the swallowed closing quote of `admin' --`),
  /// or, in a filter, a second statement.
  String? injectionSign({required bool filter}) {
    final String marked = skeleton('\x00#\x00');
    int n = 0;
    final String numbered = marked.replaceAllMapped(RegExp('\x00#\x00'), (_) => '\x00${n++}\x00');
    for (final RegExpMatch m in _orTexts.allMatches(numbered)) {
      if (literals[int.parse(m[1]!)].$3 == literals[int.parse(m[2]!)].$3) return 'an always-true comparison of two equal texts after OR';
    }
    // Comments and literals are both in text order: one pass over each.
    int l = 0;
    for (final (int start, int end) in comments) {
      while (l < literals.length && literals[l].$2 <= start) {
        l++;
      }
      final (int, int, String)? before = l == 0 ? null : literals[l - 1];
      // The swallowed closing quote starts the comment (`'admin' --' AND ...`); a quote further in is prose (`-- don't`).
      if (before != null && sql.substring(before.$2, start).trim().isEmpty && sql.substring(start + 2, end).trimLeft().startsWith("'")) {
        return 'a comment right after a text that swallows a quote';
      }
    }
    if (filter && statementBreaks.isNotEmpty) return 'a second statement in a filter';
    return null;
  }
}

/// What the analyzer remembers of one raw SQL shape: the different text values it ran with (at most
/// [FluentAnalyzer.sqlValuesDistinct]).
class _SqlShapeValues {
  final Set<String> seen = {};
  bool reported = false;
}

/// The checks of raw SQL ([FluentAnalyzer.onSql]).
extension _FluentSqlValuesCheck on FluentAnalyzer {
  void _checkSql(FluentTask task) {
    final TableHelper? h = task.helper;
    if (h == null) return;
    final bool filter = h.sql == null;
    // Library SQL never writes changing texts into a statement; aggregates are built by the library around the user's
    // filter, which the find path checks too.
    if (task.action == FluentDbAction.aggregate) return;
    final String? text = h.sql ?? h.where;
    if (text == null) return;
    final _SqlText? sql = _SqlText.of(text);
    if (sql == null || sql.literals.isEmpty && sql.statementBreaks.isEmpty) return;
    final String? sign = sql.injectionSign(filter: filter);
    if (sign != null) _reportInjection(task, sign, sql);
    if (sql.literals.isEmpty || !collects(task.dbName)) return;
    _checkValues(task, sql, filter);
  }

  void _reportInjection(FluentTask task, String sign, _SqlText sql) {
    final String where = task.helper?.sql == null ? 'A filter' : (task.action == FluentDbAction.execute ? 'An execute() statement' : 'A rawQuery() statement');
    FluentLog.publish(
      FluentIssue(
        kind: FluentIssueKind.sqlInjection,
        database: task.dbName,
        table: task.table,
        subject: sign.split(' ').take(3).join('_'),
        title: 'SQL of "${task.table}" looks like an injection',
        details: '$where of "${task.table}" holds $sign. This is what a value from a user written into the SQL text '
            'does when it carries SQL of its own. The call ran as written.'
            '${FluentLog.showSqlArguments ? ' SQL: ${sql.sql}' : ''}',
        fix: 'Never write values into SQL text: put ? where the value goes and pass the value as an argument, '
            'or use the filter helpers (FluentFilter.eq, contains, inList, ...), which always pass arguments.',
        code: "FluentFilter('\"email\" = ?', [email]) // not FluentFilter(\"\\\"email\\\" = '\$email'\")",
      ),
    );
  }

  void _checkValues(FluentTask task, _SqlText sql, bool filter) {
    // Keyed by the skeleton's length and hash, not its text (a long statement is not kept). The map is kept in the
    // order of last use: when full, the shape unused the longest goes, so new shapes are still looked at.
    final String skeleton = sql.skeleton();
    final String shape = '${task.dbName}|${task.table}|${task.action.name}|${skeleton.length}|${skeleton.hashCode}';
    _SqlShapeValues? known = _sqlShapes.remove(shape);
    if (known == null) {
      known = _SqlShapeValues();
      if (_sqlShapes.length >= FluentAnalyzer._maxSqlShapes) _sqlShapes.remove(_sqlShapes.keys.first);
    }
    _sqlShapes[shape] = known;
    if (known.reported) return;
    final String values = [for (final (int, int, String) l in sql.literals) l.$3].join('\x00');
    if (known.seen.length < FluentAnalyzer.sqlValuesDistinct) known.seen.add(values);
    if (known.seen.length < 2) return;
    // Name-like values (enum names, fixed states) written into SQL are harmless; free text (spaces, @, quotes, ...)
    // or many different values are what a user's input looks like.
    // Only the values that change count: a constant text (`LIKE '%'`, `ESCAPE '\'`) is the developer's own.
    final List<List<String>> tuples = [for (final String v in known.seen) v.split('\x00')];
    bool freeText = false;
    for (int i = 0; i < sql.literals.length && !freeText; i++) {
      final Set<String> at = {for (final List<String> t in tuples) t[i]};
      freeText = at.length > 1 && at.any((s) => !_nameLike.hasMatch(s));
    }
    if (!freeText && known.seen.length < FluentAnalyzer.sqlValuesDistinct) return;
    known.reported = true;
    final String model = FluentAnalyzer._model(task.dbName, task.table);
    final String withArgs = sql.skeleton().replaceAll("'", r"\'");
    final String args = List.filled(sql.literals.length, 'value').join(', ');
    FluentLog.publish(
      FluentIssue(
        kind: FluentIssueKind.sqlValues,
        database: task.dbName,
        table: task.table,
        subject: '${task.action.name}_${sql.skeleton().hashCode.toUnsigned(32).toRadixString(16)}',
        title: 'Pass the values of this SQL of "${task.table}" as arguments',
        details: 'The same ${filter ? 'filter' : '${task.action.name}() statement'} of "${task.table}" ran with '
            '${known.seen.length >= FluentAnalyzer.sqlValuesDistinct ? 'many ' : ''}different text values written into it. '
            'A value written into SQL text is read as SQL: text from a user can change the query (SQL injection). '
            'An argument is never read as SQL, and SQLite reuses the prepared statement.',
        fix: 'Put ? where each value goes and pass the values as arguments.',
        code: filter
            ? "FluentFilter('\"column\" = ?', [value]) // the filter helpers pass arguments too: FluentFilter.eq('column', value)"
            : "FluentDb.${task.action == FluentDbAction.execute ? 'execute' : 'rawQuery'}<$model>('$withArgs', arguments: [$args]);",
      ),
    );
  }
}

final RegExp _nameLike = RegExp(r'^[A-Za-z0-9_.\-]*$');
