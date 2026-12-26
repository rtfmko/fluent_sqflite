// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

/// fluent_sqflite: model-driven SQLite for Flutter — schema from your models, typed queries, relations, soft delete,
/// streams and server sync.
///
/// This is the main import: enough to declare models, open databases, read and write. The rest is imported next to it:
/// `accounts.dart` (several users), `sync.dart` (server sync), `schema.dart` (migrations, converters, column options)
/// and `diagnostics.dart` (logging, issues, tuner, costs). What the library uses internally (engine, registry, schema sync, row mapping, internal
/// extensions and enums) lives in `src/internal.dart` and is hidden here, so it cannot be misused by accident.
library;

export 'src/accounts/accounts.dart'
    hide
        FluentAccountIds, FluentAccountRegistry, FluentMoveConflictsInternals, FluentPendingDelete,
        FluentAccountsConfig, FluentAccount, FluentAccountState, FluentAccountStatus, FluentAccountData,
        FluentStartAccount, FluentStartAccountId, FluentMoveConflicts, FluentMoveReport;
export 'src/core/core.dart'
    hide
        FluentAccountMove, FluentDbInternals, FluentEventCapture, FluentEarlyChanges, FluentFilesInternals, FluentLoadWatch, FluentOnlineGate, FluentParentWaits, FluentPendingWindow, FluentServerRows, fluentEntryWaits, FluentOutboxCore, FluentFullTextSchema,
        FluentLifecycleHooks, FluentSpaceHooks, fluentCallingPackage, FluentProviderInternals, FluentPullStats, FluentPullState, FluentPullDeletes, FluentRelationLink, FluentRelationSaveContext,
        FluentRelationSchema, FluentSchema, FluentSchemaSync, FluentSchemaSyncContext, FluentSyncCore,
        buildFluentRelationGraph, ensureFluentSchemaTables, fluentLazyTrash, fluentLazyWithTrash,
        fluentMigrateRelations, fluentAdoptLegacyNames, fluentAdoptLegacyTypeValues, fluentSchemaUpToDate, checkFluentTimeUnits, checkFluentConvertedReferences, fluentMicrosecondColumnsOf, FluentSchemaState, readFluentSchemaState,
        fluentSchemaHistoryTable, fluentSchemaTable, readFluentSchemaHistory, readFluentSchemaSnapshots,
        writeFluentSchemaHistory, FluentAccountDb;
export 'src/exceptions/exceptions.dart';
export 'src/interfaces/interfaces.dart' hide FluentStorableInternals, fluentSameKeyValue;
export 'src/models/models.dart'
    hide
        FluentAccountDatabase, FluentGroupInternals, FluentDbColumnRules, fluentIsoText, fluentSqlLiteral,
        FluentValueKind, FluentUpdateOperation, FluentRedactedError, FluentAccountGroup, FluentDiagnostics,
        FluentLogRecord, FluentIssue, FluentTuning, FluentQueryCost, FluentQueryStats, FluentEngineStats,
        FluentIssueKind, FluentIssueImpact, FluentIssueType, FluentChangeEvent, FluentDbMigration,
        FluentMigrationPlan, FluentMigrationPlanCallback, MigrationPlanCallback, FluentConverter, FluentJsonConverter, FluentEnumConverter,
        FluentIsoDateTimeConverter, FluentEpochDateTimeConverter, FluentCollation, FluentSchemaChange,
        FluentSchemaChangeKind, FluentTableSnapshot, FluentSchemaHistoryEntry, FluentSchemaReport,
        FluentArchivedColumn, FluentCheck, FluentColumnRemoval, FluentSyncBatch, FluentUpload, FluentPushResult, FluentRejectedChange, FluentPullRequest,
        FluentPullResult, FluentConflictPolicy, FluentSyncResult, FluentSyncState, FluentSyncStatus,
        FluentCancelToken, FluentRemoteEvent, FluentRemoteRequest, FluentRemoteResponse;
export 'src/relations/relations.dart';
export 'src/single/single.dart';
export 'src/soft_delete/soft_delete.dart';
export 'src/sync/sync.dart'
    hide
        FluentAndroidProcesses, FluentIosProcesses, FluentProcessPlatform, FluentSyncProcess,
        FluentEventRoute, FluentStateRoute, FluentManualClaim, FluentSyncEngine, FluentSyncableInternals, FluentThrottledResult, FluentBackgroundLink, FluentWorkerWatch, fluentOutboxEntryDb,
        fluentReachabilityChanges, liveNotStored, FluentSyncRunner, FluentSyncSkip, FluentOutboxKind, FluentDrainReport, FluentTableMode,
        FluentSyncSetup, FluentRoute, FluentSend, FluentSendResult, FluentSendOutcome, FluentAutoSync,
        FluentAutoSyncStatus, FluentSyncProgress, FluentSyncError, FluentOutboxEntry, FluentOutboxStatus,
        FluentAfterSignOut, FluentReachability, FluentSyncStats, FluentRouteStats, FluentSyncRunReport,
        FluentSyncAttempt, FluentHttpResponse, FluentWindow, FluentRunRetention;
export 'src/timestamps/timestamps.dart';
// Extensions the library uses itself stay internal: they would add members to String, Map, DateTime in user code.
export 'src/utils/utils.dart'
    hide
        fluentSqliteAtLeast, fluentSqliteVersions, fluentSpaceOf,
        ExecutionPolicyUtils, FluentNetworkGate, FluentColorStrings, FluentDateTimeX, FluentDbAction, FluentDbActionX,
        FluentDeferredCondition, FluentFilterArgs, FluentFilterInternals, FluentIdentifier, FluentQuotedColumns,
        FluentQuotedRow, FluentJsonExtension, FluentKeyCondition, FluentListCondition, FluentRelatedCondition,
        FluentRelatedMode, FluentSearchCondition, fluentRetryCanHelp, fluentIsNoAnswer, fluentGotNoAnswer, fluentAskAgainLater, fluentRefusesFile, FluentFileFolder, fluentRetryDelay, fluentMaxRetryDelay,
        fluentValueKey, fluentFilterKey, FluentLogLevel, FluentChangeKind, FluentStatementCounter, FluentFullText, FluentDbDataType,
        FluentDateTimeFormat, FluentSyncStrategy, FluentRemoteDeleteBehavior, FluentRemoteStore, FluentRemotePhase,
        FluentRemoteSource;
