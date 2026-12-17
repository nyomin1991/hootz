import Foundation

#if canImport(Embeddings)
    import CoreML
    import Embeddings
#endif

// Multilingual sentence embeddings for the extractive key points.
//
// Why a real embedding model: `LexicalEmbedder` ranks by shared surface forms,
// so "we should hire two engineers" and "let's bring on a couple of people"
// are unrelated to it. The founder's meetings are bilingual (English + 中文),
// and a paraphrase-trained multilingual model is the only way a sentence in
// one language can be recognised as the same point as a sentence in the other.
// `sentence-transformers/paraphrase-multilingual-MiniLM-L12-v2` is that model:
// 12-layer MiniLM (BERT architecture, 384-dim hidden), 250k multilingual
// WordPiece vocabulary, trained on paraphrase pairs across 50+ languages.
//
// Loader choice (exact, no invented behaviour):
// - Package: https://github.com/jkrukowski/swift-embeddings, product
//   `Embeddings`. `Bert.loadModelBundle(from:downloadBase:)` downloads the
//   Hugging Face snapshot through `HubApi` and builds an MLTensor `Bert.Model`
//   plus the model's own tokenizer. The MiniLM family is BERT-shaped, which is
//   why the `Bert` bundle — not `Roberta`/`XLMRoberta` — is the right loader.
// - Pooling: this checkpoint is a *mean-pooling* sentence-transformers model
//   (`modules.json` lists Transformer → Pooling(mean) → Normalize). Its
//   reference embedding is therefore the arithmetic mean of the last hidden
//   state over all tokens of the unpadded sequence (special tokens included,
//   mask all ones), then L2 normalization. We reproduce exactly that: tokenize
//   one sentence (no padding), run `bundle.model(inputIds:)`, and mean the
//   `[1, seq, hidden]` sequence output over the sequence axis.
//   The pinned package revision (0.0.30) hardcodes CLS pooling inside
//   `ModelBundle.encode`, so we deliberately use the lower-level `model` call
//   and `MiniLMMath.meanPool` instead of `encode` — CLS would embed the wrong
//   vector for this checkpoint. `MiniLMMath` is plain Swift, so the pooling
//   arithmetic is host-testable without downloading weights.
//
// Footprint (memory plan): the checkpoint is ~117.7M parameters. The package
// builds Float32 MLTensors only (MLTensor cannot represent BF16, and the
// upstream repo ships fp32 `model.safetensors`), so the resident bundle is
// ~471 MB (117.7M × 4 B) on disk and in memory — not the ~118 MB an fp16
// conversion would need; there is no fp16 path in this package, so the fp32
// number is the honest one to plan against. Consequences:
// - The bundle is loaded at most once and reused for every sentence of every
//   meeting in the process (one `shared` actor, one stored `bundle`).
// - Loading is opt-in: `load(allowDownload: false)` never touches the network,
//   so key points never download weights behind the founder's back on open.
// - `unload()` releases the bundle; the next `load()` re-reads the cache. The
//   app can call it from a memory-pressure hook (none is wired yet, and one
//   resident bundle is the stated budget).
// - Because the pass is all-or-nothing (see the coordinator below), an
//   unloaded/unavailable model costs one lexical summary, never a mixed
//   vector space.
//
// Failure discipline: nothing here traps. Every failure — module not built,
// weights not downloaded, download refused, tokenizer/model error, malformed
// output — is a thrown `MiniLMEmbedderError` (or the package's own error), and
// the coordinator turns that into the deterministic `LexicalEmbedder` path.
// `SentenceEmbedder.embed` is synchronous by design (see ExtractiveSummarizer),
// and materializing an MLTensor result is `async`, so MiniLM cannot conform to
// that protocol directly without blocking a thread. The protocol-shaped seam
// is `PrecomputedSentenceEmbedder`: the coordinator awaits MiniLM once per
// candidate text and hands MMR a pure, synchronous lookup of the finished
// vectors. MMR itself is untouched.

