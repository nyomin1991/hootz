#!/bin/bash
set -euo pipefail

# Usage: bash prototype/simulator-scale-qc.sh SIMULATOR_APP FIXTURE_EXECUTABLE OUTPUT_DIRECTORY
# The fixture executable is built from check-build-usefulness.swift. This
# creates a disposable simulator and never writes to an existing simulator.
# Timings include simctl, screenshot/OCR and polling; they are smoke-test
# observations, not first-paint, device search, or on-device inference metrics.
if [[ $# -ne 3 || ! -d "$1" || ! -x "$2" ]]; then
    echo "Usage: $0 SIMULATOR_APP FIXTURE_EXECUTABLE OUTPUT_DIRECTORY" >&2
    exit 2
fi

app="$(cd "$1" && pwd)"
fixture="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"
mkdir -p "$3"
output="$(cd "$3" && pwd)"
bundle=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Info.plist")
build=$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$app/Info.plist")
scratch=$(mktemp -d "${TMPDIR:-/tmp}/popi-scale-qc.XXXXXXXX")
device=""

cleanup() {
    if [[ -n "$device" ]]; then
        xcrun simctl shutdown "$device" >/dev/null 2>&1 || true
        xcrun simctl delete "$device" >/dev/null 2>&1 || true
    fi
    rm -rf -- "$scratch"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
device=$(xcrun simctl create "PoPi scale QC $build" \
    com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro-Max \
    com.apple.CoreSimulator.SimRuntime.iOS-27-0)

cat >"$scratch/read-screen.swift" <<'SWIFT'
import Foundation
import Vision

let request = VNRecognizeTextRequest()
request.recognitionLanguages = ["en-US"]
let screenshot = URL(fileURLWithPath: CommandLine.arguments[1])
try VNImageRequestHandler(url: screenshot).perform([request])
for line in request.results ?? [] {
    if let text = line.topCandidates(1).first?.string {
        print(text)
    }
}
SWIFT
xcrun swiftc "$scratch/read-screen.swift" -o "$scratch/read-screen"

verify_store() {
    python3 - "$1" "$2" "$3" <<'PY'
import hashlib
import json
import sqlite3
import sys
from pathlib import Path

database, fixture, expected_count = map(str, sys.argv[1:])
if not Path(database).is_file():
    print("SQLite database has not been created.", file=sys.stderr)
    raise SystemExit(2)
expected = json.loads(Path(fixture).read_text())
try:
    with sqlite3.connect(Path(database).as_uri() + "?mode=ro", uri=True) as store:
        store.execute("BEGIN")
        envelope = store.execute("SELECT payload FROM library_envelope WHERE id = 1").fetchone()
        if envelope is None:
            print("SQLite envelope has not been committed.", file=sys.stderr)
            raise SystemExit(2)
        envelope = json.loads(envelope[0])
        meetings = [json.loads(payload) for (payload,) in
                    store.execute("SELECT payload FROM meetings ORDER BY position")]
except sqlite3.OperationalError as error:
    print(f"SQLite read is not ready: {error}", file=sys.stderr)
    raise SystemExit(2)
if not isinstance(envelope.get("recapMembershipIndex"), dict):
    print(f"SQLite contains {len(meetings)} meetings, but no saved recap membership.", file=sys.stderr)
    raise SystemExit(2)
index = envelope["recapMembershipIndex"]
if (len(meetings) != int(expected_count) or len(expected["notes"]) != len(meetings)
        or envelope["meetingCount"] != len(meetings)
        or len(index["entries"]) != len(meetings)):
    raise SystemExit("Unexpected meeting, envelope or recap membership count.")
if expected["meetings"] != meetings or expected["notes"] != envelope.get("notes"):
    raise SystemExit("Fixture meetings or notes changed during SQLite activation.")
recaps = envelope.get("recaps", [])
if not recaps or not all(row.get("text") for row in recaps):
    raise SystemExit("Expected non-empty stored day recaps.")
fingerprint = hashlib.sha256(json.dumps([recaps, index], sort_keys=True).encode()).hexdigest()
print(f"meetings={len(meetings)} notes={len(expected['notes'])} recaps={len(recaps)} state={fingerprint}")
PY
}

wait_for_store() {
    local status=0
    for _ in {1..120}; do
        if verify_store "$@" 2>"$scratch/store-status"; then
            return 0
        else
            status=$?
        fi
        if [[ "$status" -ne 2 ]]; then
            cat "$scratch/store-status" >&2
            return "$status"
        fi
        sleep 1
    done
    echo "Timed out waiting for migrated SQLite library and recaps." >&2
    cat "$scratch/store-status" >&2
    return 1
}

assert_screen() {
    local image="$1"
    local expected="$2"
    for _ in {1..30}; do
        xcrun simctl io "$device" screenshot "$image" >/dev/null 2>&1
        "$scratch/read-screen" "$image" >"${image%.png}.txt"
        if grep -Fqi -- "$expected" "${image%.png}.txt"; then return 0; fi
        sleep 1
    done
    echo "Expected screen text '$expected' did not appear; see ${image%.png}.txt" >&2
    return 1
}

now_ms() {
    # Wall-clock ms. time.monotonic_ns() is unreliable on this host; time.time()
    # is verified correct. These are simulator observations, not device metrics.
    python3 -c 'import time; print(int(time.time() * 1000))'
}

xcrun simctl boot "$device"
xcrun simctl bootstatus "$device" -b
for count in 10 100 500; do
    if [[ "$count" -ne 10 ]]; then xcrun simctl uninstall "$device" "$bundle"; fi
    xcrun simctl install "$device" "$app"
    container=$(xcrun simctl get_app_container "$device" "$bundle" data)
    support="$container/Library/Application Support"
    database="$support/HootzLibrary/library.sqlite3"
    seed="$support/HootzSpeechProbe/meetings.json"
    mkdir -p "$(dirname "$seed")"
    "$fixture" --write-fixture "$seed" --count "$count"
    started=$(now_ms)
    xcrun simctl launch "$device" "$bundle"
    if ! before=$(wait_for_store "$database" "$seed" "$count"); then
        image="$output/build-$build-$count-restore-failure.png"
        if xcrun simctl io "$device" screenshot "$image" >/dev/null 2>&1; then
            "$scratch/read-screen" "$image" >"${image%.png}.txt" || true
        fi
        exit 1
    fi
    migration_ms=$(( $(now_ms) - started ))
    xcrun simctl terminate "$device" "$bundle"
    started=$(now_ms)
    xcrun simctl launch "$device" "$bundle" --hootz-tab search '--hootz-query=marigold launch'
    assert_screen "$output/build-$build-$count-search.png" "Marigold launch review"
    transcript_ms=$(( $(now_ms) - started ))
    after=$(verify_store "$database" "$seed" "$count")
    [[ "$before" == "$after" ]]
    xcrun simctl terminate "$device" "$bundle"
    started=$(now_ms)
    xcrun simctl launch "$device" "$bundle" --hootz-tab search '--hootz-query=saffron follow-up'
    assert_screen "$output/build-$build-$count-note.png" "Saffron follow-up"
    note_ms=$(( $(now_ms) - started ))
    xcrun simctl terminate "$device" "$bundle"
    xcrun simctl launch "$device" "$bundle" --hootz-tab search '--hootz-query=obsidian telemetry'
    assert_screen "$output/build-$build-$count-no-results.png" "No Results"
    printf 'PASS: build=%s migrated and reopened %s; known meeting and note visible; unknown query empty.\n' "$build" "$after"
    printf 'Simulator wall time (ms; launch + first observed result): migration/recaps=%s transcript=%s note=%s\n' "$migration_ms" "$transcript_ms" "$note_ms"
    xcrun simctl terminate "$device" "$bundle"
done
