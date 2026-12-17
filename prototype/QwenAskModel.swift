import Foundation
import CryptoKit

// Build 37: the Apple Intelligence half of the Settings self-test needs
// `SystemLanguageModel` without any MLX product. Only the iOS app links
// FoundationModels into this file; the Mac host check (`check-qwen.swift`)
// compiles it for macOS, where `os(iOS)` keeps this import — and everything
// that depends on it — out of the build.
#if os(iOS) && canImport(FoundationModels)
import FoundationModels
#endif

// Qwen3-1.7B as the optional, on-demand Ask generator.
//
// The engine is `mlx-swift-lm` 3.33.0's own `MLXFoundationModels.MLXLanguageModel`
// adapter: it conforms to `FoundationModels.LanguageModel`, so the answer is
// produced by the *same* `LanguageModelSession` type the app already uses for
// Apple's on-device model. That is deliberate — the citation contract
// (`MemorySearch.parseAnswer` + per-citation `validate` + abstention) lives in
// `BetaSearchView.applyAnswer` and is identical for both engines because both
// hand it a plain `String`.
//
// Three layers live here:
//
//   1. Foundation-only value types: the pinned weight manifest, the token
//      budget, the prompt, and the weights-directory arithmetic. A Mac host can
//      compile and check these with no MLX, no weights, and no network
//      (`check-qwen.swift`).
//   2. A downloader that fetches the pinned snapshot through the app's own
//      `HuggingFace.HubClient` cache (Application Support, not the purgeable
//      Caches directory) and reports progress. Nothing downloads implicitly.
//   3. Behind `#if canImport(...)` for the linked products, the actor that
//      builds an `MLXLanguageModel`, preloads it under the Ask lease, answers
//      one question through `LanguageModelSession.respond`, and evicts.
//
// `swift-transformers` supplies the tokenizer. Inference only reads the
// installed snapshot; the Settings download is the only network path.
//
// Build 37 adds two Foundation-only facts and one guarded runner per engine:
//
//   * `QwenAskWeights.installStatus` reports what is *measured* on disk per
//     size (exact-size file count, the failed-check marker, real byte totals).
//     `isInstalled()` is byte-for-byte the Build 36 rule, so weights cached by
//     Build 36 keep reading as installed and nothing is downloaded again.
//   * The model self-test checkpoint: stage, timings and engine/model name,
//     written before each step because loading the 4B model can end the
//     process. It never holds a transcript, a prompt, a reply or error text.
//   * The self-test itself: a content-free synthetic request run on the
//     selected engine — Qwen3 with the selected pinned weights under the
//     `ModelMemoryArbiter` lease, or Apple Intelligence through
//     `SystemLanguageModel.default` only (never Private Cloud Compute).

#if canImport(MLXLLM) && canImport(MLXLMCommon) && canImport(MLXFoundationModels) && canImport(HuggingFace) && canImport(Tokenizers)
import FoundationModels
import HuggingFace
import MLX
import MLXFoundationModels
import MLXLLM
import MLXLMCommon
import Tokenizers
#endif

// MARK: - Build support

/// Whether this binary contains the Qwen3 Ask path at all. Requires every
/// product the recipe links, not just `MLXLLM`, so UI can never offer a toggle
/// the binary cannot honour.
enum QwenAskSupport {
    static var includedInBuild: Bool {
        #if canImport(MLXLLM) && canImport(MLXLMCommon) && canImport(MLXFoundationModels) && canImport(HuggingFace) && canImport(Tokenizers)
        true
        #else
        false
        #endif
    }
}

// MARK: - Pinned weights

/// Pinned metadata for `mlx-community/Qwen3-1.7B-4bit`.
///
/// The revision is a commit, not a branch: a moved `main` cannot silently
/// change what a released build loads, and `HubCache`'s snapshot directory is
/// named by that commit, so the path below is predictable without asking the
/// network.
///
/// The cache root is application support, not `Library/Caches`: the OS may
/// purge Caches under storage pressure, and re-downloading ~1 GB without the
/// user asking is not acceptable.
enum QwenAskWeights: String, CaseIterable, Hashable, Sendable {
    case small = "1.7B"
    case large = "4B"

    var repoID: String { "mlx-community/Qwen3-\(rawValue)-4bit" }
    var revision: String {
        switch self {
        case .small: "3b1b1768f8f8cf8351c712464f906e86c2b8269e"
        case .large: "4dcb3d101c2a062e5c1d4bb173588c54ea6c4d25"
        }
    }

    /// Root of the app-owned HuggingFace cache for this one model.
    static let cacheRootDirectory = URL.applicationSupportDirectory
        .appending(path: "Qwen3AskHub", directoryHint: .isDirectory)

    /// `models--<namespace>--<name>`, the Python-compatible layout
    /// `HubCache.repoDirectory(repo:kind:)` produces.
    var repoCacheDirectory: URL {
        Self.cacheRootDirectory.appending(
            path: "models--" + repoID.replacingOccurrences(of: "/", with: "--"),
            directoryHint: .isDirectory
        )
    }

