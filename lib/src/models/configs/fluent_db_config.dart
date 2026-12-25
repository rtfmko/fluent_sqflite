// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

import 'package:meta/meta.dart' show internal;
import '../../utils/fluent_enum.dart';
import 'fluent_cache_size.dart';
import 'fluent_diagnostics.dart';

/// Settings of one database (`FluentGroup.config`): SQLite pragmas, plus overrides of the global [FluentConfig].
///
/// The override fields ([readConnections], [trashRetention], [indexReferences], [autoRelations], [fullText],
/// [diagnostics], [batchKeys], [bigValueBytes], [fullFileCheck]) are `null` by default: the database follows `FluentConfig`. A table may override some of them again
/// in its model's `tableConfig`.
///
/// ```dart
/// FluentGroup(dbKey: AppDb.ledger, providerList: [...], config: FluentDbConfig.highIntegrity);
/// FluentGroup(dbKey: AppDb.cache, providerList: [...], config: const FluentDbConfig(trashRetention: Duration(days: 1)));
/// ```
class FluentDbConfig {
  /// Whether SQLite enforces foreign keys (`PRAGMA foreign_keys`, default `true`). Relation deletes rely on them;
  /// without them the library cleans dangling references itself.
  final bool enableForeignKeys;

  /// The journal mode (default [FluentJournalMode.wal]: readers never block the writer, and parallel reads work).
  final FluentJournalMode journalMode;

  /// How strictly writes are flushed to storage (default [FluentSynchronous.normal]). With WAL the file is always intact and
  /// a crash of the app loses nothing, but a device that loses power can lose the last commits. [FluentSynchronous.full]
  /// writes every commit at once: for databases that matter, such as payments; each write takes longer.
  final FluentSynchronous synchronous;

  /// The memory budget of the page cache (default about 10 MB).
  final FluentCacheSize cacheSize;

  /// Keeps temporary tables and indexes of sorting / grouping in memory (`PRAGMA temp_store = MEMORY`, default `true`).
  final bool tempStoreInMemory;

  /// The longest time one call waits for the database file while another connection (a background worker, another
  /// isolate or process) holds it: the open of the database, a transaction (the wait is before it starts, never in
  /// the middle), a statement outside a transaction. `null` (the default) waits as long as it takes, with a
  /// `databaseLocked` warning after 5 s and every 30 s after; a duration is the total wait of one call, after which it
  /// fails with `databaseBusy` (nothing written, try again); `Duration.zero` fails at once. `FluentDb.close`,
  /// `restart`, `deleteDatabases` and closing an account's database stop every waiting call with a
  /// `FluentCancelledException`. A background worker never waits past its run budget (and 3 s when this is `null`):
  /// it gives way to the app.
  final Duration? busyTimeout;

  /// Extra read-only connections of this database (0 or more; more than 4 rarely helps); `null` follows `FluentConfig.readConnections`. Only used
  /// in WAL mode.
  final int? readConnections;

  /// How long soft-deleted rows of this database stay in the trash; `null` follows `FluentConfig.trashRetention`.
  final Duration? trashRetention;

  /// Whether relation reference columns of this database get an index; `null` follows `FluentConfig.indexReferences`.
  final bool? indexReferences;

  /// Whether model fields holding stored models become relations without a declaration; `null` follows
  /// `FluentConfig.autoRelations`.
  final bool? autoRelations;

  /// How full-text indexes of this database are kept; `null` follows `FluentConfig.fullText`.
  final FluentFullText? fullText;

  /// What the library measures, suggests and tunes for this database; `null` follows `FluentConfig.diagnostics`.
  final FluentDiagnostics? diagnostics;

  /// Where the keys of batched `findById` / `findByIds` lookups come from; `null` follows `FluentConfig.batchKeys`.
  final FluentBatchKeys? batchKeys;

  /// The size in bytes from which a value of this database is read in chunks at once; `null` follows
  /// `FluentConfig.bigValueBytes`. A table may override it.
  final int? bigValueBytes;

  /// Android: whether every page of this database's file is checked before it is opened; `null` follows
  /// `FluentConfig.fullFileCheck`.
  final bool? fullFileCheck;

  /// Creates the settings of a database.
  const FluentDbConfig({
    this.enableForeignKeys = true,
    this.journalMode = FluentJournalMode.wal,
    this.synchronous = FluentSynchronous.normal,
    this.cacheSize = FluentCacheSize.defaultSize,
    this.tempStoreInMemory = true,
    this.busyTimeout,
    this.readConnections,
    this.trashRetention,
    this.indexReferences,
    this.autoRelations,
    this.fullText,
    this.diagnostics,
    this.batchKeys,
    this.bigValueBytes,
    this.fullFileCheck,
  });

  /// This config with [busyTimeout] and [readConnections] replaced (the start's fallbacks for values that cannot
  /// work); every other field is kept. Next to the fields, so a new field is copied too.
  @internal
  FluentDbConfig withLimits({required Duration? busyTimeout, required int? readConnections}) => FluentDbConfig(
    enableForeignKeys: enableForeignKeys,
    journalMode: journalMode,
    synchronous: synchronous,
    cacheSize: cacheSize,
    tempStoreInMemory: tempStoreInMemory,
    busyTimeout: busyTimeout,
    readConnections: readConnections,
    trashRetention: trashRetention,
    indexReferences: indexReferences,
    autoRelations: autoRelations,
    fullText: fullText,
    diagnostics: diagnostics,
    batchKeys: batchKeys,
    bigValueBytes: bigValueBytes,
    fullFileCheck: fullFileCheck,
  );

  /// Data safety over speed, for records that must survive a crash or a power loss (payments, ledgers): rollback
  /// journal and `synchronous = FULL`. Reads run one at a time (no WAL).
  static const FluentDbConfig highIntegrity = FluentDbConfig(journalMode: FluentJournalMode.delete, synchronous: FluentSynchronous.full, tempStoreInMemory: false);

  @override
  String toString() => 'FluentDbConfig{journal: ${journalMode.name}, sync: ${synchronous.name}, cache: $cacheSize'
      '${enableForeignKeys ? '' : ', fk: off'}${readConnections == null ? '' : ', readConnections: $readConnections'}}';
}
