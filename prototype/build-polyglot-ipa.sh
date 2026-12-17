#!/bin/bash
set -euo pipefail

# Package the full MLX Polyglot app with XcodeGen. Unlike the
# swiftc-invoked builds in build-ipas.sh (1-8), this script generates an
# Xcode project from prototype/project.yml (MLXAudio pinned by revision
# ea001a1087a813abd1d73d7267fb9f807bddb319), compiles the whole polyglot
# slice in Release -O for arm64 iOS, and lets Xcode run its own
# "Extract App Intents Metadata" step (the same appintentsmetadataprocessor
# pipeline build-ipas.sh reproduces by hand; the successful run is logged in
# artifacts/xcodegen-check/build-polyglot-full3.log), so the app carries
# Metadata.appintents from the build itself. The MLX Metal library
# (mlx-swift_Cmlx.bundle/default.metallib) is copied into the bundle by
# SwiftPM resource handling.
#
# Release wiring foundations packaged here:
# - PrivacyGate.swift (device-owner app lock / purpose grants),
#   LibraryArchive.swift (encrypted library archive) and LibraryTransfer.swift
#   (Files/iCloud Drive passphrase backup + conservative merge restore) are
#   compiled into the app.
# - Localizable.xcstrings (EN / zh-Hans) and PrivacyInfo.xcprivacy (app-owned
#   UserDefaults / file-timestamp / disk-space reasons, no tracking) are app
#   resources and are verified in the built bundle and archived IPA.
# - The recording Live Activity widget extension (HootzRecordingActivity,
#   built from live-activity/*) is embedded at
#   PlugIns/HootzRecordingActivity.appex and both the app and the extension
#   must carry their App Intents metadata. HootzGate0 compiles with
#   HOOTZ_LIVE_ACTIVITY and HOOTZ_PRIVACY.
# - FluidAudio uses the explicit SwiftPM trait list [Diarizer] (project.yml),
#   so the unused TTS G2P resources bundle (LuxTtsG2pResources) and the unused
#   NemoTextProcessing xcframework must be absent from the built app. This
#   needs XcodeGen >= 2.46.0, which writes package-reference traits.
# No model weights are embedded, and the IPA stays unsigned for sideloading
# (signatures are stripped from both the app and the embedded extension).
#
# Usage (on a Mac with Xcode 27):
#   bash prototype/build-polyglot-ipa.sh OUTPUT_DIRECTORY [BUILD_NUMBER]
# Example:
#   bash prototype/build-polyglot-ipa.sh artifacts 21
#
# Optional environment variables:
#   XCODEGEN        path to the xcodegen binary (default: xcodegen on PATH)
#   SOURCE_PACKAGES path to a SwiftPM source packages directory to reuse
#                   (equivalent of xcodebuild -clonedSourcePackagesDirPath;
#                   if unset, packages resolve inside the fresh work dir,
#                   pinned by Package.resolved)
#   HOOTZ_DERIVED_DATA
#                   path to an Xcode derived data directory to reuse for this
#                   build. The same path is passed to xcodebuild
#                   -derivedDataPath and used to locate Release-iphoneos/
#                   HootzGate0.app. Defaults to a fresh "$work_dir/DerivedData".
#                   A supplied path is never deleted by this script; every
#                   post-build check still runs on the freshly built product,
#                   and an existing IPA is never overwritten.
#
# The build always runs in a fresh throwaway work directory created inside
# the output directory; existing IPAs and artifacts are never overwritten,
# and the script deletes only its own work directory.

