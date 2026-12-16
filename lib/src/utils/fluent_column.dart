// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

import '../exceptions/exceptions.dart';
import 'fluent_filter.dart';
import 'fluent_identifier.dart';

/// One column of a model, declared once on the model and used instead of its name in filters and ordering. The value
/// type [V] is checked by the compiler; every operator builds the same [FluentFilter] as its static twin.
///
/// ```dart
/// class Note extends FluentStorable {
///   static const FluentColumn<bool> done = FluentColumn('done');
///   static const FluentColumn<String> title = FluentColumn('title');
///   static const FluentColumn<DateTime> createdAt = FluentColumn('created_at');
///   // ...
/// }
///
/// await notes.find(where: Note.done.eq(false).and(Note.title.contains('milk')), orderBy: Note.createdAt.desc);
/// ```
///
/// [name] is the column (the key `buildJson` writes). A name the table does not have fails when the query runs.
class FluentColumn<V> {
  /// The column [name].
  const FluentColumn(this.name);

  /// The column name, or the SQL of a value inside a JSON column ([json]).
  final String name;

  /// Equals [value]; `null` matches rows without a value. [ignoreCase] ignores the case of ASCII letters.
  FluentFilter eq(V value, {bool ignoreCase = false}) => FluentFilter.eq(name, value, ignoreCase: ignoreCase);

  /// Differs from [value] (rows without a value do not match, unless [value] is `null`).
  FluentFilter notEq(V value, {bool ignoreCase = false}) => FluentFilter.notEq(name, value, ignoreCase: ignoreCase);

  /// Greater than [value].
  FluentFilter gt(V value) => FluentFilter.gt(name, _required(value, 'gt'));

  /// Greater than or equal to [value].
  FluentFilter gte(V value) => FluentFilter.gte(name, _required(value, 'gte'));

  /// Less than [value].
  FluentFilter lt(V value) => FluentFilter.lt(name, _required(value, 'lt'));

  /// Less than or equal to [value].
  FluentFilter lte(V value) => FluentFilter.lte(name, _required(value, 'lte'));

  /// Between [start] and [end], both included.
  FluentFilter between(V start, V end) => FluentFilter.between(name, _required(start, 'between'), _required(end, 'between'));

  /// One of [values] (none for an empty list).
  FluentFilter inList(Iterable<V> values) => FluentFilter.inList(name, [for (final V v in values) _required(v, 'inList')]);

  /// None of [values] (every row for an empty list).
  FluentFilter notInList(Iterable<V> values) => FluentFilter.notInList(name, [for (final V v in values) _required(v, 'notInList')]);

  /// Has no value.
  FluentFilter isNull() => FluentFilter.isNull(name);

  /// Has a value.
  FluentFilter isNotNull() => FluentFilter.isNotNull(name);

  /// Equals the column [other] of the same row.
  FluentFilter eqColumn(FluentColumn<V> other) => FluentFilter.compareColumns(name, '=', other.name);

  /// Differs from the column [other] of the same row.
  FluentFilter notEqColumn(FluentColumn<V> other) => FluentFilter.compareColumns(name, '!=', other.name);

  /// Greater than the column [other] of the same row.
  FluentFilter gtColumn(FluentColumn<V> other) => FluentFilter.compareColumns(name, '>', other.name);

  /// Greater than or equal to the column [other] of the same row.
  FluentFilter gteColumn(FluentColumn<V> other) => FluentFilter.compareColumns(name, '>=', other.name);

  /// Less than the column [other] of the same row.
  FluentFilter ltColumn(FluentColumn<V> other) => FluentFilter.compareColumns(name, '<', other.name);

  /// Less than or equal to the column [other] of the same row.
  FluentFilter lteColumn(FluentColumn<V> other) => FluentFilter.compareColumns(name, '<=', other.name);

  /// The value at [path] inside this JSON column (`'address.city'`, `'tags[0]'`), usable in every condition (not in
  /// ordering). See [FluentFilter.jsonPath].
  FluentColumn<R> json<R>(String path) => FluentColumn<R>(FluentFilter.jsonPath(name, path));

  /// Ascending order by this column.
  FluentOrder get asc => FluentOrder.asc(name);

  /// Descending order by this column.
  FluentOrder get desc => FluentOrder.desc(name);

  Object _required(V value, String operator) {
    if (value != null) return value;
    throw FluentArgumentException('value', '$operator of column "$name" needs a value, got null', hint: 'Use isNull() / isNotNull() for rows without a value.');
  }

  @override
  String toString() => 'FluentColumn($name)';
}

/// The text conditions of a [FluentColumn] of strings.
extension FluentTextColumn on FluentColumn<String?> {
  /// A `LIKE` pattern (`%` and `_` are wildcards). See [FluentFilter.like].
  FluentFilter like(String pattern) => FluentFilter.like(name, pattern);

  /// Contains [text] (ignores the case of ASCII letters). See [FluentFilter.contains].
  FluentFilter contains(String text) => FluentFilter.contains(name, text);

  /// Starts with [text] (ignores the case of ASCII letters).
  FluentFilter startsWith(String text) => FluentFilter.startsWith(name, text);

  /// Ends with [text] (ignores the case of ASCII letters).
  FluentFilter endsWith(String text) => FluentFilter.endsWith(name, text);
}

/// An `orderBy` built from column names, accepted wherever `orderBy:` takes a string.
///
/// ```dart
/// await notes.find(orderBy: Note.createdAt.desc.then(Note.title.asc));
/// ```
extension type const FluentOrder._(String sql) implements String {
  /// Ascending by [column].
  FluentOrder.asc(String column) : this._('${column.quotedIfPlain} ASC');

  /// Descending by [column].
  FluentOrder.desc(String column) : this._('${column.quotedIfPlain} DESC');

  /// This order, rows that are equal in it ordered by [next].
  FluentOrder then(FluentOrder next) => FluentOrder._('$sql, ${next.sql}');
}
