#!/bin/bash
set -euo pipefail

# Hootz Live Activity prototype build (Mac with Xcode 27, direct swiftc).
#
# Mirrors prototype/build-ipas.sh conventions (SDK guard, plutil, lipo/vtool,
# unsigned device binaries, ad-hoc-signed simulator builds) but never edits
# it: this script is this slice's direct-swiftc build and verification entry
# point. The production XcodeGen wiring lives in prototype/project.yml (target
# HootzRecordingActivity, embedded by HootzGate0) and is packaged by
# prototype/build-polyglot-ipa.sh.
#
# The extension Info.plist carries $(CURRENT_PROJECT_VERSION) so Xcode stamps
# the same build number as the app there; this direct build stamps the same
# keys with plutil (CURRENT_PROJECT_VERSION / MARKETING_VERSION env overrides,
# defaulting to the previous 6 / 1.0).
#
# Usage:
#   bash prototype/live-activity/build-live-activity.sh OUTPUT_DIR [appex|integration|simulator|simulator-appex|all]
#
# Modes:
#   appex        device widget extension bundle (arm64-apple-ios27.0),
#                unsigned like the app IPAs (the device installer signs it)
#                -> HootzRecordingActivity.appex
#   integration  compile proof that the real Build 6 app slice + the four
#                app-side Live Activity files drop into the existing direct
#                swiftc compile with ZERO edits to shared sources
#                -> HootzGate0-liveactivity-integration-device (binary)
#   simulator    prototype host app + the extension embedded in PlugIns/,
#                ad-hoc signed for the simulator
#                -> HootzLiveActivityHost-simulator.app
#   simulator-appex  standalone simulator widget extension bundle
#                (arm64-apple-ios27.0-simulator) for the later Build 8 step
#                that embeds the widget into the app; kept exactly as the
#                linker emits it (ad-hoc linker signature only, the outer
#                build signs later) -> HootzRecordingActivity.appex
#   all          default: appex + integration + simulator
#
# The host deliberately reuses the production app bundle id
# (com.hootz.gate0probe) so the extension id nesting
# (com.hootz.gate0probe.recordingactivity) is production-shaped; it is
# installed only on throwaway simulators.

