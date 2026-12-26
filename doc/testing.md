# Testing

The `fluent_sqflite_test` package runs your database code in plain `flutter test` on the Dart VM — no device or
emulator — and gives tests what they need: a database per test, a clock you can move, a way to wait for streams, and
the issues the library raised.

```yaml
dev_dependencies:
  fluent_sqflite_test: ^2.0.0
```

Until the package is on pub.dev, depend on it from the repository (it always matches the library version):

```yaml
dev_dependencies:
  fluent_sqflite_test:
    git:
      url: https://github.com/rtfmko/fluent_sqflite.git
      path: packages/fluent_sqflite_test
```

```dart
import 'package:fluent_sqflite/fluent_sqflite.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  setUpFluentTests(); // SQLite through FFI, a temporary directory, logs off

  late FluentTestDb db;
  late NoteProvider notes;

  setUp(() async {
    notes = NoteProvider();
    db = FluentTestDb();          // in memory: no file, every test starts empty
    await db.open([notes]);
  });

  tearDown(() => db.close());

  test('saves and reads', () async {
    await notes.save(Note(title: 'a'));
    expect((await notes.findAll()).single.title, 'a');
  });
}
```

## On a phone or emulator

The same tests can run on a device with the platform's sqflite and SQLite (Android's SQLite differs from the desktop
one: other version, no FTS5, double-quoted names that are not columns read as text, rows over ~2 MB not readable).
Put them under `integration_test/` of an app and build with `FLUENT_TEST_PLATFORM`:

```bash
flutter test integration_test/my_db_test.dart -d <device> --dart-define=FLUENT_TEST_PLATFORM=true
```

`setUpFluentTests()` then keeps the plugin's database factory (no FFI) and puts the temporary databases under the
app's databases path. The library's own suite runs this way through `tool/device_suite.py` (`example/integration_test/core`).
The stress tests run there too (`stress_test.dart`; `--dart-define=FLUENT_STRESS=<n>` for a bigger scale, the report is
printed); numbers of a phone against the desktop: `doc/device_performance_android.md`.

## FluentTestDb

* `FluentTestDb({name, persistent, failOnWarnings})`; `open(providers, config:, fluentConfig:, ...)` takes the options
  of `FluentGroup` and `FluentDb.init`. One test database is open at a time: opening another closes the first.
* `close()` closes it, removes its file and puts the clock back (`close(keepFile: true)` to inspect the file).
* `persistent: true` stores a file in the temporary directory. Needed for `restart` and for read connections (an
  in-memory database has no read pool).
* `restart(newProviders)` closes and opens the same file again: test a schema change between app versions.

```dart
final FluentTestDb db = FluentTestDb(persistent: true);
await db.open([NoteProviderV1()]);
await notesV1.save(...);
await db.restart([NoteProviderV2()]); // the new schema runs against the old data
```

## Planned migrations

`db.plan(newProviders)` shows what opening the file with newer models would change, without changing it (another open
test database stays open; see
`FluentDb.planMigrations` in [Schema](schema.md)): guard releases against data loss.

```dart
final FluentTestDb db = FluentTestDb(persistent: true);
await db.open([NoteProviderV1()]);
await notesV1.save(...);
final FluentMigrationPlan plan = await db.plan([NoteProviderV2()]);
expect(plan.losesData, isFalse);
expect(plan.warnings, isEmpty);             // no possible rename, no type change of stored values
await db.restart([NoteProviderV2()]);       // then apply it
```

`open` / `restart` also take `onMigrationPlan:`.

## Time

`db.clock` is the time the library sees: timestamps, soft-delete stamps, expiry (`timeToLive`), trash retention,
sync times and `maxAge`. It is the real time until the test moves it. Moving it also runs the maintenance timers
that are due (`trashPurgeInterval`, `optimizeInterval`).

```dart
await notes.delete(note);
db.clock.advance(const Duration(days: 1));
expect(await notes.trash.count(), 1);         // still in the trash
db.clock.advance(const Duration(days: 7));    // past the default trash retention of 7 days:
await db.settle();                            // the trash purge timer runs
expect(await notes.trash.count(), 0);

db.clock.set(DateTime(2026, 1, 1));           // stopped at a fixed moment
```

## Network

`db.network` stands between the library and the callbacks of the app (`send`, `onPush` / `onPull`, `fetch` of
`watchRemote`), so the fake server of a test needs no code for failures:

```dart
db.network.offline();              // a SocketException, the server is not reached
await notes.save(Note(id: 1, text: 'written in a tunnel'));
await sync.syncNow();
expect(await notes.pendingChanges(), 1);
db.network.online();
await sync.syncNow();              // sent
```

