#!/usr/bin/env bash
# "iPhone day": one command that runs the whole iOS check on a real iPhone or on an iOS simulator and collects the results.
#
#   tool/ios_device_day.sh <device id> [--steps suite,background,packages,probes] [--results <dir>] [--keep-app] [--keep-build]
#
# <device id>  the id `fvm flutter devices` shows (a simulator's UDID or a phone's id). The same command runs on both, so the two
#              columns of the table in doc/device_performance_ios.md come from the same steps.
# steps        suite       the library's device suite, one run per area (tool/device_suite.py), debug build
#              background  the background group (these files are not in the suite areas): every library test that touches workers, runSync, the claim, app lifecycle, sign-out drain
#              packages    the integration tests of packages/fluent_sqflite_background (secrets / Keychain, the sync chain with a real HTTP server)
#              probes      serialization, ui_freeze, sync_ui_stall, read_pool; on a phone in a PROFILE build (`flutter drive --profile`),
#                          on a simulator in debug (a simulator cannot run profile)
#              default: all four, in this order.
# Results      <results>/summary.tsv (one row per step: status, passed, skipped, failed, seconds), <results>/<step>.log, <results>/probes.txt.
#              Default folder: build/ios_day/<simulator|phone>_<time>.
# Cleanup      the example apps are uninstalled and the build folders removed at the end, also when a step fails or the run is stopped
#              (--keep-app / --keep-build keep them); the sync server is stopped; a simulator this script booted is shut down.
# Manual steps that cannot be automated (BGTask, locked phone, restore, signing): doc/ios_device_day.md.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEV="${1:-}"
[ -z "$DEV" ] && { sed -n 2,22p "$0"; exit 2; }
shift
STEPS="suite,background,packages,probes"
RES=""
KEEP_APP=0
KEEP_BUILD=0
while [ $# -gt 0 ]; do
  case "$1" in
    --steps) STEPS="$2"; shift 2;;
    --results) RES="$2"; shift 2;;
    --keep-app) KEEP_APP=1; shift;;
    --keep-build) KEEP_BUILD=1; shift;;
    *) echo "unknown option $1"; exit 2;;
  esac
done

APP_ID="dev.rtfm.fluentSqfliteExample"
BG_APP_ID="dev.fluentsqflite.fluentSqfliteBackgroundExample"
DEFINE="--dart-define=FLUENT_TEST_PLATFORM=true"
SERVER_PID=""
BOOTED_BY_US=0
KIND=""
# macOS has no `timeout` unless coreutils is installed (then it may be `gtimeout`), like tool/mirror_test.sh.
TIMEOUT="$(command -v timeout || command -v gtimeout)" || { echo "ios_device_day.sh: needs timeout (macOS: brew install coreutils)"; exit 2; }
SUITE_LIMIT=2400   # seconds per area (the longest area on a simulator takes about 10 minutes)

# ---- the device -----------------------------------------------------------------------------------------------------
if xcrun simctl list devices 2>/dev/null | grep -q "$DEV"; then
  KIND="simulator"
  if ! xcrun simctl list devices booted | grep -q "$DEV"; then
    echo "booting the simulator $DEV"
    xcrun simctl boot "$DEV" && BOOTED_BY_US=1
    open -a Simulator >/dev/null 2>&1 || true
    xcrun simctl bootstatus "$DEV" -b >/dev/null 2>&1
  fi
else
  KIND="phone"
  LIST="$(xcrun devicectl list devices 2>&1)"
  if ! echo "$LIST" | grep -q "$DEV"; then
    echo "The device $DEV is not connected (xcrun devicectl list devices):"; echo "$LIST"
    echo "Connect the phone with a cable, unlock it, tap Trust, turn on Developer Mode (doc/ios_device_day.md, step 0)."; exit 3
  fi
  if ! echo "$LIST" | grep "$DEV" | grep -qi "connected\|available"; then
    echo "The phone is listed but not connected / available:"; echo "$LIST" | grep "$DEV"; exit 3
  fi
  echo "lock state: $(xcrun devicectl device info lockState --device "$DEV" 2>&1 | tr '\n' ' ')"
  echo "Keep the phone unlocked and on the charger for the whole run (Settings > Display > Auto-Lock: Never)."
fi
[ -z "$RES" ] && RES="$ROOT/build/ios_day/${KIND}_$(date +%Y%m%d_%H%M%S)"
mkdir -p "$RES"
printf 'step\tstatus\tpassed\tskipped\tfailed\tseconds\n' > "$RES/summary.tsv"
echo "device: $DEV ($KIND); results: $RES"

# Stops only the sync server this script started (its own process group, so the `dart run` child dies too).
stop_server() {
  [ -z "$SERVER_PID" ] && return 0
  kill -- "-$SERVER_PID" 2>/dev/null || kill "$SERVER_PID" 2>/dev/null
  SERVER_PID=""
}

# Build folders that existed before the run are not ours: only the ones this run created are removed.
PRE_BUILD=""
for d in "$ROOT/build/native_assets" "$ROOT/example/build" "$ROOT/packages/fluent_sqflite_background/example/build"; do
  [ -e "$d" ] && PRE_BUILD="$PRE_BUILD|$d|"
done

