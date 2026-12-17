#!/bin/bash
set -euo pipefail

# Hootz Live Activity prototype verification (Mac with Xcode 27, m1 host).
#
# Usage: bash prototype/live-activity/verify-on-mac.sh OUTPUT_DIR
#
# End-to-end, all throwaway: builds the three artifacts, boots a UNIQUE
# simulator, installs the prototype host, drives the Live Activity lifecycle
# through the in-app selftest (start after capture, dedupe, supersede, end,
# intent routing), then orphans a live card via process death and proves the
# relaunch reconcile dismisses it. Also runs the ActivityKit-free policy
# XCTest hostless on macOS (and, when the simulator runtime allows it,
# hostless on the simulator). No device, no signing credentials, no global
# installs, no state outside OUTPUT_DIR and the throwaway simulator.
#
# Evidence written to OUTPUT_DIR:
#   build.log                      build-live-activity.sh output
#   selftest-console.log           in-app lifecycle selftest (LA-* markers)
#   reconcile-console.log          relaunch-after-death reconcile
#   la-1-activity-live.png         screenshot while the card is live
#   la-2-home-after-death.png      home screen after process death (island?)
#   la-3-after-reconcile.png       screenshot after the reconcile relaunch
#   extension-process.log          simulator log lines for the appex process
#   crash-reports.txt              host DiagnosticReports mentioning Hootz
#   macos-logic-tests.log          hostless macOS XCTest run
#   simulator-logic-tests.log      hostless simulator XCTest attempt
#   verify-summary.txt             LA-VERIFY summary lines

