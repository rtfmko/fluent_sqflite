# iPhone day: one run on a real iPhone

No iPhone is connected on the development Mac today. This kit makes the day short: connect the phone, run one command, do the manual steps
below, collect the results, return the phone. The same command ran on the iOS simulator as a dry run (2026-12-20, all steps green), so the
two columns of `doc/device_performance_ios.md` come from the same steps.

## Time (measured on the simulator, estimated for the phone)

| Part | Simulator (measured) | iPhone (estimate, with margin) |
|---|---|---|
| First build, signing, install | in the first step | 10 to 20 min (a first device build; later builds are incremental) |
| `suite` (17 areas, 3 700 tests) | 8 min | 40 to 90 min (an area is a rebuild + install + run; the phone runs the tests 3 to 6 times slower than the Mac) |
| `background` (library tests that touch workers) | 1 min | 5 to 10 min |
| `packages` (Keychain / secrets, sync chain with a real server) | 0.5 min | 5 to 10 min |
| `probes` (4 probes, profile build on the phone) | 3 min | 25 to 45 min (4 profile builds of 3 to 6 min each + the runs) |
| Manual steps below | | 30 to 45 min (the overnight check M4 runs by itself) |
| **Total** | **about 13 min** | **2 to 3.5 hours**; plan half a day, the overnight check M4 is the next morning |

