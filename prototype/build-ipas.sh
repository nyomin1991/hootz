#!/bin/bash
set -euo pipefail

# On a Mac with Xcode 27: bash prototype/build-ipas.sh artifacts 5
# Build 6 is Build 5's PERSONAL_BETA slice plus on-device meeting summaries
# (prototype/MeetingSummary.swift) and Siri App Intents metadata
# (Metadata.appintents, compiled before signing and archiving):
# bash prototype/build-ipas.sh artifacts 6
# The simulator candidate is the same Build 6 slice for the simulator,
# versioned as build 6: bash prototype/build-ipas.sh artifacts simulator
# Build 7 adds the Knowledge Map slice (prototype/KnowledgeMapView.swift,
# -D HOOTZ_KNOWLEDGE_MAP) on top of Build 6's features:
# bash prototype/build-ipas.sh artifacts 7
# simulator7 is the same Build 7 slice for the simulator.
# Build 8 adds the Live Activity slice (-D HOOTZ_LIVE_ACTIVITY, app-side
# sources in prototype/live-activity/) on top of Build 7:
# bash prototype/build-ipas.sh artifacts 8
# simulator8 is the same Build 8 slice for the simulator.
if [[ $# -lt 1 || $# -gt 2 ]]; then
    echo "Usage: bash $0 OUTPUT_DIRECTORY [4|5|6|7|8|simulator|simulator7|simulator8]" >&2
    exit 2
fi

source_dir="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$1"
output_dir="$(cd "$1" && pwd)"
work_dir="$(mktemp -d "$output_dir/.hootz-build.XXXXXXXX")"
trap 'rm -rf -- "$work_dir"' EXIT

builds=(1 2)
sources=("$source_dir/HootzGate0.swift")
flags=(-D GATE0)
platform=iphoneos
target=arm64-apple-ios27.0
emit_metadata=0
live_activity=0
case "${2:-}" in
    "") ;;
    4|5|6|7|8|simulator|simulator7|simulator8)
        builds=(4)
        sources+=("$source_dir/Gate1Sections.swift" "$source_dir/MeetingHistoryView.swift")
        sources+=("$source_dir/MemoryModels.swift" "$source_dir/BetaFixtures.swift")
        # C3 durable capture storage helpers: Gate1Sections/SpeechProbe now
        # reference them, so every direct-swiftc Gate 1-family build compiles
        # them explicitly (XcodeGen's project.yml already lists them).
        sources+=("$source_dir/CapturePartStore.swift" "$source_dir/CapturePartReader.swift")
        sources+=("$source_dir/PartAudioRecorder.swift")
        # Summary support ships with every Gate 1-family build so the
        # controller's summarizeMeeting entry point resolves in all of them.
        sources+=("$source_dir/MeetingSummary.swift" "$source_dir/SpeechEngineSettings.swift" "$source_dir/PolyglotModelDownloader.swift")
        flags=(-D GATE1 -D MEETING_HISTORY)
        if [[ "$2" != 4 ]]; then
            builds=(5)
            flags+=(-D PERSONAL_BETA)
            # HootzRootView reads the shared PoPi typography/icon tokens from
            # PopiDesign, so every PERSONAL_BETA direct-swiftc build compiles
            # it explicitly (XcodeGen's project.yml already lists it).
            for file in PopiDesign HootzRootView BetaMeetingView BetaNotesView BetaSearchView MemorySearch; do
                sources+=("$source_dir/$file.swift")
            done
            # C4 audio-import flow: HootzRootView references the preview
            # sheet and the staging store actor, so every PERSONAL_BETA
            # direct-swiftc build compiles them explicitly (XcodeGen's
            # project.yml already lists them).
            sources+=("$source_dir/AudioImportStore.swift" "$source_dir/AudioImportNormalizer.swift" "$source_dir/AudioImportFlowView.swift")
        fi
        if [[ "$2" == 6 ]]; then
            # Build 6 = PERSONAL_BETA + on-device meeting summaries + Siri
            # App Intents metadata (generate_siri_metadata below). The "5"
            # argument keeps its version and artifact name exactly as before:
            # nothing here bumps or repackages Build 5, and only an explicit
            # "6" packages HootzGate0-build6-unsigned.ipa.
            builds=(6)
            emit_metadata=1
        fi
        if [[ "$2" == 7 ]]; then
            # Build 7 = Build 6 + the Knowledge Map slice. Same module,
            # app ID, and metadata pipeline; only the extra source file and
            # the HOOTZ_KNOWLEDGE_MAP flag differ.
            builds=(7)
            sources+=("$source_dir/KnowledgeMapView.swift")
            flags+=(-D HOOTZ_KNOWLEDGE_MAP)
            emit_metadata=1
        fi
        if [[ "$2" == simulator ]]; then
            # The simulator candidate is versioned as Build 6 and carries the
            # same Siri metadata, so the smoke test installs the slice the
            # phone beta ships.
            builds=(6)
            platform=iphonesimulator
            target=arm64-apple-ios27.0-simulator
            flags+=(-D DEBUG)
            emit_metadata=1
        fi
        if [[ "$2" == 8 ]]; then
            # Build 8 = Build 7 + the Live Activity slice: the same Knowledge
            # Map graph flag and sources, plus HOOTZ_LIVE_ACTIVITY and the
            # app-side Live Activity sources. The widget extension itself is
            # built by live-activity/build-live-activity.sh below.
            builds=(8)
            sources+=("$source_dir/KnowledgeMapView.swift")
            flags+=(-D HOOTZ_KNOWLEDGE_MAP -D HOOTZ_LIVE_ACTIVITY)
            for file in RecordingActivityAttributes RecordingActivityPolicy RecordingActivityManager RecordingActivityIntents; do
                sources+=("$source_dir/live-activity/$file.swift")
            done
            emit_metadata=1
            live_activity=1
        fi
        if [[ "$2" == simulator7 ]]; then
            # The Build 7 simulator candidate: same Knowledge Map slice and
            # metadata as Build 7, but for the simulator.
            builds=(7)
            sources+=("$source_dir/KnowledgeMapView.swift")
            flags+=(-D HOOTZ_KNOWLEDGE_MAP)
            platform=iphonesimulator
            target=arm64-apple-ios27.0-simulator
            flags+=(-D DEBUG)
            emit_metadata=1
        fi
        if [[ "$2" == simulator8 ]]; then
            # The Build 8 simulator candidate: same Live Activity slice and
            # metadata as Build 8, but for the simulator.
            builds=(8)
            sources+=("$source_dir/KnowledgeMapView.swift")
            flags+=(-D HOOTZ_KNOWLEDGE_MAP -D HOOTZ_LIVE_ACTIVITY)
            for file in RecordingActivityAttributes RecordingActivityPolicy RecordingActivityManager RecordingActivityIntents; do
                sources+=("$source_dir/live-activity/$file.swift")
            done
            platform=iphonesimulator
            target=arm64-apple-ios27.0-simulator
            flags+=(-D DEBUG)
            emit_metadata=1
            live_activity=1
        fi
        ;;
    *) echo "Expected 4, 5, 6, 7, 8, simulator, simulator7, or simulator8" >&2; exit 2 ;;