if [[ $# -lt 1 || $# -gt 2 ]]; then
    echo "Usage: bash $0 OUTPUT_DIRECTORY [BUILD_NUMBER]" >&2
    exit 2
fi

source_dir="$(cd "$(dirname "$0")" && pwd)"
build="${2:-41}"
if [[ ! "$build" =~ ^[1-9][0-9]{1,3}$ ]]; then
    echo "Build number must be an integer from 10 to 9999." >&2
    exit 2
fi
bundle_id=com.hootz.gate0probe
name="HootzGate0-build${build}-unsigned.ipa"

mkdir -p "$1"
output_dir="$(cd "$1" && pwd)"
if [[ -e "$output_dir/$name" ]]; then
    echo "Refusing to overwrite existing $output_dir/$name; choose a new output directory." >&2
    exit 1
fi

work_dir="$(mktemp -d "$output_dir/.hootz-polyglot.XXXXXXXX")"
trap 'rm -rf -- "$work_dir"' EXIT

# Fixed-string content check with an actionable failure message.
require_in_file() {
    if ! grep -qF -- "$2" "$1"; then
        echo "Missing \"$2\" in $1" >&2
        exit 1
    fi
}

# Reads one key from a plist as raw text; empty when absent or unreadable.
plutil_extract() {
    /usr/bin/plutil -extract "$2" raw "$1" 2>/dev/null || true
}

proj="$work_dir/prototype"
mkdir -p "$proj"
cp "$source_dir/project.yml" "$source_dir/Info.plist" "$source_dir/"*.swift "$proj/"
# Asset catalogs (app icon, etc.) are directories, not covered by the *.swift
# glob above; copy them so XcodeGen's source validation and the build find them.
if [[ -d "$source_dir/Assets.xcassets" ]]; then
    cp -R "$source_dir/Assets.xcassets" "$proj/Assets.xcassets"
fi
# The app icon lives in the asset catalog: copy the whole catalog into the
# fresh staging folder before XcodeGen runs so the real Release bundle
# compiles it instead of shipping without an icon.
cp -R "$source_dir/Assets.xcassets" "$proj/"

# The app string catalog (English + Simplified Chinese UI strings) is a
# resource, not a *.swift file, and is listed in project.yml's app sources.
# Require it explicitly so a checkout without the catalog fails here rather
# than silently producing an English-only bundle.
if [[ ! -f "$source_dir/Localizable.xcstrings" ]]; then
    echo "Missing app string catalog: $source_dir/Localizable.xcstrings" >&2
    exit 1
fi
cp "$source_dir/Localizable.xcstrings" "$proj/Localizable.xcstrings"

# App-owned privacy manifest. It is a required app resource copied verbatim
# to the bundle root (not compiled), covering UserDefaults CA92.1, file
# timestamp C617.1/3B52.1, and disk space 85F4.1/E174.1 with no tracking. This
# is the app-owned declaration only, not a final SDK privacy report.
privacy_manifest_source="$source_dir/PrivacyInfo.xcprivacy"
if [[ ! -f "$privacy_manifest_source" ]]; then
    echo "Missing app privacy manifest: $privacy_manifest_source" >&2
    exit 1
fi
/usr/bin/plutil -lint "$privacy_manifest_source" >/dev/null
if [[ "$(plutil_extract "$privacy_manifest_source" NSPrivacyTracking)" != "false" ]]; then
    echo "$privacy_manifest_source must declare NSPrivacyTracking false" >&2
    exit 1
fi
for required_privacy_entry in \
    NSPrivacyAccessedAPICategoryUserDefaults CA92.1 \
    NSPrivacyAccessedAPICategoryFileTimestamp C617.1 3B52.1 \
    NSPrivacyAccessedAPICategoryDiskSpace 85F4.1 E174.1; do
    require_in_file "$privacy_manifest_source" "$required_privacy_entry"
done
cp "$privacy_manifest_source" "$proj/PrivacyInfo.xcprivacy"

# Live Activity sources and the extension Info.plist live in
# prototype/live-activity/ and are referenced by project.yml. Stage only the
# files the Xcode project names; the prototype host, selftest, logic tests and
# direct-swiftc scripts are deliberately not copied into the app staging.
mkdir -p "$proj/live-activity"
for live_file in \
    RecordingActivityAttributes.swift \
    RecordingActivityIntents.swift \
    RecordingActivityPolicy.swift \
    RecordingActivityManager.swift \
    RecordingActivityWidget.swift \
    HootzRecordingActivityExtension-Info.plist; do
    cp "$source_dir/live-activity/$live_file" "$proj/live-activity/$live_file"
done

# App Store icons must be opaque 1024 x 1024 artwork. Check the three
# appearance slots before the build so a translucent or mis-sized PNG fails
# here instead of shipping a broken icon.
icon_dir="$source_dir/Assets.xcassets/AppIcon.appiconset"
for icon in AppIcon-1024.png AppIcon-1024-dark.png AppIcon-1024-tinted.png; do
    if [[ ! -s "$icon_dir/$icon" ]]; then
        echo "Missing app icon artwork: $icon_dir/$icon" >&2
        exit 1
    fi
    icon_info="$(/usr/bin/sips -g pixelWidth -g pixelHeight -g hasAlpha "$icon_dir/$icon" 2>/dev/null)"
    if ! grep -q 'pixelWidth: 1024' <<< "$icon_info" ||
        ! grep -q 'pixelHeight: 1024' <<< "$icon_info" ||
        ! grep -q 'hasAlpha: no' <<< "$icon_info"; then
        echo "$icon must be an opaque 1024 x 1024 PNG (found: $icon_info)" >&2
        exit 1
    fi
done

xcodegen_bin="${XCODEGEN:-xcodegen}"
if ! command -v "$xcodegen_bin" >/dev/null 2>&1; then
    echo "xcodegen not found: $xcodegen_bin (set XCODEGEN to its path)" >&2
    exit 1
fi

if ! (cd "$proj" && "$xcodegen_bin" generate); then
    echo "xcodegen generate failed (project.yml requires XcodeGen >= 2.46.0 for SwiftPM package traits)" >&2
    exit 1
fi
pbxproj="$proj/HootzGate0.xcodeproj/project.pbxproj"
# Verify the generated project really carries the FluidAudio trait selection.
# An older XcodeGen (or a dropped `traits` key) would silently fall back to
# FluidAudio's default traits and bundle the unused TTS lexicon again.
fluid_traits="$(python3 - "$pbxproj" <<'PY'
import re
import sys

text = open(sys.argv[1], encoding="utf-8").read()
if "https://github.com/FluidInference/FluidAudio.git" not in text:
    sys.exit("FluidAudio package reference is missing from the generated project")
blocks = re.findall(r"traits = \((.*?)\);", text, re.S)
if len(blocks) != 1:
    sys.exit(
        "expected exactly one package traits list (FluidAudio Diarizer), "
        f"found {len(blocks)}; XcodeGen >= 2.46.0 is required"
    )
traits = [part.strip().strip('"') for part in blocks[0].split(",") if part.strip()]
print(",".join(traits))
PY
)" || {
    echo "Could not verify FluidAudio package traits in $pbxproj" >&2
    exit 1
}
if [[ "$fluid_traits" != "Diarizer" ]]; then
    echo "FluidAudio package traits must be exactly [Diarizer] (found: ${fluid_traits:-none})" >&2
    exit 1