Keep the phone on the charger, unlocked, Auto-Lock off, on the same Wi-Fi as the Mac (the sync chain reaches the Mac's test server).

## Step 0: once, before the day (by hand)

1. Xcode with the iOS platform of the phone's iOS version installed; `fvm flutter doctor -v` shows no problem in the Xcode part.
2. A signing team for both example apps: open `example/ios/Runner.xcworkspace` and `packages/fluent_sqflite_background/example/ios/Runner.xcworkspace`
   in Xcode, target Runner, Signing & Capabilities, "Automatically manage signing", pick the team (bundle ids `dev.rtfm.fluentSqfliteExample` and
   `dev.fluentsqflite.fluentSqfliteBackgroundExample`; with a free account change them to ids of your own, and then also in `tool/ios_device_day.sh` and
   `tool/device_suite.py`). Do not commit the team id.
3. Phone: connect with a cable, unlock, tap "Trust", turn on Developer Mode (Settings, Privacy & Security, Developer Mode; the phone restarts), then
   Settings, Display & Brightness, Auto-Lock: Never.
4. Check: `fvm flutter devices` lists the phone (copy its id), and `xcrun devicectl list devices` shows it as connected.
5. First run of the app on the phone: Settings, General, VPN & Device Management: trust the developer profile of your team.

## Step 1: the one command (automated)

```bash
tool/ios_device_day.sh <device id>                # everything: suite, background, packages, probes
tool/ios_device_day.sh <device id> --steps probes  # only some steps (suite,background,packages,probes)
```

It checks that the device is connected (phone: prints its lock state), regenerates the device suite, runs the steps, writes
`build/ios_day/phone_<time>/summary.tsv` (one row per step: status, passed, skipped, failed, seconds), one log per step and `probes.txt`
(every `fluent_ser:` / `fluent_freeze:` / `fluent_stall:` / `fluent_pool:` line). At the end, also when a step failed or you stop it with Ctrl-C, it
uninstalls both example apps, removes the build folders and stops the sync server. `--keep-app` / `--keep-build` keep them. Build folders that existed before the run are kept; the sync server started by the script is stopped by its own PID only. `--steps suite` alone does not run the background files; add `background`.

| Step | What runs | Phone | Simulator |
|---|---|---|---|
| `suite_<area>` (17 areas) | the library's tests with the platform's sqflite (`tool/device_suite.py`), debug build | yes | yes |
| `background_library` | 18 files that touch workers, `runSync`, the claim between app and worker, app lifecycle paused / resumed, accounts draining after a sign-out (`BACKGROUND_FILES` in `tool/device_suite.py`). These files are not in the area runs; each library test file runs exactly once (`tool/device_suite.py` takes them out of their areas). | yes | yes |
| `package_secrets` | `packages/fluent_sqflite_background/example/integration_test/secrets_test.dart`: Keychain key, the store file, a background isolate reading the app's secret, key lost / rotated | yes | yes |
| `package_sync_chain` | the whole chain against `tool/sync_server.dart` on the Mac: app sync, 503 retries, 401 and a new token from `FluentSecrets`, a one-off task in a worker | yes (the script gives the Mac's address; the worker test also runs) | yes (the worker test is skipped: no BGTask) |
| `probe_*` | serialization, ui_freeze, sync_ui_stall, read_pool | profile build (`flutter drive --profile`) | debug (`flutter test`; a simulator has no profile) |

Afterwards, the comparison table (paste it into `doc/device_performance_ios.md`):

```bash
python3 tool/ios_day_compare.py doc/ios_runs/simulator_2026-12-20 build/ios_day/phone_<time>
```

Then copy the phone's `summary.tsv` and `probes.txt` to `doc/ios_runs/phone_<model>_<date>/` and delete `build/ios_day`.

## Step 2: manual steps (cannot be automated)

All use the example of the background package: open `packages/fluent_sqflite_background/example/ios/Runner.xcworkspace` in Xcode, choose the phone,
run (Product, Run). Its `Info.plist` already allows the background modes `fetch` and `processing` and the two task identifiers
`fluent_sqflite.sync.periodic` and `fluent_secrets.probe.periodic`; `AppDelegate.swift` registers them.

**M1. A BGTask run (what the simulator refuses).** With the app running from Xcode (and the phone unlocked), pause the process (the pause button in the
debug bar), and in the lldb console run:

```text
e -l objc -- (void)[[BGTaskScheduler sharedScheduler] _simulateLaunchForTaskWithIdentifier:@"fluent_secrets.probe.periodic"]
```

then continue (the play button). Expected in the console: `fluent_secrets_probe: task=fluent_secrets.probe ... state=ready ... keysBefore=true keysAfter=true`
and `fluent_secrets_probe: background run ... ended ok=true` within the iOS budget (about 25 s), no crash. Repeat with
`@"fluent_sqflite.sync.periodic"`: expected `fluent_sqflite.sync: a background sync run started` and a finished run. If lldb says "No task request with
identifier ... has been scheduled", the app did not schedule it yet: let it run 20 s after the start, then try again.

**M2. The same with the phone locked after the first unlock.** Run the app from Xcode, wait 30 s, lock the phone with the side button, then run the
lldb command of M1 (the debugger stays attached to a locked phone). Expected: the same lines, `state=ready` (the Keychain item is
`AfterFirstUnlockThisDeviceOnly`, readable while locked after the first unlock) and the store file under `Application Support/fluent_secrets` readable
(file protection `completeUntilFirstUserAuthentication`).

**M3. Background work with the app in the background.** Start the app once, press Home, wait 2 minutes, then in Xcode choose Debug, Simulate
Background Fetch (the app is woken in the background). Expected: the probe line with `state=ready` and the sync run line, no crash.

**M4. First unlock after a restart (overnight).** Run the app once so it makes its key and schedules the periodic probe. Restart the phone and do not
unlock it. Leave it until the morning (iOS decides when a periodic task runs; it may run a few times). Unlock, then read the probe log the task wrote:

```bash
xcrun devicectl device copy from --device <id> --domain-type appDataContainer --domain-identifier dev.fluentsqflite.fluentSqfliteBackgroundExample \
  --source "Library/Application Support/fluent_secrets/probe.log" --destination /tmp/probe.log && cat /tmp/probe.log
```

Expected: lines of runs before the first unlock show `state=unavailable` (the locked Keychain: nothing is lost, no key was made, `keysAfter` equals
`keysBefore`); runs after the unlock show `state=ready`. A run that shows `keyLost` or a new key is a bug. Delete `/tmp/probe.log` afterwards.

**M5. Restore to another phone.** Needs a second phone (or the same one after an erase). Make an encrypted Finder backup of the phone with the app
and the signed-in example, restore it to the other phone, open the example app: the Keychain item is `ThisDeviceOnly`, so it does not come along.
Expected: the app reports the secrets as lost (`FluentSecretsState.keyLost`: the tokens stored before cannot be read, the app makes a new key and the
user signs in again), the sync data itself (the database) is still there. Details: `packages/fluent_sqflite_background/doc/secrets.md`.

**M6. D6 with a real worker.** The example has no button that holds the database; add a temporary debug button that runs
`FluentDb.transaction((txn) => Future<void>.delayed(const Duration(seconds: 60)))` (do not commit it). Press it, and while it runs do M1 with
`fluent_sqflite.sync.periodic`. Expected: the background run reports `skipped: appActive` (or waits out a short lock), no error, and the next run
sends what was waiting. Record what you see in `TODO.md` ("D6").

**M7. Background run before the first unlock (typed, no crash).** After a restart of the phone, do not unlock it, and let a
background task run (as in M4, or `_simulateLaunchForTaskWithIdentifier:` from Xcode where the phone allows it). iOS may refuse to
open the database file before the first unlock (`open_failed`). Expected: `FluentDb.runSync` ends with `retryLater: true` and a hint (an info line,
no `initFailed` warning, no crash); the next run after the unlock syncs. `SqfliteDarwin.createUnprotectedFolder` (experimental in
sqflite) is the way to keep the file available before the first unlock; the library does not use it.

**M8. No wait after a kill.** Start auto sync in the example, kill the app from Xcode (Stop) while it sends, start it again. Expected: it sends at
once, not after minutes, and the server gets each change once (same idempotency key). Then the same after a restart of the phone.

## What to write down

For every manual step: pass / fail, the console lines, the iOS version and the phone model. Put the result in `doc/device_performance_ios.md`
("iPhone column") and `TODO.md`; a failure goes to `KNOWN_BUGS.md` with the steps.
