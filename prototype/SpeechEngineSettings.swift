import Foundation
import Speech
#if canImport(FluidAudio)
import FluidAudio
#endif

/// Pinned metadata for the Polyglot-Lion 8bit model, mirrored from the exact
/// Hugging Face revision `PolyglotModel.revision`
/// (knoveleng/polyglot-lion-0.6b-v1.5-mlx-8bit). Keeping this in a plain
/// (non-isolated) enum lets the transcriber validate the installation from any
/// execution context.
enum PolyglotModel {
    static let repoID = "knoveleng/polyglot-lion-0.6b-v1.5-mlx-8bit"
    static let revision = "2bcd41e6e9d70ac798ec2c84010940b105eea07d"

    static let modelDirectory = URL.applicationSupportDirectory
        .appending(path: "PolyglotLion", directoryHint: .isDirectory)

    /// Hidden staging directory next to the final folder (same volume so the
    /// final promotion is a rename, not a cross-volume copy).
    static let stagingDirectory = URL.applicationSupportDirectory
        .appending(path: ".PolyglotLion.download", directoryHint: .isDirectory)

    /// Name of the marker file written after a successful, fully validated
    /// install; records the pinned revision that produced the files.
    static let revisionMarkerFileName = ".polyglot-revision"

    struct FileSpec: Sendable {
        let name: String
        let expectedBytes: Int64
        /// SHA-256 for LFS-backed files (weights / large tokenizer), as
        /// reported by the HF API `blobs` metadata for the pinned revision.
        let sha256: String?

        init(_ name: String, _ expectedBytes: Int64, _ sha256: String? = nil) {
            self.name = name
            self.expectedBytes = expectedBytes
            self.sha256 = sha256
        }

        func matchesSize(of url: URL) -> Bool {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
                return false
            }
            return attributes[.type] as? FileAttributeType == .typeRegular
                && (attributes[.size] as? NSNumber)?.int64Value == expectedBytes
        }
    }

    /// Files needed by the local loader, with the sizes at the pinned revision.
    static let manifest: [FileSpec] = [
        FileSpec("added_tokens.json", 1_566),
        FileSpec("chat_template.json", 1_161),
        FileSpec("config.json", 7_315),
        FileSpec("generation_config.json", 131),
        FileSpec("merges.txt", 1_671_853),
        FileSpec("model.safetensors", 1_006_229_426,
                 "9de64fa057fc3925765dae774c6bfd64fa2fb0ccb5adcd6fde5ee5d1905aabf6"),
        FileSpec("model.safetensors.index.json", 71_815),
        FileSpec("preprocessor_config.json", 330),
        FileSpec("special_tokens_map.json", 1_008),
        FileSpec("tokenizer.json", 11_429_377,
                 "bd2a97b55c8f7f9c328c73ee9b9178771037e9f566dfca8e238a063d41cbac92"),
        FileSpec("tokenizer_config.json", 12_517),
        FileSpec("vocab.json", 2_776_833),
    ]

    static let approximateDownloadBytes = manifest.reduce(0) { $0 + $1.expectedBytes }

    /// Full installation check: the revision marker must match the pinned
    /// revision and every manifest file must be present with its exact
    /// expected size. Deliberately not a config.json-only check.
    static func isInstalled() -> Bool {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: modelDirectory.path) else { return false }

        let markerURL = modelDirectory.appending(path: revisionMarkerFileName)
        guard
            let marker = try? String(contentsOf: markerURL, encoding: .utf8),
            marker.trimmingCharacters(in: .whitespacesAndNewlines) == revision
        else { return false }

        return manifest.allSatisfy { $0.matchesSize(of: modelDirectory.appending(path: $0.name)) }
    }
}

enum SpeechEngineKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case appleEnglish
    case appleMandarin
    case parakeetUltra
    case polyglotLion

    var id: String { rawValue }

    var isApple: Bool {
        switch self {
        case .appleEnglish, .appleMandarin: true
        case .parakeetUltra, .polyglotLion: false
        }
    }

    var displayName: String {
        switch self {
        case .appleEnglish: "Apple · English"
        case .appleMandarin: "Apple · Mandarin"
        case .parakeetUltra: "Parakeet Ultra"
        case .polyglotLion: "Polyglot-Lion"
        }
    }

    /// The Parakeet Ultra on-device engine (distinct from the MLX/Polyglot
    /// path kept for legacy recordings and user choice).
    var isParakeetUltra: Bool { self == .parakeetUltra }
}

/// On-device speaker-diarization backend. FluidAudio's streaming
/// `DiarizerManager` is the default; Nemotron-3 is the second option. Both
/// produce anonymous `SpeakerSpan`s the transcript alignment already consumes.
enum SpeakerDiarizerEngine: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case fluidDiarizer
    case nemotron3

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .fluidDiarizer: "FluidAudio Diarizer"
        case .nemotron3: "Nemotron-3"
        }
    }
}

// MARK: - U1 readiness

/// Honest, plain-language readiness for one speech engine. Every value is
/// derived on demand from state that already exists (the Apple asset catalog,
/// the pinned Polyglot-Lion directory, the C7 storage snapshot). Nothing here
/// writes a flag or introduces a durable store.
struct SpeechEngineReadiness: Identifiable, Equatable, Sendable {
    enum State: Equatable, Sendable {
        /// The engine cannot transcribe on this device/build at all.
        case notAvailable(reason: String)
        /// Apple's on-device speech files for the chosen language are absent.
        case assetsMissing
        /// The Polyglot-Lion model is absent; `approximateBytes` is its
        /// pinned download size, never a guess.
        case modelMissing(approximateBytes: Int64?)
        case downloading(progress: Double)
        case ready
    }

