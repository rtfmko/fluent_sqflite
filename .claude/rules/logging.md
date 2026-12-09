---
paths:
  - "lib/src/core/fluent_log/**"
  - "lib/src/core/fluent_analyzer/**"
  - "lib/src/core/fluent_tuner/**"
  - "lib/src/exceptions/**"
  - "lib/src/models/fluent_issue.dart"
  - "test/log/**"
  - "test/analyzer/**"
  - "test/tuner/**"
  - "doc/ai/issues.md"
---

# Logging, issues, analyzer and tuner

- Logging (`core/fluent_log/fluent_log.dart`, configured via `FluentDb.setupLogging`): every error is logged **once**.
  Throw with `throw FluentLog.raise(e, tag: ...)`; inside a provider call it defers to
  `FluentProvider.internalExecute`, which maps `DatabaseException` → typed (`_sqlError`) and logs (`FluentLog.report`,
  skipped for merged batches, which re-run call by call). Errors the caller receives → warning; failures nobody
  receives (background, maintenance, timers) → `FluentLog.report` (error level). Recoverable misconfig → a warning
  `FluentIssue` (`FluentLog.issue`) with a hint.
  Everything that is not an exception to the caller is a `FluentIssue` (`models/fluent_issue.dart`): kind
  (`FluentIssueKind`, decides the type hint / autoFix / warning / error), title, details, fix (required), code, key
  `<kind>:<db>:<table>:<subject>`. Report with `FluentLog.issue(kind, message, hint: ...)` or `FluentLog.publish(issue)`;
  never `print` / free-text warnings. Hints and warnings once per run, autoFix and errors every time; muted by
  `setupLogging(mute:)`; hints only while `FluentAnalyzer().collects(db)` (`FluentDiagnostics`). A new kind gets a doc
  comment and a row in `doc/ai/issues.md` (generated table; `docs_test` checks it). Wrong calls / settings never throw
  when a safe fallback exists: fall back and report. Any automatic change at run time is an `autoFix` issue.
  Usage / engine / plan hints live in `core/fluent_analyzer/` (`FluentAnalyzer`, engine hooks
  `onDispatch` / `onEnqueue` / `onStart` / `onDone` / `onFinish`): observe only, never change scheduling; thresholds are
  its constants (the only hint thresholds; reads judged by their average over `minSamples` runs); `EXPLAIN` only when
  `canExplain` (not in release). The tuner (`core/fluent_tuner/`, `FluentTuning` levers, each switchable) acts only
  through the queue or on idle databases, reports `tuned` and takes back what fails or does not help (`tuningReverted`);
  a new lever gets its own `FluentTuning` switch. SQL arguments and
  database paths never appear in messages unless `FluentLog.showSqlArguments`; error texts go through `FluentLog.redact`.