    /// The snapshot directory the loader reads: `snapshots/<commit>`.
    var modelDirectory: URL {
        repoCacheDirectory
            .appending(path: "snapshots", directoryHint: .isDirectory)
            .appending(path: revision, directoryHint: .isDirectory)
    }

    private struct SnapshotFile {
        let name: String
        let bytes: Int64
        let sha256: String
    }

    /// Sizes and SHA-256 digests from the pinned Hugging Face snapshots.
    private var manifest: [SnapshotFile] {
        let tokenizer = SnapshotFile(
            name: "tokenizer.json", bytes: 11_422_654,
            sha256: "aeb13307a71acd8fe81861d94ad54ab689df773318809eed3cbe794b4492dae4"
        )
        let tokenizerConfig = SnapshotFile(
            name: "tokenizer_config.json", bytes: 9_706,
            sha256: "253153d0738ceb4c668d2eff957714dd2bea0b56de772a9fdccd96cbf517e6a0"
        )
        switch self {
        case .small:
            return [
                SnapshotFile(name: "config.json", bytes: 937,
                             sha256: "507a6701220524eb8b283425bf0856a9ae4f21f4052e563896ddd668994b1dc7"),
                SnapshotFile(name: "model.safetensors", bytes: 968_080_210,
                             sha256: "0e86d9677e519323849eac1bc272caae88567a481ff188c431f70be543d9995f"),
                SnapshotFile(name: "model.safetensors.index.json", bytes: 49_731,
                             sha256: "1e3058d4ba4b04e4de35b74467725cbef90ff022198404218e48f21adc9cfa15"),
                tokenizer, tokenizerConfig
            ]
        case .large:
            return [
                SnapshotFile(name: "config.json", bytes: 937,
                             sha256: "b5efdcf3b0035a3638e7228dad4d85f5c4a23f156eb7cdb0b44c8366a5d34d9b"),
                SnapshotFile(name: "model.safetensors", bytes: 2_263_022_529,
                             sha256: "e240c0bdc0ebb0681bf0da0f98d9719fd6ebe269a3633f81542c13e81345651d"),
                SnapshotFile(name: "model.safetensors.index.json", bytes: 63_924,
                             sha256: "f7825defe5865d179c3b593173d37056be5f202dcb7153985cf74e75ecf1628b"),
                tokenizer, tokenizerConfig
            ]
        }
    }

    static var requiredFiles: [String] { Self.small.manifest.map(\.name) }

    /// Roughly 0.98 GB at the pinned revision, for the Settings row.
    var approximateDownloadBytes: Int64 {
        switch self {
        case .small: 984_003_244
        case .large: 2_274_445_183
        }
    }

    /// Fast size check. Resolve the blob behind each snapshot symlink.
    /// Settings verification and download completion additionally hash it.
    ///
    /// Unchanged since Build 36 on purpose: a failed-check marker, or any
    /// pinned file that is not a regular file of the exact pinned size, means
    /// "not installed" — so weights a Build 36 install already cached keep
    /// reading as installed and are never fetched again.
    func isInstalled(in directory: URL? = nil) -> Bool {
        let directory = directory ?? modelDirectory
        guard !FileManager.default.fileExists(atPath: verificationFailureURL(in: directory).path) else {
            return false
        }
        return hasExpectedFiles(in: directory)
    }

    /// Build 37: what is *measured* on disk for this size, for one Settings
    /// refresh. Attribute-only: five pinned files, plus a single enumeration
    /// of the per-size cache directory (a handful of entries). Callers run it
    /// off the main actor — `SpeechEngineSettings` does.
    func installStatus(in directory: URL? = nil) -> QwenAskInstallStatus {
        let isDefaultLocation = directory == nil
        let directory = directory ?? modelDirectory
        let files = manifest
        var matchingFileCount = 0
        var requiredFileBytes: Int64 = 0
        for file in files {
            let url = directory.appending(path: file.name).resolvingSymlinksInPath()
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize
            else { continue }
            requiredFileBytes += Int64(size)
            if Int64(size) == file.bytes { matchingFileCount += 1 }
        }
        let cacheDirectory = isDefaultLocation ? repoCacheDirectory : directory
        return QwenAskInstallStatus(
            weights: self,
            matchingFileCount: matchingFileCount,
            requiredFileCount: files.count,
            verificationFailed: FileManager.default.fileExists(
                atPath: verificationFailureURL(in: directory).path
            ),
            requiredFileBytes: requiredFileBytes,
            cacheDirectoryBytes: Self.directoryBytes(at: cacheDirectory)
        )
    }