    enum DeviceCompatibility: Equatable, Sendable {
        case supported
        case unsupported(reason: String)
        case unknown(reason: String)
    }

    let engine: SpeechEngineKind
    let state: State
    let compatibility: DeviceCompatibility
    /// On-disk bytes for this engine's installed files when known. Apple owns
    /// its asset storage, so those stay nil instead of being guessed.
    let installedBytes: Int64?
    /// Extra honest context: free space, last download failure, and so on.
    let note: String?

    var id: SpeechEngineKind { engine }
    var isReady: Bool { state == .ready }

    /// One plain sentence: what the phone can do right now.
    var stateText: String {
        switch state {
        case .ready:
            "Ready: this iPhone transcribes with \(engine.displayName) without a network."
        case .assetsMissing:
            "Not ready: Apple's \(languageName) speech files aren't downloaded. "
                + "Recording still works; transcripts wait until they are."
        case .modelMissing(let bytes):
            "Not ready: the \(engine.displayName) model isn't installed"
                + (bytes.map { " (about \($0.formatted(.byteCount(style: .file))) to download)" } ?? "")
                + ". Recording and search still work; Hootz won't switch to Apple on its own."
        case .downloading(let progress):
            "Downloading \(Int((min(max(progress, 0), 1) * 100).rounded(.down)))%. "
                + "Recording works now; transcripts wait for the download to finish."
        case .notAvailable(let reason):
            "Not available: \(reason) Recording and search still work."
        }
    }

    var compatibilityText: String {
        switch compatibility {
        case .supported:
            "Device: this iPhone reports Apple on-device recognition support."
        case .unsupported(let reason):
            "Device: \(reason)"
        case .unknown(let reason):
            "Device: unknown — \(reason)"
        }
    }

    var sizeText: String? {
        guard let installedBytes else { return nil }
        return "Installed: \(installedBytes.formatted(.byteCount(style: .file))) on this iPhone."
    }

    private var languageName: String {
        switch engine {
        case .appleEnglish: "English"
        case .appleMandarin: "Mandarin"
        case .parakeetUltra: "Parakeet Ultra"
        case .polyglotLion: "Polyglot-Lion"
        }
    }
}

/// One readiness snapshot for every engine, plus the C7 storage report the UI
/// already shows. The storage numbers are passed through, never recomputed.
struct SpeechReadinessReport: Equatable, Sendable {
    let selected: SpeechEngineKind
    let engines: [SpeechEngineReadiness]
    let storage: StorageAccountingReport

    func readiness(for engine: SpeechEngineKind) -> SpeechEngineReadiness? {
        engines.first { $0.engine == engine }
    }

    var selectedReadiness: SpeechEngineReadiness? { readiness(for: selected) }
    var isSelectedReady: Bool { selectedReadiness?.isReady ?? false }

    /// The single line shown before recording starts. It names the exact
    /// limitation and never implies capture or search stopped working.
    var summaryText: String {
        guard let selectedReadiness else { return "Checking the speech engine…" }
        return selectedReadiness.stateText
    }
}

enum SpeechReadiness {
    /// One tested default (Gate 2 · U1). Changing this changes only the
    /// recommendation text below; it never rewrites the user's choice.
    static let recommendedEngine: SpeechEngineKind = .appleEnglish

    static let recommendationText =
        "Default: Apple English (or Apple Mandarin for Mandarin). Choose "
        + "Polyglot-Lion 8-bit only when one conversation mixes English, "
        + "Mandarin or Singlish."

    static func appleLocaleIdentifier(for engine: SpeechEngineKind) -> String? {
        switch engine {
        case .appleEnglish: "en-US"
        case .appleMandarin: "zh-CN"
        case .parakeetUltra, .polyglotLion: nil
        }
    }

