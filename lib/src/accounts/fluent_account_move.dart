// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

import '../interfaces/interfaces.dart';

/// How `FluentDb.moveAccount` settles a row both accounts hold: per model type, a function that returns the row to
/// keep. Models not listed keep the target account's row (the moved one is dropped).
///
/// Both models are read without their relations. The returned model is written over the kept row (its key stays the
/// kept row's) as a local change: timestamps, sync versions and event routes see it like any save.
///
/// ```dart
/// await FluentDb.moveAccount(
///   from: 'guest',
///   to: 'u42',
///   onConflict: FluentMoveConflicts()..on<CartItem>((moved, kept) => kept.copyWith(qty: kept.qty + moved.qty)),
/// );
/// ```
final class FluentMoveConflicts {
  /// Creates an empty set of rules: every conflict keeps the target account's row.
  FluentMoveConflicts();

  final Map<Type, FluentStorable Function(FluentStorable moved, FluentStorable kept)> _merges = {};

  /// Settles conflicts of the model [T]: [merge] receives the moved row and the row the target account already has,
  /// and returns the row to keep. A second call for the same type replaces the first.
  void on<T extends FluentStorable>(T Function(T moved, T kept) merge) => _merges[T] = (moved, kept) => merge(moved as T, kept as T);
}

/// Internal access to [FluentMoveConflicts] (hidden from the public API).
extension FluentMoveConflictsInternals on FluentMoveConflicts {
  /// The model types with a rule.
  Iterable<Type> get types => _merges.keys;

  /// The rule of [type], or `null` (the target account's row is kept).
  FluentStorable Function(FluentStorable moved, FluentStorable kept)? mergeOf(Type type) => _merges[type];
}

/// What `FluentDb.moveAccount` did, summed over the tables of every account group.
final class FluentMoveReport {
  /// Creates a report.
  const FluentMoveReport({this.moved = 0, this.merged = 0, this.kept = 0, this.entries = 0, this.droppedEntries = 0});

  /// Rows added to the target account (with a new key where the key is made by the database).
  final int moved;

  /// Rows both accounts held, written as the [FluentMoveConflicts] rule returned them.
  final int merged;

  /// Rows both accounts held where the target account's row was kept and the moved one dropped.
  final int kept;

  /// Unsent event entries carried over to the target account (sent by its routes).
  final int entries;

  /// Unsent event entries dropped: their row was dropped for the target's row ([kept]), or it is gone and its key was
  /// made by the source database (nothing in the target account to point them to), or their event route is one the
  /// target account does not have (decided while the sync engine runs; without it the entries are carried over).
  final int droppedEntries;

  /// This report plus [other].
  FluentMoveReport operator +(FluentMoveReport other) => FluentMoveReport(
    moved: moved + other.moved,
    merged: merged + other.merged,
    kept: kept + other.kept,
    entries: entries + other.entries,
    droppedEntries: droppedEntries + other.droppedEntries,
  );

  @override
  String toString() => 'FluentMoveReport(moved: $moved, merged: $merged, kept: $kept, entries: $entries, droppedEntries: $droppedEntries)';
}