`serverDown()`: HTTP 503. `loseAnswers()`: the server does its work, the answer is lost (the library sends the change again
with the same key). `mobileData()` / `wifi()`: the network costs money or not (routes with `sendUnmeteredOnly` hold
their changes on mobile data). `calls: 2` limits each to the next two calls. `reached` / `failed` count the calls. Closing the test
database brings the network back.

## Streams

`await db.settle()` waits until no call is queued or running and no change happened for one frame (watch streams
refresh within a frame). Use it instead of `Future.delayed` after writes a stream should show:

```dart
final List<int> sizes = [];
notes.watch().listen((rows) => sizes.add(rows.length));
await db.settle();
await notes.save(Note(title: 'a'));
await db.settle();
expect(sizes, [0, 1]);
```

## Counting statements

`FluentStatementCounter.install()` (from `fluent_sqflite_test`, also `package:fluent_sqflite/diagnostics.dart`) counts the
SQL statements the library sends, so a test can guard a call against N+1 reads. Install it before `db.open`; it sees the
main connection and the read pool, not connections your own code opens. `count`, `reads`, `writes` and the text of every
statement (`statements`) are kept; `reset()` starts again, `uninstall()` stops.

```dart
final FluentStatementCounter sql = FluentStatementCounter.install();
await db.open([todos]);
sql.reset();
await todos.findById(1);
expect(sql.count, 1);
sql.uninstall();
```

Measure from the second call when the first may pay one-time costs (a size probe, the name check's column read).

## Is every test needed? (audit tools)

The library's own suite has about 4 000 tests. Two audit tools keep it honest:

* `tool/mutation_check.py`: applies one small change to the library code (a flipped condition, a removed `await`, a boundary off by one)
  in a mirror of the checkout, runs the whole suite there and lists the tests that fail. A mutant no test kills is a missing test (or an
  equivalent change); a test that kills nothing in its area and is no regression or guarantee test is a candidate to merge. The working
  tree is never touched. About 2 minutes per mutant. In dev.8: 30 compiling mutants over crud, engine, schema, sync, accounts and
  relations; 18 were killed (by 1 to 155 tests), 12 survived (7 got a test, 5 are equivalent; the last two needed a test seam: `FluentSyncEngine.afterWatchRead` and `FluentDbInternals.countedThroughFile`, both unset in production).
* `tool/mirror_test.sh`: a synced copy of the checkout with its own build folder, so test runs do not fight over `sqlite3.dll`.

* Line coverage per test file (`flutter test --coverage` run once per file, lines of `lib/` compared across files; dev.8): of 280
  files, 158 have no line that no other file covers, 38 of them also kill no mutant and are not a mutation, fuzz, guarantee, regression,
  fix or probe test. Lines are a weak measure here (every file covers about 3 000 lines through the library start), so the list is a
  place to look, not a reason to delete.

Rule of thumb for removing a test: keep regression tests of fixed bugs, guarantee tests (G1..G31), fuzz harnesses and tests of the public
API; a test is a candidate for merging only when it is a plain duplicate, its mutants are killed by another test in the same file, and
nothing names it.

## Issues

`db.issues` holds every issue the library raised since `open` (hints when diagnostics collect them, automatic changes,
warnings, errors); `db.warnings` only warnings and errors. With `FluentTestDb(failOnWarnings: true)`, `close()` fails
the test when there are any. `FluentDiagnostics.none` in `fluentConfig` makes a database fully predictable (no
measuring, no hints, no tuning).

The package resets logging after every test: call `setupLogging` in `setUp` or in the test, not in `setUpAll`.
Library logs are off in tests; `setUpFluentTests(logging: true)` or the `FLUENT_LOG` environment variable turns them on.

### Clean up after every run

After any test, probe or mutation run, clean up everything the run created: mirror copies, temp dirs, build outputs, test databases, worktrees, logs, and on devices/emulators/simulators the installed test apps, pushed files and app data. Do this on every system (Windows, Mac, Android, iOS), also when a run fails. Options: `FLUENT_MIRROR_CLEAN=1 bash tool/mirror_test.sh <name> ...` removes the copy when the run ends (default: it stays as a cache; `tool/fuzz_parallel.sh` sets it to 1 for its slices, logs stay); `python tool/mutation_check.py run <module>` removes `.mirrors/mut` at the end (results in `.mirrors/mutation_results` stay; `clean` removes it by hand); `python tool/device_suite.py --uninstall android <serial> | simulator <udid> | ios <udid>` removes the example app and its data after a device run. A mirror under `.mirrors/` is a cache that can be regenerated: it may stay between runs of one session, but not after the session (mirrors held more than 200 GB once).
