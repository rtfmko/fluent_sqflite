# Handoff: iOS checks of `fluent_sqflite_background` on a Mac

For an agent working on a Mac with Xcode and an iOS Simulator. Everything else (Dart, Android, Kotlin) is checked on
Windows; iOS has never been built. Your job: build the plugin as a Swift Package, run the device tests on a
simulator, check the Swift code paths, run a real background task, and report. Fix what fails (test first), but keep
changes small and say exactly what you changed.

## Ground rules (from the repo's `CLAUDE.md`, read it first)

- Repo root: `fluent_sqflite/`; the package: `packages/fluent_sqflite_background/`; the app used for device tests:
  `packages/fluent_sqflite_background/example/`.
- Flutter is pinned with FVM (`.fvmrc`, Flutter 3.47.9): always `fvm flutter ...`, never the system `flutter`.
- **No commits, no pushes, no branch switches.** The owner commits. Leave your changes in the working tree.
- Never run `dart format` on whole files (the code uses a wider line length).
- Documentation is English only.
- Every test run gets a hard limit (`timeout 900 fvm flutter test ...`; install `coreutils` for `gtimeout` if `timeout`
  is missing). A hung run is killed at once (`pkill -f flutter_tester`, `pkill -f xcodebuild`), never waited for; a
  hang is a bug to report.
- A bug found: write the failing test first, then the fix; a fixed bug goes to `FIXED_ISSUES.md` with its test, one
  not fixed to `KNOWN_BUGS.md`.

## What the iOS side is

- `ios/fluent_sqflite_background/Package.swift` + `Sources/fluent_sqflite_background/FluentSecretsPlugin.swift`
  (+ `PrivacyInfo.xcprivacy`). **Swift Package only: there is no podspec** (removed on purpose). The dependencies
  `sqflite_darwin` and `workmanager_apple` are Swift Packages too, so the example must build with no CocoaPods at all.
- Channel `fluent_sqflite_background/secrets`, methods:
  - `readKey` → the 32-byte Keychain key or `nil`;
  - `storeKey {key}` → adds the item; **an item already there is never replaced** (answers `unavailable`);
  - `deleteKey`;
  - `directory` → `Application Support/fluent_secrets`, made with `completeUntilFirstUserAuthentication` and excluded
    from backups.