esac
sdk_version="$(xcrun --sdk "$platform" --show-sdk-version)"
if [[ "$sdk_version" != "27.0" ]]; then
    echo "Expected iOS SDK 27.0; found $sdk_version" >&2
    exit 1
fi
sdk="$(xcrun --sdk "$platform" --show-sdk-path)"
echo "$platform SDK $sdk_version"

app="$work_dir/Payload/HootzGate0.app"
mkdir -p "$app"
binary="$app/HootzGate0"

# Build 6 and the simulator candidate embed Siri App Intents metadata: the
# compiler gathers constant values for App Intents conformances during a
# whole-module compile, and appintentsmetadataprocessor later turns them into
# Metadata.appintents before anything is signed or archived. Every other
# build keeps the exact prior compiler command line so its output is
# unchanged.
swiftc_args=(-parse-as-library -O
    -target "$target" -sdk "$sdk" -module-name HootzGate0)
if [[ "$emit_metadata" == 1 ]]; then
    toolchain="$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain"
    appintents_protocols="$toolchain/usr/share/swift/SwiftConstantValues/AppIntents.json"
    if [[ ! -f "$appintents_protocols" ]]; then
        echo "Missing App Intents const-value protocols: $appintents_protocols" >&2
        exit 1
    fi
    # The compiler wants the App Intents protocol names as a bare JSON array.
    if ! python3 -c 'import json,sys
