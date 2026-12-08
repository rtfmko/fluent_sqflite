## 2.0.0-dev.5.1

* `--dart-define=FLUENT_TEST_PLATFORM=true`: the tests run on a device with the platform's sqflite (no FFI), the
  temporary databases under the app's databases path.

## 2.0.0-dev.1

* First version: `setUpFluentTests`, `FluentTestDb` (in memory or persistent, `restart`, `settle`, `issues`,
  `failOnWarnings`), `FluentTestClock`.