    /// Attribute-only byte total for one directory tree. Snapshot entries are
    /// symlinks to the blobs beside them, so symlinks are skipped and every
    /// byte is counted once, where it lives. 0 when nothing exists; nil when
    /// the tree cannot be listed (an unreadable total is never reported as 0).
    private static func directoryBytes(at url: URL) -> Int64? {
        let files = FileManager.default
        var isDirectory: ObjCBool = false
        guard files.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return 0 }
        guard isDirectory.boolValue,
              let enumerator = files.enumerator(
                at: url,
                includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey],
                options: [],
                errorHandler: nil
              )
        else { return nil }
        var total: Int64 = 0
        for case let child as URL in enumerator {
            guard let values = try? child.resourceValues(
                forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]
            ), values.isSymbolicLink != true, values.isRegularFile == true,
              let size = values.fileSize
            else { continue }
            total += Int64(size)
        }
        return total
    }

    private func verificationFailureURL(in directory: URL) -> URL {
        directory.appending(path: ".hootz-verification-failed")
    }

    private func hasExpectedFiles(in directory: URL) -> Bool {
        manifest.allSatisfy { file in
            let url = directory.appending(path: file.name).resolvingSymlinksInPath()
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  let size = values.fileSize else { return false }
            return values.isRegularFile == true && Int64(size) == file.bytes
        }
    }

    func verifyIntegrity() async throws {
        let worker = Task.detached(priority: .utility) {
            let directory = modelDirectory
            guard hasExpectedFiles(in: directory) else { throw QwenAskError.incompleteDownload }
            let marker = verificationFailureURL(in: directory)
            do {
                try verifySnapshot(in: directory)
            } catch QwenAskError.integrityMismatch {
                try Data().write(to: marker, options: .atomic)
                throw QwenAskError.integrityMismatch
            }
            if FileManager.default.fileExists(atPath: marker.path) {
                try FileManager.default.removeItem(at: marker)
            }
        }
        try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private func verifySnapshot(in directory: URL) throws {
        for file in manifest {
            try Task.checkCancellation()
            let url = directory.appending(path: file.name).resolvingSymlinksInPath()
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var hash = SHA256()
            var bytes: Int64 = 0
            while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty {
                try Task.checkCancellation()
                bytes += Int64(data.count)
                guard bytes <= file.bytes else { throw QwenAskError.integrityMismatch }
                hash.update(data: data)
            }
            let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
            guard bytes == file.bytes, digest == file.sha256 else {
                throw QwenAskError.integrityMismatch
            }
        }
    }
}

/// Build 37: the disk picture for one Qwen3 size, measured rather than
/// assumed. "Installed" is an exact-size fact about the five pinned files;
/// "verified" is a separate, session-only claim (`QwenVerificationRecord`)
/// recorded only after every one of them hashed to its pinned digest.
struct QwenAskInstallStatus: Equatable, Sendable {
    let weights: QwenAskWeights
    /// Pinned files that resolve to a regular file of the exact expected size.
    let matchingFileCount: Int
    let requiredFileCount: Int
    /// A checksum check failed earlier and its marker is still in the
    /// snapshot, so the loader refuses these files.
    let verificationFailed: Bool
    /// Measured bytes of the pinned files that are present (0 when none).
    let requiredFileBytes: Int64
    /// Measured bytes of this size's whole cache directory — blobs plus any
    /// plain snapshot files, symlinks counted once. 0 when nothing was ever
    /// downloaded; nil when the directory could not be listed.
    let cacheDirectoryBytes: Int64?

    /// Every pinned file is present at its exact size and no failed check is
    /// on record — the rule `isInstalled()` has always applied.
    var filesPresent: Bool { matchingFileCount == requiredFileCount }
    var isInstalled: Bool { filesPresent && !verificationFailed }

    /// Anything at all is on disk for this size; a partial download counts.
    var hasCachedFiles: Bool { requiredFileBytes > 0 || (cacheDirectoryBytes ?? 0) > 0 }
}

// MARK: - Generation limits

/// Every number the Ask generation is allowed to spend, in one place so the
/// host check can assert the caps instead of trusting the call site.
enum QwenAskLimits {
    /// Answers are one short citation-bearing paragraph. 512 is generous for
    /// 80 words plus an ANSWER/CITATIONS pair and keeps the KV cache small.
    static let maxAnswerTokens = 512
    /// Qwen3-1.7B's published context window. Used only to refuse a prompt that
    /// cannot fit; the Ask prompt itself is bounded before this point.
    static let contextWindowTokens = 40_960
    /// Passed as a hint only: the request samples greedily, so the framework
    /// forces argmax and the temperature never reaches the sampler.
    static let temperature: Double = 0.2

    /// New tokens the model may generate, never more than the cap and never
    /// past the context window after the prompt.
    static func answerTokenBudget(promptTokens: Int) -> Int {
        let used = max(promptTokens, 0)
        let remaining = contextWindowTokens - used
        guard remaining > 0 else { return 0 }
        return min(maxAnswerTokens, remaining)
    }
}

// MARK: - Prompt shape