    /// Apple's per-locale on-device capability. `SFSpeechRecognizer` reports
    /// this without requesting permission; an unsupported locale or a device
    /// that cannot transcribe it locally is reported as such, not assumed.
    /// NOTE: this probes the legacy `SFSpeechRecognizer` capability, while the
    /// pipeline itself uses `SpeechTranscriber`/`SpeechAnalyzer`; the two can
    /// differ on some OS versions, so the label says exactly what was checked.
    @MainActor
    static func appleCompatibility(
        for engine: SpeechEngineKind
    ) -> SpeechEngineReadiness.DeviceCompatibility {
        guard SpeechTranscriber.isAvailable else {
            return .unsupported(
                reason: "Apple's on-device speech transcriber isn't available on this iPhone."
            )
        }
        guard let identifier = appleLocaleIdentifier(for: engine) else {
            return .unknown(reason: "no Apple language is selected for this engine.")
        }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: identifier)) else {
            return .unsupported(reason: "this iPhone has no Apple speech recognizer for \(identifier).")
        }
        guard recognizer.supportsOnDeviceRecognition else {
            return .unsupported(
                reason: "this iPhone can't transcribe \(identifier) on-device with Apple's recognizer."
            )
        }
        return .supported
    }

    /// Apple readiness from the asset catalog result already gathered by
    /// `SpeechProbe.checkAssets`/`AssetInventory`.
    static func apple(
        engine: SpeechEngineKind,
        compatibility: SpeechEngineReadiness.DeviceCompatibility,
        assetsInstalled: Bool,
        assetsCheckFailedReason: String?
    ) -> SpeechEngineReadiness {
        if case .unsupported(let reason) = compatibility {
            return SpeechEngineReadiness(
                engine: engine,
                state: .notAvailable(reason: reason),
                compatibility: compatibility,
                installedBytes: nil,
                note: nil
            )
        }
        if let assetsCheckFailedReason {
            return SpeechEngineReadiness(
                engine: engine,
                state: .notAvailable(
                    reason: "Hootz couldn't check Apple's speech files (\(assetsCheckFailedReason))."
                ),
                compatibility: compatibility,
                installedBytes: nil,
                note: nil
            )
        }
        return SpeechEngineReadiness(
            engine: engine,
            state: assetsInstalled ? .ready : .assetsMissing,
            compatibility: compatibility,
            installedBytes: nil,
            note: nil
        )
    }

    /// Whether this build can actually decode with Polyglot-Lion. Mirrors the
    /// `#if PERSONAL_BETA && canImport(MLXAudioSTT)` gate around the
    /// transcriber itself, so readiness can never claim an engine the binary
    /// does not contain.
    static var polyglotIncludedInBuild: Bool {
        #if PERSONAL_BETA && canImport(MLXAudioSTT)
        true
        #else
        false
        #endif
    }

    /// Polyglot-Lion readiness. Disk truth (`PolyglotModel.isInstalled()`)
    /// wins over the in-memory state; a running download is reported as such.
    /// The model's installed size comes from the C7 scan (`modelBytes`).
    @MainActor
    static func polyglot(
        modelState: SpeechEngineSettings.PolyglotModelState,
        modelBytes: Int64,
        usableFreeBytes: Int64?
    ) -> SpeechEngineReadiness {
        guard polyglotIncludedInBuild else {
            return SpeechEngineReadiness(
                engine: .polyglotLion,
                state: .notAvailable(reason: "this build contains Apple speech only."),
                compatibility: .unsupported(
                    reason: "this build doesn't include the Polyglot-Lion engine."
                ),
                installedBytes: nil,
                note: nil
            )
        }

        let compatibility = polyglotCompatibility()
        let installed = PolyglotModel.isInstalled()
        if installed {
            return SpeechEngineReadiness(
                engine: .polyglotLion,
                state: .ready,
                compatibility: compatibility,
                installedBytes: modelBytes > 0 ? modelBytes : PolyglotModel.approximateDownloadBytes,
                note: nil
            )
        }

        let needed = PolyglotModel.approximateDownloadBytes
        let spaceNote: String? = {
            guard let free = usableFreeBytes, free < needed else { return nil }
            return "Only \(free.formatted(.byteCount(style: .file))) is usable right now; "
                + "the model needs about \(needed.formatted(.byteCount(style: .file)))."
        }()

        switch modelState {
        case .downloading(let progress):
            return SpeechEngineReadiness(
                engine: .polyglotLion,
                state: .downloading(progress: progress),
                compatibility: compatibility,
                installedBytes: nil,
                note: spaceNote
            )
        case .failed(let message):
            return SpeechEngineReadiness(
                engine: .polyglotLion,
                state: .modelMissing(approximateBytes: needed),
                compatibility: compatibility,
                installedBytes: nil,
                note: "Last attempt: \(message)"
            )
        case .notDownloaded, .installed:
            return SpeechEngineReadiness(
                engine: .polyglotLion,
                state: .modelMissing(approximateBytes: needed),
                compatibility: compatibility,
                installedBytes: nil,
                note: spaceNote
            )
        }
    }

    /// The downloader performs no memory or Neural Engine gate today, so the
    /// honest answer is "unknown" rather than an invented requirement.
    static func polyglotCompatibility() -> SpeechEngineReadiness.DeviceCompatibility {
        .unknown(
            reason: "Hootz hasn't measured Polyglot-Lion memory or Neural Engine fit "
                + "on this iPhone yet."
        )
    }

    /// Whether this build can actually decode with Parakeet Ultra. Mirrors the
    /// `#if canImport(FluidAudio)` gate around the transcriber itself, so
    /// readiness can never claim an engine the binary does not contain.
    static var parakeetUltraIncludedInBuild: Bool {
        #if canImport(FluidAudio)
        true
        #else
        false
        #endif
    }

    /// Real device gate: Parakeet Ultra runs on Apple Silicon devices with
    /// iOS 17 or later. On anything else it is reported unsupported instead of
    /// guessed.
    static func parakeetUltraCompatibility() -> SpeechEngineReadiness.DeviceCompatibility {
        #if canImport(FluidAudio)
        if !SystemInfo.isAppleSilicon {
            return .unsupported(reason: "Parakeet Ultra needs an Apple Silicon iPhone.")
        }
        if #available(iOS 17, *) {
            return .supported
        } else {
            return .unsupported(reason: "Parakeet Ultra needs iOS 17 or later.")
        }
        #else
        return .unsupported(reason: "this build doesn't include the Parakeet Ultra engine.")
        #endif
    }

    /// Parakeet Ultra readiness. Disk truth (`AsrModels.modelsExist`) wins
    /// over the in-memory state; a running download is reported as such. The
    /// model's installed size comes from the C7 scan (`modelBytes`); FluidAudio
    /// owns the cache, so no pinned download byte count is invented here.
    static func parakeetUltra(
        modelState: SpeechEngineSettings.ParakeetUltraModelState,
        modelBytes: Int64,
        usableFreeBytes: Int64?
    ) -> SpeechEngineReadiness {
        guard parakeetUltraIncludedInBuild else {
            return SpeechEngineReadiness(
                engine: .parakeetUltra,
                state: .notAvailable(reason: "this build contains Apple speech only."),
                compatibility: .unsupported(
                    reason: "this build doesn't include the Parakeet Ultra engine."
                ),
                installedBytes: nil,
                note: nil
            )
        }

        let compatibility = parakeetUltraCompatibility()
        let installed = SpeechEngineSettings.isParakeetUltraModelInstalled()
        if installed {
            return SpeechEngineReadiness(
                engine: .parakeetUltra,
                state: .ready,
                compatibility: compatibility,
                installedBytes: modelBytes > 0 ? modelBytes : nil,
                note: nil
            )
        }

        switch modelState {
        case .downloading(let progress):
            return SpeechEngineReadiness(
                engine: .parakeetUltra,
                state: .downloading(progress: progress),
                compatibility: compatibility,
                installedBytes: nil,
                note: nil
            )
        case .failed(let message):
            return SpeechEngineReadiness(
                engine: .parakeetUltra,
                state: .modelMissing(approximateBytes: nil),
                compatibility: compatibility,
                installedBytes: nil,
                note: "Last attempt: \(message)"
            )
        case .notDownloaded, .installed:
            return SpeechEngineReadiness(
                engine: .parakeetUltra,
                state: .modelMissing(approximateBytes: nil),
                compatibility: compatibility,
                installedBytes: nil,
                note: nil
            )
        }
    }
}

