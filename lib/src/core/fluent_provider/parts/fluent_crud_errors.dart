// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../fluent_provider.dart';

// Owns the translation of SQLite errors into typed `Fluent*Exception`s with hints.

extension _FluentCrudErrors<T extends FluentStorable> on FluentProvider<T> {
  // ---------------------------------------------------------------------------
  // Errors
  // ---------------------------------------------------------------------------

  /// Turns a SQLite error into a typed exception with a hint ("what → why → how to fix"); not logged here
  /// ([internalExecute] logs it once on its way to the caller).
  FluentException _sqlError(DatabaseException e, StackTrace stackTrace, String operation) {
    // Match SQLite's messages ("... constraint failed"), never the statement text the error also contains.
    final String text = e.toString();
    if (TableHelper.isCorrupt(e)) {
      return FluentQueryException(
        '$operation on "$tableName" failed: the database file is damaged or not a database',
        code: FluentErrorCode.databaseCorrupt,
        hint: 'Restore the file from a backup, or start with an empty database: FluentGroup(resetOnSchemaError: true) recreates it on the next start '
            '(all data in the file is lost then; the library never deletes the file on its own).',
        cause: e,
        stackTrace: stackTrace,
      );
    }
    if (text.contains('Row too big to fit into CursorWindow') || text.contains('SQLiteBlobTooBigException')) {
      return FluentQueryException(
        '$operation on "$tableName" failed: a row is too big to read on Android (rows are read through a 2 MB CursorWindow)',
        code: FluentErrorCode.rowTooBig,
        hint: 'The row was saved, but Android cannot hand it over in one piece. find, findById, findMaps, pluck and relation reads read such rows in chunks; '
            'a raw query, a search or an aggregate with the large column cannot. Use one of those reads, or leave the large column out (SELECT without it), '
            'keep large data (images, files, big JSON) in a file and store its path, or split it over several rows. The save reported it as largeValue.',
        cause: e,
        stackTrace: stackTrace,
      );
    }
    if (e.isReadOnlyError() || text.contains('readonly database')) {
      return FluentQueryException(
        '$operation on "$tableName" failed: the database is read-only',
        code: FluentErrorCode.readOnly,
        hint: 'The group was opened with FluentGroup(readOnly: true), or a write ran on a read connection (rawQuery only '
            'reads: use execute() for statements that change data).',
        cause: e,
        stackTrace: stackTrace,
      );
    }
    if (TableHelper.isTransactionClosed(e)) return FluentTransactionScope.rolledBackError('$operation on "$tableName"', cause: e, stackTrace: stackTrace);
    // Another connection held the file past FluentDbConfig.busyTimeout (or a write inside a started transaction).
    if (fluentIsBusy(e)) return FluentBusyWait.busyError(dbName, e, stackTrace, what: '$operation on "$tableName"');
    if (TableHelper.isDatabaseClosed(e)) {
      return FluentConfigException(
        '$operation on "$tableName" failed: the database is closed',
        code: FluentErrorCode.databaseNotOpen,
        hint: 'The database was closed (FluentDb.close, or the platform closed it) before or while the call ran; nothing of it was written. '
            'Open it again with FluentDb.init / FluentDb.restart before using it.',
        cause: e,
        stackTrace: stackTrace,
      );
    }
    // Constraint errors by SQLite's extended result code (the same on every platform), else by the message text.
    switch (TableHelper.constraintCode(e, text)) {
      case FluentErrorCode.uniqueViolation:
        return FluentConstraintException(
          '$operation on "$tableName" violates a UNIQUE constraint: ${_FluentCrudHelper._constraintDetail(text)}',
          code: FluentErrorCode.uniqueViolation,
          hint: 'Another row already has this value. Load and update that row, or save with conflictOn: [<unique columns>] to update it by those columns.',
          cause: e,
          stackTrace: stackTrace,
        );
      case FluentErrorCode.foreignKeyViolation:
        return FluentConstraintException(
          '$operation on "$tableName" violates a FOREIGN KEY constraint',
          code: FluentErrorCode.foreignKeyViolation,
          hint: 'The referenced row does not exist. Save the referenced model first (or in the same save through a relation).',
          cause: e,
          stackTrace: stackTrace,
        );
      case FluentErrorCode.notNullViolation:
        return FluentConstraintException(
          '$operation on "$tableName" leaves a NOT NULL column empty: ${_FluentCrudHelper._constraintDetail(text)}',
          code: FluentErrorCode.notNullViolation,
          hint: 'Give the field a value in buildJson, or a defaultValue in the column definition.',
          cause: e,
          stackTrace: stackTrace,
        );
      case FluentErrorCode.checkViolation:
        return FluentConstraintException(
          '$operation on "$tableName" violates a CHECK constraint: ${_FluentCrudHelper._constraintDetail(text)}',
          code: FluentErrorCode.checkViolation,
          hint: 'The value is outside the range allowed by the model\'s checks.',
          cause: e,
          stackTrace: stackTrace,
        );
      default:
        break;
    }
    // Names stop at a quote too: the iOS plugin quotes the SQLite text inside its own (`... "no such table: x" UserInfo=...`).
    final String? missing = RegExp(r'no such table: "?([^\s,)"]+)').firstMatch(text)?.group(1);
    if (e.isNoSuchTableError() || missing != null) {
      return FluentQueryException(
        'Table "${missing ?? tableName}" does not exist ($operation on "$tableName")',
        code: FluentErrorCode.noSuchTable,
        hint: missing == null || missing == tableName
            ? 'Register the provider of "$tableName" in FluentDb.init before using it.'
            : 'Check the table name in the SQL; models are stored in the tables of their providers (tableName).',
        cause: e,
        stackTrace: stackTrace,
      );
    }
    final RegExpMatch? m = RegExp(r'no such column: (?:"([^"]+)"|([^\s,)"]+))').firstMatch(text); // iOS wraps the text in quotes
    final String? column = m?.group(1) ?? m?.group(2);
    if (column != null) return _noSuchColumn(operation, column, cause: e, stackTrace: stackTrace);
    final String? json = RegExp(r'no such function: (json\w*)', caseSensitive: false).firstMatch(text)?.group(1);
    if (json != null) {
      return FluentQueryException(
        '$operation on "$tableName" failed: this SQLite has no JSON functions ($json)',
        hint: 'FluentFilter.jsonPath / FluentColumn.json and json_* in raw SQL need SQLite 3.38 or a build with JSON: Android has them from 14. '
            'Keep the value you filter by in its own column, filter in Dart, or bundle a newer SQLite (sqflite_common_ffi with sqlite3).',
        cause: e,
        stackTrace: stackTrace,
      );
    }
    if (TableHelper.isOtherConstraint(e)) {
      return FluentConstraintException(
        '$operation on "$tableName" violates a constraint of the table',
        code: FluentErrorCode.sqlError,
        hint: 'SQLite refused the write because of a constraint the library does not tell apart (a trigger, a collation, a custom check). The SQLite message is the cause.',
        cause: e,
        stackTrace: stackTrace,
      );
    }
    final bool syntax = e.isSyntaxError() || text.contains('syntax error');
    return FluentQueryException(
      '$operation on "$tableName" failed: SQLite rejected the statement',
      hint: syntax
              ? 'Check the SQL (raw filters, rawQuery, execute) against the cause below. A column name that is not a plain identifier '
                    "(a space, a dash, a dot) must be quoted in a FluentFilter and in orderBy: FluentFilter.eq('\"first name\"', value), orderBy: '\"first name\"'."
              : 'Check the SQL (raw filters, rawQuery, execute) against the cause below.',
      cause: e,
      stackTrace: stackTrace,
    );
  }

  /// The error of a statement naming [column], which the table does not have (from SQLite, or found by `_checkNames`
  /// where SQLite would read the name as a string). [stale]: the model declares the column, the table lost it.
  FluentQueryException _noSuchColumn(String operation, String column, {Object? cause, StackTrace? stackTrace, bool stale = false}) => FluentQueryException(
    '$operation on "$tableName" failed: no such column "$column"',
    hint: stale
        ? 'The model declares "$column", but the table no longer has it (dropped outside the library, or an older database file). '
              'Restart the database (FluentDb.restart) so the schema sync adds it back, or remove the field from the model.'
        : 'Use column names of the table (see the model\'s buildJson); a FluentFilter on a typo\'d field fails the same way.',
    cause: cause,
    stackTrace: stackTrace,
  );
}