protocols = json.load(open(sys.argv[1], encoding="utf-8"))["constValueProtocols"]
open(sys.argv[2], "w", encoding="utf-8").write(json.dumps(protocols) + "\n")' \
        "$appintents_protocols" "$work_dir/protocols.json"; then
        /usr/bin/plutil -extract constValueProtocols json \
            -o "$work_dir/protocols.json" "$appintents_protocols"
    fi
    [[ -s "$work_dir/protocols.json" ]] || {
        echo "Empty App Intents protocol list: $work_dir/protocols.json" >&2
        exit 1
    }
    swiftc_args=(-whole-module-optimization
        -const-gather-protocols-list "$work_dir/protocols.json"
        -emit-const-values-path "$work_dir/HootzGate0.swiftconstvalues"
        "${swiftc_args[@]}")
fi
xcrun --sdk "$platform" swiftc "${swiftc_args[@]}" \
    "${flags[@]}" "${sources[@]}" -o "$binary"

# Fixed-string content check with an actionable failure message.
require_in_file() {
    if ! grep -qF -- "$2" "$1"; then
        echo "Missing \"$2\" in $1" >&2
        exit 1
    fi
}

# Both recorder intents and all four Siri phrase templates (English and
# Mandarin) must be present in the App Intents metadata. Fixed-string
# matching keeps ${applicationName} literal and makes an absent or partial
# file fail the build instead of passing silently.
verify_siri_metadata() {
    local actionsdata="$1/Metadata.appintents/extract.actionsdata"
    if [[ ! -f "$actionsdata" ]]; then
        echo "Missing Siri metadata file: $actionsdata" >&2
        exit 1
    fi
    if [[ ! -f "$1/Metadata.appintents/version.json" ]]; then
        echo "Missing Siri metadata file: $1/Metadata.appintents/version.json" >&2
        exit 1
    fi
    require_in_file "$actionsdata" '"OpenHootzRecorderIntent"'
    require_in_file "$actionsdata" '"StartHootzRecordingIntent"'
    require_in_file "$actionsdata" 'Open ${applicationName} Recorder'
    require_in_file "$actionsdata" 'Start a ${applicationName} recording'
    require_in_file "$actionsdata" '打开 ${applicationName} 录音机'
    require_in_file "$actionsdata" '用 ${applicationName} 开始录音'
}

