// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

import '../interfaces/interfaces.dart';

/// Stable identifiers of fluent_sqflite errors ([FluentException.code]).
///
/// Use them to react to a specific error or to show a localized message; the English [FluentException.message]
/// is meant for developers and may change between versions.
enum FluentErrorCode {
  /// The database (or a provider) was used before `FluentDb.init` finished.
  notInitialized,

  /// A database name contains characters other than letters, digits and `_`.
  invalidDatabaseName,

  /// The file of a read-only group (`FluentGroup.readOnly`) does not exist.
  databaseNotFound,

  /// A `FluentSpace` of this name was made before in this run of the app (a name is taken until the next start).
  spaceTaken,

  /// The database file belongs to another space (another package, or the app): it is left as it is.
  foreignDatabase,

  /// A call names a database (`dbKey`) that is not open: never initialized, closed, or deleted without `reopen`.
  databaseNotOpen,

  /// SQLite reports the file as damaged or not a database (`SQLITE_NOTADB` / `SQLITE_CORRUPT`).
  databaseCorrupt,

  /// No provider is registered for the requested model / table.
  providerNotFound,

  /// The model is registered in several database groups and the call did not say which one to use.
  ambiguousProvider,

  /// Any other setup / configuration mistake.
  invalidConfiguration,

  /// The model, its columns or keys contradict each other or the stored schema.
  schemaConflict,

  /// A migration step failed; the schema change was rolled back.
  migrationFailed,

  /// A start was refused and nothing was changed: by `FluentGroup.onMigrationPlan`, or because stored times have another
  /// unit than the model reads (`FluentDbMigration.dateTimeFormat`), or a step that converts them failed.
  migrationRefused,

  /// An argument of a call is not valid.
  invalidArgument,

  /// A key value does not identify a row of the table (wrong columns, null, composite key given as one value).
  invalidKey,

  /// A value cannot be stored in SQLite (unsupported type).
  unsupportedValue,

  /// Another row already has the value of a UNIQUE column / key.
  uniqueViolation,

  /// The referenced row does not exist (FOREIGN KEY).
  foreignKeyViolation,

  /// A NOT NULL column got no value.
  notNullViolation,

  /// A value is outside the range allowed by a CHECK constraint.
  checkViolation,

  /// A write to a database opened read-only.
  readOnly,

  /// The table does not exist in the database.
  noSuchTable,

  /// SQLite rejected the statement (syntax error, unknown column, ...).
  sqlError,

  /// SQLite ended the transaction itself (a statement with `ROLLBACK` conflict handling, a trigger's
  /// `RAISE(ROLLBACK, ...)`): everything the transaction wrote is gone, also when the error was caught inside it.
  transactionRolledBack,

  /// A row is too big to read on this platform: Android reads rows through a 2 MB `CursorWindow`, so a row holding a
  /// value near that size is stored but cannot be read back there.
  rowTooBig,

  /// A relation is declared or used incorrectly.
  invalidRelation,

  /// The provider does not support synchronization (`FluentSyncable` is missing).
  syncNotSupported,

  /// The server answered with an error status.
  apiError,

  /// A synchronization step failed.
  syncFailed,

  /// The file of a row (`keepFile`) is not on the device: nothing at the path given, or its copy is gone. A row that
  /// names it is refused, not sent.
  fileMissing,

  /// An online-only table (`FluentTableMode.onlineOnly`) could not ask the server: a read did not get fresh rows, a write
  /// was not saved.
  offline,

  /// A `syncWithServer` was stopped through its `FluentCancelToken`.
  syncCancelled,

  /// The call came while the databases were closed (`FluentDb.close`), or they were closed before it ran.
  engineClosed,

  /// The call was refused because it would close a wait-for cycle between databases: a transaction holding one
  /// database waits for another one whose transaction (directly or through others) waits for the first (A → B → A).
  deadlock,

  /// A sync read (`syncWithServer`, `watchRemote`) waited longer than `FluentConfig.committedReadTimeout` for a
  /// transaction on the same database and was not run: it never reads uncommitted data, and that transaction may be
  /// waiting for the sync itself. Transient: nothing was lost, a later attempt (`retries`) runs it.
  databaseBusy,

