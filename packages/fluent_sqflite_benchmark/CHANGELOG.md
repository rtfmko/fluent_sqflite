## 2.0.0-dev.8.2

* Version aligned with `fluent_sqflite` 2.0.0-dev.8.2 (no changes).

## 2.0.0-dev.5.2

* Version aligned with `fluent_sqflite` 2.0.0-dev.5.2 (no changes).

## 2.0.0-dev.5.1

* `FluentStatementCounter` keeps the plugin's error wrapping: on a device a SQL error stays a `DatabaseException`
  (it was a raw `PlatformException`).

## 2.0.0-dev.1

* First version as its own package (was `package:fluent_sqflite/benchmark.dart`): `FluentBenchmark.run`.
* `FluentBenchmark.runScenarios`: queue, save, relation-load and delete scenarios with `FluentBenchmarkReport` / `FluentBenchmarkResult` (median, statements, engine counters), `compareTo` a baseline and an N+1 check.