fi
echo "FluidAudio package traits: $fluid_traits"
swiftpm="$proj/HootzGate0.xcodeproj/project.xcworkspace/xcshareddata/swiftpm"
mkdir -p "$swiftpm"
cp "$source_dir/Package.resolved" "$swiftpm/Package.resolved"
echo "Generated $proj/HootzGate0.xcodeproj"

sdk_version="$(xcrun --sdk iphoneos --show-sdk-version)"
if [[ "$sdk_version" != "27.0" ]]; then
    echo "Expected iOS SDK 27.0; found $sdk_version" >&2
    exit 1
fi
echo "iphoneos SDK $sdk_version"

packages_dir="${SOURCE_PACKAGES:-$work_dir/SourcePackages}"
mkdir -p "$packages_dir"

# Derived data: an optional caller-supplied cache (HOOTZ_DERIVED_DATA) or a
# fresh directory inside this run's throwaway work dir. The TWO uses below -
# xcodebuild's -derivedDataPath and the built app path - must always reference
# exactly this one variable. A supplied path is created if missing and is
# never removed here (the EXIT trap removes only "$work_dir").
derived_data="${HOOTZ_DERIVED_DATA:-$work_dir/DerivedData}"
mkdir -p "$derived_data"
derived_data="$(cd "$derived_data" && pwd)"
echo "DerivedData: $derived_data"

build_log="$(mktemp "$output_dir/hootz-polyglot-xcodebuild.XXXXXXXX")"
# Hosted Xcode may normalize package identities differently on a fresh
# checkout. Let it refresh the generated workspace's lockfile, then require
# the exact same package locations and revisions before we compile.
xcodebuild -resolvePackageDependencies \
    -project "$proj/HootzGate0.xcodeproj" \
    -scheme HootzGate0 \
    -derivedDataPath "$derived_data" \
    -packageDependencySCMToRegistryTransformation none \
    -skipPackageUpdates \
    -clonedSourcePackagesDirPath "$packages_dir" > "$build_log" 2>&1 || {
        echo "Package resolution failed; log: $build_log" >&2
        exit 1
    }

python3 - "$source_dir/Package.resolved" "$swiftpm/Package.resolved" <<'PY'
import json
import sys

def pins(path):
    with open(path, encoding="utf-8") as file:
        return {
            (pin["kind"], pin["location"].lower().removesuffix(".git"), pin["state"].get("version"),
             pin["state"].get("revision"), pin["state"].get("branch"))
            for pin in json.load(file)["pins"]
        }

expected, resolved = map(pins, sys.argv[1:])
if expected != resolved:
    for pin in sorted(expected - resolved, key=repr):
        print(f"Missing pinned dependency: {pin}", file=sys.stderr)
    for pin in sorted(resolved - expected, key=repr):
        print(f"Unexpected resolved dependency: {pin}", file=sys.stderr)
    sys.exit("Resolved dependencies differ from the checked-in pins.")
