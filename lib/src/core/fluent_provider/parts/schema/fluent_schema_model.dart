// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../../fluent_provider.dart';

// Owns what schema sync compares: the rename plan, the table as it is on disk and as the model wants it.

/// The renames of one sync (see `_renames`).
class _RenamePlan {
  _RenamePlan(this.renames, this.displaced, this.cycles, this.swaps);

  /// New name → live column it is renamed from, in running order.
  final Map<String, String> renames;

  /// Live columns whose name a rename takes: archived before the rename.
  final Set<String> displaced;

  /// Names that are exchanged, each list one cycle (run through a temporary name).
  final List<List<String>> cycles;

  /// The exchanges of this sync (new name → old name), recorded in the snapshot.
  final Map<String, String> swaps;
}

class _DiskColumn {
  _DiskColumn(this.name, this.type, this.pk, {this.notNull = false, this.defaultValue});

  final String name;
  final String type;
  final int pk;

  /// `PRAGMA table_info.notnull`.
  final bool notNull;

  /// `PRAGMA table_info.dflt_value` (the SQL text of the default), `null` without one.
  final String? defaultValue;
}

/// A `CREATE TABLE` statement split into its column definitions (name → definition with the quoted name) and its
/// table constraints, as SQLite keeps it in `sqlite_master.sql`.
class _DiskTable {
  _DiskTable(this.columns, this.constraints, {required this.withoutRowId});

  /// Parses [sql]; an empty result when it cannot be read (the caller then falls back to `PRAGMA table_info`).
  factory _DiskTable.parse(String? sql) {
    final Map<String, String> columns = {};
    final List<String> constraints = [];
    if (sql == null) return _DiskTable(columns, constraints, withoutRowId: false);
    final int open = sql.indexOf('(');
    final int close = sql.lastIndexOf(')');
    if (open < 0 || close <= open) return _DiskTable(columns, constraints, withoutRowId: false);
    final bool withoutRowId = RegExp(r'WITHOUT\s+ROWID\s*;?\s*$', caseSensitive: false).hasMatch(sql.substring(close + 1));
    for (final String part in _splitTopLevel(sql.substring(open + 1, close))) {
      final String text = part.trim();
      if (text.isEmpty) continue;
      final (String name, String rest, bool quoted) = _leadingName(text);
      if (!quoted && const {'CONSTRAINT', 'PRIMARY', 'UNIQUE', 'CHECK', 'FOREIGN'}.contains(name.toUpperCase())) {
        constraints.add(text.replaceAll(RegExp(r'\s+'), ' '));
        continue;
      }
      columns[name] = rest.isEmpty ? name.quotedIdentifier : '${name.quotedIdentifier} ${rest.replaceAll(RegExp(r'\s+'), ' ')}';
    }
    return _DiskTable(columns, constraints, withoutRowId: withoutRowId);
  }

  final Map<String, String> columns;
  final List<String> constraints;
  final bool withoutRowId;

  /// Splits at the commas outside parentheses and quotes.
  static List<String> _splitTopLevel(String body) {
    final List<String> parts = [];
    final StringBuffer current = StringBuffer();
    int depth = 0;
    String? quote;
    for (int i = 0; i < body.length; i++) {
      final String ch = body[i];
      if (quote != null) {
        current.write(ch);
        if (ch == quote) quote = null; // a doubled quote reopens on the next character
        continue;
      }
      if (ch == "'" || ch == '"' || ch == '`') {
        quote = ch;
      } else if (ch == '[') {
        quote = ']';
      } else if (ch == '(') {
        depth++;
      } else if (ch == ')') {
        depth--;
      } else if (ch == ',' && depth == 0) {
        parts.add(current.toString());
        current.clear();
        continue;
      }
      current.write(ch);
    }
    parts.add(current.toString());
    return parts;
  }

  /// The leading identifier of a definition (unquoted), the rest, and whether it was quoted.
  static (String, String, bool) _leadingName(String text) {
    final String first = text[0];
    final String? end = switch (first) {
      '"' => '"',
      '`' => '`',
      '[' => ']',
      _ => null,
    };
    if (end != null) {
      final StringBuffer name = StringBuffer();
      int i = 1;
      while (i < text.length) {
        if (text[i] == end) {
          if (end != ']' && i + 1 < text.length && text[i + 1] == end) {
            name.write(end);
            i += 2;
            continue;
          }
          break;
        }
        name.write(text[i]);
        i++;
      }
      return (name.toString(), text.substring(i + 1 < text.length ? i + 1 : text.length).trim(), true);
    }
    final int space = text.indexOf(RegExp(r'\s'));
    return space < 0 ? (text, '', false) : (text.substring(0, space), text.substring(space + 1).trim(), false);
  }
}

/// Compares column definitions / constraints as SQLite reads them: case and spacing do not matter outside literals.
String _canonicalSql(String sql) {
  final StringBuffer out = StringBuffer();
  bool inText = false;
  for (final String part in sql.split("'")) {
    out.write(inText ? "'$part'" : part.toUpperCase().replaceAll('"', '').replaceAll(RegExp(r'\s+'), ' ').replaceAll(RegExp(r'\s*([(),])\s*'), r'$1'));
    inText = !inText;
  }
  return out.toString().trim();
}

/// A column definition without its `DEFAULT` clause (to compare a pending NOT NULL column that got a default).
String _withoutDefault(String definition) =>
    definition.replaceAll(RegExp(r"\s+DEFAULT\s+('(?:[^']|'')*'|\((?:[^()]|\([^()]*\))*\)|[^\s]+)", caseSensitive: false), '');

class _DesiredSchema {
  _DesiredSchema(this.columns, this.definitions, this.key, this.checks, this.withoutRowId, this.indexes);

  final List<FluentDbColumn> columns;
  final Map<String, String> definitions;
  final List<String> key;
  final List<String> checks;
  final bool withoutRowId;
  final Map<String, FluentIndex> indexes;
}
