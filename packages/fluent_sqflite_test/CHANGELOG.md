## 2.0.0-dev.5.2

* `FluentTestDb.issues` collects only the issues of its own database (and global ones), not those of other
  databases.
* `close()` puts back only its own clock: a clock of another test database moved later stays in place.

## 2.0.0-dev.5.1

* `--dart-define=FLUENT_TEST_PLATFORM=true`: the tests run on a device with the platform's sqflite (no FFI), the
  temporary databases under the app's databases path.

## 2.0.0-dev.1

* First version: `setUpFluentTests`, `FluentTestDb` (in memory or persistent, `restart`, `settle`, `issues`,
  `failOnWarnings`), `FluentTestClock`.
