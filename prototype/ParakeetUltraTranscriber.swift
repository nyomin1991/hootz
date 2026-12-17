import AVFoundation
import Foundation
import FluidAudio

/// On-device transcription backed by FluidAudio's Parakeet Ultra ASR model
/// (`AsrModelVersion.ultra`, the full-precision post-training of
/// parakeet-tdt-0.6b-v3 with an int8-linear encoder).
///
/// A sibling of the MLX/Polyglot `PolyglotTranscriber`, kept alongside it as a
/// second on-device engine. The window/cursor/checkpoint contract matches that
/// actor so `Gate1Sections` mirrors its call sites: each ≤25 s window of 16 kHz
/// mono Float samples is fed to `AsrManager.transcribe`, and exactly one
/// `Segment` is returned spanning the window's cursor range (Parakeet's own
/// token timings are not sub-split into segments yet).
actor ParakeetUltraTranscriber {
    static let shared = ParakeetUltraTranscriber()
    static let windowSampleLimit = 25 * sampleRate
    private static let sampleRate = 16_000

    /// Parakeet's transcript requires at least ~300 ms of audio; a shorter
    /// non-silent tail has no segment rather than a thrown error that would
    /// pin the cursor and retry forever.
    private static let minimumSampleCount = Int(0.3 * Double(sampleRate))

    struct Segment: Sendable {
        let text: String
        let startSeconds: Double
        let endSeconds: Double
    }

    struct Result: Sendable {
        let segments: [Segment]
    }

    enum TranscribeError: LocalizedError {
        case modelNotDownloaded
        case transcriptionFailed(String)

        var errorDescription: String? {
            switch self {
            case .modelNotDownloaded:
                "The Parakeet Ultra model isn't downloaded. Open Settings and download it first."
            case .transcriptionFailed(let reason):
                reason
            }
        }
    }

    /// The loaded AsrManager, kept resident across windows so the decoder
    /// context survives the cursor advancing; released by `unload()` when the
    /// memory arbiter needs the slot for Qwen3.
    private var manager: AsrManager?
    private var decoderState: TdtDecoderState?
    private var decoding = false

    private init() {
        // The memory arbiter must be able to free the ASR weights before it
        // loads the Qwen3 answer model. It only calls this once it holds the
        // Ask lease, i.e. while no window is decoding.
        Task { [weak self] in
            await ModelMemoryArbiter.shared.registerTranscriptionEviction {
                await self?.unload()
            }
        }
    }

    func unload() async {
        guard !decoding, manager != nil || decoderState != nil else { return }
        if let manager {
            await manager.cleanup()
        }
        manager = nil
        decoderState = nil
    }

    /// Takes one transcription lease for the duration of `body`, keeping the
    /// ASR and Qwen3 models mutually exclusive and one decode in flight.
    private func transcribing<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        await ModelMemoryArbiter.shared.acquireTranscriptionLease()
        guard !decoding else {
            await ModelMemoryArbiter.shared.releaseTranscriptionLease()
            throw TranscribeError.transcriptionFailed("Parakeet Ultra is already transcribing.")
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
            throw TranscribeError.transcriptionFailed("Parakeet Ultra is already transcribing.")
        }
        guard !samples.isEmpty, samples.lowerBound >= 0, samples.count <= Self.windowSampleLimit else {
            throw TranscribeError.transcriptionFailed("Invalid Parakeet Ultra audio range.")
        }
        try await requireForeground(mayRun)
        guard Self.modelInstalled else { throw TranscribeError.modelNotDownloaded }
        return try await transcribing {
            try await decode(samples: samples, mayRun: mayRun) { try readSamples(audioFile, samples: $0) }
        }
    }

    func transcribeWindow(
        partReader: CapturePartReader,
        samples: Range<Int>,
        mayRun: @Sendable () async -> Bool
    ) async throws -> Result {
        guard !decoding else {
            throw TranscribeError.transcriptionFailed("Parakeet Ultra is already transcribing.")
        }
        guard !samples.isEmpty, samples.lowerBound >= 0, samples.count <= Self.windowSampleLimit else {
            throw TranscribeError.transcriptionFailed("Invalid Parakeet Ultra audio range.")
        }
        guard samples.upperBound <= partReader.totalFrames else {
            throw TranscribeError.transcriptionFailed("The captured 16 kHz mono audio range is not readable yet.")
        }
        try await requireForeground(mayRun)
        guard Self.modelInstalled else { throw TranscribeError.modelNotDownloaded }
        return try await transcribing {
            try await decode(samples: samples, mayRun: mayRun) { try partReader.floatSamples(in: $0) }
        }
    }

    /// Load-ready (not bare existence) model check, so a partial download is
    /// never mistaken for an installed model. Safe from any executor.
    nonisolated private static var modelInstalled: Bool {
        AsrModels.modelsExist(
            at: AsrModels.defaultCacheDirectory(for: .ultra),
            version: .ultra
        )
    }

    private func decode(
        samples: Range<Int>,
        mayRun: @Sendable () async -> Bool,
        readSamples: (Range<Int>) throws -> [Float]
    ) async throws -> Result {
        try await requireForeground(mayRun)
        let audio = try readSamples(samples)
        // Digital silence stays skipped; short or quiet speech still goes
        // through the model.
        guard audio.contains(where: { abs($0) >= 1e-5 }) else {
            return Result(segments: [])
        }
        guard audio.count >= Self.minimumSampleCount else {
            return Result(segments: [])
        }

        if manager == nil {
            try await requireForeground(mayRun)
            let models = try await AsrModels.load(
                from: AsrModels.defaultCacheDirectory(for: .ultra),
                version: .ultra
            )
            manager = AsrManager(config: .default, models: models)
            decoderState = try TdtDecoderState(decoderLayers: 2)
        }
        guard let manager else {
            throw TranscribeError.transcriptionFailed("Could not load the Parakeet Ultra model.")
        }

        var state = try decoderState ?? TdtDecoderState(decoderLayers: 2)
        let asrResult: ASRResult
        do {
            asrResult = try await manager.transcribe(audio, decoderState: &state)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw TranscribeError.transcriptionFailed(
                "Parakeet Ultra failed: \(error.localizedDescription)"
            )
        }
        decoderState = state

        try await requireForeground(mayRun)
        let text = asrResult.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return Result(segments: []) }
        // One segment per window, using the window cursor as its time range.
        let segment = Segment(
            text: text,
            startSeconds: Double(samples.lowerBound) / Double(Self.sampleRate),
            endSeconds: Double(samples.upperBound) / Double(Self.sampleRate)
        )
        return Result(segments: [segment])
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
}