PY

xcodebuild -project "$proj/HootzGate0.xcodeproj" \
    -scheme HootzGate0 \
    -sdk iphoneos \
    -configuration Release \
    -destination 'generic/platform=iOS' \
    -derivedDataPath "$derived_data" \
    -packageDependencySCMToRegistryTransformation none \
    -disableAutomaticPackageResolution \
    -clonedSourcePackagesDirPath "$packages_dir" \
    CODE_SIGNING_ALLOWED=NO \
    CURRENT_PROJECT_VERSION="$build" \
    build >> "$build_log" 2>&1 || {
        echo "xcodebuild failed; log: $build_log" >&2
        exit 1
    }
grep -q '\*\* BUILD SUCCEEDED \*\*' "$build_log" || {
    echo "Build did not report success; log: $build_log" >&2
    exit 1
}

app="$derived_data/Build/Products/Release-iphoneos/HootzGate0.app"
if [[ ! -d "$app" ]]; then
    echo "No app bundle at $app" >&2
    exit 1
fi
binary="$app/HootzGate0"

# The real Release bundle must carry the compiled app icon, not just the
# editor preview. actool turns Assets.xcassets into Assets.car; the processed
# Info.plist names the primary icon set.
assets_car="$app/Assets.car"
if [[ ! -s "$assets_car" ]]; then
    echo "$app is missing its compiled asset catalog (Assets.car)" >&2
    exit 1
fi
processed_icon="$(/usr/bin/plutil -extract CFBundleIcons.CFBundlePrimaryIcon.CFBundleIconName raw "$app/Info.plist" 2>/dev/null || true)"
if [[ "$processed_icon" != "AppIcon" ]]; then
    echo "$app/Info.plist does not declare AppIcon as its primary icon (found: ${processed_icon:-none})" >&2
    exit 1
fi
if grep -qF 'None of the input catalogs contained a matching app icon set named "AppIcon"' "$build_log"; then
    echo "actool did not compile the AppIcon set; see $build_log" >&2
    exit 1
fi
icon_renditions="$(/usr/bin/assetutil --info "$assets_car" | python3 -c '
import json, sys
assets = json.load(sys.stdin)
def label(asset):
    return " ".join(str(asset.get(key, "")) for key in ("Name", "RenditionName"))
icons = [asset for asset in assets if "AppIcon" in label(asset)]
appearances = " ".join(str(asset.get("Appearance", "")) for asset in icons).lower()
if not icons or "dark" not in appearances or "tint" not in appearances:
    sys.exit(1)
print(len(icons))
')" || {
    echo "Assets.car does not contain AppIcon renditions for default, dark and tinted appearances" >&2
    exit 1
}
echo "AppIcon renditions in Assets.car: $icon_renditions"

# The MLX Metal library must be in the bundle: the app cannot run any MLX
# compute without the exact default.metallib SwiftPM copied from mlx-swift.
metallib="$app/mlx-swift_Cmlx.bundle/default.metallib"
if [[ ! -s "$metallib" ]]; then
    echo "$app is missing MLX default.metallib (mlx-swift_Cmlx.bundle)" >&2
    exit 1
fi
echo "MLX Metal library: ${metallib#"$app"/}"

# Xcode's Extract App Intents Metadata step ran during the build (see the
# appintentsmetadataprocessor invocation for target HootzGate0 in
# artifacts/xcodegen-check/build-polyglot-full3.log); the bundle it wrote is
# copied along with the app. If it is genuinely absent, fail instead of
# shipping a silent regression of the Siri metadata.
siri_metadata="$app/Metadata.appintents"
if [[ ! -s "$siri_metadata/extract.actionsdata" || ! -s "$siri_metadata/version.json" ]]; then
    echo "$app is missing Metadata.appintents (Xcode Extract App Intents Metadata did not run; see $build_log)" >&2
    exit 1
fi
require_in_file "$siri_metadata/extract.actionsdata" '"OpenHootzRecorderIntent"'
require_in_file "$siri_metadata/extract.actionsdata" '"StartHootzRecordingIntent"'
# Ask Hootz is compiled only under HOOTZ_PRIVACY, which HootzGate0 defines in
# project.yml alongside HOOTZ_LIVE_ACTIVITY.
require_in_file "$siri_metadata/extract.actionsdata" '"AskHootzIntent"'
require_in_file "$siri_metadata/extract.actionsdata" '"RecordingControlIntent"'
require_in_file "$siri_metadata/extract.actionsdata" 'Open ${applicationName} Recorder'
require_in_file "$siri_metadata/extract.actionsdata" 'Start a ${applicationName} recording'
require_in_file "$siri_metadata/extract.actionsdata" '打开 ${applicationName} 录音机'
require_in_file "$siri_metadata/extract.actionsdata" '用 ${applicationName} 开始录音'