// MARK: - Build 37: Qwen3 check results

/// What one explicit "Verify install" check of a Qwen3 size established. A
/// check that did not run cannot produce a `.verified`, so a success reported
/// through this type is always a real, completed one.
enum QwenVerificationOutcome: Equatable, Sendable {
    /// Every pinned file hashed to its pinned SHA-256 digest.
    case verified(weights: QwenAskWeights)
    /// Pinned files are missing or not the exact pinned size, so nothing was
    /// hashed. No verdict about their contents exists.
    case incomplete(weights: QwenAskWeights)
    /// At least one complete file hashed differently from its pinned digest.
    /// The failure marker is on disk now and the loader refuses the files.
    case integrityMismatch(weights: QwenAskWeights)
    /// The check was interrupted before it reached a verdict.
    case failed(weights: QwenAskWeights, cancelled: Bool)
    /// Nothing ran: a download owns the model right now.
    case skippedDownloadInProgress
}

/// Session-only positive evidence that one size's files hashed correctly.
/// Deliberately not persisted: a stored "verified" could outlive the files it
/// described, and a stale positive is worse than an honest "installed".
struct QwenVerificationRecord: Equatable, Sendable {
    let weights: QwenAskWeights
    let completedAt: Date
    /// Length of the explicit hash pass; nil when a download's own trailing
    /// check supplied this record.
    let milliseconds: Int64?
}

enum QwenRemovalOutcome: Equatable, Sendable {
    case removed(weights: QwenAskWeights, bytes: Int64)
    case nothingToRemove
    /// Nothing was deleted: a download, a check or another removal owns the
    /// model right now.
    case busy
}

@MainActor
@Observable
final class SpeechEngineSettings {
    static let shared = SpeechEngineSettings()

    private static let engineKey = "hootz.speechEngine"
    /// R2: the Qwen3 answer toggle. OFF by default and persisted separately
    /// from the transcription engine, because it changes only Ask.
    private static let qwenModelKey = "hootz.qwenModelSize"
    /// Build 37: which on-device engine answers Ask and writes summaries.
    /// `true` (the default) is Apple Intelligence — `SystemLanguageModel.default`
    /// — and `false` is Qwen3. On device only: no Private Cloud Compute is
    /// involved on either side of this choice.
    private static let prefersAppleIntelligenceKey = "hootz.prefersAppleIntelligence"
    /// U3+: which on-device speaker-diarization backend to run. Persisted and
    /// defaulted to FluidAudio's streaming Diarizer; Nemotron-3 is the second
    /// option.
    private static let diarizerEngineKey = "hootz.speakerDiarizerEngine"
    static let polyglotRepoID = PolyglotModel.repoID
    static let polyglotRevision = PolyglotModel.revision
    static let polyglotLegacy4BitDirectory = URL.applicationSupportDirectory
        .appending(path: "PolyglotLion4Bit", directoryHint: .isDirectory)
    static let polyglotApproximateDownloadBytes = PolyglotModel.approximateDownloadBytes

    static let polyglotModelDirectory = PolyglotModel.modelDirectory

    /// Real installation check for the transcriber: the pinned-revision marker
    /// must be present and every manifest file must match its exact expected
    /// size. Safe to call from any executor.
    nonisolated static func isPolyglotModelInstalled() -> Bool {
        PolyglotModel.isInstalled()
    }

    /// FluidAudio's Parakeet Ultra cache directory (Application Support /
    /// FluidAudio / Models / parakeet-ultra).
    nonisolated static var parakeetUltraModelDirectory: URL {
        #if canImport(FluidAudio)
        AsrModels.defaultCacheDirectory(for: .ultra)
        #else
        URL.applicationSupportDirectory
            .appending(path: "FluidAudio/Models/parakeet-ultra", directoryHint: .isDirectory)
        #endif
    }

    /// Real installation check for the Parakeet Ultra transcriber: FluidAudio's
    /// load-ready model-existence check, never a bare directory probe. Safe to
    /// call from any executor.
    nonisolated static func isParakeetUltraModelInstalled() -> Bool {
        #if canImport(FluidAudio)
        AsrModels.modelsExist(
            at: AsrModels.defaultCacheDirectory(for: .ultra),
            version: .ultra
        )
        #else
        false
        #endif
    }

    private var engineBacking: SpeechEngineKind
    private var polyglotStateBacking: PolyglotModelState = .notDownloaded
    private var parakeetUltraStateBacking: ParakeetUltraModelState = .notDownloaded
    private var diarizerEngineBacking: SpeakerDiarizerEngine = .fluidDiarizer
    private var qwenSelectionBacking: QwenAskWeights
    private var qwenStateBacking: QwenModelState = .notDownloaded
    /// Build 37: the persisted answer-engine choice (see
    /// `prefersAppleIntelligence`).
    private var prefersAppleIntelligenceBacking: Bool

    private(set) var polyglotModelState: PolyglotModelState {
        get { polyglotStateBacking }
        set { polyglotStateBacking = newValue }
    }