# ---- cleanup (always) -----------------------------------------------------------------------------------------------
cleanup() {
  stop_server
  if [ "$KEEP_APP" = 0 ]; then
    echo "cleanup: uninstalling the example apps"
    if [ "$KIND" = "simulator" ]; then
      xcrun simctl uninstall "$DEV" "$APP_ID" >/dev/null 2>&1
      xcrun simctl uninstall "$DEV" "$BG_APP_ID" >/dev/null 2>&1
    else
      xcrun devicectl device uninstall app --device "$DEV" "$APP_ID" >/dev/null 2>&1
      xcrun devicectl device uninstall app --device "$DEV" "$BG_APP_ID" >/dev/null 2>&1
    fi
    [ "$BOOTED_BY_US" = 1 ] && xcrun simctl shutdown "$DEV" >/dev/null 2>&1
  fi
  if [ "$KEEP_BUILD" = 0 ]; then
    for d in "$ROOT/build/native_assets" "$ROOT/example/build" "$ROOT/packages/fluent_sqflite_background/example/build"; do
      case "$PRE_BUILD" in *"|$d|"*) ;; *) rm -rf "$d" 2>/dev/null;; esac
    done
  fi
  git -C "$ROOT" worktree prune 2>/dev/null
  echo "results are in $RES"
}
trap cleanup EXIT
trap 'echo "stopped"; exit 130' INT TERM

# ---- one step: run, time it, count the tests ------------------------------------------------------------------------
# step <name> <limit seconds> <directory> <command...>
step() {
  local name="$1" limit="$2" dir="$3"; shift 3
  local log="$RES/$name.log" start end status
  echo "== $name (limit ${limit}s)"
  start=$(date +%s)
  ( cd "$dir" && "$TIMEOUT" "$limit" "$@" ) > "$log" 2>&1
  status=$?
  end=$(date +%s)
  python3 - "$log" "$name" "$status" "$((end - start))" >> "$RES/summary.tsv" <<'PY'
import re, sys
log, name, code, secs = sys.argv[1:5]
p = s = f = 0
for line in open(log, errors='replace'):
    m = re.match(r'^\d+:\d+ \+(\d+)(?: ~(\d+))?(?: -(\d+))?:', line)
    if m:
        p, s, f = int(m.group(1)), int(m.group(2) or 0), int(m.group(3) or 0)
status = 'timeout' if code == '124' else ('ok' if code == '0' else 'FAIL')
print('\t'.join([name, status, str(p), str(s), str(f), secs]))
PY
  tail -n 1 "$RES/summary.tsv"
}

has() { case ",$STEPS," in *",$1,"*) return 0;; *) return 1;; esac; }

# ---- 0. generated wrappers, dependencies -----------------------------------------------------------------------------
cd "$ROOT" && python3 tool/device_suite.py > "$RES/device_suite_generate.log" 2>&1
( cd "$ROOT/example" && fvm flutter pub get >/dev/null 2>&1 )

# ---- 1. the whole device suite ---------------------------------------------------------------------------------------
if has suite; then
  for f in "$ROOT"/example/integration_test/core/*_test.dart; do
    area="$(basename "$f" _test.dart)"
    [ "$area" = "background" ] && continue   # its own step below (a file runs once: tool/device_suite.py takes the background files out of their areas)
    step "suite_$area" "$SUITE_LIMIT" "$ROOT/example" fvm flutter test "integration_test/core/${area}_test.dart" -d "$DEV" $DEFINE
  done
fi

# ---- 2. the background group -----------------------------------------------------------------------------------------
if has background; then
  step "background_library" "$SUITE_LIMIT" "$ROOT/example" fvm flutter test integration_test/core/background_test.dart -d "$DEV" $DEFINE
fi

# ---- 3. the integration tests of the background package ----------------------------------------------------------------
if has packages; then
  PKG="$ROOT/packages/fluent_sqflite_background/example"
  ( cd "$PKG" && fvm flutter pub get >/dev/null 2>&1 )
  step "package_secrets" 900 "$PKG" fvm flutter test integration_test/secrets_test.dart -d "$DEV"
  # The sync chain needs the test server on this Mac. A simulator shares the Mac's localhost; a phone needs the Mac's address.
  if [ "$KIND" = "phone" ]; then
    MAC_IP=""
    for i in 0 1 2 3 4 5 6 7 8 9; do
      MAC_IP="$(ipconfig getifaddr "en$i" 2>/dev/null)"
      [ -n "$MAC_IP" ] && break
    done
    [ -z "$MAC_IP" ] && echo "no network address found (en0..en9): the phone cannot reach the sync server on this Mac"
    ( cd "$PKG" && set -m && fvm dart run tool/sync_server.dart 8787 any > "$RES/sync_server.log" 2>&1 & echo $! > "$RES/.server_pid" )
    SYNC_DEFINE="--dart-define=SYNC_SERVER=http://$MAC_IP:8787"
  else
    ( cd "$PKG" && set -m && fvm dart run tool/sync_server.dart 8787 > "$RES/sync_server.log" 2>&1 & echo $! > "$RES/.server_pid" )
    SYNC_DEFINE=""
  fi
  SERVER_PID="$(cat "$RES/.server_pid")"
  sleep 5
  step "package_sync_chain" 1200 "$PKG" fvm flutter test integration_test/sync_chain_test.dart -d "$DEV" $SYNC_DEFINE
  stop_server
fi

# ---- 4. the probes ---------------------------------------------------------------------------------------------------
if has probes; then
  for probe in serialization_probe ui_freeze_probe sync_ui_stall_probe read_pool_probe; do
    if [ "$KIND" = "phone" ]; then
      step "probe_$probe" 1800 "$ROOT/example" fvm flutter drive --profile -d "$DEV" --driver=test_driver/integration_test.dart \
        --target="integration_test/${probe}_test.dart" $DEFINE
    else
      step "probe_$probe" 1800 "$ROOT/example" fvm flutter test "integration_test/${probe}_test.dart" -d "$DEV" $DEFINE
    fi
    grep -hE "^fluent_[a-z_]+:" "$RES/probe_$probe.log" >> "$RES/probes.txt" 2>/dev/null
  done
fi

echo; column -t -s "$(printf '\t')" "$RES/summary.tsv"