# No embedded model weights: this build downloads weights on device.
if [[ -n "$(find "$app" -type f \( -name '*.safetensors' -o -name '*.gguf' -o -name '*.bin' \) -print -quit)" ]]; then
    echo "$app embeds model weight files; Hootz downloads weights on device" >&2
    exit 1
fi

# Localizable.xcstrings must have been compiled into runtime localization
# resources (.lproj/Localizable.strings or Localizable.loctable); shipping the
# raw .xcstrings alone would leave the UI untranslated.
if [[ -z "$(find "$app" -maxdepth 3 \( -name 'Localizable.strings' -o -name 'Localizable.loctable' -o -name 'Localizable.stringsdict' \) -print -quit)" ]]; then
    echo "$app is missing compiled Localizable localization resources (Localizable.xcstrings was not compiled into the bundle)" >&2
    exit 1
fi

# The app privacy manifest must be in the bundle root and declare no tracking
# with the app-owned required-reason categories intact. Verified by parsing the
# built plist (XML or binary) with plistlib so an Xcode format change cannot
# hide a dropped declaration. This is not an SDK privacy report.
privacy_manifest="$app/PrivacyInfo.xcprivacy"
if [[ ! -s "$privacy_manifest" ]]; then
    echo "$app is missing PrivacyInfo.xcprivacy (app privacy manifest was not copied)" >&2
    exit 1
fi
/usr/bin/plutil -lint "$privacy_manifest" >/dev/null
privacy_category_count="$(python3 - "$privacy_manifest" <<'PY'
import plistlib
import sys

with open(sys.argv[1], "rb") as handle:
    manifest = plistlib.load(handle)
if manifest.get("NSPrivacyTracking") is not False:
    sys.exit("NSPrivacyTracking must be false")
if manifest.get("NSPrivacyCollectedDataTypes"):
    sys.exit("NSPrivacyCollectedDataTypes must be empty")
categories = {}
for entry in manifest.get("NSPrivacyAccessedAPITypes", []):
    categories[entry.get("NSPrivacyAccessedAPIType")] = set(entry.get("NSPrivacyAccessedAPITypeReasons", []))
expected = {
    "NSPrivacyAccessedAPICategoryUserDefaults": {"CA92.1"},
    "NSPrivacyAccessedAPICategoryFileTimestamp": {"C617.1", "3B52.1"},
    "NSPrivacyAccessedAPICategoryDiskSpace": {"85F4.1", "E174.1"},
}
for category, reasons in expected.items():
    if not reasons <= categories.get(category, set()):
        sys.exit(f"missing required-reason declaration for {category}")
print(len(categories))
PY
)" || {
    echo "$privacy_manifest is missing required privacy declarations" >&2
    exit 1
}
echo "PrivacyInfo.xcprivacy required-reason categories: $privacy_category_count"

# Recording Live Activity widget extension. The Release app must embed exactly
# one appex under PlugIns, built from the same shared activity/intent sources
# as the app, with version metadata matching the app build.
plugins_dir="$app/PlugIns"
appex="$plugins_dir/HootzRecordingActivity.appex"
extension_bundle_id="$bundle_id.recordingactivity"
if [[ ! -d "$plugins_dir" ]]; then
    echo "$app is missing PlugIns (the recording Live Activity extension was not embedded)" >&2
    exit 1
fi
embedded_plugins="$(find "$plugins_dir" -mindepth 1 -maxdepth 1 -print | sort)"
if [[ "$embedded_plugins" != "$appex" ]]; then
    echo "Unexpected PlugIns contents in $app (expected only HootzRecordingActivity.appex): ${embedded_plugins:-none}" >&2
    exit 1
fi
appex_binary="$appex/HootzRecordingActivity"
if [[ ! -x "$appex_binary" || ! -f "$appex/Info.plist" ]]; then
    echo "$appex is missing its executable or Info.plist" >&2
    exit 1