enum QwenAskPrompt {
    /// The session's instructions. The numbered evidence and the
    /// ANSWER/CITATIONS contract stay in `MemorySearch.askPrompt`; this only
    /// sets the posture. The last line matters because the FoundationModels
    /// path renders Qwen3's chat template with its default (thinking on) and
    /// the adapter has no `additionalContext` seam to switch it off.
    static let systemInstructions = """
        You answer questions about meeting transcripts for a private, on-device \
        memory app. Use only the numbered transcript evidence in the user's \
        message. Never use outside knowledge, never guess, and never cite \
        anything that is not one of the numbered evidence lines. Reply in the \
        exact ANSWER: / CITATIONS: format the user's message specifies. Do not \
        show your reasoning or any preamble.
        """
}

// MARK: - Answer cleanup

/// Qwen3 thinks before it answers unless its chat template is told otherwise,
/// and the FoundationModels adapter renders the template itself with thinking
/// enabled. Anything the model writes inside a `think` block is not an answer,
/// so it is removed before the citation parser ever sees it.
enum QwenAskAnswer {
    static func withoutReasoning(_ raw: String) -> String {
        let openTag = "<think>"
        let closeTag = "</think>"
        guard let start = raw.range(of: openTag) else {
            return raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let end = raw.range(of: closeTag, range: start.upperBound..<raw.endIndex) else {
            // Truncated mid-thought: there is no answer in this response.
            return ""
        }
        return String(raw[end.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Errors

enum QwenAskError: LocalizedError {
    case unsupportedBuild
    case modelNotDownloaded
    case modelNotLoaded
    case promptTooLong
    case incompleteDownload
    case integrityMismatch

    var errorDescription: String? {
        switch self {
        case .unsupportedBuild:
            "This build does not include the Qwen3 answer model."
        case .modelNotDownloaded:
            "Download the selected Qwen3 model in Settings first."
        case .modelNotLoaded:
            "The Qwen3 answer model isn't loaded."
        case .promptTooLong:
            "The evidence is too long for the Qwen3 context window."
        case .incompleteDownload:
            "The Qwen3 answer model download is incomplete. Try again."
        case .integrityMismatch:
            "Qwen3 did not match the expected files. Remove the model and download it again."
        }
    }
}

// MARK: - Model self-test (Build 37)
//
// "Test selected model" in Settings runs one tiny, content-free request on
// whichever on-device answer engine is selected: Apple Intelligence
// (`SystemLanguageModel.default` only) or Qwen3 with the selected pinned
// weights, loaded through `ModelMemoryArbiter` exactly like a real Ask.
//
// Loading the 4B model can end the process, so every step is checkpointed to
// disk before it starts. A checkpoint holds only the stage, the timings and
// the engine/model name — never a transcript, a prompt, a reply or error
// text — and the next launch can report where an interrupted test stopped.
// Everything in this section is Foundation-only so the Mac host check
// (`check-qwen.swift`) still compiles it without MLX or weights.

/// Which on-device answer engine a self-test exercised.
enum ModelSelfTestEngine: String, Codable, Sendable {
    case appleIntelligence
    case qwen3
}

/// The steps of a self-test, in the order they happen. Apple Intelligence has
/// no lease and no weights of ours to load, so it goes `.started` →
/// `.responding` → done.
enum ModelSelfTestStage: String, Codable, CaseIterable, Sendable {
    case started
    case waitingForLease
    case loadingWeights
    case loaded
    case responding
    case passed
    case failed

    var isTerminal: Bool { self == .passed || self == .failed }

    /// Stages only move forward, so a late or reordered report can never move
    /// a checkpoint backwards (for example back from `.loaded` to
    /// `.loadingWeights`).
    func precedes(_ other: ModelSelfTestStage) -> Bool {
        guard let here = Self.order.firstIndex(of: self),
              let there = Self.order.firstIndex(of: other) else { return false }
        return here < there
    }

    private static let order: [ModelSelfTestStage] = [
        .started, .waitingForLease, .loadingWeights, .loaded, .responding, .passed, .failed
    ]
}

/// Why a self-test failed. A category only: the underlying error text is
/// never persisted, because an error can echo prompt content and a persisted
/// checkpoint must stay safe to read after a crash.
enum ModelSelfTestFailure: String, Codable, Error, Sendable {
    /// `SystemLanguageModel.default.availability` was not `.available`.
    case appleIntelligenceUnavailable
    case unsupportedBuild
    case modelNotDownloaded
    /// The weights never finished loading (or the lease never came).
    case loadFailed
    /// The weights were loaded and the request itself failed.
    case responseFailed
    /// The weights were loaded and the engine generated no text at all.
    case emptyResponse
    case cancelled
}

/// The crash-safe record of one self-test. Every field is safe to persist:
/// no transcript, note, prompt, reply or error text ever enters it.
struct ModelSelfTestCheckpoint: Codable, Equatable, Sendable {
    static let currentVersion = 1

    var version: Int = ModelSelfTestCheckpoint.currentVersion
    var engine: ModelSelfTestEngine
    /// `SystemLanguageModel.default`, or the selected Qwen3 size (`1.7B`, `4B`).
    var modelName: String
    var stage: ModelSelfTestStage
    var startedAt: Date
    var stageUpdatedAt: Date
    /// From start until the arbiter granted the Ask lease.
    var leaseWaitMilliseconds: Int64?
    /// From the start of the weight preload until the weights were resident.
    var loadMilliseconds: Int64?
    /// From the request leaving until the reply (or the failure) arrived.
    var responseMilliseconds: Int64?
    var generatedCharacters: Int?
    var failure: ModelSelfTestFailure?

    var isTerminal: Bool { stage.isTerminal }

    /// Left behind by a process that died mid-test. Read on a later launch it
    /// is the only evidence of where the test stopped.
    var isInterrupted: Bool { !isTerminal }

    static func beginning(
        engine: ModelSelfTestEngine,
        modelName: String,
        now: Date
    ) -> ModelSelfTestCheckpoint {
        ModelSelfTestCheckpoint(
            engine: engine,
            modelName: modelName,
            stage: .started,
            startedAt: now,
            stageUpdatedAt: now
        )
    }
}

/// One small JSON file in Application Support, written atomically before each
/// step of a self-test. Excluded from backup: a checkpoint restored onto
/// another phone would describe a test that never ran there.
enum ModelSelfTestCheckpointStore {
    static let fileURL = URL.applicationSupportDirectory
        .appending(path: "HootzModelSelfTest", directoryHint: .isDirectory)
        .appending(path: "checkpoint.json")

    static func load() -> ModelSelfTestCheckpoint? {
        guard let data = try? Data(contentsOf: fileURL),
              let checkpoint = try? JSONDecoder().decode(ModelSelfTestCheckpoint.self, from: data),
              checkpoint.version == ModelSelfTestCheckpoint.currentVersion
        else { return nil }
        return checkpoint
    }

    /// A checkpoint that cannot be written must never fail the test itself,
    /// so every error here is swallowed.
    static func save(_ checkpoint: ModelSelfTestCheckpoint) {
        let files = FileManager.default
        var directory = fileURL.deletingLastPathComponent()
        do {
            if !files.fileExists(atPath: directory.path) {
                try files.createDirectory(at: directory, withIntermediateDirectories: true)
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try? directory.setResourceValues(values)
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(checkpoint).write(to: fileURL, options: .atomic)
        } catch {
            return
        }
    }

    static func clear() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}

/// The synthetic request both engines receive. It is deliberately inert: no
/// recording, transcript, note or memory is read to build it.
enum ModelSelfTestRequest {
    /// Name recorded for the Apple engine; the system model has no size.
    static let appleModelName = "SystemLanguageModel.default"

    static let instructions = "This is a device self-test. Reply with exactly the word OK and nothing else."
    static let prompt = "Reply with exactly: OK"

    /// Qwen3 renders its chat template with thinking on and the adapter has
    /// no seam to switch it off, so a short reasoning block can precede the
    /// reply. 96 tokens still bounds the test to a moment of work.
    static let qwenMaximumResponseTokens = 96
    static let appleMaximumResponseTokens = 16
}

/// What a self-test learned about the reply, as counts only. The reply text
/// itself is synthetic and is dropped here; it is never shown or persisted.
struct ModelSelfTestReply: Equatable, Sendable {
    /// Characters the engine generated at all, reasoning block included.
    let generatedCharacters: Int
    /// Characters left after a `<think>…</think>` block was removed.
    let answerCharacters: Int

    init(raw: String, strippingReasoning: Bool) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let answer = strippingReasoning ? QwenAskAnswer.withoutReasoning(raw) : trimmed
        generatedCharacters = trimmed.count
        answerCharacters = answer.count
    }

    /// The test passes when the engine generated anything: it proves the
    /// selected weights load on this device and decode. Whether a tiny "OK"
    /// survives Qwen3's reasoning block is reported, not required.
    var generatedSomething: Bool { generatedCharacters > 0 }
}

// MARK: - Downloader

#if canImport(MLXLLM) && canImport(MLXLMCommon) && canImport(MLXFoundationModels) && canImport(HuggingFace) && canImport(Tokenizers)

/// The explicit Settings download writes to the same cache inference reads.
enum QwenAskHub {
    static let cache = HuggingFace.HubCache(cacheDirectory: QwenAskWeights.cacheRootDirectory)
    static let client = HuggingFace.HubClient(cache: cache)

}

/// Downloads the pinned snapshot on demand into the app-owned cache.
///
/// This is a download only — it never loads weights, so pressing the button in
/// Settings does not move the model into memory. A second call while one is
/// running is a no-op; `cancel()` cancels the task, and a partial snapshot is
/// resumed by the next attempt because the cache keys blobs by etag.
@MainActor
final class QwenAskModelDownloader {
    static let shared = QwenAskModelDownloader()

    private var activeTask: Task<Void, Error>?

    private init() {}

    /// Downloads the snapshot if needed. `progress` receives 0…1.
    func download(_ weights: QwenAskWeights, progress: @escaping @MainActor (Double) -> Void) async throws {
        guard activeTask == nil else { return }
        let task = Task { try await self.performDownload(weights, progress: progress) }
        activeTask = task
        defer { activeTask = nil }
        try await task.value
    }

    func cancel() {
        activeTask?.cancel()
    }

    private func performDownload(
        _ weights: QwenAskWeights,
        progress: @escaping @MainActor (Double) -> Void
    ) async throws {
        let files = FileManager.default
        var root = QwenAskWeights.cacheRootDirectory
        if !files.fileExists(atPath: root.path) {
            try files.createDirectory(at: root, withIntermediateDirectories: true)
        }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try root.setResourceValues(values)

        guard let repo = HuggingFace.Repo.ID(rawValue: weights.repoID) else {
            throw QwenAskError.incompleteDownload
        }

        if !weights.isInstalled() {
            progress(0)
            _ = try await QwenAskHub.client.downloadSnapshot(
                of: repo,
                kind: .model,
                revision: weights.revision,
                matching: ["*.safetensors", "*.json", "*.jinja"],
                progressHandler: { snapshotProgress in
                    let total = snapshotProgress.totalUnitCount
                    let fraction = total > 0
                        ? Double(snapshotProgress.completedUnitCount) / Double(total)
                        : 0
                    progress(min(max(fraction, 0), 0.99))
                },
                fileProgressHandler: nil
            )
        }

        try Task.checkCancellation()
        progress(0.99)
        try await weights.verifyIntegrity()
        progress(1)
    }
}

// MARK: - Local tokenizer

/// `MLXLMCommon.Tokenizer` bridging a `Tokenizers.Tokenizer` (the expansion of
/// `#adaptHuggingFaceTokenizer`).
struct QwenTokenizerBridge: MLXLMCommon.Tokenizer {
    let upstream: any Tokenizers.Tokenizer

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        upstream.encode(text: text, addSpecialTokens: addSpecialTokens)
    }

    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        upstream.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens)
    }

    func convertTokenToId(_ token: String) -> Int? { upstream.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { upstream.convertIdToToken(id) }

    var bosToken: String? { upstream.bosToken }
    var eosToken: String? { upstream.eosToken }
    var unknownToken: String? { upstream.unknownToken }

    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        do {
            return try upstream.applyChatTemplate(
                messages: messages, tools: tools, additionalContext: additionalContext
            )
        } catch Tokenizers.TokenizerError.missingChatTemplate {
            throw MLXLMCommon.TokenizerError.missingChatTemplate
        }
    }
}

/// `MLXLMCommon.TokenizerLoader` loading a `Tokenizers.AutoTokenizer` (the
/// expansion of `#huggingFaceTokenizerLoader`).
struct QwenTokenizerLoader: MLXLMCommon.TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        let upstream = try await Tokenizers.AutoTokenizer.from(modelFolder: directory)
        return QwenTokenizerBridge(upstream: upstream)
    }
}

