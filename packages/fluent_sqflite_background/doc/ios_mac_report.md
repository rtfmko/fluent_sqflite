# iOS checks on a Mac: report (2026-12-08)

The iOS side of `fluent_sqflite_background` built and checked on the iOS Simulator, following the Mac handoff.
Summary: the plugin builds as a Swift Package with no CocoaPods, the device tests pass (8/8) after a test fix, and the
manual checks pass. Two bugs were found and fixed: in the package, the iOS periodic sync never synced; in the device
test, the `hasKeys` calls made it fail and hang. The simulator refuses BGTask requests, so the BGTaskScheduler launch
was replaced by a background fetch, which runs in the same kind of headless engine.

## Versions

| | |
|---|---|
| macOS | 27.2.1 (Apple silicon) |
| Xcode | 27.2 (27B52), Swift language mode 5 |
| Simulator | iPhone 16e, iOS 27.2 (`7D353258-9B8E-4D62-ADF1-CBFF6663007B`) |
| Flutter | 3.47.9 stable (FVM), Dart 3.13.7, `enable-swift-package-manager: true` |
| Plugins | workmanager 0.10.10, workmanager_apple 0.9.11, sqflite 2.4.6, sqflite_darwin 2.4.6 |

## Step 2: build as a Swift Package: passed

```bash
cd packages/fluent_sqflite_background/example
fvm flutter pub get
timeout 900 fvm flutter build ios --simulator --debug
```

```
Adding Swift Package Manager integration...                         3.1s
Xcode build done.                                           26.2s
✓ Built build/ios/iphonesimulator/Runner.app
```

- `example/ios/Podfile` and `Pods/` were not created.
- `ios/Flutter/ephemeral/Packages/FlutterGeneratedPluginSwiftPackage/Package.swift` lists `fluent_sqflite_background`
  (product `fluent-sqflite-background`), `sqflite_darwin`, `workmanager_apple`, `integration_test` and
  `FlutterFramework` as local Swift Packages. `Package.swift` of the plugin needed no change.
- A clean `xcodebuild ... clean build` (to see the warnings `flutter build` hides): **no warning from
  `FluentSecretsPlugin.swift`**. All Swift warnings come from workmanager_apple 0.9.11 (`taskIdentifier` mutated after
  capture by a sendable closure; an optionality mismatch of `application(_:didFinishLaunchingWithOptions:)`; a
  retroactive `CustomDebugStringConvertible` conformance).
- The privacy manifest is bundled:
  `Runner.app/fluent_sqflite_background_fluent_sqflite_background.bundle/PrivacyInfo.xcprivacy`.

## Step 3: device tests on the simulator: passed after a test fix

```bash
timeout 900 fvm flutter test integration_test/secrets_test.dart -d 7D353258-9B8E-4D62-ADF1-CBFF6663007B
```

First run: failed and hung (killed after 10 min):

```
MissingPluginException(No implementation found for method hasKeys on channel fluent_sqflite_background/secrets)
  ... the platform key works: write, close, read again, rotate, delete [E]
09:48 +0 -1: a background isolate reads what the app wrote ... - did not complete [E]
```