/// The model's immutable identity and cost, shared by both build branches so
/// the coordinator and the host harness can read them without the package.
enum MiniLMModel {
    /// Hugging Face repo id, exactly as the upstream card spells it.
    static let hubRepoID = "sentence-transformers/paraphrase-multilingual-MiniLM-L12-v2"
    /// Hidden size of the L12 checkpoint (384 = 12 heads × 32).
    static let embeddingDimension = 384
    /// Token budget per sentence. The checkpoint's `max_seq_length` is 128 and
    /// a meeting candidate is one or two merged turns, so 128 is enough and
    /// keeps the 12-layer forward pass cheap on device.
    static let maxTokens = 128
    /// Approximate fp32 checkpoint bytes (117.7M params × 4 B). Used only to
    /// turn a byte count into a download fraction; never a hard limit.
    static let approximateModelBytes: Int64 = 471_000_000
    /// Files whose presence means "the snapshot is complete enough to load".
    /// `config.json` + `model.safetensors` build the network, `tokenizer.json`
    /// + `tokenizer_config.json` build the WordPiece tokenizer. `modules.json`
    /// and `1_Pooling/config.json` are present in the snapshot but only
    /// document the pooling this file implements itself.
    static let requiredFiles = [
        "config.json",
        "model.safetensors",
        "tokenizer.json",
        "tokenizer_config.json",
    ]
}

enum MiniLMEmbedderError: Error, Equatable, LocalizedError {
    /// No complete snapshot on disk and the caller did not allow a download.
    case modelNotDownloaded
    /// The package is not part of this build (module missing / unsupported
    /// platform). Always recoverable: the lexical path runs instead.
    case unavailableOnThisPlatform
    /// The model ran but produced a vector that cannot be used (empty or
    /// non-finite after pooling). Treated exactly like "not downloaded".
    case invalidModelOutput

    var errorDescription: String? {
        switch self {
        case .modelNotDownloaded:
            return "The multilingual embedding model has not been downloaded."
        case .unavailableOnThisPlatform:
            return "The multilingual embedding model is not available in this build."
        case .invalidModelOutput:
            return "The multilingual embedding model returned an unusable vector."
        }
    }
}

/// Which provider produced a summary's vectors. Recorded so a caller (or the
/// harness) can tell "ranked by the model" from "ranked lexically" without
/// inspecting the vectors, and so the fallback is observable rather than
/// silent.
enum SentenceEmbeddingSource: String, Sendable, Equatable {
    case miniLM
    case lexical
}

/// Everything the fallback decision depends on, as plain values. Kept separate
/// from the actor so `check-minilm.swift` can exercise the rule for every
/// combination without a model, a network, or the package.
struct MiniLMPlanInput: Equatable, Sendable {
    /// A complete snapshot is on disk (`MiniLMEmbedder.isModelDownloaded()`).
    var modelDownloaded: Bool
    /// A previous attempt in this plan failed to load the bundle.
    var modelLoadFailed: Bool = false
    /// There is at least one candidate sentence to embed. An empty transcript
    /// needs no embedder at all.
    var hasCandidates: Bool = true
}

/// The single fallback rule. MiniLM is primary; lexical is the deterministic
/// fallback; there is no third state and no partial mixing.
enum KeyPointEmbeddingDecision {
    static func source(for input: MiniLMPlanInput) -> SentenceEmbeddingSource {
        guard input.hasCandidates else { return .lexical }
        guard input.modelDownloaded else { return .lexical }
        guard !input.modelLoadFailed else { return .lexical }
        return .miniLM
    }
}

/// Mean-pooling and normalization, exactly as the checkpoint's sentence-
/// transformers pipeline defines them, in plain Swift.
///
/// Deliberately not fused into the MLTensor graph: doing the reduction here
/// means the arithmetic that ships is the arithmetic `check-minilm.swift`
/// tests on a hand-built tensor. `flat` is the row-major `[1, tokenCount,
/// hidden]` sequence output; a single unpadded sentence's mask is all ones, so
/// the masked mean the reference model computes over that sequence is just the
/// mean over `tokenCount`.
enum MiniLMMath {
    /// Row-wise mean of `flat` viewed as `tokenCount × hidden`. Returns `[]`
    /// when the shape does not divide evenly, so a bad tensor can never be
    /// mistaken for a real embedding.
    static func meanPool(flat: [Float], tokenCount: Int) -> [Float] {
        guard tokenCount > 0, !flat.isEmpty, flat.count % tokenCount == 0 else { return [] }
        let hidden = flat.count / tokenCount
        var sum = [Float](repeating: 0, count: hidden)
        for token in 0..<tokenCount {
            let base = token * hidden
            for dimension in 0..<hidden {
                let value = flat[base + dimension]
                sum[dimension] += value.isFinite ? value : 0
            }
        }
        let scale = 1 / Float(tokenCount)
        return sum.map { $0 * scale }
    }

