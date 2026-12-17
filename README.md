# Hootz

A private, on-device meeting notebook for iPhone. Hootz records or imports
meeting audio, transcribes it on the phone, separates speakers, and builds
grounded summaries, action items, day recaps, and a searchable library with
linked notes. "Ask" answers questions over your own library with tappable
citations to the exact transcript lines. English and Simplified Chinese.

- **No account, no server, no cloud inference.** Transcription, search, and
  generation run on-device, with Apple Intelligence where available or Qwen3
  via MLX for supported generation tasks. Downloadable model weights are
  downloaded from Hugging Face on first use and verified by SHA-256.
- **iOS 27.0+**, iPhone (arm64).
- Recording Live Activity (Lock Screen / Dynamic Island), Siri App Intents,
  device-owner app lock, and passphrase-encrypted portable backup via Files.

Hootz **2.0** opens on Today and gives Archive, Assistant, and Settings their
own destinations. Conversation details let you switch between Summary and
Transcript. Summarize reads each transcript chunk once to draft the summary
and extract tasks, events, and memories, then combines the chunk summaries.
See [the Hootz 2.0 design plan](DESIGN.md) for the screen flows and release checks.

> Status: personal beta. Builds are distributed as **unsigned IPAs** and
> sideloaded with [Sideloadly](https://sideloadly.io/) using a free Apple ID.

## Building

### GitHub Actions (no Mac needed)

1. Open the **Actions** tab → **Build unsigned IPA** → **Run workflow**.
2. Enter the build number (`CFBundleVersion`, e.g. `41`).
3. When the run finishes, download
   `HootzGate0-build<N>-unsigned.ipa` from the **Releases** page (the run
   summary and release notes carry the SHA-256).

The workflow runs by default on Avrea's macOS 27 Apple M5 Max runner
(`avrea-macos-27-16-vcpu`, billed to the $12/month free credit; the runner
dropdown also offers an 8-vCPU size and GitHub's free `xcode-27` runner as a
fallback). Either way it selects Xcode 27.0 / iPhoneOS 27.0 SDK and executes
the same `prototype/build-polyglot-ipa.sh` used for local Mac builds,
including all post-build verification: compiled
app icon, Siri App Intents metadata, MLX Metal library, privacy manifest,
localization resources, the embedded Live Activity extension, and the
FluidAudio Diarizer-only trait check (no TTS/Nemo resources).

### On a Mac with Xcode 27

```sh
brew install xcodegen        # >= 2.46.0 required (SwiftPM package traits)
bash prototype/build-polyglot-ipa.sh artifacts 41
```

The script generates the Xcode project from `prototype/project.yml`
(XcodeGen), resolves the pinned Swift packages (`prototype/Package.resolved`),
builds Release for arm64 iOS with code signing disabled, verifies the bundle,
and packages `artifacts/HootzGate0-build41-unsigned.ipa` with its SHA-256.

## Installing

Use Sideloadly on Windows or macOS with the **same Apple ID / signing
identity** as the previous install so the app updates in place and keeps its
library. The bundle ID is `com.hootz.gate0probe`.

## Repository layout

- `prototype/` — app source (SwiftUI), `project.yml` (XcodeGen), build and
  verification scripts, string catalog, privacy manifest, asset catalog, and
  the `live-activity/` widget extension sources.
- `.github/workflows/build-ipa.yml` — the CI build described above.

## License

Apache-2.0 — see [LICENSE](LICENSE). Third-party components and their
licenses are listed in [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).
Model weights downloaded at runtime are subject to their own licenses on
Hugging Face; they are not distributed in this repository or in the IPA.