// MARK: - MLX implementation

/// Builds the model once per Ask lease. `QwenAskGeneration` keeps the fixed
/// arguments (instructions, options) in one place so the request is auditable.
enum QwenAskGeneration {
    static func options(maxAnswerTokens: Int) -> GenerationOptions {
        GenerationOptions(
            samplingMode: .greedy,
            temperature: QwenAskLimits.temperature,
            maximumResponseTokens: maxAnswerTokens
        )
    }

    /// The exact `MLXLanguageModel` construction the package documents: the
    /// configuration identifies the snapshot, `weightsLocation` resolves the
    /// same directory the loader downloads into (so availability and
    /// `isInstalled` agree), and `load` is the HuggingFace wiring.
    static func makeModel(weights: QwenAskWeights, progress: LoadProgressHandlers) -> MLXLanguageModel {
        MLXLanguageModel(
            configuration: ModelConfiguration(
                id: weights.repoID, revision: weights.revision, extraEOSTokens: ["<|im_end|>"]
            ),
            capabilities: [.guidedGeneration],
            weightsLocation: { _ in weights.modelDirectory },
            progress: progress,
            load: { _, loadProgress in
                try await loadModelContainer(
                    from: weights.modelDirectory,
                    using: QwenTokenizerLoader(),
                    progress: loadProgress
                )
            }
        )
    }
}