fi
/usr/bin/plutil -lint "$appex/Info.plist"
[[ "$(plutil_extract "$appex/Info.plist" CFBundleIdentifier)" == "$extension_bundle_id" ]] || {
    echo "Unexpected widget extension bundle identifier (expected $extension_bundle_id)" >&2
    exit 1
}
[[ "$(plutil_extract "$appex/Info.plist" CFBundleExecutable)" == "HootzRecordingActivity" ]] || {
    echo "The widget extension executable name changed from HootzRecordingActivity" >&2
    exit 1
}
[[ "$(plutil_extract "$appex/Info.plist" CFBundlePackageType)" == "XPC!" ]] || {
    echo "The widget extension is not packaged as an XPC! app extension" >&2
    exit 1
}
[[ "$(plutil_extract "$appex/Info.plist" NSExtension.NSExtensionPointIdentifier)" == "com.apple.widgetkit-extension" ]] || {
    echo "The widget extension does not declare the WidgetKit extension point" >&2
    exit 1
}
[[ "$(plutil_extract "$appex/Info.plist" CFBundleVersion)" == "$build" ]] || {
    echo "Widget extension CFBundleVersion does not match app build $build (found: $(plutil_extract "$appex/Info.plist" CFBundleVersion))" >&2
    exit 1
}
marketing_version="$(plutil_extract "$app/Info.plist" CFBundleShortVersionString)"
[[ "$marketing_version" =~ ^[0-9]+[.][0-9]+([.][0-9]+)?$ ]] || {
    echo "The app has no valid CFBundleShortVersionString (found: $marketing_version)" >&2
    exit 1
}
[[ "$(plutil_extract "$appex/Info.plist" CFBundleShortVersionString)" == "$marketing_version" ]] || {
    echo "Widget extension CFBundleShortVersionString does not match the app ($marketing_version)" >&2
    exit 1
}
[[ "$(plutil_extract "$appex/Info.plist" MinimumOSVersion)" == "27.0" ]] || {
    echo "Widget extension MinimumOSVersion is not 27.0" >&2
    exit 1
}
# The widget's own App Intents metadata must be present and describe the
# shared Live Activity control intent used by its Stop button.
appex_metadata="$appex/Metadata.appintents"
if [[ ! -s "$appex_metadata/extract.actionsdata" || ! -s "$appex_metadata/version.json" ]]; then
    echo "$appex is missing Metadata.appintents (Xcode Extract App Intents Metadata did not run for HootzRecordingActivity; see $build_log)" >&2
    exit 1
fi
require_in_file "$appex_metadata/extract.actionsdata" '"RecordingControlIntent"'

# FluidAudio is declared with traits = (Diarizer): the unused TTS lexicon
# bundle and the unused NeMo text-normalization binary must not ship or link.
if [[ -n "$(find "$app" -iname '*LuxTts*' -print -quit)" ]]; then
    echo "$app still bundles FluidAudio LuxTTS TTS resources (the TTS trait is active)" >&2
    exit 1
fi
if [[ -n "$(find "$app" -iname '*NemoTextProcessing*' -print -quit)" ]]; then
    echo "$app still bundles FluidAudio NemoTextProcessing resources" >&2
    exit 1
fi
app_symbols="$(xcrun nm -gU "$binary" 2>/dev/null || true)"
# ModelNames.LuxTts is core Apache-2.0 model-download metadata (file-name and
# variant string constants), not the TTS engine and not the GPL/CC-BY-SA lexicon.
# The authoritative L-A guards are the absent resource bundles above. Exclude
# only that metadata from the symbol guard so real TTS/Nemo engine code is still
# caught (the TTS sources are #if TTS and compile out under traits=[Diarizer]).
tts_engine_symbols="$(grep -E 'NemoTextProcessing|LuxTts|LuxTTS' <<< "$app_symbols" | grep -v 'ModelNames' || true)"
if [[ -n "$tts_engine_symbols" ]]; then
    echo "$binary still links FluidAudio TTS/Nemo engine code (the Diarizer-only trait was not applied)" >&2
    exit 1
fi
echo "FluidAudio TTS/Nemo resources absent: Diarizer-only build verified"