- Keychain item: generic password, service `fluent_sqflite_background`, account `fluent_secrets_key`, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`,
  not synchronizable. `errSecInteractionNotAllowed` answers `locked`; any other failure `unavailable`.
- The Dart side (`lib/src/secrets/fluent_key_provider.dart`, `_PlainKeyProvider`; `fluent_platform_keys.dart`) wraps
  the store key in Dart with the Keychain key. `missing` is the only code that counts as a lost key.

## Steps

### 1. Setup

```bash
cd fluent_sqflite
fvm install && fvm flutter --version            # 3.47.9
fvm flutter config --enable-swift-package-manager
fvm flutter doctor -v                            # Xcode, an iOS simulator runtime
xcrun simctl list devices available | grep -i iphone
xcrun simctl boot "<an iPhone>" && open -a Simulator
cd packages/fluent_sqflite_background/example && fvm flutter pub get
```

### 2. Build as a Swift Package

```bash
timeout 900 fvm flutter build ios --simulator --debug
```

Check and report:
- the build passes; `example/ios/Podfile` and `Pods/` were **not** created;
- the build log / Xcode project shows `fluent_sqflite_background`, `sqflite_darwin` and `workmanager_apple` as Swift
  Packages (`example/ios/Flutter/ephemeral/Packages/FlutterGeneratedPluginSwiftPackage/Package.swift` lists them);
- no warnings from `FluentSecretsPlugin.swift` (Swift 5.9 tools, iOS 15 target); the privacy manifest is bundled.

If the build fails on `Package.swift` (e.g. the `FlutterFramework` dependency path, the product name
`fluent-sqflite-background`), compare with the `Package.swift` of `sqflite_darwin` in the pub cache and fix ours.

### 3. Device tests on the simulator

```bash
timeout 900 fvm flutter test integration_test/secrets_test.dart -d <simulator id>
```

Expected: 8 tests pass (the Android-only one returns at once on iOS). What they prove on iOS:
- the Keychain key works: write, close, read again, `rotateKey` (forgets the key first, then makes a new one),
  `deleteStore` (the file is gone);
- a background isolate (`Isolate.run` + `BackgroundIsolateBinaryMessenger`) reads the app's secret with the same
  Keychain key and makes no key; before the app opened the store it reads `null` (`noKey`);
- a sign-out during a refresh drops the fetched token;
- a deleted Keychain item (`deleteKey`, like a reset of the Keychain) is a lost key: the app makes a new one;
- **new, untested so far:** `storeKey` on an item that is there answers `unavailable` and keeps the first key;
- the directory is `…/fluent_secrets`, exists, and is the same on a second lookup.

### 4. Manual checks of the Swift code

Report each with what you saw:
1. Backup exclusion and protection of the directory. After a test run, find the app container
   (`xcrun simctl get_app_container booted dev.fluentsqflite.fluentSqfliteBackgroundExample data`) and look at `Library/Application Support/fluent_secrets`:
   `xattr -l` should show `com.apple.metadata:com_apple_backup_excludeItem`. (File protection classes are not
   enforced on the simulator: only note what the code sets.)
2. The Keychain item's attributes: add a temporary debug print or a small XCTest in the example's `RunnerTests` that queries the item with `kSecReturnAttributes` and prints `kSecAttrAccessible` (expected
   `cku`: `AfterFirstUnlockThisDeviceOnly`) and `kSecAttrSynchronizable` (false). Remove the temporary
   code afterwards, or keep it as a test and say so.
3. Reinstall: run the app, write a token, uninstall from the simulator, install again. Keychain items survive a
   reinstall, the file does not: the store must start empty (no crash, state `ready`, a `secretsKeyLost` issue is
   **not** expected because the file is new and iOS has no "had keys" check — report what you see).
4. Locked phone: the simulator cannot lock the Keychain; skip `errSecInteractionNotAllowed` and say so.

### 5. A real background task

The example's Dart side is ready (checked on an Android phone): `main` opens the store, writes a token on the first
start, calls `FluentBackgroundSync.initialize(callbackDispatcher)` and schedules a one-off **probe** task
(`fluent_secrets.probe`, unique name `fluent_secrets.probe.once`, 20 s later; also the "Run a probe in 20 s" button).
The probe runs through `FluentBackgroundSync.handleTasks(..., otherTasks:)`, reads the token in its own isolate and
appends one line to `probe.log` in the store's directory (`Library/Application Support/fluent_secrets/probe.log` in
the app container; also `fluent_secrets_probe:` in the log): `state=ready`, the app's token and `keysBefore=true
keysAfter=true` is the expected result. What is missing is the iOS project setup, following the workmanager iOS
quickstart
(`https://docs.page/fluttercommunity/flutter_workmanager/quickstart`):
- `Info.plist`: `UIBackgroundModes` (`fetch`, `processing`) and `BGTaskSchedulerPermittedIdentifiers` with the
  identifiers the package uses (unique names `fluent_sqflite.sync.periodic` and `fluent_sqflite.sync.once`, task
  name `fluent_sqflite.sync`; which one iOS needs as the BGTask identifier depends on workmanager_apple 0.9 — check
  its docs and `FluentBackgroundSync` in `lib/src/fluent_background_sync.dart`, and report what worked);
- `AppDelegate.swift`: the workmanager registration it documents (plugin registrant callback, task registration);
- the probe's identifier (`fluent_secrets.probe` / `fluent_secrets.probe.once`) in `BGTaskSchedulerPermittedIdentifiers`
  as workmanager_apple needs it for one-off tasks.

Then trigger it on the simulator: run the app from Xcode, pause in the debugger, and run
`e -l objc -- (void)[[BGTaskScheduler sharedScheduler] _simulateLaunchForTaskWithIdentifier:@"<identifier>"]`, then
continue. Expected: the task reads the token the app wrote, state `ready`, no key made, the run ends within the
budget, no crash. Report the log.

Keep the example changes if they work (they are wanted), and add a short note to
`packages/fluent_sqflite_background/README.md` "Platform setup" if a step was not obvious.

## Report

Write `packages/fluent_sqflite_background/doc/ios_mac_report.md` (English) with:
- versions: macOS, Xcode, simulator device and iOS version, `fvm flutter --version`;
- step by step: passed / failed, with the exact command and the relevant log lines;
- every file you changed and why (the owner reviews the diff);
- bugs found: fixed (test + fix, `FIXED_ISSUES.md`) or not (`KNOWN_BUGS.md`);
- what could not be checked on a simulator (locked Keychain, file protection, a restore to another phone).

Then update `TODO.md` (root): tick "iOS build of the plugin" when steps 2–3 pass, and the iOS device-check items you
covered.