    private(set) var parakeetUltraModelState: ParakeetUltraModelState {
        get { parakeetUltraStateBacking }
        set { parakeetUltraStateBacking = newValue }
    }

    enum PolyglotModelState: Equatable {
        case notDownloaded
        case downloading(Double)
        case installed
        case failed(String)
    }

    enum ParakeetUltraModelState: Equatable {
        case notDownloaded
        case downloading(Double)
        case installed
        case failed(String)
    }

    /// R2: the optional Qwen3 answer model. Nothing here is downloaded
    /// implicitly; the toggle only chooses which engine answers a question.
    enum QwenModelState: Equatable {
        case notDownloaded
        case downloading(Double)
        case installed
        case failed(String)
    }

    var engine: SpeechEngineKind { engineBacking }

    /// The on-device speaker-diarization backend. Defaults to FluidAudio's
    /// streaming Diarizer; Nemotron-3 is the second option. Persisted.
    var diarizerEngine: SpeakerDiarizerEngine {
        get { diarizerEngineBacking }
        set {
            guard newValue != diarizerEngineBacking else { return }
            diarizerEngineBacking = newValue
            UserDefaults.standard.set(newValue.rawValue, forKey: Self.diarizerEngineKey)
        }
    }

    private init() {
        engineBacking = SpeechEngineKind(rawValue: UserDefaults.standard.string(forKey: Self.engineKey) ?? "")
            ?? .appleEnglish
        diarizerEngineBacking = UserDefaults.standard.string(forKey: Self.diarizerEngineKey)
            .flatMap(SpeakerDiarizerEngine.init(rawValue:)) ?? .fluidDiarizer
        qwenSelectionBacking = UserDefaults.standard.string(forKey: Self.qwenModelKey)
            .flatMap(QwenAskWeights.init(rawValue:)) ?? .small
        // Absent (a fresh install, or a build that never wrote the key) means
        // true: Apple Intelligence is the default on-device answer engine.
        prefersAppleIntelligenceBacking =
            UserDefaults.standard.object(forKey: Self.prefersAppleIntelligenceKey) as? Bool ?? true
    }

    func setEngine(_ kind: SpeechEngineKind) {
        engineBacking = kind
        UserDefaults.standard.set(kind.rawValue, forKey: Self.engineKey)
    }

    // MARK: - Build 37: answer engine

    /// Which on-device engine answers Ask and writes summaries: `true` is
    /// Apple Intelligence (`SystemLanguageModel.default`), `false` is Qwen3 at
    /// the size `qwenSelection` names. Persisted, default `true`, and on
    /// device only — Private Cloud Compute is never used on either side.
    var prefersAppleIntelligence: Bool {
        get { prefersAppleIntelligenceBacking }
        set {
            guard newValue != prefersAppleIntelligenceBacking else { return }
            prefersAppleIntelligenceBacking = newValue
            UserDefaults.standard.set(newValue, forKey: Self.prefersAppleIntelligenceKey)
            DownstreamService.noteCapabilityChanged()
        }
    }

    func setPrefersAppleIntelligence(_ enabled: Bool) {
        prefersAppleIntelligence = enabled
    }

    var appleLocaleIdentifier: String? {
        switch engineBacking {
        case .appleEnglish: "en-US"
        case .appleMandarin: "zh-CN"
        case .parakeetUltra, .polyglotLion: nil
        }
    }

    func setPolyglotState(_ state: PolyglotModelState) {
        polyglotModelState = state
    }

    func refreshPolyglotModelState() {
        if case .downloading = polyglotModelState { return }
        polyglotModelState = Self.isPolyglotModelInstalled() ? .installed : .notDownloaded
    }

    /// U1 verify-after-install: re-check the pinned revision marker and every
    /// manifest file size on disk instead of trusting an earlier state. An
    /// active download owns the state and is never overridden here.
    @discardableResult
    func verifyPolyglotModel() -> Bool {
        let installed = Self.isPolyglotModelInstalled()
        if case .downloading = polyglotModelState { return installed }
        polyglotModelState = installed ? .installed : .notDownloaded
        return installed
    }

    /// U1 removal: deletes the verified model directory and any staging
    /// leftovers. The engine choice is deliberately kept, so capture and
    /// ordinary search continue and the app reports the missing model instead
    /// of switching to Apple silently.
    @discardableResult
    func removePolyglotModel() -> Bool {
        let files = FileManager.default
        var removed = false
        for url in [PolyglotModel.modelDirectory, PolyglotModel.stagingDirectory]
        where files.fileExists(atPath: url.path) {
            try? files.removeItem(at: url)
            removed = true
        }
        if removed { polyglotModelState = .notDownloaded }
        return removed
    }

    func removeLegacy4BitModelIfPresent() -> Bool {
        guard FileManager.default.fileExists(atPath: Self.polyglotLegacy4BitDirectory.path) else { return false }
        try? FileManager.default.removeItem(at: Self.polyglotLegacy4BitDirectory)
        return true
    }

    // MARK: - Parakeet Ultra (FluidAudio ASR) install / verify / remove

    func setParakeetUltraState(_ state: ParakeetUltraModelState) {
        parakeetUltraModelState = state
    }

    func refreshParakeetUltraModelState() {
        if case .downloading = parakeetUltraModelState { return }
        parakeetUltraModelState = Self.isParakeetUltraModelInstalled() ? .installed : .notDownloaded
    }

    /// One Parakeet Ultra download attempt in flight; a second call is a no-op.
    private var parakeetUltraDownloadTask: Task<Void, Never>?

    /// True while a Parakeet Ultra download owns the state.
    var parakeetUltraDownloadInProgress: Bool {
        if case .downloading = parakeetUltraModelState { return true }
        return parakeetUltraDownloadTask != nil
    }

