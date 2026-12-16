// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

/// Schema changes and column options: migrations, converters, checks, full-text, reports.
/// Import it next to `package:fluent_sqflite/fluent_sqflite.dart`.
library;

export 'src/internal.dart'
    show
        FluentDbMigration, FluentMigrationPlan, FluentMigrationPlanCallback, MigrationPlanCallback, FluentConverter, FluentJsonConverter,
        FluentEnumConverter, FluentIsoDateTimeConverter, FluentEpochDateTimeConverter, FluentCollation,
        FluentFullText, FluentSchemaChange, FluentSchemaChangeKind, FluentTableSnapshot, FluentSchemaHistoryEntry,
        FluentSchemaReport, FluentArchivedColumn, FluentCheck, FluentDbDataType, FluentDateTimeFormat,
        FluentColumnRemoval;
