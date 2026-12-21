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

// The optional, on-demand Ask generator: whichever pinned MLX model is
// selected in Settings (Qwen3 1.7B/4B, Qwen3.5 2B, Gemma 4 E2B).
//
// The engine is `mlx-swift-lm` 3.33.0's own `MLXFoundationModels.MLXLanguageModel`
// adapter: it conforms to `FoundationModels.LanguageModel`, so the answer is
// produced by the *same* `LanguageModelSession` type the app already uses for
// Apple's on-device model. That is deliberate — the citation contract
// (`MemorySearch.parseAnswer` + per-citation `validate` + abstention) lives in
// `BetaSearchView.applyAnswer` and is identical for both engines because both
// hand it a plain `String`.
//
// Runtime integration notes for the pinned library (ca661dc, 3.33.0) and
// tokenizer (402a8a1) revisions:
//
//   * Every snapshot loads through `LLMModelFactory` from the installed
//     directory only. The two newer snapshots are mlx-vlm conversions whose
//     `config.json` nests the text configuration under `text_config`
//     (`model_type` `gemma4` / `qwen3_5`); the pinned LLM factory registers
//     both and builds only the text backbone. The Gemma 4 checkpoint's
//     vision/audio towers and Qwen3.5's vision tower stay on disk — the text
//     loader never reads their tensor namespaces into memory.
//   * `chat_template.jinja` is the only chat template for both newer
//     snapshots (`tokenizer_config.json` carries none). `swift-transformers`
//     merges the `.jinja` file into the tokenizer config when loading from
//     the snapshot directory, and `swift-jinja` renders it.
//   * `QwenTokenizerBridge` forces `enable_thinking = false` for every model,
//     because the FoundationModels adapter does not re-render the prompt on
//     its guided/schema path. Qwen3 and Qwen3.5 then prefill a closed think
//     block and Gemma 4 omits `<|think|>`, so plain, guided and self-test
//     calls all start from a non-thinking turn.
//   * Stop tokens come from the *loaded* `ModelConfiguration`, not from the
//     `MLXLanguageModel` descriptor, so the loader is given the same
//     `extraEOSTokens` as the library's registry entries.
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
//     selected engine — the selected MLX model with its pinned weights under
//     the `ModelMemoryArbiter` lease, or Apple Intelligence through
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

/// Whether this binary contains the MLX answer path at all. Requires every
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