Cause: the test (and the example's probe) called `hasKeys`, which only the Android plugin has; the library itself
asks `hasKeys` only on Android (`PlatformKeyProvider.hadKeys`). A probe confirmed how an unimplemented method behaves
on iOS:

```
PROBE directory main=ok background=ok String
PROBE hasKeys main=threw MissingPluginException background=TIMEOUT
```

From a background isolate (`BackgroundIsolateBinaryMessenger`), a method the iOS plugin does not implement never
answers, which is why the run hung instead of failing. The library never calls an unimplemented method on iOS, so this
does not reach users; the test now has a limit so it can never hang again.

Fix (test and example only, no native change): a `_hasKeys()` helper asks `hasKeys` on Android and `readKey != null`
(the Keychain item) on iOS; `Isolate.run` calls get `.timeout(30 s)`; the rotate check now expects one key on both
platforms (Android one alias, iOS one Keychain item), and the `deleteStore` check runs on iOS too.

Second run: **8/8 passed**:

```
00:00 +1: a background isolate reads what the app wrote with the same platform key and makes none
00:00 +2: a background isolate before the app ever opened the store reads null and makes no key
00:00 +3: a sign-out during a refresh drops the fetched token
00:00 +4: a key store wiped (a reinstall) is a lost key: the app makes a new one and goes on
00:00 +5: iOS: storeKey never replaces a Keychain key that is there (a read that missed it must not lose it)
00:00 +6: iOS: the store directory is the platform one and survives a second lookup
00:00 +7: Android: a store file lost while its platform key stays is reported
00:00 +8: All tests passed!
```

The new `storeKey` test passes: a second `storeKey` answers `unavailable` and the first key stays.

## Step 4: manual checks of the Swift code

1. **Backup exclusion: passed.** After a run of the app:
   ```
   $ xattr -l ".../Library/Application Support/fluent_secrets"
   com.apple.metadata:com_apple_backup_excludeItem: com.apple.MobileBackup
   ```
   The directory holds `fluent_secrets.db` (+ `-wal`, `-shm`). The protection class
   `completeUntilFirstUserAuthentication` is set by the code when the directory is made; the simulator does not
   enforce file protection, so it was not checked.
2. **Keychain item attributes: passed.** Kept as a test: `example/ios/RunnerTests/RunnerTests.swift`,
   `testSecretsKeychainItemAttributes` (queries the item with `kSecReturnAttributes` and `kSecAttrSynchronizableAny`;
   skipped when the app has not made a key yet).
   ```bash
   cd example/ios && xcodebuild test -workspace Runner.xcworkspace -scheme Runner -sdk iphonesimulator \
     -destination 'id=<simulator id>' -only-testing:RunnerTests
   ```
   `Test case 'RunnerTests.testSecretsKeychainItemAttributes()' passed`: one item, `kSecAttrAccessible` =
   `AfterFirstUnlockThisDeviceOnly` (`cku`), not synchronizable. Note: `xcodebuild test` ran it on a clone of the
   simulator and shut the original down afterwards (it was booted again).
3. **Reinstall: passed.** Token before: `device-1796739151952`. `xcrun simctl uninstall`, then install and run again:
   state `ready`, a new token `device-1796739586321` (the store started empty, the old file went with the app), no
   crash; the Keychain item survived (`keysBefore=true` in the probe). No `secretsKeyLost` issue was expected (iOS has
   no "had keys" check); the example does not show issues, so their absence was not checked in a log.
4. **Locked phone: skipped.** The simulator cannot lock the Keychain, so `errSecInteractionNotAllowed` → `locked` was
   not checked.

## Step 5: a real background task: partly (BGTask refused by the simulator, background fetch passed)

Example set up following the workmanager iOS quickstart:
- `Info.plist`: `UIBackgroundModes` `fetch` + `processing`; `BGTaskSchedulerPermittedIdentifiers`
  `fluent_sqflite.sync.periodic` and `fluent_secrets.probe.periodic`.
- `AppDelegate.swift`: `WorkmanagerPlugin.setPluginRegistrantCallback` (registers the generated plugins in a
  background engine) and `WorkmanagerPlugin.registerPeriodicTask(withIdentifier:earliestBeginInSeconds:)` for both
  identifiers (`earliestBeginInSeconds` takes an `NSNumber`).
- `lib/main.dart`: schedules `FluentBackgroundSync.schedule()` and a periodic probe
  (`fluent_secrets.probe.periodic`); the dispatcher runs the probe and the package's sync (details below).

**Which identifier iOS needs (workmanager_apple 0.9.11, read in its sources):**
- `registerPeriodicTask` submits a `BGAppRefreshTaskRequest` whose identifier is the **unique name**
  (`fluent_sqflite.sync.periodic`), and the run reaches Dart under that name, **not** the task name.
- `registerOneOffTask` (`syncWhenOnline`, `fluent_sqflite.sync.once`) is no BGTask on iOS: it is a
  `beginBackgroundTask` in the running app, run after the delay on a global queue, under the task name
  `fluent_sqflite.sync`. The network constraint is ignored, and it does not run once the app is suspended.
- A background fetch runs under `iOSPerformFetch`.

This found **the package bug** (fixed, below): `runTask` synced only `fluent_sqflite.sync` and `iOSPerformFetch`, so
every iOS periodic run went to `otherTasks`.

**BGTaskScheduler on the simulator: refused.** `submit` fails on this simulator:

```
[com.apple.BackgroundTasks:Framework] submitTaskRequest: <BGAppRefreshTaskRequest: fluent_secrets.probe.periodic, ...>
(Runner.debug.dylib) Could not schedule BGAppRefreshTask BGTaskScheduler is not available on this platform.
...
[com.apple.BackgroundTasks:Framework] Simulating launch for task with identifier fluent_secrets.probe.periodic
[com.apple.BackgroundTasks:Framework] No task request with identifier fluent_secrets.probe.periodic has been scheduled
```

So `_simulateLaunchForTaskWithIdentifier` cannot run on a simulator; it needs an iPhone (TODO).

**Background fetch instead: passed.** workmanager handles a fetch through the same `BackgroundWorker` as a BGTask (a
new headless `FlutterEngine` running the callback dispatcher). The example's dispatcher runs the probe on
`iOSPerformFetch` (through `FluentBackgroundSync.runTask`, so in task mode: the store opened lazily, no key made),
then the package's sync. Triggered from lldb with the app in the foreground:

```bash
lldb -b -p <pid> -o 'expression -t 15000000 -l objc -- (void)[(id)[[UIApplication sharedApplication] delegate] application:(id)[UIApplication sharedApplication] performFetchWithCompletionHandler:^(NSUInteger r){}]' -o detach
```

```
flutter: fluent_secrets_probe: task=fluent_secrets.probe ran=2026-12-08T16:29:01.764134 scheduled=null state=ready token=device-1796739586321 keysBefore=true keysAfter=true
flutter: fluent_sqflite.sync: a background sync run started
flutter: fluent_secrets_probe: background run iOSPerformFetch ended ok=true in 74 ms
```

The background engine read the token the app wrote, state `ready`, no key made, and the run ended in 74 ms (iOS
budget 25 s), no crash. Notes from the way there:
- With the app in the background, the simulator suspends it, and lldb expressions were cut off by `SIGSTOP`. A
  `kill -CONT` after that crashed the app in BackBoardServices (`IOHIDEventSystemClientSetDispatchQueue`, SIGTRAP):
  a debugger artefact, not code of this package. The fetch was then started with the app in the foreground; the
  engine and the isolate it runs in are the same as in the background.
- The in-app one-off probe (`Run a probe in 20 s`) also ran: `state=ready`, token read, `keysAfter=true` with no new key.
- workmanager_apple logs `channel sent a message from native to Flutter on a non-platform thread`
  (`backgroundChannelInitialized`) for every delayed one-off task: its `startOneOffTask` runs the task from
  `DispatchQueue.global().asyncAfter`. That is a workmanager_apple bug (not ours); for now it only logs.
- `flutter run` from a non-interactive shell needs `< /dev/null`; launching the debug `Runner.app` straight from the
  simulator (without `flutter run`) showed a white screen.

## Library tests on the simulator

The question was whether the library's own tests (`test/`, 3255 tests, normally on FFI sqflite) can check the core on
iOS without an iPhone. They can: the simulator runs the same `sqflite_darwin` plugin and the same system SQLite
(3.54.0, `DQS=3`, FTS3/4/5) as a phone. What only a phone has (Keychain lock, file protection, real BGTask
scheduling) is in "Not checkable on a simulator".

Method (a throw-away runner, not in the repo): a Flutter iOS app that depends on `fluent_sqflite` and
`fluent_sqflite_test`; a generated `integration_test` imports each test file by `file://` URI, and before each file a
`setUpAll` switches `databaseFactory` to `databaseFactorySqflitePlugin` with a temp databases path. So every
statement goes through the iOS plugin and the iOS SQLite.

Results:
- All files in one app run: 3255 tests, 46 failed; 39 after the test helper fix below.
- 12 of those need files of the repo on the host (`log/diagnostics`, `log/hints_guarantees`,
  `db/schema_upgrade_guarantees`, the golden files of `values_guarantees` / `schema_golden`): not runnable on a device.
- The rest were run again one file per app run (as `flutter test` does). Six files passed alone (`settings`,
  `engine_stats_mutation`, `crud_audit2`, `crud_guarantees`, `reactivity`, `relations_guarantees`): their failures
  came from global state of other files in the same app.

What the failures that are left mean:

| Group | Tests | What it is |
|---|---|---|
| Error text with the plugin's quote | `platform_error_text` (new; the names in `write_rows_mutation` / `errors_logging` now match, their remaining failure is `DQS=3`) | **Library bug, fixed:** table / column names in `_sqlError` took the quote of the iOS error text. Test: `test/provider/crud/platform_error_text_test.dart` (passes on host and iOS). |
| Test helpers without the plugin's error wrapping | `failures_guarantees`, `chaos`, `lazy_savepoints_mutation` | **Test bug, fixed:** `faults.dart` and `query_counter.dart` skipped `wrapDatabaseException`, so errors reached the library as `PlatformException`. `lazy_savepoints_mutation` and `chaos` pass on iOS after it. |
| A failing `ROLLBACK TO` ends the transaction | `failures_guarantees` G1 | **Library bug, fixed:** savepoint rollbacks are sent as `/* savepoint */ ROLLBACK TO x` (sqflite reads only the first word). G1 passes on iOS. |
| `DQS=3`: a misspelt column is a string | `errors_logging`, `crud_audit_probes`, `write_rows_mutation`, `read_api_mutation`, `failures_guarantees` G15, `engine_mutation`, `input_guarantees`, `schema_sync`, `fluent_tuner` | **Library bug, fixed:** the system SQLite (iOS and Android) took the name for a literal, so these calls did not fail. The provider now checks quoted names when the task runs (`_checkNames`); the tuner and the rebuild check the indexes they create. All these tests pass on iOS. |
| NUL in a string | `input_guarantees` G22 | Known limit: sqflite_darwin cuts the string at the NUL. |
| `-wal` file next to a read-only file | `lifecycle_audit_fixes` DB-10 | Known limit: the file's bytes and mtime stay the same. |
| Test assumes the desktop SQLite | `analyzer_detectors` (EXPLAIN with too few arguments is accepted on iOS), `full_text_mutation` (expects no FTS4; iOS has it) | Test environment, not a bug. |

Everything else passed on iOS: CRUD, relations, soft delete, streams, schema sync and migrations, sync engine,
engine scheduling and write groups, transactions and savepoints.

After the fixes, the files of the groups above were run again on the simulator one by one: all pass except
`input_guarantees` G22 (the NUL limit). The new tests `unknown_names_test.dart` and the DQS-simulated index tests
pass there too.

## Files changed

| File | Why |
|---|---|
| `lib/src/fluent_background_sync.dart` | **Fix:** `runTask` also syncs a run named `periodicName` (iOS delivers a periodic run under its BGTask identifier); doc of `periodicName`. |
| `test/fluent_background_sync_test.dart` | Test of the fix: a run named `fluent_sqflite.sync.periodic` on iOS syncs and does not reach `otherTasks` (failed before the fix). |
| `example/integration_test/secrets_test.dart` | `_hasKeys()` (`readKey` on iOS), a 30 s limit on the background isolate runs, key checks after rotate / `deleteStore` on both platforms. |
| `example/lib/main.dart` | Same `_hasKeys()`; a periodic probe (`fluent_secrets.probe.periodic`) and `FluentBackgroundSync.schedule()`; a dispatcher that also runs the probe on a background fetch and logs the run time; how to trigger on a device and on a simulator. |
| `example/ios/Runner/Info.plist` | `UIBackgroundModes` and `BGTaskSchedulerPermittedIdentifiers`. |
| `example/ios/Runner/AppDelegate.swift` | Workmanager registrant callback and periodic task registration. |
| `example/ios/RunnerTests/RunnerTests.swift` | Keychain item attributes test (kept). |
| `example/ios/Runner.xcodeproj/project.pbxproj` | Written by Flutter's SwiftPM integration during the build (local package references `fluent_sqflite_background`, `FlutterFramework`), not by hand. |
| `README.md` (package) | Platform setup: the iOS steps that are easy to miss (identifier = unique name, `syncWhenOnline` is no BGTask, the simulator refuses BGTasks). |
| `CHANGELOG.md` (package) | The fix. |
| `FIXED_ISSUES.md`, `TODO.md` (root) | The bugs; iOS items ticked, a new item for the checks that need an iPhone. |
| `lib/src/core/fluent_provider/parts/fluent_crud_helper.dart` (root) | **Fix:** names in SQL error texts stop at a quote (the iOS plugin quotes the SQLite text); a quote before the name is skipped. |
| `test/provider/crud/platform_error_text_test.dart` (root) | Test of that fix with the iOS error text (failed before the fix). |
| `test/helpers/faults.dart`, `test/helpers/query_counter.dart` (root) | Call the inner factory through its `wrapDatabaseException`, so plugin errors arrive as `DatabaseException`. |
| `KNOWN_BUGS.md` (root) | Two known limits found by the library tests on the simulator (the two bugs found are fixed). |
| `fluent_transaction_scope.dart`, `fluent_schema_sync.dart` (root) | **Fix:** savepoint rollbacks through `FluentTransactionScope.rollbackToSql`; app indexes that lost a column in a rebuild are dropped. |
| `parts/fluent_name_check.dart`, `fluent_provider.dart`, `fluent_tuner.dart` (root) | **Fix:** unknown quoted names fail before SQLite sees them; automatic indexes on a constant are dropped. |
| `test/provider/crud/unknown_names_test.dart`, `test/helpers/dqs_factory.dart`, tests in `lazy_savepoints_mutation`, `fluent_tuner`, `schema_sync` (root) | Tests of these fixes (each failed before its fix). |

## Bugs

Fixed (in `FIXED_ISSUES.md`):
1. **iOS periodic sync never synced** (package). Test: `test/fluent_background_sync_test.dart` "iOS: a periodic run
   arrives under its unique name (BGTask identifier) and syncs"; it failed with
   `Expected: empty, Actual: ['fluent_sqflite.sync.periodic']` before the fix.
2. **The iOS device test failed and hung on `hasKeys`** (test / example). Fixed in the test and the example; 8/8 pass.

Not ours, not fixed: workmanager_apple 0.9.11 sends `backgroundChannelInitialized` off the platform thread for delayed
one-off tasks (logged as an engine error).

Also fixed (see "Library tests on the simulator"): SQL error names with the iOS quote, a failing `ROLLBACK TO` that
ended the whole transaction on iOS, and misspelt columns that were no error with the system SQLite (`DQS=3`)
(library); the test helpers' error wrapping (tests). Open bugs: none.

## Not checkable on a simulator

- A locked Keychain (`errSecInteractionNotAllowed` → `locked`) before the first unlock after a restart.
- File protection classes (`completeUntilFirstUserAuthentication`): set by the code, not enforced.
- A real BGTaskScheduler schedule and `_simulateLaunchForTaskWithIdentifier` (`submit` is refused here), and runs the
  system starts with the app suspended or killed.
- A restore to another phone (`ThisDeviceOnly` keeps the key off the new phone: a lost key, the user signs in again).
