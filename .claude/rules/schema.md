---
paths:
  - "**/schema/**"
  - "lib/src/core/fluent_db/**"
  - "test/provider/schema/**"
---

# Schema sync

- Files: every path of a group's file comes from `FluentLifecycleHooks.databasePath` (a relative `directory` lies under the
  databases folder; `dart:io` would take it from the process folder). Every open goes through
  `FluentLifecycleHooks.openConnection`: on Android it checks the file read-only first (`fullFileCheck`), since a
  writable connection deletes a damaged file, and keeps that connection open meanwhile, so Android cannot switch a WAL file
  to `truncate`. Android's own connection pool (`androidWalEnabled`) stays off: connection state (`foreign_keys`, TEMP
  tables) set outside a transaction would be missing on its other connections. `_recreateFixes` lists the causes `resetOnSchemaError` may delete a file for; an unknown cause
  keeps it.

- Schema: `parts/schema/fluent_schema_sync.dart` (`syncTable`; apply / rebuild / model in `fluent_schema_{apply,rebuild,model}.dart`) compares the model with the snapshot in
  `__fluent_schema` and applies only the difference; history goes to `__fluent_schema_history`. FluentDb runs it
  per group in one transaction with foreign keys off (`_runSchemaTransaction`). Never drop user data implicitly:
  removed columns are archived unless the group / a `dropColumns` step says otherwise; rows a rebuilt table rejects
  (CHECK / UNIQUE) go to `__fluent_rejected_<table>_r<rev>` (`_copyRows`). Start: `fluentSchemaUpToDate` skips the
  whole sync when every table's `fingerprint` (`_fingerprint`: definitions, steps, link statements, relation storage,
  settings) matches — anything a full sync reads must be part of the fingerprint. Every change is a typed
  `FluentSchemaChange` collected in `ctx.changes` (history stores the descriptions); `planMigrations` /
  `onMigrationPlan` run the same `_syncTables` in a rolled-back transaction with issues captured
  (`FluentLog.captureIssues`), so a new change kind needs no separate planning code. The snapshot also keeps a hash of
  the table's `sqlite_master.sql` (`tableSql`), so DDL from outside takes the full sync. A column kept in place
  (`RENAME COLUMN` archive) must have no rules (`REFERENCES`, `UNIQUE`, `CHECK`, key): rules on archives act on data.
- Time units: a stored number does not say whether it is ms or µs, so the snapshot's `microsecondColumns` does (first key of its
  JSON, readable from a cut text; `true` = declared `DateTime`, `false` = only rows with a type tag). The library never
  converts times (`parts/schema/fluent_time_units.dart`): `_refuseOtherUnit` stops the sync before the first change, unless a pending
  step names the unit of the model (`FluentDbMigration.dateTimeFormat`); after the steps the units are checked again. The snapshot must
  always say what a column really holds: code that moves or copies a column must carry its unit, and a fill (backfill, default) never goes
  into a column that waits for its step. What a converter stores is unknown. `checkFluentConvertedReferences` refuses a step that converts a
  key without its references. Read-only files are checked by `checkFluentTimeUnits`.