/// The on-demand Qwen3 generator.
///
/// Lifetime is owned by `ModelMemoryArbiter`: `loadIfNeeded` runs under the Ask
/// lease and `unload` runs before the lease is released, whether the answer
/// succeeded, failed, or was cancelled. Nothing else may load it. `unload`
/// evicts the adapter's process-global cache too, which is what actually frees
/// the weights.
actor QwenAskModel: QwenAskResidentModel {
    let weights: QwenAskWeights

    init(weights: QwenAskWeights) {
        self.weights = weights
    }

    private var model: MLXLanguageModel?
    private var progressHandler: (@Sendable (Double) -> Void)?
    /// Build 37: awaited stage reports for the Settings self-test. nil for
    /// every Ask and summary caller, so the production path is unchanged.
    private var stageHandler: (@Sendable @MainActor (ModelSelfTestStage) -> Void)?

    /// Optional weight-load progress (0…1), for the "Loading Qwen3…" status.
    func setProgressHandler(_ handler: (@Sendable (Double) -> Void)?) {
        progressHandler = handler
    }

    /// Build 37: stage reports for the self-test. Each is awaited on the main
    /// actor, so `.loadingWeights` is on record before the preload starts and
    /// a crash during the load leaves a checkpoint that says so.
    func setStageHandler(_ handler: (@Sendable @MainActor (ModelSelfTestStage) -> Void)?) {
        stageHandler = handler
    }

    func loadIfNeeded() async throws {
        if model != nil { return }
        guard QwenAskSupport.includedInBuild else { throw QwenAskError.unsupportedBuild }
        guard weights.isInstalled() else { throw QwenAskError.modelNotDownloaded }

        if let stageHandler {
            await stageHandler(.loadingWeights)
        }

        // The arbiter holds the Ask lease, so no transcription window is
        // decoding. Releasing the transcription weights here is what keeps the
        // two MLX models from ever being resident together.
        #if canImport(MLXAudioSTT)
        await PolyglotTranscriber.shared.unload()
        #endif

        let handler = progressHandler
        let loaded = QwenAskGeneration.makeModel(
            weights: weights,
            progress: LoadProgressHandlers(
                download: nil,
                weights: { progress in
                    let total = progress.totalUnitCount
                    handler?(total > 0
                        ? Double(progress.completedUnitCount) / Double(total)
                        : 0)
                }
            )
        )
        model = loaded
        try await loaded.preload()
        try Task.checkCancellation()
        handler?(1)
    }

    func unload() async {
        guard let loaded = model else { return }
        model = nil
        progressHandler = nil
        stageHandler = nil
        // Evicting the adapter's cache is what frees the weights; clearing the
        // MLX buffer pool afterwards keeps the generation arena from being
        // charged to the transcription window that starts next.
        await loaded.evict()
        Memory.clearCache()
    }

    /// Answers one question. Requires `loadIfNeeded` to have run under the
    /// arbiter's lease. The budget comes from the real tokenizer, so an
    /// over-long prompt is refused rather than silently truncated
    /// mid-citation.
    func answer(prompt: String) async throws -> String {
        guard let model else { throw QwenAskError.modelNotLoaded }

        let container = try await model.loadContainer()
        let tokenizer = await container.tokenizer
        let promptTokens = tokenizer.encode(text: prompt, addSpecialTokens: false).count
        let budget = QwenAskLimits.answerTokenBudget(promptTokens: promptTokens)
        guard budget > 0 else { throw QwenAskError.promptTooLong }

        // One fresh session per question, exactly like the Apple path: follow-up
        // continuity comes from the persisted prior turns, not from reusing
        // model state.
        let session = LanguageModelSession(
            model: model,
            tools: [],
            instructions: QwenAskPrompt.systemInstructions
        )
        let response = try await session.respond(
            to: prompt,
            options: QwenAskGeneration.options(maxAnswerTokens: budget),
            contextOptions: ContextOptions()
        )
        try Task.checkCancellation()
        return QwenAskAnswer.withoutReasoning(response.content)
    }

    func respond<Content: Generable & Sendable>(
        to prompt: String,
        generating type: Content.Type,
        options: GenerationOptions
    ) async throws -> Content {
        guard let model else { throw QwenAskError.modelNotLoaded }
        try Task.checkCancellation()
        let session = LanguageModelSession(model: model)
        let response = try await session.respond(to: prompt, generating: type, options: options)
        try Task.checkCancellation()
        return response.content
    }

    /// Plain-text batch analysis under the same resident-model lease as guided requests.
    func respondForAnalysis(to prompt: String, maximumResponseTokens: Int) async throws -> String {
        guard let model else { throw QwenAskError.modelNotLoaded }
        try Task.checkCancellation()
        let session = LanguageModelSession(model: model)
        let response = try await session.respond(
            to: prompt + "\n/no_think",
            options: QwenAskGeneration.options(maxAnswerTokens: maximumResponseTokens),
            contextOptions: ContextOptions()
        )
        try Task.checkCancellation()
        return QwenAskAnswer.withoutReasoning(response.content)
    }

    /// Build 37: one tiny synthetic generation with the weights the arbiter
    /// has just preloaded. Throws if they are not resident, so a failure here
    /// can never be mistaken for a load failure.
    func selfTestReply() async throws -> ModelSelfTestReply {
        guard let model else { throw QwenAskError.modelNotLoaded }
        try Task.checkCancellation()
        let session = LanguageModelSession(
            model: model,
            tools: [],
            instructions: ModelSelfTestRequest.instructions
        )
        let response = try await session.respond(
            to: ModelSelfTestRequest.prompt,
            options: GenerationOptions(
                samplingMode: .greedy,
                temperature: QwenAskLimits.temperature,
                maximumResponseTokens: ModelSelfTestRequest.qwenMaximumResponseTokens
            ),
            contextOptions: ContextOptions()
        )
        try Task.checkCancellation()
        return ModelSelfTestReply(raw: response.content, strippingReasoning: true)
    }
}

