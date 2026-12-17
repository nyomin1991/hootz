import AVFoundation
import Foundation
import MLX
import MLXAudioSTT
import os

actor PolyglotTranscriber {
    static let shared = PolyglotTranscriber()
    static let windowSampleLimit = 25 * sampleRate
    private static let sampleRate = 16_000

    // MARK: - Decode tuning

    /// KV-cache quantization for the decode loop only. This shrinks the
    /// attention cache; the model weights keep their on-disk bit width, so
    /// no re-download and no weight re-quantization is involved.
    ///   `nil` → cache at full model precision. Baseline accuracy, most memory.
    ///   `4`   → smallest cache, fastest long-window decode. Risk is quiet
    ///           logit drift that surfaces as dropped words or punctuation on
    ///           the longest (25 s) windows, so any change here needs a
    ///           side-by-side transcript check on real recordings.
    ///   `8`   → near-lossless middle ground, roughly half the 4-bit savings.
    /// Status at the pinned mlx-audio-swift ea001a1: `Qwen3ASRModel.generate` /
    /// `generateStream(audio:generationParameters:)` forward every field except
    /// `kvBits`/`kvGroupSize`/`quantizedKVStart`, and `makeCache()` still returns
    /// `KVCacheSimple`, so today this value is plumbed and logged but inert.
    /// It starts paying off as soon as the package routes kvBits into the cache.
    static let kvBits: Int? = 4
    static let kvGroupSize = 64
    static let quantizedKVStart = 0

    /// One line per decoded window: the founder's device run reports the real
    /// token rate without turning on verbose package logging.
    private static let decodeLog = Logger(subsystem: "com.hootz.gate0probe", category: "com.hootz.gate0probe")

    struct Segment: Sendable {
        let text: String
        let startSeconds: Double
        let endSeconds: Double
    }

    struct Result: Sendable {
        let segments: [Segment]
        let detectedLanguage: String?
    }

    enum TranscribeError: LocalizedError {
        case modelNotDownloaded
        case transcriptionFailed(String)

        var errorDescription: String? {
            switch self {
            case .modelNotDownloaded:
                "The Polyglot-Lion model isn't downloaded. Open Settings and download it first."
            case .transcriptionFailed(let reason):
                reason
            }
        }
    }

    private var model: Qwen3ASRModel?
    private var decoding = false

    private init() {
        // R2: the memory arbiter must be able to free these weights before it
        // loads the Qwen3 answer model. It only calls this once it holds the
        // Ask lease, i.e. while no window is decoding.
        Task { [weak self] in
            await ModelMemoryArbiter.shared.registerTranscriptionEviction {
                await self?.unload()
            }
        }
    }

    func unload() {
        guard !decoding, model != nil else { return }
        model = nil
        Memory.clearCache()
    }

    /// Takes one transcription lease for the duration of `body`.
    ///
    /// The lease is what makes the two heavyweight MLX models mutually
    /// exclusive: while it is held the arbiter will not start a Qwen3 load,
    /// and while Qwen3 is resident this call waits before decoding. `decoding`
    /// is re-checked after the lease is granted, so two callers that both
    /// passed the early fast-path check cannot decode at the same time.
    private func transcribing<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        await ModelMemoryArbiter.shared.acquireTranscriptionLease()
        guard !decoding else {
            await ModelMemoryArbiter.shared.releaseTranscriptionLease()
            throw TranscribeError.transcriptionFailed("Polyglot-Lion is already transcribing.")
        }
        decoding = true
        do {
            let value = try await body()
            decoding = false
            await ModelMemoryArbiter.shared.releaseTranscriptionLease()
            return value
        } catch {
            decoding = false
            await ModelMemoryArbiter.shared.releaseTranscriptionLease()
            throw error
        }
    }

    func transcribeWindow(
        audioFile: URL,
        samples: Range<Int>,
        mayRun: @Sendable () async -> Bool
    ) async throws -> Result {
        guard !decoding else {
            throw TranscribeError.transcriptionFailed("Polyglot-Lion is already transcribing.")
        }
        guard !samples.isEmpty, samples.lowerBound >= 0, samples.count <= Self.windowSampleLimit else {
            throw TranscribeError.transcriptionFailed("Invalid Polyglot-Lion audio range.")
        }
        try await requireForeground(mayRun)
        guard PolyglotModel.isInstalled() else { throw TranscribeError.modelNotDownloaded }
        return try await transcribing {
            try await decode(samples: samples, mayRun: mayRun) { try readSamples(audioFile, samples: $0) }
        }
    }

    /// Build 16 · C3: same window/silence/retry/model semantics as
    /// `transcribeWindow(audioFile:samples:mayRun:)`, but the samples come
    /// from a frozen `CapturePartReader` snapshot of recovered
    /// `CapturePartStore` parts (16 kHz mono PCM) instead of an AVAudioFile.
    /// `samples` is a global captured-frame range, so segment timestamps keep
    /// the existing global-offset meaning. Memory stays bounded to the
    /// requested ≤25 s window: only that range is decoded, no capture is
    /// copied to a temporary CAF. Reader failures (missing/short part files)
    /// propagate honestly — never silence substitution.
    /// Not wired into SpeechProbe yet: the next integration slice switches
    /// the caller once the reader path is proven.
    func transcribeWindow(
        partReader: CapturePartReader,
        samples: Range<Int>,
        mayRun: @Sendable () async -> Bool
    ) async throws -> Result {
        guard !decoding else {
            throw TranscribeError.transcriptionFailed("Polyglot-Lion is already transcribing.")
        }
        guard !samples.isEmpty, samples.lowerBound >= 0, samples.count <= Self.windowSampleLimit else {
            throw TranscribeError.transcriptionFailed("Invalid Polyglot-Lion audio range.")
        }
        guard samples.upperBound <= partReader.totalFrames else {
            throw TranscribeError.transcriptionFailed("The captured 16 kHz mono audio range is not readable yet.")
        }
        try await requireForeground(mayRun)
        guard PolyglotModel.isInstalled() else { throw TranscribeError.modelNotDownloaded }
        return try await transcribing {
            try await decode(samples: samples, mayRun: mayRun) { try partReader.floatSamples(in: $0) }
        }
    }

    private func decode(
        samples: Range<Int>,
        mayRun: @Sendable () async -> Bool,
        readSamples: (Range<Int>) throws -> [Float]
    ) async throws -> Result {
        try await requireForeground(mayRun)
        let audio = try readSamples(samples)
        // Skip digital silence; quiet or short speech still goes through the model.
        guard audio.contains(where: { abs($0) >= 1e-5 }) else {
            return Result(segments: [], detectedLanguage: nil)
        }

        if model == nil {
            try await requireForeground(mayRun)
            model = try await Qwen3ASRModel.fromModelDirectory(PolyglotModel.modelDirectory)
        }
        guard let model else {
            throw TranscribeError.transcriptionFailed("Could not load the Polyglot-Lion model.")
        }

        let duration = Double(samples.count) / Double(Self.sampleRate)
        let tokenLimit = min(384, max(32, Int(duration * 16) + 8))
        try await requireForeground(mayRun)
        // Keep greedy decode and the anti-repetition guards byte-for-byte
        // identical to the previous call; the only new inputs are the KV-cache
        // quantization knobs, which never touch weights or sampling.
        let generationParameters = STTGenerateParameters(
            maxTokens: tokenLimit,
            temperature: 0,
            verbose: false,
            language: nil,
            chunkDuration: Float(duration) + 0.5,
            minChunkDuration: 1,
            repetitionPenalty: 1.1,
            repetitionContextSize: 20,
            kvBits: Self.kvBits,
            kvGroupSize: Self.kvGroupSize,
            quantizedKVStart: Self.quantizedKVStart
        )
        // The package checks cancellation between token steps. Cancelling
        // the consumer requests producer cancellation; Metal already in flight may finish.
        let stream = model.generateStream(
            audio: MLXArray(audio),
            generationParameters: generationParameters
        )
        var output: STTOutput?
        for try await event in stream {
            try Task.checkCancellation()
            if case .result(let result) = event { output = result }
        }
        try await requireForeground(mayRun)
        guard let output else {
            throw TranscribeError.transcriptionFailed("Polyglot-Lion ended without a transcript result.")
        }
        // Measured speed for this window. peakMemoryUsage is the process peak
        // since launch (MLX global), not a per-window allocation.
        let kvLabel = Self.kvBits.map { String($0) } ?? "off"
        Self.decodeLog.info(
            "polyglot decode samples=\(samples.count, privacy: .public) seconds=\(duration, privacy: .public) kvBits=\(kvLabel, privacy: .public) promptTps=\(output.promptTps, privacy: .public) generationTps=\(output.generationTps, privacy: .public) totalTime=\(output.totalTime, privacy: .public) generationTokens=\(output.generationTokens, privacy: .public) tokenLimit=\(tokenLimit, privacy: .public) peakMemoryGB=\(output.peakMemoryUsage, privacy: .public)"
        )

        let raw = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Retry capped or runaway output in shorter ranges before committing the cursor.
        if output.generationTokens >= tokenLimit || raw.count > 2_000 {
            guard samples.count >= 2 * Self.sampleRate else {
                throw TranscribeError.transcriptionFailed("Polyglot-Lion reached its decode limit.")
            }
            let middle = samples.lowerBound + samples.count / 2
            let left = try await decode(samples: samples.lowerBound..<middle, mayRun: mayRun, readSamples: readSamples)
            let right = try await decode(samples: middle..<samples.upperBound, mayRun: mayRun, readSamples: readSamples)
            return Result(segments: left.segments + right.segments, detectedLanguage: left.detectedLanguage ?? right.detectedLanguage)
        }

        let text = Self.strippingTrailingRepetition(raw)
        guard !text.isEmpty else { return Result(segments: [], detectedLanguage: output.language) }
        // Each generate call covers one range. Streaming doesn't expose word alignment.
        let segment = Segment(
            text: text,
            startSeconds: Double(samples.lowerBound) / Double(Self.sampleRate),
            endSeconds: Double(samples.upperBound) / Double(Self.sampleRate)
        )
        return Result(segments: [segment], detectedLanguage: output.language)
    }

    private func requireForeground(_ mayRun: @Sendable () async -> Bool) async throws {
        guard await mayRun() else { throw CancellationError() }
        try Task.checkCancellation()
    }

    private func readSamples(_ audioFile: URL, samples: Range<Int>) throws -> [Float] {
        let file = try AVAudioFile(forReading: audioFile, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        let count = AVAudioFrameCount(samples.count)
        guard format.sampleRate == Double(Self.sampleRate), format.channelCount == 1,
              samples.upperBound <= file.length,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count) else {
            throw TranscribeError.transcriptionFailed("The recorded 16 kHz mono audio range is not readable yet.")
        }
        file.framePosition = AVAudioFramePosition(samples.lowerBound)
        try file.read(into: buffer, frameCount: count)
        guard buffer.frameLength == count, let channel = buffer.floatChannelData?[0] else {
            throw TranscribeError.transcriptionFailed("Could not read every sample in the recorded range.")
        }
        return Array(UnsafeBufferPointer(start: channel, count: Int(count)))
    }

    private static func strippingTrailingRepetition(_ text: String) -> String {
        let hasSpaces = text.contains(" ")
        let units = hasSpaces ? text.split(separator: " ").map(String.init) : text.map(String.init)
        guard units.count >= 16 else { return text }

        for blockLength in 4...(units.count / 4) {
            let last = units.suffix(blockLength)
            var start = units.count - blockLength
            var blocks = 1
            while start >= blockLength, units[(start - blockLength)..<start].elementsEqual(last) {
                start -= blockLength
                blocks += 1
            }
            if blocks >= 4 {
                // Keep the first occurrence of a repeated phrase.
                return units.prefix(start + blockLength).joined(separator: hasSpaces ? " " : "")
            }
        }
        return text
    }
}