    /// L2 normalization; a zero/degenerate vector is returned unchanged so the
    /// summarizer's dot product is 0 rather than NaN (same rule as
    /// `ExtractiveSummarizer.normalize`).
    static func normalize(_ vector: [Float]) -> [Float] {
        var sum: Float = 0
        for value in vector { sum += value * value }
        let magnitude = sum.squareRoot()
        guard magnitude.isFinite, magnitude > 0 else { return vector }
        return vector.map { $0 / magnitude }
    }

    /// The shipped embedding: mean over tokens, then unit length.
    static func pooledEmbedding(flat: [Float], tokenCount: Int) -> [Float] {
        let mean = meanPool(flat: flat, tokenCount: tokenCount)
        guard !mean.isEmpty else { return [] }
        return normalize(mean)
    }
}

/// A synchronous `SentenceEmbedder` over finished vectors, keyed by the exact
/// candidate text. This is the bridge that lets an async model feed the
/// untouched, synchronous MMR summarizer: the coordinator embeds each unique
/// candidate once, then `summarize` calls `embed` in candidate order and gets
/// an O(1) lookup.
///
/// A miss returns `[]` rather than inventing a vector: `summarize` already
/// treats an empty vector as "no similarity" and falls back to chronological
/// order. The coordinator only builds a plan when *every* candidate embedded,
/// so a miss means a caller bypassed the plan, not a silent quality change.
struct PrecomputedSentenceEmbedder: SentenceEmbedder {
    let vectors: [String: [Float]]
    /// Width reported to callers that care (diagnostics only).
    let dimension: Int

    init(vectors: [String: [Float]], dimension: Int = MiniLMModel.embeddingDimension) {
        self.vectors = vectors
        self.dimension = dimension
    }

    func embed(_ text: String) -> [Float] {
        vectors[text] ?? []
    }
}

/// The provider handed to `ExtractiveSummarizer.summarize`. `source` is carried
/// alongside so the fallback is visible without re-deriving it.
struct KeyPointEmbeddingPlan {
    let embedder: SentenceEmbedder
    let source: SentenceEmbeddingSource

    /// The deterministic, model-free plan: MMR over `LexicalEmbedder`.
    static func lexical() -> KeyPointEmbeddingPlan {
        KeyPointEmbeddingPlan(embedder: LexicalEmbedder(), source: .lexical)
    }
}

/// Tries the multilingual model first and falls back to the lexical embedder.
///
/// All-or-nothing on purpose: MiniLM emits 384-dim vectors and the lexical
/// embedder emits 2048-dim ones. `ExtractiveSummarizer.dot` compares over the
/// common prefix, so a summary built from *some* MiniLM vectors and *some*
/// lexical ones would rank on nonsense. If the model is missing, refused, or
/// fails on any candidate, the whole summary is lexical — a consistent ranking
/// in the weaker space instead of an inconsistent ranking across two.
enum KeyPointEmbeddingCoordinator {
    /// Embeds every unique candidate text (empty transcript → lexical plan,
    /// no model touched) and returns the embedder to hand MMR.
    static func plan(for texts: [String]) async -> KeyPointEmbeddingPlan {
        var input = MiniLMPlanInput(
            modelDownloaded: MiniLMEmbedder.isModelDownloaded(),
            hasCandidates: !texts.isEmpty
        )
        guard KeyPointEmbeddingDecision.source(for: input) == .miniLM else {
            return .lexical()
        }

        // Load explicitly so a load failure is attributed to the decision rule
        // rather than surfacing as a per-sentence error. No implicit download:
        // opening a meeting must never pull ~471 MB over the founder's network.
        do {
            try await MiniLMEmbedder.shared.load(allowDownload: false)
        } catch {
            input.modelLoadFailed = true
        }
        guard KeyPointEmbeddingDecision.source(for: input) == .miniLM else {
            return .lexical()
        }

        // Sorted so the order of model calls is deterministic (the vectors do
        // not depend on it, but reproducible work is easier to reason about).
        var vectors: [String: [Float]] = [:]
        vectors.reserveCapacity(texts.count)
        do {
            for text in Set(texts).sorted() {
                vectors[text] = try await MiniLMEmbedder.shared.embed(text)
            }
        } catch {
            // One bad sentence demotes the whole summary to the lexical path;
            // see the all-or-nothing note above.
            return .lexical()
        }
        return KeyPointEmbeddingPlan(
            embedder: PrecomputedSentenceEmbedder(vectors: vectors),
            source: .miniLM
        )
    }
}