// MARK: - Self-test (Qwen3)

extension QwenAskModel {
    /// Build 37: the Settings self-test for one pinned size. The weights are
    /// acquired exactly like a real Ask — under the `ModelMemoryArbiter` lease,
    /// after the idle transcription weights are evicted — and released whether
    /// the reply arrives, fails, or the task is cancelled.
    ///
    /// `onStage` is awaited on the main actor, so the record is exact:
    /// `.loadingWeights` is reported when the preload starts, and `.loaded`
    /// only once the arbiter's `loadIfNeeded` has returned under the lease —
    /// the first line of the closure below cannot run before that. Anything
    /// that fails after `.loaded` is therefore a response failure, never a
    /// load failure.
    static func runSelfTest(
        weights: QwenAskWeights,
        onStage: @escaping @Sendable @MainActor (ModelSelfTestStage) -> Void,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> ModelSelfTestReply {
        guard QwenAskSupport.includedInBuild else { throw QwenAskError.unsupportedBuild }
        guard weights.isInstalled() else { throw QwenAskError.modelNotDownloaded }

        let model = QwenAskModel(weights: weights)
        await model.setStageHandler(onStage)
        await model.setProgressHandler(onProgress)

        return try await ModelMemoryArbiter.shared.withQwenAsk(model) {
            await onStage(.loaded)
            await onStage(.responding)
            return try await model.selfTestReply()
        }
    }
}

#else

/// Without the MLX products there is no downloader either: the Settings row is
/// already disabled by `QwenAskSupport.includedInBuild`, and this stub keeps the
/// view compiling.
@MainActor
final class QwenAskModelDownloader {
    static let shared = QwenAskModelDownloader()