# The linker can add an ad hoc signature. Leave signing to the device
# installer, and strip any signature the build left behind from both the app
# executable and the embedded widget extension executable.
strip_unsigned_binary() {
    local target="$1"
    if /usr/bin/codesign --display "$target" >/dev/null 2>&1; then
        /usr/bin/codesign --remove-signature "$target"
    fi
    if /usr/bin/codesign --display "$target" >/dev/null 2>&1; then
        echo "Unexpected signature on the packaged executable: $target" >&2
        exit 1
    fi
    # No entitlements: the bundle must carry no entitlement properties at all.
    if /usr/bin/codesign -d --entitlements :- "$target" 2>/dev/null | grep -q .; then
        echo "Unexpected entitlements on $target" >&2
        exit 1
    fi
}
rm -rf "$app/_CodeSignature" "$appex/_CodeSignature"
strip_unsigned_binary "$binary"
strip_unsigned_binary "$appex_binary"
[[ "$(xcrun lipo -archs "$binary")" == "arm64" ]]
build_info="$(xcrun vtool -show-build "$binary")"
grep -Eq '^[[:space:]]*platform IOS[[:space:]]*$' <<< "$build_info"
grep -Eq '^[[:space:]]*minos 27\.0[[:space:]]*$' <<< "$build_info"
echo "$build_info"
[[ "$(xcrun lipo -archs "$appex_binary")" == "arm64" ]]
appex_build_info="$(xcrun vtool -show-build "$appex_binary")"
grep -Eq '^[[:space:]]*platform IOS[[:space:]]*$' <<< "$appex_build_info"
grep -Eq '^[[:space:]]*minos 27\.0[[:space:]]*$' <<< "$appex_build_info"
echo "$appex_build_info"

# Verify the compiled identity and permission metadata from the source plist.
/usr/bin/plutil -replace CFBundleVersion -string "$build" "$app/Info.plist"
[[ "$(plutil_extract "$app/Info.plist" NSMicrophoneUsageDescription)" == Hootz\ * ]] || {
    echo "The build is missing the Hootz microphone permission copy" >&2
    exit 1
}
[[ "$(plutil_extract "$app/Info.plist" NSFaceIDUsageDescription)" == Hootz\ * ]] || {
    echo "The build is missing the Hootz Face ID permission copy" >&2
    exit 1
}
[[ "$(plutil_extract "$app/Info.plist" NSSupportsLiveActivities)" == "true" ]] || {
    echo "The build does not declare NSSupportsLiveActivities" >&2
    exit 1
}
/usr/bin/plutil -lint "$app/Info.plist"
[[ "$(plutil_extract "$app/Info.plist" CFBundleIdentifier)" == "$bundle_id" ]] || {
    echo "Unexpected bundle identifier in $app/Info.plist (expected $bundle_id)" >&2
    exit 1
}
[[ "$(plutil_extract "$app/Info.plist" CFBundleDisplayName)" == "Hootz" ]] || {
    echo "The build did not declare the Hootz display name in $app/Info.plist" >&2
    exit 1
}
[[ "$(plutil_extract "$app/Info.plist" CFBundleExecutable)" == "HootzGate0" ]] || {
    echo "The app executable name changed from HootzGate0" >&2
    exit 1
}
[[ "$(plutil_extract "$app/Info.plist" CFBundleVersion)" == "$build" ]] || {
    echo "Failed to stamp CFBundleVersion $build in $app/Info.plist" >&2
    exit 1
}
if [[ "$(/usr/libexec/PlistBuddy -c 'Print UIBackgroundModes:0' "$app/Info.plist")" != "audio" ]]; then
    echo "The app is missing its background audio declaration" >&2
    exit 1
fi

# Package a fresh Payload with the app exactly as verified above.
archive_dir="$work_dir/archive"
payload="$archive_dir/Payload"
mkdir -p "$payload"
cp -R "$app" "$payload/HootzGate0.app"
(cd "$archive_dir" && COPYFILE_DISABLE=1 /usr/bin/zip -X -q -r "$name" Payload)
/usr/bin/unzip -tq "$archive_dir/$name"
# The IPA itself — not just the build product — must carry the compiled icon
# catalog, the Hootz display name/primary icon declaration, the permission and
# Live Activity declarations, and the embedded widget extension.
if ! /usr/bin/unzip -p "$archive_dir/$name" 'Payload/HootzGate0.app/Assets.car' \
        > "$work_dir/archived.Assets.car" || ! cmp -s "$assets_car" "$work_dir/archived.Assets.car"; then
    echo "$name does not contain the compiled AppIcon catalog" >&2
    exit 1
fi
archived_plist="$work_dir/archived.Info.plist"
if ! /usr/bin/unzip -p "$archive_dir/$name" 'Payload/HootzGate0.app/Info.plist' \
        > "$archived_plist"; then
    echo "$name does not contain Payload/HootzGate0.app/Info.plist" >&2
    exit 1