    /// Downloads (or loads, when already cached) the Parakeet Ultra models via
    /// FluidAudio. Progress is mapped onto the download state machine so the
    /// Settings UI keeps its existing progress surface.
    func downloadParakeetUltraModel() async {
        guard parakeetUltraDownloadTask == nil else { return }
        if Self.isParakeetUltraModelInstalled() {
            parakeetUltraModelState = .installed
            return
        }
        let task = Task { @MainActor in await self.performParakeetUltraInstall() }
        parakeetUltraDownloadTask = task
        await task.value
        parakeetUltraDownloadTask = nil
    }

    func cancelParakeetUltraDownload() {
        parakeetUltraDownloadTask?.cancel()
    }

    private func performParakeetUltraInstall() async {
        #if canImport(FluidAudio)
        parakeetUltraModelState = .downloading(0)
        do {
            _ = try await AsrModels.downloadAndLoad(
                version: .ultra,
                progressHandler: { progress in
                    let fraction = min(max(progress.fractionCompleted, 0), 0.99)
                    Task { @MainActor in
                        self.parakeetUltraModelState = .downloading(fraction)
                    }
                }
            )
            parakeetUltraModelState = .installed
        } catch {
            if Task.isCancelled {
                parakeetUltraModelState = .notDownloaded
            } else {
                parakeetUltraModelState = .failed(
                    "Download stopped: \(error.localizedDescription)"
                )
            }
        }
        #else
        parakeetUltraModelState = .failed(
            "This build doesn't include the Parakeet Ultra engine."
        )
        #endif
    }

    /// U1 verify-after-install: FluidAudio's own model-validity check (loads
    /// every model component on the CPU) instead of trusting an earlier state.
    @discardableResult
    func verifyParakeetUltraModel() async -> Bool {
        #if canImport(FluidAudio)
        if case .downloading = parakeetUltraModelState {
            return Self.isParakeetUltraModelInstalled()
        }
        do {
            let valid = try await AsrModels.isModelValid(version: .ultra)
            parakeetUltraModelState = valid ? .installed : .failed(
                "The Parakeet Ultra model files are missing or the wrong size. "
                    + "Remove the model, then download it again."
            )
            return valid
        } catch {
            parakeetUltraModelState = .failed("Verify failed: \(error.localizedDescription)")
            return false
        }
        #else
        return false
        #endif
    }

    /// U1 removal: deletes FluidAudio's Parakeet Ultra cache directory. The
    /// engine choice is deliberately kept.
    @discardableResult
    func removeParakeetUltraModel() -> Bool {
        let directory = Self.parakeetUltraModelDirectory
        let files = FileManager.default
        guard files.fileExists(atPath: directory.path) else { return false }
        do {
            try files.removeItem(at: directory)
            parakeetUltraModelState = .notDownloaded
            return true
        } catch {
            return false
        }
    }

    // MARK: - On-device Qwen3

    var qwenSelection: QwenAskWeights {
        get { qwenSelectionBacking }
        set {
            guard !qwenDownloadInProgress else { return }
            qwenSelectionBacking = newValue
            UserDefaults.standard.set(newValue.rawValue, forKey: Self.qwenModelKey)
            refreshQwenModelState()
        }
    }

    var qwenDownloadInProgress: Bool {
        if case .downloading = qwenModelState { return true }
        return false
    }

    private(set) var qwenModelState: QwenModelState {
        get { qwenStateBacking }
        set { qwenStateBacking = newValue }
    }

    func setQwenModelState(_ state: QwenModelState) {
        qwenModelState = state
    }

    /// Build 37: what is measured on disk for each size. Refreshed off the
    /// main actor; Settings reads this instead of touching the filesystem on
    /// every render.
    private(set) var qwenInstallStatus: [QwenAskWeights: QwenAskInstallStatus] = [:]

    /// Session-only evidence that one size's files hashed correctly (see
    /// `QwenVerificationRecord`).
    private(set) var qwenLastVerification: QwenVerificationRecord?

    private var qwenRefreshID = 0
    private var qwenVerificationTask: Task<QwenVerificationOutcome, Never>?
    private(set) var qwenRemovalInProgress = false

    /// Disk truth wins unless a download owns the state. Build 37: the disk is
    /// measured off the main actor, so a result that arrives after a newer
    /// refresh, or after a download started, is dropped instead of applied.
    func refreshQwenModelState() {
        if case .downloading = qwenModelState { return }
        qwenRefreshID += 1
        let id = qwenRefreshID
        Task { @MainActor in
            let statuses = await Self.measureQwenInstall()
            guard id == self.qwenRefreshID else { return }
            self.applyQwenInstallStatuses(statuses, keepingFailureMessage: false)
        }
    }

    /// Re-measure both sizes off the main actor and apply the result.
    func refreshQwenInstallStatus(keepingFailureMessage: Bool) async {
        let statuses = await Self.measureQwenInstall()
        applyQwenInstallStatuses(statuses, keepingFailureMessage: keepingFailureMessage)
    }

