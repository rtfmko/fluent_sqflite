# Handoff: iOS Simulator checks before 2.0.0-dev.6

For an agent on a Mac with Xcode and an iOS Simulator (no real iPhone). The last Mac round (2026-12-08, report:
`packages/fluent_sqflite_background/doc/ios_mac_report.md`) built the background package and fixed iOS bugs. Since
then the library changed in ways that touch iOS: run the checks below, fix what fails (test first), and report.

## Ground rules (read the repo's `CLAUDE.md` first)

- Flutter is pinned with FVM (Flutter 3.47.9): always `fvm flutter ...`; Swift Package Manager on
  (`fvm flutter config --enable-swift-package-manager`), no CocoaPods.
- **No commits, no pushes, no branch switches.** The owner commits. Leave changes in the working tree.
- Never run `dart format` on whole files. Documentation is English only.
- Every test run gets a hard limit (`timeout` / `gtimeout` from `coreutils`). A hung run is killed at once
  (`pkill -f flutter_tester`, `pkill -f xcodebuild`), never waited for; a hang is a bug to report.
- A bug found: the failing test first, then the fix; a fixed bug goes to `FIXED_ISSUES.md` with its test, one not
  fixed to `KNOWN_BUGS.md`.

## What changed since the last Mac round (and why it matters on iOS)

1. **Paged reads (new on iOS and Android).** `pagedReadsOn` is true on Android and iOS: reads that may return many
   rows (find / findAll / findMaps / search, raw queries, relation loads, merged `findById`) go through
   `queryCursor` / `rawQueryCursor` of sqflite_darwin in pages of about 4 MB (`parts/crud/fluent_paged_reads.dart`).
   **Never run on iOS so far.** Checked by `provider_crud` (`big_reads_test.dart`) and the stress run.
2. **Column-name check (`DQS=3`)** is case-insensitive now and caches the schema per connection under
   `PRAGMA schema_version` (`parts/fluent_name_check.dart`). Checked by `provider_crud` (`unknown_names_test.dart`).
3. **SQL error texts:** `no such column` of a name with a space (`platform_error_text_test.dart`); the iOS plugin
   wraps the message in its own quotes, so this matters most on iOS.
4. **Damaged-file check** before `init` resolves relative paths in the databases directory; on iOS sqflite does not
   delete damaged files, so the check must only refuse (`databaseCorrupt`), never delete. `db` area.
5. **`largeValue` / `rowTooBig`:** iOS has no 2 MB `CursorWindow`; rows over 2 MB must read back fine there
   (`large_values_test.dart` skips or passes per platform: report what it does).
6. **Secrets store** (`packages/fluent_sqflite_background`): one key operation at a time, caches with bounds, one
   `data_version` per call, WAL `synchronous = NORMAL`, `watch` stops in the background (app lifecycle). The Swift
   code only got a comment (`readKey`: why the key bytes are not cleared).

## Steps

### 1. Setup

```bash
cd fluent_sqflite
fvm install && fvm flutter --version
fvm flutter config --enable-swift-package-manager
xcrun simctl list devices available | grep -i iphone
xcrun simctl boot "<an iPhone>" && open -a Simulator
fvm flutter pub get
(cd example && fvm flutter pub get)
(cd packages/fluent_sqflite_background && fvm flutter pub get && cd example && fvm flutter pub get)
```

### 2. Host tests on the Mac (FFI, no simulator)

```bash
timeout 1200 fvm flutter test                                    # repo root: about 3400 tests
(cd packages/fluent_sqflite_background && timeout 600 fvm flutter test)   # 204
(cd packages/fluent_sqflite_test && timeout 300 fvm flutter test)
fvm dart analyze
```

All pass on Windows. A failure only on macOS is a finding (path, file locking, SQLite version of FFI).

### 3. The library's suite on the simulator (platform SQLite)

The generated files are in `example/integration_test/core/` (`python3 tool/device_suite.py` writes them again; they
are up to date in the push). Run each area, from `example/`:

```bash
cd example
for a in provider_crud db provider_sync provider_schema provider_relations provider_mapping engine regressions \
         analyzer interfaces log models stats tuner utils; do
  timeout 1800 fvm flutter test integration_test/core/${a}_test.dart -d <simulator id> \
    --dart-define=FLUENT_TEST_PLATFORM=true 2>&1 | tee /tmp/ios_${a}.log | tail -3
done
```

Most important: **`provider_crud`** (paged reads, name check, error texts, large values) and **`db`** (damaged file).
Then the stress run, scale 1 and, if it passes, scale 5 (the scale that crashed Android before paged reads):

```bash
timeout 2400 fvm flutter test integration_test/core/stress_test.dart -d <simulator id> \
  --dart-define=FLUENT_TEST_PLATFORM=true --dart-define=FLUENT_STRESS=5 2>&1 | tee /tmp/ios_stress.log | tail -5
grep '\[stress-md\]' /tmp/ios_stress.log      # the report lines
```

Report per area: passed / failed / skipped counts and every failure with its log. Note the simulator runs on the
Mac's CPU and memory: times and memory say nothing about a phone (do not compare them with
`doc/device_performance_android.md`), but a crash, a hang or a wrong result does.

### 4. Background package on the simulator

```bash
cd packages/fluent_sqflite_background/example
timeout 900 fvm flutter test integration_test/secrets_test.dart -d <simulator id>     # expected 8/8
```

The sync chain needs the local server; the simulator shares the Mac's `localhost`, so no port forwarding:

```bash
fvm dart run tool/sync_server.dart &           # port 8787; stop it afterwards (kill %1)
timeout 900 fvm flutter test integration_test/sync_chain_test.dart -d <simulator id>
```

Expected: the 4 app tests pass; the worker test is **skipped** on the simulator (it refuses BGTask requests). If you
can, check the worker path by hand with a background fetch as in the last report (step 5 of
`packages/fluent_sqflite_background/doc/ios_mac_report.md`): the run should send what the app left (`chain_sync:`
lines in the log).

### 5. Watch and the app lifecycle (by hand, optional)

In the example app: open a screen that watches a secret (or add a temporary `FluentSecrets.watch('api_token')`
listener with a `debugPrint`), send the app to the background (Home), change the value from a background fetch or
wait, come back: the watcher emits once on return, and no `data_version` polling runs while in the background
(`FLUENT_LOG=1` or a temporary print in `_startWatchTimer`). Remove temporary code afterwards.

## Not possible on a simulator (say so in the report)

A locked Keychain (`errSecInteractionNotAllowed`), file protection classes, a real BGTask launch, real memory limits
of a phone (jetsam), a restore to another phone.

## Report

Write `doc/ios_simulator_report.md` (English): versions (macOS, Xcode, simulator device and iOS version,
`fvm flutter --version`, SQLite version: `SELECT sqlite_version()` is printed by the suite or add a line), each step
with the command and its result, every file you changed and why, bugs fixed (`FIXED_ISSUES.md`) or left
(`KNOWN_BUGS.md`). Then tick what you covered in `TODO.md`.