if [[ $# -lt 1 || $# -gt 2 ]]; then
    echo "Usage: bash $0 OUTPUT_DIRECTORY [appex|integration|simulator|all]" >&2
    exit 2
fi
mode="${2:-all}"
if [[ "$mode" != "appex" && "$mode" != "integration" && "$mode" != "simulator" && "$mode" != "simulator-appex" && "$mode" != "all" ]]; then
    echo "Expected appex, integration, simulator, simulator-appex, or all" >&2
    exit 2
fi

source_dir="$(cd "$(dirname "$0")" && pwd)"        # prototype/live-activity
app_source_dir="$(cd "$source_dir/.." && pwd)"     # prototype (read-only)
mkdir -p "$1"
output_dir="$(cd "$1" && pwd)"
work_dir="$(mktemp -d "$output_dir/.hootz-la-build.XXXXXXXX")"
trap 'rm -rf -- "$work_dir"' EXIT

# Sources compiled into BOTH binaries: the shared attributes file is the
# contract (never fork it). Intents compile into both; the policy and the
# manager are app-side only; the widget is extension-side only.
shared_sources=(
    "$source_dir/RecordingActivityAttributes.swift"
    "$source_dir/RecordingActivityIntents.swift"
)
app_side_sources=(
    "$source_dir/RecordingActivityPolicy.swift"
    "$source_dir/RecordingActivityManager.swift"
)
extension_sources=("$source_dir/RecordingActivityWidget.swift")
host_sources=(
    "$source_dir/LiveActivityHostApp.swift"
    "$source_dir/LiveActivitySelfTest.swift"
)
# The real Build 6 (PERSONAL_BETA) slice from the shared prototype sources,
# read-only, exactly as build-ipas.sh selects it.
app_slice_sources=(
    HootzGate0.swift Gate1Sections.swift MeetingHistoryView.swift
    MemoryModels.swift BetaFixtures.swift MeetingSummary.swift
    HootzRootView.swift BetaMeetingView.swift BetaNotesView.swift
    BetaSearchView.swift MemorySearch.swift PopiDesign.swift
    CapturePartStore.swift CapturePartReader.swift PartAudioRecorder.swift
    AudioImportStore.swift AudioImportNormalizer.swift AudioImportFlowView.swift
)
app_slice_sources=("${app_slice_sources[@]/#/$app_source_dir/}")
app_slice_flags=(-D GATE1 -D MEETING_HISTORY -D PERSONAL_BETA)

sdk_version="$(xcrun --sdk iphoneos --show-sdk-version)"
if [[ "$sdk_version" != "27.0" ]]; then
    echo "Expected iOS SDK 27.0; found $sdk_version" >&2
    exit 1
fi
device_sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
simulator_sdk="$(xcrun --sdk iphonesimulator --show-sdk-path)"
echo "iphoneos + iphonesimulator SDK $sdk_version"

stamp_appex_plist() {
    # Xcode substitutes $(CURRENT_PROJECT_VERSION) / $(MARKETING_VERSION) in
    # the production XcodeGen build; direct swiftc has no build settings, so
    # fill the same keys explicitly (preserving the earlier 6 / 1.0 output).
    local plist="$1"
    /usr/bin/plutil -replace CFBundleVersion -string "${CURRENT_PROJECT_VERSION:-6}" "$plist"
    /usr/bin/plutil -replace CFBundleShortVersionString -string "${MARKETING_VERSION:-1.0}" "$plist"
    /usr/bin/plutil -lint "$plist"
}

check_device_binary() {
    # Same proof build-ipas.sh applies to the app binary.
    local binary="$1"
    if /usr/bin/codesign --display "$binary" >/dev/null 2>&1; then
        /usr/bin/codesign --remove-signature "$binary"
    fi
    if /usr/bin/codesign --display "$binary" >/dev/null 2>&1; then
        echo "Unexpected signature on $binary" >&2
        exit 1
    fi
    [[ "$(xcrun lipo -archs "$binary")" == "arm64" ]]
    local build_info
    build_info="$(xcrun vtool -show-build "$binary")"
    grep -Eq '^[[:space:]]*platform IOS[[:space:]]*$' <<< "$build_info"
    grep -Eq '^[[:space:]]*minos 27\.0[[:space:]]*$' <<< "$build_info"
    echo "$build_info"
}

build_appex() {
    local appex="$work_dir/HootzRecordingActivity.appex"
    mkdir -p "$appex"
    xcrun --sdk iphoneos swiftc -parse-as-library -O \
        -target arm64-apple-ios27.0 -sdk "$device_sdk" \
        -module-name HootzRecordingActivity \
        "${shared_sources[@]}" "${extension_sources[@]}" \
        -o "$appex/HootzRecordingActivity"
    cp "$source_dir/HootzRecordingActivityExtension-Info.plist" "$appex/Info.plist"
    stamp_appex_plist "$appex/Info.plist"
    check_device_binary "$appex/HootzRecordingActivity"
    rm -rf -- "$output_dir/HootzRecordingActivity.appex"
    mv "$appex" "$output_dir/HootzRecordingActivity.appex"
    echo "Built $output_dir/HootzRecordingActivity.appex"
}

build_integration() {
    # Zero shared-source edits: the Build 6 slice plus the app-side Live
    # Activity files must compile as-is for the device target.
    local binary="$work_dir/HootzGate0-liveactivity-integration-device"
    xcrun --sdk iphoneos swiftc -parse-as-library -O \
        -target arm64-apple-ios27.0 -sdk "$device_sdk" \
        -module-name HootzGate0 \
        "${app_slice_flags[@]}" \
        "${app_slice_sources[@]}" "${shared_sources[@]}" "${app_side_sources[@]}" \
        -o "$binary"
    check_device_binary "$binary"
    rm -f "$output_dir/HootzGate0-liveactivity-integration-device"
    mv "$binary" "$output_dir/HootzGate0-liveactivity-integration-device"
    echo "Built $output_dir/HootzGate0-liveactivity-integration-device"
}

build_simulator_appex() {
    # Standalone simulator extension bundle for the later Build 8 embed:
    # same sources/plist as build_appex, simulator target, and no codesign
    # calls at all (the swiftc linker's default ad-hoc signature stays; the
    # outer build signs the final app).
    local appex="$work_dir/HootzRecordingActivity-simulator.appex"
    mkdir -p "$appex"
    xcrun --sdk iphonesimulator swiftc -parse-as-library -O \
        -target arm64-apple-ios27.0-simulator -sdk "$simulator_sdk" \
        -module-name HootzRecordingActivity \
        "${shared_sources[@]}" "${extension_sources[@]}" \
        -o "$appex/HootzRecordingActivity"
    cp "$source_dir/HootzRecordingActivityExtension-Info.plist" "$appex/Info.plist"
    /usr/bin/plutil -replace CFBundleSupportedPlatforms.0 -string iPhoneSimulator "$appex/Info.plist"
    stamp_appex_plist "$appex/Info.plist"
    [[ "$(xcrun lipo -archs "$appex/HootzRecordingActivity")" == "arm64" ]]
    local build_info
    build_info="$(xcrun vtool -show-build "$appex/HootzRecordingActivity")"
    grep -Eq '^[[:space:]]*platform IOSSIMULATOR[[:space:]]*$' <<< "$build_info"
    grep -Eq '^[[:space:]]*minos 27\.0[[:space:]]*$' <<< "$build_info"
    rm -rf -- "$output_dir/HootzRecordingActivity.appex"
    mv "$appex" "$output_dir/HootzRecordingActivity.appex"
    echo "Built $output_dir/HootzRecordingActivity.appex (simulator)"
}

build_simulator() {
    local app="$work_dir/HootzLiveActivityHost-simulator.app"
    mkdir -p "$app/PlugIns/HootzRecordingActivity.appex"

    xcrun --sdk iphonesimulator swiftc -parse-as-library -O \
        -target arm64-apple-ios27.0-simulator -sdk "$simulator_sdk" \
        -module-name HootzLiveActivityHost \
        "${shared_sources[@]}" "${app_side_sources[@]}" "${host_sources[@]}" \
        -o "$app/HootzLiveActivityHost"

    xcrun --sdk iphonesimulator swiftc -parse-as-library -O \
        -target arm64-apple-ios27.0-simulator -sdk "$simulator_sdk" \
        -module-name HootzRecordingActivity \
        "${shared_sources[@]}" "${extension_sources[@]}" \
        -o "$app/PlugIns/HootzRecordingActivity.appex/HootzRecordingActivity"

    # Host plist: the shared app plist (read-only) + the one key Live
    # Activities need. Executable name matches the host binary above.
    # -replace (not -insert) so this keeps working now that the production
    # app plist declares NSSupportsLiveActivities itself.
    cp "$app_source_dir/Info.plist" "$app/Info.plist"
    /usr/bin/plutil -replace CFBundleExecutable -string HootzLiveActivityHost "$app/Info.plist"
    /usr/bin/plutil -replace NSSupportsLiveActivities -bool true "$app/Info.plist"
    /usr/bin/plutil -replace CFBundleVersion -string "${CURRENT_PROJECT_VERSION:-6}" "$app/Info.plist"
    /usr/bin/plutil -replace CFBundleShortVersionString -string "${MARKETING_VERSION:-1.0}" "$app/Info.plist"
    /usr/bin/plutil -replace CFBundleSupportedPlatforms.0 -string iPhoneSimulator "$app/Info.plist"
    /usr/bin/plutil -lint "$app/Info.plist"

    # Extension plist: production-shaped (same id nesting), simulator platform.
    local appex="$app/PlugIns/HootzRecordingActivity.appex"
    cp "$source_dir/HootzRecordingActivityExtension-Info.plist" "$appex/Info.plist"
    /usr/bin/plutil -replace CFBundleSupportedPlatforms.0 -string iPhoneSimulator "$appex/Info.plist"
    stamp_appex_plist "$appex/Info.plist"

    # Sign the nested extension first, then the app (simulator ad-hoc).
    /usr/bin/codesign --force --sign - "$appex"
    /usr/bin/codesign --force --sign - "$app"

    rm -rf -- "$output_dir/HootzLiveActivityHost-simulator.app"
    mv "$app" "$output_dir/HootzLiveActivityHost-simulator.app"
    xcrun vtool -show-build "$output_dir/HootzLiveActivityHost-simulator.app/HootzLiveActivityHost"
    echo "Built $output_dir/HootzLiveActivityHost-simulator.app"
}

case "$mode" in
    appex) build_appex ;;
    integration) build_integration ;;
    simulator) build_simulator ;;
    simulator-appex) build_simulator_appex ;;
    all) build_appex; build_integration; build_simulator ;;
esac
