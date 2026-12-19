---
paths:
  - "**/schema/**"
  - "lib/src/core/fluent_db/**"
  - "test/provider/schema/**"
---

# Schema sync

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