fi
[[ "$(plutil_extract "$archived_plist" CFBundleDisplayName)" == "Hootz" ]] || {
    echo "$name does not install with the Hootz display name" >&2
    exit 1
}
[[ "$(plutil_extract "$archived_plist" CFBundleShortVersionString)" == "$marketing_version" ]] || {
    echo "$name does not install with Hootz version $marketing_version" >&2
    exit 1
}
[[ "$(plutil_extract "$archived_plist" CFBundleIcons.CFBundlePrimaryIcon.CFBundleIconName)" == "AppIcon" ]] || {
    echo "$name does not declare AppIcon as its primary icon" >&2
    exit 1
}
[[ "$(plutil_extract "$archived_plist" NSSupportsLiveActivities)" == "true" ]] || {
    echo "$name does not declare NSSupportsLiveActivities" >&2
    exit 1
}
[[ "$(plutil_extract "$archived_plist" NSFaceIDUsageDescription)" == Hootz\ * ]] || {
    echo "$name is missing the Hootz Face ID usage description" >&2
    exit 1
}
archived_appex_plist="$work_dir/archived.appex.Info.plist"
if ! /usr/bin/unzip -p "$archive_dir/$name" 'Payload/HootzGate0.app/PlugIns/HootzRecordingActivity.appex/Info.plist' \
        > "$archived_appex_plist"; then
    echo "$name does not embed the HootzRecordingActivity widget extension" >&2
    exit 1
fi
[[ "$(plutil_extract "$archived_appex_plist" CFBundleIdentifier)" == "$extension_bundle_id" ]] || {
    echo "$name archives an unexpected widget extension bundle identifier" >&2
    exit 1
}
[[ "$(plutil_extract "$archived_appex_plist" NSExtension.NSExtensionPointIdentifier)" == "com.apple.widgetkit-extension" ]] || {
    echo "$name archives a widget extension without the WidgetKit extension point" >&2
    exit 1
}
[[ "$(plutil_extract "$archived_appex_plist" CFBundleVersion)" == "$build" ]] || {
    echo "$name archives a widget extension whose CFBundleVersion does not match build $build" >&2
    exit 1
}
[[ "$(plutil_extract "$archived_appex_plist" CFBundleShortVersionString)" == "$marketing_version" ]] || {
    echo "$name archives a widget extension whose version does not match Hootz $marketing_version" >&2
    exit 1
}
if ! /usr/bin/unzip -p "$archive_dir/$name" \
        'Payload/HootzGate0.app/PlugIns/HootzRecordingActivity.appex/HootzRecordingActivity' \
        > "$work_dir/archived.appex.binary" || ! cmp -s "$work_dir/archived.appex.binary" "$appex_binary"; then
    echo "$name does not contain the built HootzRecordingActivity extension executable" >&2
    exit 1
fi
if ! /usr/bin/unzip -p "$archive_dir/$name" \
        'Payload/HootzGate0.app/PlugIns/HootzRecordingActivity.appex/Metadata.appintents/extract.actionsdata' \
        > "$work_dir/archived.appex.actionsdata" || ! cmp -s "$work_dir/archived.appex.actionsdata" \
        "$appex_metadata/extract.actionsdata"; then
    echo "$name does not contain the generated widget App Intents metadata" >&2
    exit 1
fi
metadata_member='Payload/HootzGate0.app/Metadata.appintents/extract.actionsdata'
if ! /usr/bin/unzip -p "$archive_dir/$name" "$metadata_member" \
        > "$work_dir/archived.actionsdata"; then
    echo "$name does not contain $metadata_member" >&2
    exit 1
fi
if ! /usr/bin/cmp -s "$work_dir/archived.actionsdata" \
        "$app/Metadata.appintents/extract.actionsdata"; then
    echo "Siri metadata archived in $name differs from the generated file" >&2
    exit 1
fi
if ! /usr/bin/unzip -p "$archive_dir/$name" \
    'Payload/HootzGate0.app/mlx-swift_Cmlx.bundle/default.metallib' \
    > "$work_dir/archived.metallib" || ! cmp -s "$metallib" "$work_dir/archived.metallib"; then
    echo "$name does not contain MLX default.metallib" >&2
    exit 1
fi
archived_privacy="$work_dir/archived.PrivacyInfo.xcprivacy"
if ! /usr/bin/unzip -p "$archive_dir/$name" 'Payload/HootzGate0.app/PrivacyInfo.xcprivacy' \
        > "$archived_privacy" || ! cmp -s "$archived_privacy" "$privacy_manifest"; then
    echo "$name does not contain the app PrivacyInfo.xcprivacy privacy manifest" >&2
    exit 1
fi
if ! ln "$archive_dir/$name" "$output_dir/$name"; then
    echo "Could not publish $name without overwriting an existing file" >&2
    exit 1
fi
(cd "$output_dir" && /usr/bin/shasum -a 256 "$name")
