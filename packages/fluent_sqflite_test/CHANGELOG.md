## 2.0.0-dev.9

* Added: `FluentTestDb.network` (`FluentTestNetwork`): `offline()`, `serverDown()`, `loseAnswers()`, `online()`, `mobileData()`, `wifi()` for the callbacks of sync and `watchRemote`.
* Added: `FluentTestDb.close` of a persistent database deletes the files kept with `keepFile` too.

## 2.0.0-dev.8.2

* Version aligned with `fluent_sqflite` 2.0.0-dev.8.2.
* `FluentTestDb.open` / `restart` return once the read pool is open (the library opens it behind `init` now).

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