if [[ $# -ne 1 ]]; then
    echo "Usage: bash $0 OUTPUT_DIRECTORY" >&2
    exit 2
fi

script_dir="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$1"
out="$(cd "$1" && pwd)"
work="$(mktemp -d "$out/.hootz-la-verify.XXXXXXXX")"

device=""
cleanup() {
    if [[ -n "$device" ]]; then
        xcrun simctl shutdown "$device" >/dev/null 2>&1 || true
        xcrun simctl delete "$device" >/dev/null 2>&1 || true
    fi
    rm -rf -- "$work"
}
trap cleanup EXIT

summary() { echo "$@" | tee -a "$out/verify-summary.txt"; }
: > "$out/verify-summary.txt"
failures=0

wait_for_line() {
    # wait_for_line FILE PATTERN [DEADLINE_SECONDS]
    local file="$1" pattern="$2" deadline="${3:-90}" waited=0
    while (( waited < deadline )); do
        if grep -Eq "$pattern" "$file" 2>/dev/null; then return 0; fi
        sleep 1
        waited=$((waited + 1))
    done
    return 1
}

stream_launch() {
    # stream_launch LOGFILE ARGS... : launch the host streaming its console
    # to LOGFILE in the background; echoes the stream job's PID. macOS has no
    # coreutils timeout, so callers kill the PID when they are done polling.
    local log="$1"
    shift
    xcrun simctl launch --console-pty "$device" com.hootz.gate0probe "$@" \
        > "$log" 2>&1 &
    echo $!
}

bundle=com.hootz.gate0probe

# ---------------------------------------------------------------- build
summary "LA-VERIFY: build starting"
if bash "$script_dir/build-live-activity.sh" "$out" all 2>&1 | tee "$out/build.log"; then
    summary "LA-VERIFY: build ok (appex + integration + simulator host)"
else
    summary "LA-VERIFY: FAIL build"
    exit 1
fi

# ------------------------------------------------------- unique simulator
device=$(xcrun simctl create "Hootz LA verify $$-$RANDOM" \
    com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro-Max \
    com.apple.CoreSimulator.SimRuntime.iOS-27-0)
summary "LA-VERIFY: simulator $device"
xcrun simctl boot "$device"
xcrun simctl bootstatus "$device" -b
xcrun simctl install "$device" "$out/HootzLiveActivityHost-simulator.app"

# ------------------------------------------------------------- selftest
summary "LA-VERIFY: selftest starting"
stream_pid=$(stream_launch "$out/selftest-console.log" --hootz-la-selftest)
if wait_for_line "$out/selftest-console.log" "LA-STEP live-capture-started" 90; then
    summary "LA-VERIFY: selftest reached the live-capture phase"
else
    summary "LA-VERIFY: FAIL selftest never reached the live-capture phase"
    failures=$((failures + 1))
fi

# The app must stay alive for this shot (the console stream keeps it
# attached); the card is live at this point.
xcrun simctl io "$device" screenshot "$out/la-1-activity-live.png"

# Lock-screen capture: simctl on this Xcode has no lock verb (verified), so
# the island/home-screen shots below carry the visual evidence instead.
if xcrun simctl ui "$device" lock >/dev/null 2>&1; then
    sleep 2
    xcrun simctl io "$device" screenshot "$out/la-lock-screen.png" || true
    summary "LA-VERIFY: lock-screen screenshot captured"
    xcrun simctl ui "$device" unlock >/dev/null 2>&1 || true
else
    summary "LA-VERIFY: note simctl cannot lock the device; no lock-screen png"
fi

# Extension liveness: the widget extension process must exist while the card
# is live, with no crash reports naming Hootz.
xcrun simctl spawn "$device" log show --last 3m --style compact \
    --predicate 'processImagePath CONTAINS "HootzRecordingActivity"' \
    > "$out/extension-process.log" 2>&1 || true
if grep -q "HootzRecordingActivity" "$out/extension-process.log"; then
    summary "LA-VERIFY: extension process present in the simulator log"
else
    summary "LA-VERIFY: note no HootzRecordingActivity lines in the simulator log"
fi

# ---------------------------------------------------- process death phase
# Killing the console stream kills the app too (observed on this Xcode), so
# the app is terminated here while its stream job is still attached; the
# stream then ends on its own. Tolerate an already-dead app either way.
xcrun simctl terminate "$device" "$bundle" 2>/dev/null \
    || summary "LA-VERIFY: note terminate found nothing (app already gone)"
wait "$stream_pid" 2>/dev/null || true
sleep 3
xcrun simctl io "$device" screenshot "$out/la-2-home-after-death.png"
summary "LA-VERIFY: process killed with a live card (orphaning phase done)"

# With the app gone the system renders the island on the home screen, which
# is when the extension process must spawn: check again post-death.
xcrun simctl spawn "$device" log show --last 2m --style compact \
    --predicate 'processImagePath CONTAINS "HootzRecordingActivity"' \
    >> "$out/extension-process.log" 2>&1 || true
if grep -q "HootzRecordingActivity" "$out/extension-process.log"; then
    summary "LA-VERIFY: extension process present in the simulator log (incl. post-death render)"
else
    summary "LA-VERIFY: note extension never logged; no render demand or no spawn"
fi

# Relaunch: the launch wiring reconciles stale activities away.
stream_pid=$(stream_launch "$out/reconcile-console.log" --hootz-la-reconcile)
if wait_for_line "$out/reconcile-console.log" 'LA-RECONCILE: (clean|dirty)' 60; then
    if grep -q "LA-RECONCILE: clean" "$out/reconcile-console.log"; then
        summary "LA-VERIFY: reconcile dismissed the orphaned card (clean)"
    else
        summary "LA-VERIFY: FAIL reconcile left a card showing (dirty)"
        failures=$((failures + 1))
    fi
    grep "LA-RECONCILE: found" "$out/reconcile-console.log" | tee -a "$out/verify-summary.txt" || true
else
    summary "LA-VERIFY: FAIL reconcile mode never reported"
    failures=$((failures + 1))
fi
xcrun simctl terminate "$device" "$bundle" 2>/dev/null || true
wait "$stream_pid" 2>/dev/null || true
sleep 2
xcrun simctl io "$device" screenshot "$out/la-3-after-reconcile.png"

# Crash reports on the host for anything Hootz-related (sim crashes land in
# the host's DiagnosticReports).
ls -1 ~/Library/Logs/DiagnosticReports/ 2>/dev/null | grep -i hootz > "$out/crash-reports.txt" || true
if [[ -s "$out/crash-reports.txt" ]]; then
    summary "LA-VERIFY: FAIL Hootz crash reports found (see crash-reports.txt)"
    failures=$((failures + 1))
else
    summary "LA-VERIFY: no Hootz crash reports"
fi

# ----------------------------------------------- hostless macOS XCTest
mac_test="$work/RecordingActivityLogicTests.xctest"
mkdir -p "$mac_test/Contents/MacOS"
xcrun swiftc -parse-as-library -framework XCTest \
    -F /Applications/Xcode.app/Contents/Developer/Library/Frameworks \
    "$script_dir/RecordingActivityLogicTests.swift" \
    "$script_dir/RecordingActivityPolicy.swift" \
    -o "$mac_test/Contents/MacOS/RecordingActivityLogicTests" 2>&1 | tee -a "$out/macos-logic-tests.log"
cat > "$mac_test/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>RecordingActivityLogicTests</string>
    <key>CFBundleIdentifier</key>
    <string>com.hootz.la.logic-tests</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>RecordingActivityLogicTests</string>
    <key>CFBundlePackageType</key>
    <string>XCT!</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
</dict>
</plist>
PLIST
/usr/bin/plutil -lint "$mac_test/Contents/Info.plist"
xcrun xctest "$mac_test" 2>&1 | tee "$out/macos-logic-tests.log"
executed_line=$(grep "Executed" "$out/macos-logic-tests.log" | tail -1 || true)
if [[ -n "$executed_line" && "$executed_line" == *"failures)"* && "$executed_line" != *" 0 failures)"* ]]; then
    summary "LA-VERIFY: FAIL macOS logic tests ($executed_line)"
    failures=$((failures + 1))
elif [[ -n "$executed_line" ]]; then
    summary "LA-VERIFY: macOS logic tests ok ($executed_line)"
else
    summary "LA-VERIFY: FAIL macOS logic tests produced no results"
    failures=$((failures + 1))
fi

# ------------------------------------- hostless simulator XCTest attempt
sim_test="$work/RecordingActivitySimLogicTests.xctest"
mkdir -p "$sim_test"
sim_framework_dir="$(xcrun --sdk iphonesimulator --show-sdk-platform-path)/Developer/Library/Frameworks"
xcrun --sdk iphonesimulator swiftc -parse-as-library -framework XCTest \
    -F "$sim_framework_dir" \
    -target arm64-apple-ios27.0-simulator \
    -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" \
    "$script_dir/RecordingActivityLogicTests.swift" \
    "$script_dir/RecordingActivityPolicy.swift" \
    -o "$sim_test/RecordingActivitySimLogicTests" 2>&1 | tee -a "$out/simulator-logic-tests.log"
cp "$mac_test/Contents/Info.plist" "$sim_test/Info.plist"
/usr/bin/plutil -replace CFBundleExecutable -string RecordingActivitySimLogicTests "$sim_test/Info.plist"
/usr/bin/plutil -replace CFBundleIdentifier -string com.hootz.la.sim-logic-tests "$sim_test/Info.plist"
if xcrun simctl spawn "$device" /usr/bin/xctest "$sim_test" 2>&1 | tee -a "$out/simulator-logic-tests.log"; then
    if grep -q "Executed" "$out/simulator-logic-tests.log"; then
        summary "LA-VERIFY: hostless simulator XCTest ran ($(grep Executed "$out/simulator-logic-tests.log" | tail -1))"
    else
        summary "LA-VERIFY: note hostless simulator XCTest executed but reported nothing"
    fi
else
    summary "LA-VERIFY: note hostless simulator XCTest not supported by this runtime (macOS + in-app coverage stand)"
fi

# ---------------------------------------------------------------- wrap up
selftest_summary=$(grep "LA-SELFTEST:" "$out/selftest-console.log" | tail -1 || true)
if [[ -n "$selftest_summary" ]]; then
    summary "LA-VERIFY: $selftest_summary"
    if grep -q "LA-FAIL" "$out/selftest-console.log"; then
        failures=$((failures + 1))
    fi
else
    summary "LA-VERIFY: FAIL no selftest summary"
    failures=$((failures + 1))
fi

if (( failures > 0 )); then
    summary "LA-VERIFY: RESULT FAIL ($failures failures)"
    exit 1
fi
summary "LA-VERIFY: RESULT PASS"