#if canImport(Embeddings)

    /// Resident multilingual MiniLM embedder.
    ///
    /// One bundle per process (`shared`), loaded lazily and reused across
    /// meetings. Actor-isolated because the package's `MLTensor` work is not
    /// reentrant-safe when driven concurrently (upstream warns that parallel
    /// forward passes can crash the underlying BNNS matmul); serializing every
    /// encode through this actor is the cheap, honest fix.
    actor MiniLMEmbedder {
        static let shared = MiniLMEmbedder()

        private var bundle: Bert.ModelBundle?
        private var loadTask: Task<Bert.ModelBundle, Error>?

        // MARK: Snapshot location

        /// Where weights live. This is our own `downloadBase` (Application
        /// Support, not `Documents/huggingface`) so meeting data stays in the
        /// app's private container and the model is not user-visible.
        static func downloadBase() -> URL {
            let manager = FileManager.default
            let base =
                (try? manager.url(
                    for: .applicationSupportDirectory,
                    in: .userDomainMask,
                    appropriateFor: nil,
                    create: true
                )) ?? manager.temporaryDirectory
            return
                base
                .appending(component: "Hootz")
                .appending(component: "EmbeddingModels")
                .appending(component: "huggingface")
        }

        /// Mirrors `HubApi.localRepoLocation`: `<downloadBase>/models/<repoId>`.
        /// Built with the same `appending(component:)` calls the package uses so
        /// the path matches the snapshot directory byte for byte.
        static func modelDirectory(downloadBase: URL? = nil) -> URL {
            (downloadBase ?? Self.downloadBase())
                .appending(component: "models")
                .appending(component: MiniLMModel.hubRepoID)
        }

        /// Cheap, offline, no package types: all four load-critical files exist.
        static func isModelDownloaded() -> Bool {
            let manager = FileManager.default
            let directory = modelDirectory()
            for name in MiniLMModel.requiredFiles {
                guard manager.fileExists(atPath: directory.appending(component: name).path) else {
                    return false
                }
            }
            return true
        }

        // MARK: Load

        /// True once the bundle is resident. Actor-isolated, so callers await.
        var isLoaded: Bool { bundle != nil }

        /// Loads the bundle once and keeps it for the process lifetime.
        ///
        /// - Parameters:
        ///   - allowDownload: when `false` (the key-points path) a missing
        ///     snapshot throws `modelNotDownloaded` instead of downloading.
        ///   - progress: fraction in `0...1`. While the snapshot downloads this
        ///     is an *approximate* byte fraction polled from the snapshot
        ///     directory against `MiniLMModel.approximateModelBytes` — the
        ///     package's `HubApi` snapshot has a per-file progress handler
        ///     internally but `loadModelBundle` does not surface it, so polling
        ///     is the only real signal available without a private dependency.
        ///     `0` is reported on failure, `1` when the bundle is ready.
        func load(
            allowDownload: Bool,
            progress: (@Sendable (Double) -> Void)? = nil
        ) async throws {
            if bundle != nil {
                progress?(1)
                return
            }
            if let loadTask {
                // A concurrent caller (two meetings opened back to back) joins
                // the in-flight load instead of starting a second one.
                bundle = try await loadTask.value
                progress?(1)
                return
            }

            let directory = Self.modelDirectory()
            let downloaded = Self.isModelDownloaded()
            if !downloaded && !allowDownload {
                throw MiniLMEmbedderError.modelNotDownloaded
            }

            var watcher: Task<Void, Never>?
            if !downloaded, let progress {
                watcher = Task {
                    while !Task.isCancelled {
                        progress(min(0.95, Self.downloadedFraction(of: directory)))
                        try? await Task.sleep(nanoseconds: 250_000_000)
                    }
                }
            }
            defer { watcher?.cancel() }

            let repoID = MiniLMModel.hubRepoID
            let downloadBase = Self.downloadBase()
            // Detached so the synchronous safetensors parse and tensor build do
            // not inherit this actor's isolation queue while a caller awaits.
            let task = Task.detached(priority: .userInitiated) { () throws -> Bert.ModelBundle in
                if downloaded {
                    return try await Bert.loadModelBundle(from: directory)
                }
                return try await Bert.loadModelBundle(
                    from: repoID,
                    downloadBase: downloadBase
                )
            }
            loadTask = task
            do {
                bundle = try await task.value
                loadTask = nil
                progress?(1)
            } catch {
                loadTask = nil
                progress?(0)
                throw error
            }
        }

        /// Releases the resident bundle. The snapshot stays on disk, so the next
        /// `load()` is a disk read, not a download.
        func unload() {
            loadTask?.cancel()
            loadTask = nil
            bundle = nil
        }

        /// Approximate bytes present under the snapshot directory, as a
        /// fraction of the checkpoint size. Used only for the progress callback.
        static func downloadedFraction(of directory: URL) -> Double {
            let manager = FileManager.default
            guard
                let enumerator = manager.enumerator(
                    at: directory,
                    includingPropertiesForKeys: [.fileSizeKey],
                    options: [.skipsHiddenFiles]
                )
            else { return 0 }
            var bytes: Int64 = 0
            for case let url as URL in enumerator {
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                bytes += Int64(size)
            }
            guard bytes > 0 else { return 0 }
            return min(1, Double(bytes) / Double(MiniLMModel.approximateModelBytes))
        }

        // MARK: Embed

        /// One sentence in, one L2-normalized 384-dim vector out.
        ///
        /// Throws when the bundle is not resident; the coordinator maps that to
        /// the lexical path. Empty/whitespace input returns `[]` (the
        /// summarizer's "no similarity" value) instead of an error, matching
        /// `LexicalEmbedder`'s zero-vector behaviour for featureless text.
        func embed(_ text: String) async throws -> [Float] {
            guard let bundle else { throw MiniLMEmbedderError.modelNotDownloaded }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return []
            }

            // Tokenize one unpadded sentence: `tokenizeText` applies the
            // checkpoint's own WordPiece + [CLS]/[SEP] post-processing, so the
            // sequence here is exactly what the reference pipeline sees.
            let tokens = try bundle.tokenizer.tokenizeText(
                text,
                maxLength: MiniLMModel.maxTokens
            )
            guard !tokens.isEmpty else { return [] }

            let inputIds = MLTensor(shape: [1, tokens.count], scalars: tokens)
            let (sequence, _) = bundle.model(inputIds: inputIds)

            // [1, seq, hidden] → row-major [Float]; pooling recomputes `hidden`
            // from `flat.count / seq` so no config plumbing is needed. The
            // sequence output is the model's Float32 last hidden state, so no
            // cast is required (and none is invented).
            let flat = await sequence.shapedArray(of: Float.self).scalars
            let pooled = MiniLMMath.pooledEmbedding(flat: flat, tokenCount: tokens.count)
            guard !pooled.isEmpty, pooled.allSatisfy({ $0.isFinite }) else {
                throw MiniLMEmbedderError.invalidModelOutput
            }
            return pooled
        }
    }

#else

    /// Stub for builds without the `Embeddings` module (package not resolved
    /// yet, or a platform the package does not build for). Keeps
    /// `Gate1Sections` compiling and makes the fallback total: the decision
    /// rule sees `isModelDownloaded() == false` and the lexical plan ships.
    actor MiniLMEmbedder {
        static let shared = MiniLMEmbedder()

        static func isModelDownloaded() -> Bool { false }

        func load(
            allowDownload: Bool,
            progress: (@Sendable (Double) -> Void)? = nil
        ) async throws {
            throw MiniLMEmbedderError.unavailableOnThisPlatform
        }

        func unload() {}

        func embed(_ text: String) async throws -> [Float] {
            throw MiniLMEmbedderError.unavailableOnThisPlatform
        }
    }

#endif
