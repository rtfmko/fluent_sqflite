// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

import '../../utils/fluent_enum.dart';

/// Settings of one table, declared on its model (`FluentStorable.tableConfig`): how values are stored, plus overrides
/// of the database ([FluentDbConfig]) and global ([FluentConfig]) settings.
///
/// The override fields are `null` by default: the table follows its database, which follows the global settings.
///
/// ```dart
/// @override
/// FluentTableConfig get tableConfig => const FluentTableConfig(trashRetention: Duration(days: 90));
/// ```
class FluentTableConfig {
  /// How `DateTime` values are stored (default [FluentDateTimeFormat.timestamp]: milliseconds since epoch, fast to
  /// compare and index; [FluentDateTimeFormat.timestampMicros] keeps microseconds).
  final FluentDateTimeFormat dateTimeFormat;

  /// Whether enums are stored by name (default `true`, survives reordering the enum) or by index. Reading accepts
  /// both, so switching keeps old rows readable.
  final bool storeEnumsAsNames;

  /// How long soft-deleted rows of this table stay in the trash; `null` follows the database / global setting.
  final Duration? trashRetention;

  /// Whether reference columns of this table's relations get an index; `null` follows the database / global setting.
  final bool? indexReferences;

  /// Whether fields of this model holding stored models become relations without a declaration; `null` follows the
  /// database / global setting.
  final bool? autoRelations;

  /// How this table's full-text index is kept; `null` follows the database / global setting.
  final FluentFullText? fullText;

  /// Columns that identify a row on the server, when they are not the local primary key (e.g. `['server_id']` next to
  /// a local auto-increment `id`). Sync and `watchRemote` match server rows and deletions by them; they should be
  /// unique (`isUnique: true`). `null`: the primary key.
  final List<String>? serverKey;

  /// The column that holds the server's version of a row (a revision number, an ETag, its last change as the server writes it),
  /// for a server that refuses changes made from an old version. Optional: without it, or with a server that does not look at
  /// versions, a push works the same, and the last change to arrive wins.
  ///
  /// A nullable text or number column of the model that only the server sets: rows of a pull and `FluentPushResult.updated`
  /// bring it, saving a model on the device never
  /// sets it. The models of a push carry the version the change was made from
  /// (deletions: `FluentSyncBatch.deletedVersions`); the server answers `FluentPushResult.accepted(conflicts:)` with its row
  /// when it has another one, and the `conflicts` policy of the sync decides.
  final String? serverVersion;

  /// Where the keys of batched `findById` / `findByIds` lookups of this table come from (`fromModels` when the
  /// model's `fromJson` changes the key); `null` follows the database / global setting.
  final FluentBatchKeys? batchKeys;

  /// The size in bytes from which a text / blob value of this table is read in chunks at once, without the failing
  /// first attempt (a table that holds big values); `null` follows the database / global setting.
  final int? bigValueBytes;

  /// Whether changes made while no auto sync runs (between `FluentDb.init` and `FluentDb.autoSync`, or after its `stop`)
  /// are kept for the event routes (`FluentRoute.event`) of this table and handed to them when auto sync starts.
  ///
  /// `null` (the default): yes once an auto sync had an event route for the table. `true`: also before the very first
  /// auto sync on this device, e.g. when the user can work before signing in; the changes stay until an auto sync
  /// starts. `false`: never.
  final bool? queueBeforeSync;

  /// Creates the settings of a table.
  const FluentTableConfig({
    this.dateTimeFormat = FluentDateTimeFormat.timestamp,
    this.storeEnumsAsNames = true,
    this.trashRetention,
    this.indexReferences,
    this.autoRelations,
    this.fullText,
    this.serverKey,
    this.serverVersion,
    this.batchKeys,
    this.bigValueBytes,
    this.queueBeforeSync,
  });
}