    private init() {}

    func download(_ weights: QwenAskWeights, progress: @escaping @MainActor (Double) -> Void) async throws {
        throw QwenAskError.unsupportedBuild
    }

    func cancel() {}
}

#endif

// MARK: - Self-test (Apple Intelligence)

#if os(iOS) && canImport(FoundationModels)

/// Build 37: the Apple Intelligence side of the Settings self-test, and the
/// availability read the Settings row shows. The engine is
/// `SystemLanguageModel.default` only — never Private Cloud Compute and no
/// fallback model — so a pass means the on-device system model answered.
/// Nothing goes through `ModelMemoryArbiter`: the system model is not an MLX
/// resident of this process.
@MainActor
enum AppleIntelligenceSelfTest {
    /// nil when the system model is available right now; otherwise a short,
    /// user-facing reason. Read on the main actor, like Ask's own preflight.
    static func unavailableReason() -> String? {
        switch SystemLanguageModel.default.availability {
        case .available:
            return nil
        case .unavailable(let reason):
            return text(forRawReason: String(describing: reason))
        @unknown default:
            return "its status is unknown on this iOS version"
        }
    }

    /// One tiny synthetic request on a fresh session. A thrown error means the
    /// request failed after the model was known to be available.
    static func run() async throws -> ModelSelfTestReply {
        let session = LanguageModelSession(
            model: SystemLanguageModel.default,
            tools: [],
            instructions: ModelSelfTestRequest.instructions
        )
        let response = try await session.respond(
            to: ModelSelfTestRequest.prompt,
            options: GenerationOptions(
                samplingMode: .greedy,
                temperature: 0,
                maximumResponseTokens: ModelSelfTestRequest.appleMaximumResponseTokens
            )
        )
        try Task.checkCancellation()
        return ModelSelfTestReply(raw: response.content, strippingReasoning: false)
    }

    /// Reason cases are matched by name on purpose: the text stays friendly
    /// without tying this file to SDK case names. An unknown reason is shown
    /// verbatim rather than hidden.
    private static func text(forRawReason rawReason: String) -> String {
        switch rawReason {
        case "deviceNotEligible":
            "this iPhone isn't eligible for Apple Intelligence"
        case "appleIntelligenceNotEnabled":
            "Apple Intelligence is turned off (enable it in iOS Settings)"
        case "modelNotReady":
            "Apple Intelligence is still preparing its model (keep the iPhone online and plugged in)"
        default:
            "unavailable (\(rawReason))"
        }
    }
}

#endif