# Xcode's "Extract App Intents Metadata" step, run before signing and
# archiving so every artifact carries Metadata.appintents. It reads the
# constant values swiftc emitted during the whole-module compile.
generate_siri_metadata() {
    if [[ ! -f "$work_dir/HootzGate0.swiftconstvalues" ]]; then
        echo "swiftc emitted no constant values: $work_dir/HootzGate0.swiftconstvalues" >&2
        exit 1
    fi
    # Newline-separated lists of the compiled sources and the const values.
    printf '%s\n' "${sources[@]}" > "$work_dir/sourcefile"
    printf '%s\n' "$work_dir/HootzGate0.swiftconstvalues" > "$work_dir/constfile"
    local xcode_build
    xcode_build="$(xcodebuild -version | awk '/Build version/ {print $3}')"
    if [[ -z "$xcode_build" ]]; then
        echo "Could not read the Xcode build version" >&2
        exit 1
    fi
    xcrun appintentsmetadataprocessor \
        --output "$app" \
        --toolchain-dir "$toolchain" \
        --module-name HootzGate0 \
        --sdk-root "$sdk" \
        --xcode-version "$xcode_build" \
        --platform-family iOS \
        --deployment-target 27.0 \
        --target-triple "$target" \
        --source-file-list "$work_dir/sourcefile" \
        --swift-const-vals-list "$work_dir/constfile" \
        --force
    verify_siri_metadata "$app"
}

if [[ "$emit_metadata" == 1 ]]; then
    generate_siri_metadata
fi

configure_plist() {
    local number="$1"
    cp "$source_dir/Info.plist" "$app/Info.plist"
    /usr/bin/plutil -replace CFBundleVersion -string "$number" "$app/Info.plist"
    /usr/bin/plutil -replace CFBundleShortVersionString -string "${MARKETING_VERSION:-1.0}" "$app/Info.plist"
    if [[ "$number" -ge 4 ]]; then
        /usr/bin/plutil -replace NSMicrophoneUsageDescription -string \
            "Hootz needs microphone access to record meetings you start and transcribe them on this iPhone." "$app/Info.plist"
    else
        /usr/bin/plutil -remove NSMicrophoneUsageDescription "$app/Info.plist"
    fi
    if [[ "$number" -ge 5 ]]; then
        /usr/bin/plutil -replace CFBundleDisplayName -string Hootz "$app/Info.plist"
    fi
    if [[ "$live_activity" == 1 ]]; then
        # Only the Live Activity host advertises Live Activities support.
        /usr/bin/plutil -replace NSSupportsLiveActivities -bool true "$app/Info.plist"
    fi
    if [[ "$platform" == iphonesimulator ]]; then
        /usr/bin/plutil -replace CFBundleSupportedPlatforms.0 -string iPhoneSimulator "$app/Info.plist"
    fi
    /usr/bin/plutil -lint "$app/Info.plist"
}

# Build the Live Activity widget extension into the app bundle and align its
# version fields with the host app. $1 is the mode passed through to
# build-live-activity.sh (appex for device, simulator-appex for simulator);
# $2 is the host's CFBundleVersion.
build_live_activity() {
    local mode="$1" number="$2"
    bash "$source_dir/live-activity/build-live-activity.sh" "$app/PlugIns" "$mode"
    appex="$(find "$app/PlugIns" -maxdepth 1 -type d -name '*.appex' -print -quit)"
    if [[ -z "$appex" ]]; then
        echo "No .appex bundle in $app/PlugIns" >&2
        exit 1
    fi
    local widget_id
    widget_id="$(/usr/bin/plutil -extract CFBundleIdentifier raw "$appex/Info.plist")"
    if [[ "$widget_id" != com.hootz.gate0probe* ]]; then
        echo "Unexpected extension bundle ID: $widget_id" >&2
        exit 1
    fi
    local short_version
    short_version="$(/usr/bin/plutil -extract CFBundleShortVersionString raw "$app/Info.plist")"
    /usr/bin/plutil -replace CFBundleVersion -string "$number" "$appex/Info.plist"
    /usr/bin/plutil -replace CFBundleShortVersionString -string "$short_version" "$appex/Info.plist"
    /usr/bin/plutil -lint "$appex/Info.plist"
    # Sideloadly signs at install time, so strip any linker-added signature
    # from the extension binary (the simulator re-signs the bundle).
    local widget_exec
    widget_exec="$(/usr/bin/plutil -extract CFBundleExecutable raw "$appex/Info.plist")"
    if /usr/bin/codesign --display "$appex/$widget_exec" >/dev/null 2>&1; then
        /usr/bin/codesign --remove-signature "$appex/$widget_exec"
    fi
    if /usr/bin/codesign --display "$appex/$widget_exec" >/dev/null 2>&1; then
        echo "Unexpected signature on the widget executable" >&2
        exit 1
    fi
}