    /// One attribute-only pass over both sizes' cache directories. Safe from
    /// any executor; never call it on the main actor for a UI refresh.
    nonisolated static func measureQwenInstall() async -> [QwenAskWeights: QwenAskInstallStatus] {
        let worker = Task.detached(priority: .utility) {
            var statuses: [QwenAskWeights: QwenAskInstallStatus] = [:]
            for weights in QwenAskWeights.allCases {
                statuses[weights] = weights.installStatus()
            }
            return statuses
        }
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private func applyQwenInstallStatuses(
        _ statuses: [QwenAskWeights: QwenAskInstallStatus],
        keepingFailureMessage: Bool
    ) {
        qwenInstallStatus = statuses
        if case .downloading = qwenModelState { return }
        if keepingFailureMessage, case .failed = qwenModelState { return }
        qwenModelState = statuses[qwenSelection]?.isInstalled == true ? .installed : .notDownloaded
    }

    var qwenVerificationInProgress: Bool { qwenVerificationTask != nil }

    /// Build 37: the explicit checksum check. A second call while one is
    /// running awaits the *same* result — it never returns early — so a
    /// double tap on "Verify install" can no longer report success before any
    /// file has been hashed, and both callers see the real verdict.
    @discardableResult
    func verifyQwenModel() async -> QwenVerificationOutcome {
        if let running = qwenVerificationTask {
            return await running.value
        }
        guard !qwenDownloadInProgress else { return .skippedDownloadInProgress }
        let selection = qwenSelection
        let startedAt = Date()
        let work = Task<QwenVerificationOutcome, Never> {
            await Self.verifyQwenOnDisk(weights: selection)
        }
        qwenVerificationTask = work
        let outcome = await work.value
        // Only the caller that started `work` reaches this line; a coalesced
        // duplicate returned above. Nothing else writes this slot meanwhile.
        qwenVerificationTask = nil

        let milliseconds = Self.milliseconds(from: startedAt, to: Date())
        switch outcome {
        case .verified(let weights) where qwenSelection == weights:
            qwenModelState = .installed
            qwenLastVerification = QwenVerificationRecord(
                weights: weights, completedAt: Date(), milliseconds: milliseconds
            )
        case .integrityMismatch(let weights) where qwenSelection == weights:
            qwenModelState = .failed(
                "A file didn't match its checksum. Remove the model, then download it again."
            )
        case .incomplete(let weights) where qwenSelection == weights:
            qwenModelState = .failed(
                "Model files are missing or the wrong size. Download again; finished files are kept."
            )
        default:
            break
        }
        // A mismatch leaves a marker and a pass removes one, so the cached
        // disk picture is re-measured (off the main actor) before returning.
        await refreshQwenInstallStatus(keepingFailureMessage: true)
        return outcome
    }

    /// Build 37: record that every pinned file of `weights` hashed to its
    /// digest just now — used by the download path, which hashes before it
    /// returns. Session-only on purpose.
    func noteQwenFilesVerified(_ weights: QwenAskWeights, milliseconds: Int64?) {
        guard qwenSelection == weights else { return }
        qwenLastVerification = QwenVerificationRecord(
            weights: weights, completedAt: Date(), milliseconds: milliseconds
        )
    }

    /// Build 37: remove the selected size. The Ask lease is held for the whole
    /// removal, so the files are never deleted under a loaded model.
    func removeQwenModel() async throws -> QwenRemovalOutcome {
        guard !qwenDownloadInProgress, !qwenVerificationInProgress, !qwenRemovalInProgress else {
            return .busy
        }
        let selection = qwenSelection
        guard FileManager.default.fileExists(atPath: selection.repoCacheDirectory.path) else {
            return .nothingToRemove
        }
        let freedBytes = qwenInstallStatus[selection]?.cacheDirectoryBytes ?? 0

        qwenRemovalInProgress = true
        defer { qwenRemovalInProgress = false }
        await ModelMemoryArbiter.shared.acquireAskLease()
        let outcome: QwenRemovalOutcome
        do {
            try FileManager.default.removeItem(at: selection.repoCacheDirectory)
            outcome = .removed(weights: selection, bytes: freedBytes)
        } catch {
            await ModelMemoryArbiter.shared.releaseAskLease()
            throw error
        }
        await ModelMemoryArbiter.shared.releaseAskLease()

        if qwenSelection == selection {
            qwenModelState = .notDownloaded
            if qwenLastVerification?.weights == selection { qwenLastVerification = nil }
        }
        await refreshQwenInstallStatus(keepingFailureMessage: false)
        return outcome
    }

    // MARK: - Qwen3 hash pass

    nonisolated private static func verifyQwenOnDisk(
        weights: QwenAskWeights
    ) async -> QwenVerificationOutcome {
        do {
            try await weights.verifyIntegrity()
            return .verified(weights: weights)
        } catch QwenAskError.integrityMismatch {
            return .integrityMismatch(weights: weights)
        } catch QwenAskError.incompleteDownload {
            return .incomplete(weights: weights)
        } catch is CancellationError {
            return .failed(weights: weights, cancelled: true)
        } catch {
            return .failed(weights: weights, cancelled: false)
        }
    }

    // MARK: - Build 37: model self-test

    /// The newest self-test checkpoint: finished, still running, or — after a
    /// relaunch — left unfinished by the process that died mid-test. Only
    /// stage, timings and engine/model name; never any content or error text.
    private(set) var selfTestCheckpoint: ModelSelfTestCheckpoint?

    /// Weight-load fraction (0…1) while a Qwen3 self-test is loading.
    private(set) var selfTestLoadProgress: Double = 0

    private var selfTestTask: Task<Void, Never>?
    private var selfTestLoadingStartedAt: Date?
    private var selfTestRespondingStartedAt: Date?

    var selfTestInProgress: Bool { selfTestTask != nil }

    /// The engine "Test selected model" would exercise right now.
    var selfTestEngine: ModelSelfTestEngine {
        prefersAppleIntelligence ? .appleIntelligence : .qwen3
    }

    /// Read the checkpoint a previous process left behind. A non-terminal
    /// record found while no test is running is the only evidence that a
    /// self-test was interrupted by a crash, a force-quit or a memory kill.
    func loadPersistedSelfTestCheckpoint() {
        guard !selfTestInProgress, selfTestCheckpoint == nil else { return }
        selfTestCheckpoint = ModelSelfTestCheckpointStore.load()
    }

    /// Start the content-free self-test on the selected engine. The first
    /// checkpoint is on disk before any work begins.
    func startSelfTest() {
        guard selfTestTask == nil, !qwenDownloadInProgress, !qwenVerificationInProgress,
              !qwenRemovalInProgress else { return }
        let engine = selfTestEngine
        let weights = qwenSelection
        let now = Date()
        selfTestLoadingStartedAt = nil
        selfTestRespondingStartedAt = nil
        selfTestLoadProgress = 0
        recordSelfTestCheckpoint(
            ModelSelfTestCheckpoint.beginning(
                engine: engine,
                modelName: engine == .qwen3 ? weights.rawValue : ModelSelfTestRequest.appleModelName,
                now: now
            )
        )
        selfTestTask = Task { @MainActor in
            defer { self.selfTestTask = nil }
            await self.runSelfTest(engine: engine, weights: weights)
        }
    }

    func cancelSelfTest() {
        selfTestTask?.cancel()
    }

    private func runSelfTest(engine: ModelSelfTestEngine, weights: QwenAskWeights) async {
        do {
            let reply: ModelSelfTestReply
            switch engine {
            case .appleIntelligence:
                #if os(iOS) && canImport(FoundationModels)
                if AppleIntelligenceSelfTest.unavailableReason() != nil {
                    throw ModelSelfTestFailure.appleIntelligenceUnavailable
                }
                advanceSelfTest(to: .responding)
                reply = try await AppleIntelligenceSelfTest.run()
                #else
                throw ModelSelfTestFailure.unsupportedBuild
                #endif
            case .qwen3:
                #if PERSONAL_BETA && canImport(MLXFoundationModels)
                advanceSelfTest(to: .waitingForLease)
                reply = try await QwenAskModel.runSelfTest(
                    weights: weights,
                    onStage: { stage in self.advanceSelfTest(to: stage) },
                    onProgress: { fraction in
                        Task { @MainActor in self.applySelfTestLoadProgress(fraction) }
                    }
                )
                #else
                throw ModelSelfTestFailure.unsupportedBuild
                #endif
            }
            guard reply.generatedSomething else { throw ModelSelfTestFailure.emptyResponse }
            finishSelfTest(stage: .passed, failure: nil, reply: reply)
        } catch {
            let failure = Self.selfTestFailure(for: error, stage: selfTestCheckpoint?.stage)
            finishSelfTest(stage: .failed, failure: failure, reply: nil)
        }
    }

    /// Move the running checkpoint forward and persist it *before* the step it
    /// names. Stages only advance; a late report can never rewind the record.
    private func advanceSelfTest(to stage: ModelSelfTestStage) {
        guard var checkpoint = selfTestCheckpoint,
              checkpoint.stage.precedes(stage) else { return }
        let now = Date()
        switch stage {
        case .loadingWeights:
            checkpoint.leaseWaitMilliseconds = Self.milliseconds(from: checkpoint.startedAt, to: now)
            selfTestLoadingStartedAt = now
            selfTestLoadProgress = 0
        case .loaded:
            if let since = selfTestLoadingStartedAt {
                checkpoint.loadMilliseconds = Self.milliseconds(from: since, to: now)
            }
        case .responding:
            selfTestRespondingStartedAt = now
        case .started, .waitingForLease, .passed, .failed:
            break
        }
        checkpoint.stage = stage
        checkpoint.stageUpdatedAt = now
        recordSelfTestCheckpoint(checkpoint)
    }

    private func finishSelfTest(
        stage: ModelSelfTestStage,
        failure: ModelSelfTestFailure?,
        reply: ModelSelfTestReply?
    ) {
        guard var checkpoint = selfTestCheckpoint, !checkpoint.isTerminal else { return }
        let now = Date()
        if let since = selfTestRespondingStartedAt {
            checkpoint.responseMilliseconds = Self.milliseconds(from: since, to: now)
        }
        if let reply {
            checkpoint.generatedCharacters = reply.generatedCharacters
        }
        checkpoint.failure = failure
        checkpoint.stage = stage
        checkpoint.stageUpdatedAt = now
        selfTestLoadProgress = 0
        recordSelfTestCheckpoint(checkpoint)
    }

    private func recordSelfTestCheckpoint(_ checkpoint: ModelSelfTestCheckpoint) {
        selfTestCheckpoint = checkpoint
        ModelSelfTestCheckpointStore.save(checkpoint)
    }

    private func applySelfTestLoadProgress(_ fraction: Double) {
        guard selfTestCheckpoint?.stage == .loadingWeights else { return }
        selfTestLoadProgress = min(max(fraction, 0), 1)
    }

    nonisolated private static func milliseconds(from start: Date, to end: Date) -> Int64 {
        Int64((end.timeIntervalSince(start) * 1000).rounded())
    }

    /// Classify a failure without keeping its text. An error thrown once the
    /// request has left is a response failure; anything earlier is a load
    /// failure — which is what makes "loaded, then no reply" distinguishable
    /// from "never loaded".
    nonisolated private static func selfTestFailure(
        for error: Error,
        stage: ModelSelfTestStage?
    ) -> ModelSelfTestFailure {
        if let failure = error as? ModelSelfTestFailure { return failure }
        if error is CancellationError { return .cancelled }
        if let urlError = error as? URLError, urlError.code == .cancelled { return .cancelled }
        if let qwenError = error as? QwenAskError {
            switch qwenError {
            case .modelNotDownloaded, .incompleteDownload: return .modelNotDownloaded
            case .unsupportedBuild: return .unsupportedBuild
            case .modelNotLoaded: return .loadFailed
            case .promptTooLong, .integrityMismatch: break
            }
        }
        if let stage, !stage.precedes(.responding) { return .responseFailed }
        return .loadFailed
    }
}