  /// The key of the secrets store (`fluent_sqflite_background`) is gone or is another key: its values cannot be read
  /// any more. Final: the user signs in again and the app writes new secrets (the store makes a new key itself).
  secretsKeyLost,

  /// The key of the secrets store could not be reached for now (a locked phone before its first unlock, a busy key
  /// store, a failing key provider). Transient: nothing was lost, a later call tries again.
  secretsUnavailable,

  /// A call to a table of an account group (`FluentGroup.account`) found no account to run in: nobody is signed in and
  /// the call passed no `account:`.
  noActiveAccount,

  /// A call names an account id that the library does not know (never signed in, or removed).
  unknownAccount,

  /// The account cannot do this now: its files are being deleted (a sign-out or removal in progress).
  accountBusy,

  /// The account a watch was pinned to (`account:`) was deleted (signed out with its data, removed or moved into
  /// another account): the watch ends with this error.
  accountRemoved,

  /// A write into a signed-out account that still sends its changes (retired): it takes reads only.
  accountClosed,

  /// An unexpected internal failure.
  engineError,
}

/// A setup or configuration mistake: not initialized, unknown or ambiguous provider, invalid database name, ...
class FluentConfigException extends FluentException {
  /// Creates a configuration error.
  FluentConfigException(super.message, {super.code = FluentErrorCode.invalidConfiguration, super.hint, super.cause, super.stackTrace});
}

/// The model's schema is inconsistent, or a migration failed.
class FluentSchemaException extends FluentException {
  /// Creates a schema error for [modelName] (and [columnName], when one column is at fault).
  FluentSchemaException(super.message, {this.modelName, this.columnName, super.code = FluentErrorCode.schemaConflict, super.hint, super.cause, super.stackTrace});

  /// The model (or table) at fault.
  final String? modelName;

  /// The column at fault, if one.
  final String? columnName;
}

/// An argument of a call is not valid: unknown columns, a wrong key, a value SQLite cannot store, ...
class FluentArgumentException extends FluentException {
  /// Creates an argument error about [argument].
  FluentArgumentException(this.argument, String details, {super.code = FluentErrorCode.invalidArgument, super.hint, super.cause, super.stackTrace}) : super('Invalid $argument: $details');

  /// The argument (or field) at fault.
  final String argument;
}

/// A write violates a UNIQUE, FOREIGN KEY, NOT NULL or CHECK constraint.
class FluentConstraintException extends FluentException {
  /// Creates a constraint error; [code] says which constraint.
  FluentConstraintException(super.message, {required super.code, super.hint, super.cause, super.stackTrace});
}

/// SQLite rejected a statement: SQL error, missing table, read-only database.
class FluentQueryException extends FluentException {
  /// Creates a query error.
  FluentQueryException(super.message, {super.code = FluentErrorCode.sqlError, super.hint, super.cause, super.stackTrace});
}

/// A relation is declared or used incorrectly.
class FluentRelationException extends FluentException {
  /// Creates a relation error.
  FluentRelationException(super.message, {super.code = FluentErrorCode.invalidRelation, super.hint, super.cause, super.stackTrace});
}

/// Synchronization failed or is not available.
class FluentSyncException extends FluentException {
  /// Creates a sync error; [statusCode] is the HTTP status of a failed API answer.
  FluentSyncException(super.message, {this.statusCode, super.code = FluentErrorCode.syncFailed, super.hint, super.cause, super.stackTrace});

  /// The HTTP status code of the failed API answer, if any.
  final int? statusCode;
}

/// The call was not run: the databases were closed before it ran, or it came after `FluentDb.close`.
class FluentCancelledException extends FluentException {
  /// Creates a cancellation error.
  FluentCancelledException(super.message, {super.code = FluentErrorCode.engineClosed, super.hint, super.cause, super.stackTrace});
}

/// An internal failure of the task engine.
class FluentEngineException extends FluentException {
  /// Creates an engine error.
  FluentEngineException(super.message, {super.code = FluentErrorCode.engineError, super.hint, super.cause, super.stackTrace});
}
