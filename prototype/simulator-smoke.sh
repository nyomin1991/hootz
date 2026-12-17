#!/bin/bash
set -euo pipefail

if [[ $# -lt 2 || $# -gt 3 ]]; then
    echo "Usage: bash $0 SIMULATOR_APP OUTPUT_DIRECTORY [PREVIOUS_SIMULATOR_APP]" >&2
    exit 2
fi

app="$(cd "$1" && pwd)"
mkdir -p "$2"
output="$(cd "$2" && pwd)"
bundle=$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Info.plist")
build=$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$app/Info.plist")
version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$app/Info.plist")
device=$(xcrun simctl create "Hootz smoke test" \
    com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro-Max \
    com.apple.CoreSimulator.SimRuntime.iOS-27-0)

cleanup() {
    xcrun simctl shutdown "$device" >/dev/null 2>&1 || true
    xcrun simctl delete "$device"
}
trap cleanup EXIT

xcrun simctl boot "$device"
xcrun simctl bootstatus "$device" -b
if [[ $# -eq 3 ]]; then
    xcrun simctl install "$device" "$3"
else
    xcrun simctl install "$device" "$app"
fi
xcrun simctl launch "$device" "$bundle" --hootz-seed-simulator --hootz-tab library
resolve_storage() {
    local container
    container=$(xcrun simctl get_app_container "$device" "$bundle" data)
    library_root="$container/Library/Application Support"
    library="$library_root/HootzSpeechProbe"
    database_root="$library_root/HootzLibrary"
    database="$database_root/library.sqlite3"
    history="$library/meetings.json"
    audio="$library/sample.caf"
    legacy="$library/passes.json"
    snapshot="$output/library-snapshot.json"
}
resolve_storage

# Build 16 splits the durable store into a versioned envelope row plus one
# SQLite row per meeting (schema v2); the Build 15 whole-store snapshot row
# and meetings.json remain untouched as safety copies. Reconstruct a plain
# JSON view of the committed library so the checks below keep reading JSON.
has_v2() {
    [[ -f "$database" ]] &&
        [[ "$(sqlite3 -batch -readonly "$database" \
            'SELECT schema_version FROM library_envelope WHERE id = 1' 2>/dev/null)" == 2 ]]
}

refresh_snapshot() {
    rm -f "$snapshot"
    if has_v2; then
        python3 - "$database" "$snapshot" <<'PY'
import json, sqlite3, sys
from pathlib import Path

database, out = sys.argv[1], sys.argv[2]
connection = sqlite3.connect(Path(database).as_uri() + "?mode=ro", uri=True)
envelope = connection.execute(
    "SELECT payload FROM library_envelope WHERE id = 1"
).fetchone()[0]
rows = connection.execute(
    "SELECT payload FROM meetings ORDER BY position"
).fetchall()
library = json.loads(envelope)
library["meetings"] = [json.loads(row[0]) for row in rows]
if library.pop("meetingCount") != len(library["meetings"]):
    raise ValueError("Committed SQLite meeting count disagrees with its rows")
with open(out, "w") as handle:
    json.dump(library, handle, sort_keys=True)
PY
    elif [[ -f "$database" ]]; then
        # Build 15 snapshot row (kept untouched after a Build 16 upgrade).
        local payload
        if payload=$(sqlite3 -batch -readonly "$database" \
            'SELECT hex(payload) FROM library_snapshot WHERE id = 1' 2>/dev/null) && [[ -n "$payload" ]]; then
            printf '%s' "$payload" | xxd -r -p > "$snapshot"
        fi
    fi
}

# The JSON view the checks read: the committed v2 (or Build 15 snapshot)
# rows when a database exists, otherwise the meetings.json written by
# older builds.
library_json() {
    if [[ -s "$snapshot" ]]; then
        echo "$snapshot"
    else
        echo "$history"
    fi
}

wait_for_library() {
    for _ in {1..20}; do
        refresh_snapshot
        if [[ "${1:-}" == v2 ]]; then
            if has_v2 && [[ -s "$snapshot" ]]; then return; fi
        elif [[ -s "$snapshot" || ( "${1:-}" != sqlite && -f "$history" ) ]]; then
            return
        fi
        sleep 1
    done
    echo "No meeting history persisted." >&2
    return 1
}

# The 3-arg flow runs the previous app first here, so wait for whichever
# store that app writes; the upgrade itself is verified after installing
# the new app below.
if [[ "$build" -ge 16 && $# -eq 2 ]]; then
    wait_for_library v2
else
    wait_for_library
fi
json=$(library_json)
[[ "$(/usr/bin/plutil -extract meetings.0.title raw "$json")" == "Synthetic prototype planning" ]]
[[ "$(/usr/bin/plutil -extract meetings.1.title raw "$json")" == "Synthetic draft follow-up" ]]
xcrun simctl terminate "$device" "$bundle"
if [[ $# -eq 3 ]]; then
    cp "$json" "$output/pre-upgrade-library.json"
    safety_copy_state=""
    if [[ -f "$history" ]]; then
        safety_copy_state=$(shasum -a 256 "$history")
    fi
    v1_snapshot_state=""
    if [[ -f "$database" ]]; then
        v1_snapshot_state=$(sqlite3 -batch -readonly "$database" \
            'SELECT hex(payload) FROM library_snapshot WHERE id = 1' 2>/dev/null || true)
    fi
    xcrun simctl install "$device" "$app"
    resolve_storage
    if [[ "$build" -ge 16 ]]; then
        # Upgrade: the previously committed store (Build 15 snapshot row or
        # older meetings.json) must migrate into v2 envelope + per-meeting
        # rows before taking authority.
        xcrun simctl launch "$device" "$bundle"
        wait_for_library v2
        python3 - "$output/pre-upgrade-library.json" "$snapshot" <<'PY'
import json, sys

with open(sys.argv[1]) as original, open(sys.argv[2]) as migrated:
    if json.load(original) != json.load(migrated):
        raise SystemExit("SQLite upgrade changed the committed library contents")
PY
        # Valid v2 must never fall back: the Build 15 snapshot row and the
        # meetings.json safety copy stay byte-identical after migration.
        if [[ -n "$safety_copy_state" ]]; then
            [[ "$(shasum -a 256 "$history")" == "$safety_copy_state" ]]
        fi
        if [[ -n "$v1_snapshot_state" ]]; then
            [[ "$(sqlite3 -batch -readonly "$database" \
                'SELECT hex(payload) FROM library_snapshot WHERE id = 1' 2>/dev/null)" \
                == "$v1_snapshot_state" ]]
        fi
        xcrun simctl terminate "$device" "$bundle"
        echo "Simulator verified the SQLite v2 migration and retained the original sources."
    elif [[ "$build" -ge 15 ]]; then
        xcrun simctl launch "$device" "$bundle"
        wait_for_library sqlite
        cmp -s "$history" "$snapshot"
        [[ "$(shasum -a 256 "$history")" == "$safety_copy_state" ]]
        xcrun simctl terminate "$device" "$bundle"
        echo "Simulator verified an exact SQLite copy of the beta library and retained the original."
    else
        wait_for_library
    fi
    json=$(library_json)
    [[ "$(/usr/bin/plutil -extract meetings.0.title raw "$json")" == "Synthetic prototype planning" ]]
    [[ "$(/usr/bin/plutil -extract meetings.1.title raw "$json")" == "Synthetic draft follow-up" ]]
    echo "Simulator updated from the previous app without losing the old store."
fi
xcrun simctl launch "$device" "$bundle" --hootz-seed-simulator
if [[ "$build" -ge 15 ]]; then wait_for_library sqlite; fi
refresh_snapshot
json=$(library_json)
if [[ "$build" -ge 5 ]]; then
    for _ in {1..20}; do
        refresh_snapshot
        json=$(library_json)
        if /usr/bin/plutil -extract notes.0.title raw "$json" 2>/dev/null | grep -q 'Synthetic decision journal'; then
            break
        fi
        sleep 1
    done
    [[ "$(/usr/bin/plutil -extract meetings raw -expect array "$json")" == 38 ]]
    [[ "$(/usr/bin/plutil -extract notes.0.title raw "$json")" == "Synthetic decision journal" ]]
    echo "Simulator loaded 36 corpus meetings plus two original fixtures and a linked note."
fi
first_state=$(shasum -a 256 "$json")
# meetings.json survives only as the migration safety copy; it must not change
# after the database has taken over.
safety_copy_state=""
if [[ -f "$history" ]]; then
    safety_copy_state=$(shasum -a 256 "$history")
fi
sleep 2
xcrun simctl io "$device" screenshot "$output/hootz-simulator-library.png"
xcrun simctl terminate "$device" "$bundle"
xcrun simctl launch "$device" "$bundle" -AppleLanguages '(en)' -AppleLocale en_US
refresh_snapshot
sleep 2
xcrun simctl io "$device" screenshot "$output/hootz-simulator.png"
if [[ "$(shasum -a 256 "$json")" != "$first_state" ]]; then
    echo "Saved synthetic data changed unexpectedly on relaunch." >&2
    exit 1
fi
if [[ -n "$safety_copy_state" && "$(shasum -a 256 "$history")" != "$safety_copy_state" ]]; then
    echo "The meetings.json safety copy changed unexpectedly after migration." >&2
    exit 1
fi
echo "Simulator installed and launched the app twice; synthetic meeting data persisted."

if [[ "${version%%.*}" -ge 2 ]]; then
    # Check the real launch screen and retain screenshots of the other roots.
    source_dir="$(cd "$(dirname "$0")" && pwd)"
    xcrun swiftc -parse-as-library "$source_dir/check-screen.swift" -o "$output/check-screen"
    "$output/check-screen" "$output/hootz-simulator.png" Today Archive Assistant Settings
    xcrun simctl terminate "$device" "$bundle"
    xcrun simctl launch "$device" "$bundle" --hootz-tab settings
    sleep 2
    xcrun simctl io "$device" screenshot "$output/hootz-simulator-settings.png"
    xcrun simctl terminate "$device" "$bundle"
    xcrun simctl launch "$device" "$bundle" --hootz-tab ask
    sleep 2
    xcrun simctl io "$device" screenshot "$output/hootz-simulator-assistant.png"
fi

if [[ "$build" -ge 36 ]]; then
    xcrun simctl terminate "$device" "$bundle"
    xcrun simctl launch "$device" "$bundle" --hootz-tab today
    sleep 2
    xcrun simctl io "$device" screenshot "$output/hootz-simulator-my-day.png"
fi

if [[ "$build" -ge 5 ]]; then
    xcrun simctl terminate "$device" "$bundle"
    xcrun simctl launch "$device" "$bundle" --hootz-tab notes
    sleep 2
    xcrun simctl io "$device" screenshot "$output/hootz-simulator-notes.png"
    xcrun simctl terminate "$device" "$bundle"
    xcrun simctl launch "$device" "$bundle" --hootz-tab search '--hootz-query=export button'
    sleep 2
    xcrun simctl io "$device" screenshot "$output/hootz-simulator-search.png"
    xcrun simctl terminate "$device" "$bundle"
    xcrun simctl launch "$device" "$bundle" --hootz-detail
    sleep 2
    xcrun simctl io "$device" screenshot "$output/hootz-simulator-meeting.png"
fi

# Persist-smoke regression: a non-idempotent, envelope-changing persist through
# the bounded delta path, verified by reading the SQLite DB directly (the
# reconstructed-JSON view could mask a stale envelope). Builds >= 16 use v2.
if [[ "$build" -ge 16 ]]; then
    xcrun simctl terminate "$device" "$bundle"
    count_before=$(sqlite3 -batch -readonly "$database" 'SELECT COUNT(*) FROM meetings')
    [[ "$count_before" =~ ^[0-9]+$ ]]
    xcrun simctl launch "$device" "$bundle" --hootz-persist-smoke
    count_after=""
    for _ in {1..20}; do
        count_after=$(sqlite3 -batch -readonly "$database" 'SELECT COUNT(*) FROM meetings' 2>/dev/null || echo "")
        [[ -n "$count_after" && "$count_after" -gt "$count_before" ]] && break
        sleep 1
    done
    [[ -n "$count_after" && "$count_after" == "$((count_before + 1))" ]]
    # The meetings table holds each record as a BLOB (uuid/position/payload),
    # so the marker must be looked up inside the encoded payload bytes.
    [[ "$(sqlite3 -batch -readonly "$database" "SELECT COUNT(*) FROM meetings WHERE hex(payload) LIKE '%706572736973742D736D6F6B65%'")" == 1 ]]
    echo "Simulator persisted an envelope-changing delta (meetings $count_before -> $count_after)."
    # The next step re-terminates anyway; tolerate the app having already
    # exited (simctl reports ESRCH) so a flaky race can't fail the smoke.
    xcrun simctl terminate "$device" "$bundle" 2>/dev/null || true
fi

# Simulate a previous build that committed a transcript but stopped before unlinking audio.
xcrun simctl terminate "$device" "$bundle" 2>/dev/null || true
if [[ -f "$history" ]]; then mv "$history" "$output/seeded-history.json"; fi
# Remove the committed database so the app replays the original JSON/Build 3
# migration path, the way a pre-database beta upgrade would.
rm -rf "$database_root"
printf '%s\n' '[{"locale":"en-US","seconds":1,"text":"Committed test transcript."}]' > "$legacy"
printf '%s\n' 'synthetic audio placeholder; never transcribed' > "$audio"
xcrun simctl launch "$device" "$bundle"
wait_for_library
json=$(library_json)
for _ in {1..20}; do
    if [[ ! -e "$legacy" && ! -e "$audio" ]]; then break; fi
    sleep 1
done
[[ ! -e "$legacy" && ! -e "$audio" ]]
refresh_snapshot
[[ "$(/usr/bin/plutil -extract meetings.0.passes.0.text raw "$json")" == "Committed test transcript." ]]
echo "Simulator migrated the committed transcript and completed interrupted cleanup."

# An untranscribed recording must survive the same relaunch.
xcrun simctl terminate "$device" "$bundle" 2>/dev/null || true
printf '%s\n' 'uncommitted synthetic audio placeholder' > "$audio"
xcrun simctl launch "$device" "$bundle"
for _ in {1..20}; do
    refresh_snapshot
    if [[ "$(/usr/bin/plutil -extract pending.transcriptSaved raw "$json" 2>/dev/null || true)" == false ]]; then
        break
    fi
    sleep 1
done
[[ "$(/usr/bin/plutil -extract pending.transcriptSaved raw "$json")" == false ]]
[[ "$(cat "$audio")" == "uncommitted synthetic audio placeholder" ]]
echo "Simulator preserved uncommitted audio for retry."