/// Pinned metadata for one selectable answer model:
/// `mlx-community/Qwen3-1.7B-4bit`, `mlx-community/Qwen3-4B-4bit`,
/// `mlx-community/Qwen3.5-2B-4bit`, or `mlx-community/gemma-4-e2b-it-4bit`.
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
    case qwen35 = "Qwen3.5 2B"
    case gemma4 = "Gemma 4 E2B"

    var displayName: String {
        isLegacyQwen3 ? "Qwen3 \(rawValue)" : rawValue
    }

    /// The original pinned Qwen3 generations take Qwen's `/no_think` soft
    /// switch as prompt text. The Qwen3.5 and Gemma 4 templates have no such
    /// suffix; they receive thinking-off through `enable_thinking = false`.
    var isLegacyQwen3: Bool { self == .small || self == .large }

    var repoID: String {
        switch self {
        case .small, .large: "mlx-community/Qwen3-\(rawValue)-4bit"
        case .qwen35: "mlx-community/Qwen3.5-2B-4bit"
        case .gemma4: "mlx-community/gemma-4-e2b-it-4bit"
        }
    }
    var revision: String {
        switch self {
        case .small: "3b1b1768f8f8cf8351c712464f906e86c2b8269e"
        case .large: "4dcb3d101c2a062e5c1d4bb173588c54ea6c4d25"
        case .qwen35: "674aaa7240b91e8012fcad5d791b7dfe5ba90207"
        case .gemma4: "238767527555cb75a05732a84dff5d6ba0dd6809"
        }
    }

    /// Turn-end tokens that are not guaranteed to be the tokenizer's single
    /// `eos_token`: Qwen3 and Qwen3.5 end an assistant turn with `<|im_end|>`
    /// and Gemma 4 ends every turn with `<turn|>`. These are the same values
    /// as the library's registry entries (`LLMRegistry.gemma4_e2b_it_4bit`,
    /// `LLMRegistry.qwen3_5_2b_4bit`). `QwenAskGeneration.loadContainer`
    /// passes them into the loaded `ModelConfiguration` so both the plain and
    /// the guided generation loops include them in their stop-token and
    /// stop-string sets.
    var extraEOSTokens: Set<String> {
        switch self {
        case .gemma4: return ["<turn|>"]
        case .small, .large, .qwen35: return ["<|im_end|>"]
        }
    }

    /// The text backbone's published context window, read from each pinned
    /// snapshot's `config.json` (`max_position_embeddings`; for the newer
    /// snapshots that field lives inside `text_config`). The Qwen3 models keep
    /// the 40,960-token budget the Ask path has always enforced.
    var contextWindowTokens: Int {
        switch self {
        case .small, .large: return 40_960
        case .qwen35: return 262_144
        case .gemma4: return 131_072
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
    /// Only files the text-only loader reads, or that the integrity pass
    /// hashes, are listed: the mlx-vlm `processor_config.json` /
    /// `preprocessor_config.json` files are not consulted by `LLMModelFactory`,
    /// and Qwen3.5's separate `vocab.json` is not read because `tokenizer.json`
    /// already carries the full vocabulary.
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
        case .qwen35:
            return [
                SnapshotFile(name: "config.json", bytes: 3113,
                             sha256: "beb7fc5a6e0405fe332821cf1a8ef7b69bb390a8c8933171647de5579debf949"),
                SnapshotFile(name: "model.safetensors", bytes: 1_722_271_785,
                             sha256: "713fe7e5d3c3965f7106b0d0ee17615f7869c23c8d327996df8c1196fbcf07d5"),
                SnapshotFile(name: "model.safetensors.index.json", bytes: 81_722,
                             sha256: "8294c05cca7d53a6c33e3db2b379539bd296d054e0b689711b16b6ac93c7e49d"),
                SnapshotFile(name: "tokenizer.json", bytes: 19_989_343,
                             sha256: "87a7830d63fcf43bf241c3c5242e96e62dd3fdc29224ca26fed8ea333db72de4"),
                SnapshotFile(name: "tokenizer_config.json", bytes: 1139,
                             sha256: "e98f1901ac6f0adff67b1d540bfa0c36ac1a0cf59eb72ed78146ef89aafa1182"),
                SnapshotFile(name: "chat_template.jinja", bytes: 7755,
                             sha256: "273d8e0e683b885071fb17e08d71e5f2a5ddfb5309756181681de4f5a1822d80")
            ]
        case .gemma4:
            return [
                SnapshotFile(name: "config.json", bytes: 6395,
                             sha256: "6397cb6eca41b911d1dcab74e17941351057bd759284052a2331918ff6f9246c"),
                SnapshotFile(name: "generation_config.json", bytes: 208,
                             sha256: "d4226bbe3117d2d253ba4609720ba82c6c4ce4627a9a6ae05387c78983ac03de"),
                SnapshotFile(name: "model.safetensors", bytes: 3_550_670_554,
                             sha256: "038e39a37a7667373d2c3991375446b10c96ae1d717a68674870343db376b76e"),
                SnapshotFile(name: "model.safetensors.index.json", bytes: 218_323,
                             sha256: "edb157dbf495e23f37377af4a628a9ad13c4ee7937f93ccb36ec9e9a19940f16"),
                SnapshotFile(name: "tokenizer.json", bytes: 32_169_626,
                             sha256: "cc8d3a0ce36466ccc1278bf987df5f71db1719b9ca6b4118264f45cb627bfe0f"),
                SnapshotFile(name: "tokenizer_config.json", bytes: 2740,
                             sha256: "080d9e1aff284e2f6043889cd05367966f7c7b80e025fbc0b06745e218158656"),
                SnapshotFile(name: "chat_template.jinja", bytes: 17_336,
                             sha256: "2f1b4d75d067bae3fe44e676721c7f077d243bc007156cb9c2f8b5836613d082")
            ]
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

    var snapshotFiles: [String] { manifest.map(\.name) }

    var approximateDownloadBytes: Int64 {
        manifest.reduce(0) { $0 + $1.bytes }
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
    /// The original Qwen3-1.7B/4B published context window. Each model now
    /// carries its own window in `QwenAskWeights.contextWindowTokens`; this
    /// constant stays as the default the older host checks pin.
    static let contextWindowTokens = 40_960
    /// Passed as a hint only: the request samples greedily, so the framework
    /// forces argmax and the temperature never reaches the sampler.
    static let temperature: Double = 0.2

    /// New tokens the model may generate, never more than the cap and never
    /// past the default Qwen3 context window after the prompt.
    static func answerTokenBudget(promptTokens: Int) -> Int {
        answerTokenBudget(promptTokens: promptTokens, contextWindowTokens: contextWindowTokens)
    }

    /// New tokens the model may generate within `contextWindowTokens`, never
    /// more than the cap and never past that window after the prompt.
    static func answerTokenBudget(promptTokens: Int, contextWindowTokens: Int) -> Int {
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
    /// sets the posture. The last line keeps a stray reasoning preamble out of
    /// the answer. Thinking itself is switched off by `QwenTokenizerBridge`
    /// (`enable_thinking = false`), which covers the guided/schema path the
    /// FoundationModels adapter does not re-render with a suppression context.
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

/// Reasoning is not an answer, whichever protocol a model family uses:
///
///   * Qwen3 and Qwen3.5 wrap reasoning in `<think>…</think>`;
///   * Gemma 4 opens a labelled channel, `<|channel>thought\n…<channel|>`,
///     and its answer channel (when one is used) is labelled `content`.
///
/// `MLXFoundationModels` normally routes these blocks out of the response
/// before they reach this app, but the cleanup here is the last line of
/// defence before the citation parser ever sees a reply. A reasoning span that
/// was cut off by the token budget yields no answer, exactly as before.
enum QwenAskAnswer {
    static func withoutReasoning(_ raw: String) -> String {
        removeGemmaChannels(removeThinkBlocks(raw))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Removes every `<think>…</think>` block. An unclosed `<think>` means the
    /// reply was truncated mid-thought: everything from that opener onward is
    /// dropped.
    private static func removeThinkBlocks(_ raw: String) -> String {
        let openTag = "<think>"
        let closeTag = "</think>"
        var text = raw
        while let start = text.range(of: openTag) {
            guard let end = text.range(of: closeTag, range: start.upperBound..<text.endIndex) else {
                return String(text[..<start.lowerBound])
            }
            text.removeSubrange(start.lowerBound..<end.upperBound)
        }
        return text
    }

    /// Removes Gemma 4 labelled channels. `<|channel>content\n…<channel|>`
    /// keeps its body; every other label (`thought`, unknown, or an unclosed
    /// channel) is reasoning and is dropped. A stray closing marker is removed.
    private static func removeGemmaChannels(_ raw: String) -> String {
        let openTag = "<|channel>"
        let closeTag = "<channel|>"
        let responseLabels: Set<String> = ["content"]
        guard raw.contains(openTag) || raw.contains(closeTag) else { return raw }

        var output = ""
        var rest = raw[...]
        while let open = rest.range(of: openTag) {
            output += String(rest[..<open.lowerBound])
            let afterOpen = rest[open.upperBound...]
            // The label sits on the opener's line: `<|channel>thought\n…`.
            guard let lineEnd = afterOpen.firstIndex(where: { $0 == "\n" || $0 == "\r" }) else {
                // Malformed opener with no label line: drop through its closing
                // marker when there is one, otherwise drop the remainder.
                if let close = afterOpen.range(of: closeTag) {
                    rest = afterOpen[close.upperBound...]
                } else {
                    rest = raw[raw.endIndex...]
                }
                continue
            }
            let label = String(afterOpen[..<lineEnd]).trimmingCharacters(in: .whitespaces)
            let bodyStart = afterOpen.index(after: lineEnd)
            let bodyAndClose = afterOpen[bodyStart...]
            if let close = bodyAndClose.range(of: closeTag) {
                if responseLabels.contains(label) {
                    output += String(bodyAndClose[..<close.lowerBound])
                }
                rest = bodyAndClose[close.upperBound...]
            } else {
                if responseLabels.contains(label) {
                    output += String(bodyAndClose)
                }
                rest = raw[raw.endIndex...]
            }
        }
        output += String(rest)
        return output.replacingOccurrences(of: closeTag, with: "")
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

    /// The copy is model-neutral on purpose: the same enum is thrown for
    /// Qwen3, Qwen3.5 and Gemma 4, and it is shown verbatim in Settings, Ask,
    /// summaries and downstream progress labels. The case set is fixed because
    /// the pipeline switches over it exhaustively (`DownstreamInference`,
    /// `SpeechEngineSettings`).
    var errorDescription: String? {
        switch self {
        case .unsupportedBuild:
            "This build doesn't include an on-device answer model."
        case .modelNotDownloaded:
            "Download the selected model in Settings first."
        case .modelNotLoaded:
            "The on-device answer model isn't loaded. Try again."
        case .promptTooLong:
            "The evidence is too long for the selected model's context window."
        case .incompleteDownload:
            "The model download is incomplete. Download it again in Settings; finished files are kept."
        case .integrityMismatch:
            "The selected model didn't match its expected files. Remove it in Settings, then download it again."
        }
    }
}

/// A weight/tokenizer/config load failure, described for the person holding
/// the phone instead of surfacing the raw MLX or factory error. The underlying
/// text is kept as `failureReason` for diagnostics, never as the headline.
/// The pipeline's classifiers read `description` (friendly text) and place it
/// under "the model failed" / an unknown downstream issue; the self-test still
/// classifies it as `.loadFailed` because it is thrown before `.responding`.
struct QwenAskModelLoadError: LocalizedError, CustomStringConvertible {
    let modelName: String
    let underlying: String

    init(weights: QwenAskWeights, underlying: String) {
        self.modelName = weights.displayName
        self.underlying = underlying
    }

    var errorDescription: String? {
        "\(modelName) couldn't be loaded on this device. It may need more memory "
            + "than is available right now; close other apps and try again, or "
            + "choose a smaller model in Settings."
    }

    var failureReason: String? { underlying }
    var description: String { errorDescription ?? modelName }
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

    /// Thinking is forced off in `QwenTokenizerBridge`, so the MLX models
    /// should answer directly. The budget stays at 96 tokens: if a model
    /// spends a few tokens on a preamble there is still room for "OK", and the
    /// test remains a moment of work rather than a long generation.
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
    /// survives a stray reasoning block is reported, not required.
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
                matching: weights.snapshotFiles,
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

    /// Renders the snapshot's `chat_template.jinja` with thinking forced off.
    ///
    /// `enable_thinking` is the one template flag shared by all pinned
    /// families: Qwen3/Qwen3.5 prefill a closed `<think>…</think>` block when
    /// it is false, and Gemma 4 omits the `<|think|>` control token from its
    /// system turn (with it absent, E2B/E4B do not open a thought channel at
    /// all). The override must live here rather than relying on the adapter's
    /// reasoning suppression because `MLXLanguageModel` only re-renders the
    /// unconstrained path with a suppression context; the guided/schema path
    /// renders the prompt once with no `additionalContext`, where Qwen3.5's
    /// template default (`enable_thinking` unset means thinking on) would
    /// otherwise open `<think>` ahead of the grammar-constrained JSON.
    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        do {
            var context = additionalContext ?? [:]
            context["enable_thinking"] = false
            return try upstream.applyChatTemplate(
                messages: messages, tools: tools, additionalContext: context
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

    /// The `MLXLanguageModel` construction the package documents: the
    /// configuration identifies the snapshot, `weightsLocation` resolves the
    /// same directory the loader downloads into (so availability and
    /// `isInstalled` agree), and `load` reads only that installed directory.
    ///
    /// Capabilities stay `[.guidedGeneration]`: the app never asks for
    /// `.reasoning` (thinking is forced off in the tokenizer bridge), and on
    /// the plain path the adapter sees the resolved reasoning configuration
    /// but no declared `.reasoning`, so it re-renders with thinking disabled
    /// and drops any reasoning events the model still emits. All three pinned
    /// families are toggleable (`templateFlag`), never `alwaysOn`, so that
    /// suppression gate succeeds for every model.
    static func makeModel(weights: QwenAskWeights, progress: LoadProgressHandlers) -> MLXLanguageModel {
        MLXLanguageModel(
            configuration: ModelConfiguration(
                id: weights.repoID, revision: weights.revision,
                extraEOSTokens: weights.extraEOSTokens
            ),
            capabilities: [.guidedGeneration],
            weightsLocation: { _ in weights.modelDirectory },
            progress: progress,
            load: { _, loadProgress in
                try await loadContainer(weights: weights, progress: loadProgress)
            }
        )
    }

    /// Loads one installed pinned snapshot through `LLMModelFactory`.
    ///
    /// `loadModelContainer(from:using:progress:)` builds a default
    /// `ModelConfiguration(directory:)` with no `extraEOSTokens`. The factory
    /// stores the configuration it is handed on the loaded `ModelContext`, and
    /// that loaded copy — not the `MLXLanguageModel` descriptor — is what both
    /// generation loops read for EOS ids and stop strings. Loading through
    /// `loadContainer(from:using:configuration:progress:)` keeps the pinned
    /// turn-end token (`<turn|>` for Gemma 4, `<|im_end|>` for Qwen3/Qwen3.5)
    /// in that copy and preserves weight-load progress reporting.
    ///
    /// The downloader passed to the factory is never called: the
    /// configuration names local `.directory` sources for both model and
    /// tokenizer, and `resolve` only reaches a downloader for `.id` sources.
    static func loadContainer(
        weights: QwenAskWeights,
        progress: LoadProgressHandlers
    ) async throws -> ModelContainer {
        var configuration = ModelConfiguration(
            directory: weights.modelDirectory,
            extraEOSTokens: weights.extraEOSTokens
        )
        // The mlx-vlm checkpoints carry vision/audio towers that this app
        // never runs. `LLMModelFactory` already leaves unread every component
        // namespace the text model has no module for (Gemma 4's vision and
        // audio towers and Qwen3.5's vision tower stay on disk); naming them
        // here states the intent and covers any future on-demand wiring.
        configuration.excludedComponents = [.vision, .audio]
        return try await LLMModelFactory.shared.loadContainer(
            from: OfflineOnlyDownloader(),
            using: QwenTokenizerLoader(),
            configuration: configuration,
            progress: progress
        )
    }
}

/// Stands in for the Hugging Face downloader on the local-only load path.
/// `QwenAskWeights.isInstalled()` has already checked every pinned file, and
/// `resolve` never calls a downloader for a `.directory` configuration; a
/// call here would mean a load escaped the app-owned cache and is reported
/// instead of triggering a second download.
private struct OfflineOnlyDownloader: Downloader {
    struct UnexpectedRequest: LocalizedError {
        let id: String
        var errorDescription: String? {
            "\(id) isn't installed in Hootz's model folder. Download it again in Settings."
        }
    }

    func download(
        id: String,
        revision: String?,
        matching patterns: [String],
        useLatest: Bool,
        progressHandler: @Sendable @escaping (Progress) -> Void
    ) async throws -> URL {
        throw UnexpectedRequest(id: id)
    }
}

/// The on-demand answer generator (Qwen3, Qwen3.5 or Gemma 4).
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

    /// Optional weight-load progress (0…1), for the "Loading <model>…" status.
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
        do {
            try await loaded.preload()
        } catch {
            // Cancellation keeps flowing through the arbiter's normal path so
            // it is still reported as cancelled, not as a model failure.
            if Task.isCancelled || error is CancellationError
                || (error as? URLError)?.code == .cancelled
            {
                throw error
            }
            // The arbiter's catch block calls `unload()`, which evicts the
            // adapter cache entry and frees anything the failed load staged.
            throw QwenAskModelLoadError(
                weights: weights, underlying: String(describing: error)
            )
        }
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
    /// arbiter's lease. The budget comes from the real tokenizer and the
    /// selected model's own context window, so an over-long prompt is refused
    /// rather than silently truncated mid-citation.
    func answer(prompt: String) async throws -> String {
        guard let model else { throw QwenAskError.modelNotLoaded }

        let container = try await model.loadContainer()
        let tokenizer = await container.tokenizer
        let promptTokens = tokenizer.encode(text: prompt, addSpecialTokens: false).count
        // The system instructions and the chat template's role markers sit
        // outside the counted prompt; 16 tokens covers the framing of every
        // pinned template (`<|im_start|>…`, `<|turn>model\n`, `<|im_end|>`).
        let framingTokens = tokenizer.encode(
            text: QwenAskPrompt.systemInstructions, addSpecialTokens: false
        ).count + 16
        let budget = QwenAskLimits.answerTokenBudget(
            promptTokens: promptTokens + framingTokens,
            contextWindowTokens: weights.contextWindowTokens
        )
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
        // Legacy Qwen3 keeps its `/no_think` soft switch alongside the
        // template flag. Qwen3.5 and Gemma 4 have no such suffix — appending
        // it would only add literal text to their user turn — and get the
        // non-thinking prompt from `enable_thinking = false` in the bridge,
        // with any reasoning routed out by the template and the cleanup below.
        let adaptedPrompt = weights.isLegacyQwen3 ? prompt + "\n/no_think" : prompt
        let response = try await session.respond(
            to: adaptedPrompt,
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

// MARK: - Self-test (on-device MLX model)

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