if [[ "$platform" == iphonesimulator ]]; then
    configure_plist "${builds[0]}"
    if [[ "$live_activity" == 1 ]]; then
        build_live_activity simulator-appex "${builds[0]}"
        # The extension must be signed before the app that embeds it.
        /usr/bin/codesign --force --sign - "$appex"
    fi
    /usr/bin/codesign --force --sign - "$app"
    output_app="$output_dir/HootzGate0-simulator.app"
    if [[ -e "$output_app" ]]; then
        echo "Simulator output already exists: $output_app; choose a new output directory." >&2
        exit 1
    fi
    mv "$app" "$output_app"
    xcrun vtool -show-build "$output_app/HootzGate0"
    if [[ "$emit_metadata" == 1 ]]; then
        # The signed simulator bundle must still carry the Siri metadata,
        # and its ad hoc signature must cover the files.
        verify_siri_metadata "$output_app"
        require_in_file "$output_app/_CodeSignature/CodeResources" \
            'Metadata.appintents/extract.actionsdata'
    fi
    exit 0
fi

# The linker can add an ad hoc signature. Leave signing to the device installer.
if /usr/bin/codesign --display "$binary" >/dev/null 2>&1; then
    /usr/bin/codesign --remove-signature "$binary"
fi
if /usr/bin/codesign --display "$binary" >/dev/null 2>&1; then
    echo "Unexpected signature on the packaged executable" >&2
    exit 1
fi
[[ "$(xcrun lipo -archs "$binary")" == "arm64" ]]
build_info="$(xcrun vtool -show-build "$binary")"
grep -Eq '^[[:space:]]*platform IOS[[:space:]]*$' <<< "$build_info"
grep -Eq '^[[:space:]]*minos 27\.0[[:space:]]*$' <<< "$build_info"
echo "$build_info"

for build in "${builds[@]}"; do
    configure_plist "$build"
    if [[ "$live_activity" == 1 ]]; then
        build_live_activity appex "$build"
    fi
    name="HootzGate0-build${build}-unsigned.ipa"
    # Create a fresh archive so a previous build cannot contribute old entries.
    (cd "$work_dir" && COPYFILE_DISABLE=1 /usr/bin/zip -X -q -r "$name" Payload)
    /usr/bin/unzip -tq "$work_dir/$name"
    if [[ "$live_activity" == 1 ]]; then
        # The archive must actually contain the widget extension bundle.
        if ! /usr/bin/unzip -l "$work_dir/$name" | grep -q 'PlugIns/[^/]*\.appex/'; then
            echo "$name does not contain the Live Activity widget extension" >&2
            exit 1
        fi
    fi
    if [[ "$emit_metadata" == 1 ]]; then
        # The archive itself must carry the Siri metadata, byte-identical to
        # the generated file: an absent entry has to fail the build rather
        # than pass as a false positive.
        metadata_member='Payload/HootzGate0.app/Metadata.appintents/extract.actionsdata'
        if ! /usr/bin/unzip -p "$work_dir/$name" "$metadata_member" \
                > "$work_dir/archived.actionsdata"; then
            echo "$name does not contain $metadata_member" >&2
            exit 1
        fi
        if ! /usr/bin/cmp -s "$work_dir/archived.actionsdata" \
                "$app/Metadata.appintents/extract.actionsdata"; then
            echo "Siri metadata archived in $name differs from the generated file" >&2
            exit 1
        fi
    fi
    mv "$work_dir/$name" "$output_dir/$name"
    (cd "$output_dir" && /usr/bin/shasum -a 256 "$name")
done
