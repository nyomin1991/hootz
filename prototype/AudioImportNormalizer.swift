//  Hootz — AudioImportNormalizer.swift
//  Build 16 · C5 second increment (bounded import normalization).
//
//  Turns one *committed* AudioImportStore original (M4A / MP3 / WAV) into
//  durable 16 kHz mono Int16 capture parts the future scheduler/worker can
//  consume through the same CapturePartReader timeline as live recordings.
//  This slice intentionally does NOT wire the job scheduler, does NOT touch
//  live capture, and does NOT persist anything into the library envelope:
//  the caller (next slice) receives a `PreparedImportAudio`, verifies it as
//  needed, and atomically sets the job's prepared/locator info in one
//  envelope transaction. An attempt that dies before that hand-off leaves
//  at most an unreferenced scratch parts directory under the parts root,
//  which that slice's recovery reconcile must sweep against the envelope
//  (scratch IDs are plain UUIDs, so name alone cannot distinguish them from
//  capture sources — reference reconciliation is the safe test).
//
//  Safety properties:
//    · The committed candidate is reloaded by UUID from AudioImportStore
//      and the expected SHA-256 / byte count (from the job locator) are
//      verified against both the fresh manifest and a streaming re-hash of
//      the staged file (plus iOS file-protection on iOS) BEFORE any decode.
//      A mismatch creates no scratch at all.
//    · Decoding is bounded: ≤8 192 source frames per read, one persistent
//      AVAudioConverter per attempt streaming to `CapturePartWriter`, whose
//      appends are themselves chunk-bounded. Cancellation is checked
//      between every read, conversion and write. No whole-file buffer, no
//      temporary CAF, and no silence is ever substituted: short, empty or
//      damaged audio (including a clean-but-short decode vs the file's
//      reported frame length) is rejected, never padded.
//    · Every attempt writes to a fresh private scratch capture-source ID
//      (a new UUID). Success commits every part (final part committed by
//      the writer finish) and the whole output is re-verified by recovery
//      + reader totals against the frames actually written before the
//      result is handed back. Failure or cancellation removes ONLY this
//      attempt's scratch directory; a previously prepared source held by
//      the caller is a different directory and is never touched here.
//    · The original staged file is only read; it is never modified or
//      removed (retention/deletion of originals is C7, after transcript
//      commit in a later slice).
//
//  Format note: the output format below is constructed identically to
//  `PartAudioRecorder.outputFormat` / Gate1Sections'
//  `CapturePartAnalyzerSource.nativeFormat` (16 kHz mono Int16 interleaved,
//  from CapturePartStore.sampleRate) but is deliberately not referenced
//  from those types: this file must compile standalone with
//  AudioImportStore + CapturePartStore + CapturePartReader for the
//  synthetic check below, and the live recorder type owns AVAudioSession
//  state that normalization must never blend with. Keep the three
//  definitions equal — they are the one timeline's format.
//
//  Verification limits (prototype gaps, stated plainly): the synthetic
//  check covers a non-16 kHz WAV through the converter and a 16 kHz WAV
//  through the exact bypass. Real M4A (AAC priming/edit-list), MP3
//  (VBR/padding), stereo/multi-channel sources, sample rates above 48 kHz,
//  locked-device reads of closed protected originals, and damaged-interior
//  files that pass container validation still require Mac/device
//  verification. Exact frame counts reported are the frames actually
//  decoded/written by AVFoundation on this run — resampler priming may
//  shift the normalized count by a few frames from the ideal ratio.

import AVFoundation
import CryptoKit
import Foundation

// MARK: - Errors

enum ImportNormalizationError: Error, LocalizedError, Sendable, Equatable {
    case cancelled
    case candidateNotFound(UUID)
    case candidateNotCommitted(UUID)
    case candidateLoadFailed(String)
    case fingerprintMismatch(expected: String, actual: String)
    case byteCountMismatch(expected: Int64, actual: Int64)
    case stagedFileMissing
    case protectionNotApplied
    case unreadableSource(String)
    case damagedAudio(String)
    case emptyAudio
    case shortAudio(decodedFrames: Int64, sampleRate: Double)
    case unsupportedAudioFormat(String)
    case converterFailed(String)
    case converterDidNotFinish
    case writeFailed(String)
    case verificationFailed(String)
    case outputMismatch(expectedFrames: Int, actualFrames: Int)

    var errorDescription: String? {
        switch self {
        case .cancelled:
            "Import normalization was cancelled; its scratch audio was discarded and the original is unchanged."
        case .candidateNotFound(let id):
            "No staged import exists for candidate \(id.uuidString)."
        case .candidateNotCommitted(let id):
            "Import candidate \(id.uuidString) is not committed, so it cannot be normalized."
        case .candidateLoadFailed(let why):
            "The committed import could not be loaded: \(why)."
        case .fingerprintMismatch(let expected, let actual):
            "The import no longer matches its expected SHA-256 (expected \(expected), found \(actual)); nothing was decoded."
        case .byteCountMismatch(let expected, let actual):
            "The import size does not match the expected byte count (expected \(expected), found \(actual)); nothing was decoded."
        case .stagedFileMissing:
            "The staged import audio is missing."
        case .protectionNotApplied:
            "The staged import audio is not protected as required; nothing was decoded."
        case .unreadableSource(let why):
            "The staged import could not be read for verification: \(why)."
        case .damagedAudio(let why):
            "The import audio is damaged or ended short during decoding: \(why). No silence was substituted."
        case .emptyAudio:
            "The import contains no decodable audio."
        case .shortAudio(let frames, let sampleRate):
            "The import decoded to only \(frames) frames at \(sampleRate) Hz, below the minimum usable length."
        case .unsupportedAudioFormat(let why):
            "The import audio format cannot be normalized to 16 kHz mono: \(why)."
        case .converterFailed(let why):
            "Converting the import to 16 kHz mono failed: \(why)."
        case .converterDidNotFinish:
            "Audio conversion did not finish within its bounded drain."
        case .writeFailed(let why):
            "Writing normalized import audio failed: \(why)."
        case .verificationFailed(let why):
            "Normalized import audio could not be verified whole: \(why)."
        case .outputMismatch(let expected, let actual):
            "Normalized import audio has \(actual) frames on disk, expected \(expected)."
        }
    }
}

// MARK: - Result

/// A verified normalized import, ready for the caller to persist as the
/// job's prepared source in its own envelope transaction. `scratchCaptureSourceID`
/// is the capture-source identity of the durable parts directory (a fresh
/// UUID per attempt); until the caller persists it, the directory is
/// unreferenced scratch that a later recovery sweep may remove.
struct PreparedImportAudio: Sendable, Equatable {
    let candidateID: UUID
    /// The import manifest's source ID (the job's source identity).
    let sourceID: UUID
    let scratchCaptureSourceID: UUID
    var scratchSourceID: String { scratchCaptureSourceID.uuidString }
    let format: AudioImportFormat
    /// Verified original fingerprint (SHA-256) and size.
    let originalSHA256: String
    let originalByteCount: Int64
    let sourceSampleRate: Double
    let sourceChannels: Int
    /// Exact frames decoded from the original on this attempt, and exact
    /// 16 kHz mono Int16 frames written durably to parts.
    let sourceDecodedFrames: Int64
    let normalizedFrames: Int
    let partCount: Int
    var normalizedByteCount: Int64 { Int64(normalizedFrames) * Int64(CapturePartStore.bytesPerFrame) }
    var durationSeconds: Double { Double(normalizedFrames) / CapturePartStore.sampleRate }
}

// MARK: - Normalizer actor

/// Actor-confined normalizer (never MainActor). One `normalize` call runs
/// its decode loop synchronously on the actor executor after the candidate
/// load suspension, so attempts on one instance effectively serialize —
/// deliberate: at most one bounded conversion at a time per normalizer,
/// with each attempt's scratch isolated by its fresh source ID. The next
/// scheduler slice owns one instance (or one per claimed job) and only
/// calls this after claiming; nothing here schedules or starts work.
actor AudioImportNormalizer {

    /// Identical construction to PartAudioRecorder.outputFormat and
    /// CapturePartAnalyzerSource.nativeFormat (see header note).
    static let outputFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: CapturePartStore.sampleRate,
        channels: 1, interleaved: true
    )!

    /// Source frames per AVAudioFile read (bounded working set).
    static let readFrameCapacity: AVAudioFrameCount = 8_192
    /// Bounded converter loops per input buffer / drain (a status cycle
    /// beyond this is a converter failure, never an unbounded spin).
    static let maxConvertIterations = 64
    static let maxDrainIterations = 128

    private let importStore: AudioImportStore
    private let partsRoot: URL

    init(
        importStore: AudioImportStore = AudioImportStore(),
        partsRoot: URL = CapturePartStore.defaultRootDirectory
    ) {
        self.importStore = importStore
        self.partsRoot = partsRoot
    }

    // MARK: Normalize

    /// Verifies and normalizes one committed import. `expectedSHA256` /
    /// `expectedByteCount` come from the job's locator (the values captured
    /// at adoption); both must match the freshly reloaded manifest AND a
    /// streaming re-hash of the staged file before decoding begins.
    /// Throws `ImportNormalizationError` (`.cancelled` included); on any
    /// throw only this attempt's scratch directory is removed.
    func normalizeCommittedImport(
        candidateID: UUID,
        expectedSHA256: String,
        expectedByteCount: Int64
    ) async throws -> PreparedImportAudio {
        try Self.checkCancellation()
        let candidate = try await loadVerifiedCandidate(
            candidateID: candidateID,
            expectedSHA256: expectedSHA256,
            expectedByteCount: expectedByteCount
        )
        try Self.checkCancellation()

        // Fresh private scratch per attempt: never a previous prepared
        // source, never the candidate/source IDs, so cleanup below can
        // only ever remove this attempt's own directory.
        let scratchCaptureSourceID = UUID()
        let scratchSourceID = scratchCaptureSourceID.uuidString
        var writer: CapturePartWriter?
        do {
            writer = try CapturePartWriter(captureSourceID: scratchSourceID, root: partsRoot)
            guard let activeWriter = writer else {
                throw ImportNormalizationError.writeFailed("part writer unavailable")
            }
            let outcome = try decode(candidate: candidate, writer: activeWriter)
            try Self.checkCancellation()
            do {
                _ = try activeWriter.finish(kind: .userFinish)
            } catch {
                throw ImportNormalizationError.writeFailed(error.localizedDescription)
            }
            writer = nil // close/release before verification reads the parts
            try Self.checkCancellation()
            let partCount = try verifyPreparedParts(
                scratchSourceID: scratchSourceID,
                expectedFrames: outcome.normalizedFrames
            )
            return PreparedImportAudio(
                candidateID: candidate.candidateID,
                sourceID: candidate.sourceID,
                scratchCaptureSourceID: scratchCaptureSourceID,
                format: candidate.format,
                originalSHA256: candidate.sha256,
                originalByteCount: candidate.byteCount,
                sourceSampleRate: outcome.sourceSampleRate,
                sourceChannels: outcome.sourceChannels,
                sourceDecodedFrames: outcome.sourceDecodedFrames,
                normalizedFrames: outcome.normalizedFrames,
                partCount: partCount
            )
        } catch {
            writer = nil // release any open handle before removing the directory
            removeScratchDirectory(scratchSourceID)
            if let error = error as? ImportNormalizationError {
                throw error
            }
            if error is CancellationError {
                throw ImportNormalizationError.cancelled
            }
            throw ImportNormalizationError.writeFailed(error.localizedDescription)
        }
    }

    // MARK: Candidate verification (before any scratch exists)

    private func loadVerifiedCandidate(
        candidateID: UUID,
        expectedSHA256: String,
        expectedByteCount: Int64
    ) async throws -> StagedAudioImport {
        let candidate: StagedAudioImport
        do {
            candidate = try await importStore.candidate(candidateID: candidateID)
        } catch let error as AudioImportError {
            if case .candidateNotFound(let id) = error {
                throw ImportNormalizationError.candidateNotFound(id)
            }
            throw ImportNormalizationError.candidateLoadFailed(error.localizedDescription)
        } catch is CancellationError {
            throw ImportNormalizationError.cancelled
        } catch {
            throw ImportNormalizationError.candidateLoadFailed(error.localizedDescription)
        }
        guard candidate.state == .committed else {
            throw ImportNormalizationError.candidateNotCommitted(candidateID)
        }
        let expectedSHA = expectedSHA256.lowercased()
        guard expectedSHA == candidate.sha256 else {
            throw ImportNormalizationError.fingerprintMismatch(
                expected: expectedSHA, actual: candidate.sha256
            )
        }
        guard expectedByteCount == candidate.byteCount else {
            throw ImportNormalizationError.byteCountMismatch(
                expected: expectedByteCount, actual: candidate.byteCount
            )
        }
        try verifyOriginalFile(candidate)
        return candidate
    }

    /// Streaming re-hash + size (and iOS protection) of the staged original.
    /// Bounded 1 MiB chunks with cancellation between reads. The original
    /// is opened read-only and never modified.
    private func verifyOriginalFile(_ candidate: StagedAudioImport) throws {
        let url = candidate.fileURL
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        } catch {
            throw ImportNormalizationError.stagedFileMissing
        }
        guard (attributes[.type] as? FileAttributeType) == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.int64Value else {
            throw ImportNormalizationError.stagedFileMissing
        }
        guard size == candidate.byteCount else {
            throw ImportNormalizationError.byteCountMismatch(
                expected: candidate.byteCount, actual: size
            )
        }
        #if os(iOS)
        guard let raw = AudioImportStore.appliedProtectionRawValue(atPath: url.path),
              raw == FileProtectionType.complete.rawValue
                || raw == FileProtectionType.completeUnlessOpen.rawValue else {
            throw ImportNormalizationError.protectionNotApplied
        }
        #endif
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw ImportNormalizationError.unreadableSource(error.localizedDescription)
        }
        defer { try? handle.close() }
        var hasher = SHA256()
        var bytes: Int64 = 0
        while true {
            try Self.checkCancellation()
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: AudioImportStore.copyChunkBytes)
            } catch {
                throw ImportNormalizationError.unreadableSource(error.localizedDescription)
            }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
            bytes += Int64(chunk.count)
        }
        guard bytes == candidate.byteCount else {
            throw ImportNormalizationError.byteCountMismatch(
                expected: candidate.byteCount, actual: bytes
            )
        }
        let fingerprint = Self.hex(hasher.finalize())
        guard fingerprint == candidate.sha256 else {
            throw ImportNormalizationError.fingerprintMismatch(
                expected: candidate.sha256, actual: fingerprint
            )
        }
    }

    // MARK: Bounded decode → parts

    private struct DecodeOutcome {
        let sourceDecodedFrames: Int64
        let normalizedFrames: Int
        let sourceSampleRate: Double
        let sourceChannels: Int
    }

    /// Streams the original through AVAudioFile (+ AVAudioConverter unless
    /// already 16 kHz mono Int16) into the writer. Throws only
    /// `ImportNormalizationError`; partial scratch is the caller's cleanup.
    private func decode(candidate: StagedAudioImport, writer: CapturePartWriter) throws -> DecodeOutcome {
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: candidate.fileURL, commonFormat: .pcmFormatInt16, interleaved: true)
        } catch {
            throw ImportNormalizationError.damagedAudio(error.localizedDescription)
        }
        let sourceFormat = file.processingFormat
        guard sourceFormat.sampleRate > 0, sourceFormat.channelCount > 0 else {
            throw ImportNormalizationError.unsupportedAudioFormat(
                "rate \(sourceFormat.sampleRate), channels \(sourceFormat.channelCount)"
            )
        }
        let expectedSourceFrames = file.length
        guard expectedSourceFrames > 0 else { throw ImportNormalizationError.emptyAudio }

        let bypass = Self.formatsMatch(sourceFormat, Self.outputFormat)
        var converter: AVAudioConverter?
        if !bypass {
            guard let created = AVAudioConverter(from: sourceFormat, to: Self.outputFormat) else {
                throw ImportNormalizationError.converterFailed(
                    "AVAudioConverter could not be created for \(sourceFormat)"
                )
            }
            converter = created
        }

        var sourceFrames: Int64 = 0
        var normalizedFrames = 0
        while sourceFrames < expectedSourceFrames {
            try Self.checkCancellation()
            let frames = AVAudioFrameCount(min(Int64(Self.readFrameCapacity), expectedSourceFrames - sourceFrames))
            guard let input = AVAudioPCMBuffer(
                pcmFormat: sourceFormat, frameCapacity: frames
            ) else {
                throw ImportNormalizationError.converterFailed("input buffer allocation failed")
            }
            do {
                try file.read(into: input, frameCount: frames)
            } catch {
                throw ImportNormalizationError.damagedAudio(error.localizedDescription)
            }
            guard input.frameLength > 0 else { break }
            sourceFrames += Int64(input.frameLength)
            try Self.checkCancellation()
            if let converter {
                try convertAndAppend(
                    converter, input: input, writer: writer, normalizedFrames: &normalizedFrames
                )
            } else {
                try appendOutput(input, writer: writer, normalizedFrames: &normalizedFrames)
            }
        }

        guard sourceFrames > 0 else { throw ImportNormalizationError.emptyAudio }
        if sourceFrames < expectedSourceFrames {
            throw ImportNormalizationError.damagedAudio(
                "decoded \(sourceFrames) of \(expectedSourceFrames) reported frames; the tail ended early and no silence was substituted"
            )
        }
        let decodedSeconds = Double(sourceFrames) / sourceFormat.sampleRate
        guard decodedSeconds.isFinite,
              decodedSeconds >= AudioImportStore.minimumAudioSeconds else {
            throw ImportNormalizationError.shortAudio(
                decodedFrames: sourceFrames, sampleRate: sourceFormat.sampleRate
            )
        }
        let tolerance = max(2.0, candidate.durationSeconds * 0.05)
        guard abs(decodedSeconds - candidate.durationSeconds) <= tolerance else {
            throw ImportNormalizationError.damagedAudio(
                "decoded duration \(decodedSeconds)s disagrees with the staged duration \(candidate.durationSeconds)s"
            )
        }

        if let converter {
            try drainConverter(converter, writer: writer, normalizedFrames: &normalizedFrames)
        }
        guard normalizedFrames > 0 else { throw ImportNormalizationError.emptyAudio }
        return DecodeOutcome(
            sourceDecodedFrames: sourceFrames,
            normalizedFrames: normalizedFrames,
            sourceSampleRate: sourceFormat.sampleRate,
            sourceChannels: Int(sourceFormat.channelCount)
        )
    }

    /// Converts one bounded input buffer, appending every output buffer it
    /// produces. Persistent converter (priming state carries between input
    /// buffers); the input block reports `.noDataNow` after its one buffer
    /// so the stream is never signalled end-of-stream here.
    private func convertAndAppend(
        _ converter: AVAudioConverter,
        input: AVAudioPCMBuffer,
        writer: CapturePartWriter,
        normalizedFrames: inout Int
    ) throws {
        let ratio = Self.outputFormat.sampleRate / input.format.sampleRate
        let capacity = AVAudioFrameCount((Double(input.frameLength) * ratio).rounded(.up)) + 1_024
        var consumed = false
        for _ in 0..<Self.maxConvertIterations {
            try Self.checkCancellation()
            guard let output = AVAudioPCMBuffer(
                pcmFormat: Self.outputFormat, frameCapacity: capacity
            ) else {
                throw ImportNormalizationError.converterFailed("output buffer allocation failed")
            }
            var conversionError: NSError?
            let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
                if consumed {
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                inputStatus.pointee = .haveData
                return input
            }
            switch status {
            case .haveData:
                try appendOutput(output, writer: writer, normalizedFrames: &normalizedFrames)
            case .inputRanDry:
                try appendOutput(output, writer: writer, normalizedFrames: &normalizedFrames)
                return
            case .endOfStream:
                throw ImportNormalizationError.converterFailed("converter reported endOfStream mid-stream")
            case .error:
                throw ImportNormalizationError.converterFailed(
                    conversionError?.localizedDescription ?? "unknown converter error"
                )
            @unknown default:
                throw ImportNormalizationError.converterFailed(
                    "unknown converter status \(status.rawValue)"
                )
            }
        }
        throw ImportNormalizationError.converterFailed("converter did not drain one input buffer within bounds")
    }

    /// Signals end-of-stream and appends the converter's tail until it
    /// reports completion. Bounded; a cycle beyond the bound is a failure.
    private func drainConverter(
        _ converter: AVAudioConverter,
        writer: CapturePartWriter,
        normalizedFrames: inout Int
    ) throws {
        for _ in 0..<Self.maxDrainIterations {
            try Self.checkCancellation()
            guard let output = AVAudioPCMBuffer(
                pcmFormat: Self.outputFormat,
                frameCapacity: AVAudioFrameCount(Self.outputFormat.sampleRate)
            ) else {
                throw ImportNormalizationError.converterFailed("output buffer allocation failed")
            }
            var conversionError: NSError?
            var signaledEnd = false
            let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
                if signaledEnd {
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                signaledEnd = true
                inputStatus.pointee = .endOfStream
                return nil
            }
            try appendOutput(output, writer: writer, normalizedFrames: &normalizedFrames)
            switch status {
            case .haveData:
                continue
            case .inputRanDry, .endOfStream:
                return
            case .error:
                throw ImportNormalizationError.converterFailed(
                    conversionError?.localizedDescription ?? "unknown converter error while finishing"
                )
            @unknown default:
                throw ImportNormalizationError.converterFailed(
                    "unknown converter status \(status.rawValue) while finishing"
                )
            }
        }
        throw ImportNormalizationError.converterDidNotFinish
    }

    /// Appends one Int16 output buffer's frames to the writer (the writer
    /// splits exact part boundaries). Empty buffers append nothing.
    private func appendOutput(
        _ buffer: AVAudioPCMBuffer,
        writer: CapturePartWriter,
        normalizedFrames: inout Int
    ) throws {
        guard buffer.frameLength > 0 else { return }
        guard let channel = buffer.int16ChannelData?[0] else {
            throw ImportNormalizationError.converterFailed("output buffer is not Int16")
        }
        let data = Data(bytes: channel, count: Int(buffer.frameLength) * CapturePartStore.bytesPerFrame)
        do {
            try writer.append(data)
        } catch {
            throw ImportNormalizationError.writeFailed(error.localizedDescription)
        }
        normalizedFrames += Int(buffer.frameLength)
    }

    // MARK: Verification / cleanup

    /// Re-reads the finished scratch source from disk and proves the whole
    /// output: every part committed and frame-aligned, no partial tail, no
    /// stray bytes, recovery + reader totals equal the frames written, and
    /// a bounded first-window read-back is byte-exact.
    private func verifyPreparedParts(
        scratchSourceID: String,
        expectedFrames: Int
    ) throws -> Int {
        let recovery: CaptureRecovery
        do {
            recovery = try CapturePartStore.recover(captureSourceID: scratchSourceID, root: partsRoot)
        } catch {
            throw ImportNormalizationError.verificationFailed(error.localizedDescription)
        }
        guard !recovery.parts.isEmpty,
              recovery.inprogressPart == nil,
              recovery.discardedTailBytes == 0,
              recovery.parts.allSatisfy({ $0.isCommitted && $0.strayTailBytes == 0 }) else {
            throw ImportNormalizationError.verificationFailed(
                "scratch parts are missing, uncommitted, or not frame-aligned"
            )
        }
        guard recovery.totalRecoveredFrames == expectedFrames else {
            throw ImportNormalizationError.outputMismatch(
                expectedFrames: expectedFrames, actualFrames: recovery.totalRecoveredFrames
            )
        }
        let expectedPartCount = (expectedFrames + CapturePartStore.partFrameCount - 1)
            / CapturePartStore.partFrameCount
        guard recovery.parts.count == expectedPartCount else {
            throw ImportNormalizationError.verificationFailed(
                "expected \(expectedPartCount) parts, recovered \(recovery.parts.count)"
            )
        }
        let reader: CapturePartReader
        do {
            reader = try CapturePartReader(recovery: recovery, includeInprogress: false)
        } catch {
            throw ImportNormalizationError.verificationFailed(error.localizedDescription)
        }
        guard reader.totalFrames == expectedFrames else {
            throw ImportNormalizationError.outputMismatch(
                expectedFrames: expectedFrames, actualFrames: reader.totalFrames
            )
        }
        let window = min(expectedFrames, Int(CapturePartStore.sampleRate))
        if window > 0 {
            do {
                let data = try reader.pcmData(in: 0..<window)
                guard data.count == window * CapturePartStore.bytesPerFrame else {
                    throw ImportNormalizationError.verificationFailed("first-window read-back was short")
                }
            } catch let error as ImportNormalizationError {
                throw error
            } catch {
                throw ImportNormalizationError.verificationFailed(error.localizedDescription)
            }
        }
        return recovery.parts.count
    }

    /// Removes ONLY this attempt's scratch directory (single-component ID
    /// under partsRoot, by construction). Best-effort: a removal failure
    /// leaves unreferenced scratch for the next slice's recovery sweep and
    /// never masks the attempt's real error.
    private func removeScratchDirectory(_ scratchSourceID: String) {
        guard CapturePartStore.isValidIdentifier(scratchSourceID),
              let directory = try? CapturePartStore.partsDirectory(
                  for: scratchSourceID, root: partsRoot
              ) else { return }
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Helpers

    private static func formatsMatch(_ first: AVAudioFormat, _ second: AVAudioFormat) -> Bool {
        first.commonFormat == second.commonFormat
            && first.sampleRate == second.sampleRate
            && first.channelCount == second.channelCount
            && first.isInterleaved == second.isInterleaved
    }

    private static func checkCancellation() throws {
        if Task.isCancelled { throw ImportNormalizationError.cancelled }
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", Int($0)) }.joined()
    }
}

// MARK: - Synthetic self-check

/// Focused synthetic check, mirroring AudioImportStoreSelfTest conventions:
/// its own root, cleanup of only what it created, not wired into any app
/// entrypoint. Covers (1) a short non-16 kHz WAV through the converter
/// with exact source-frame accounting, (2) a 16 kHz WAV through the exact
/// bypass, (3) fingerprint/byte-count mismatches creating no scratch, and
/// (4) a cancellation race leaving no new scratch when cancelled. Real
/// M4A/MP3/Voice Memos files still need Mac/device verification.
enum AudioImportNormalizerSelfTest {

    enum SelfTestError: Error, CustomStringConvertible {
        case failed(String)
        var description: String {
            switch self { case .failed(let message): "AudioImportNormalizer self-check failed: \(message)" }
        }
    }

    private static func expect(_ condition: Bool, _ message: String) throws {
        if !condition { throw SelfTestError.failed(message) }
    }

    static func run(root: URL) async throws {
        let ownRoot = root.appending(path: "import-normalize-selftest-\(UUID().uuidString)", directoryHint: .isDirectory)
        let sources = ownRoot.appending(path: "sources", directoryHint: .isDirectory)
        let storeRoot = ownRoot.appending(path: "store", directoryHint: .isDirectory)
        let partsRoot = ownRoot.appending(path: "parts", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: ownRoot) }

        let store = AudioImportStore(root: storeRoot)
        let normalizer = AudioImportNormalizer(importStore: store, partsRoot: partsRoot)

        func partsListing() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: partsRoot.path)) ?? []).sorted()
        }
        func scratchDirectory(_ id: UUID) -> URL {
            partsRoot.appending(path: id.uuidString, directoryHint: .isDirectory)
        }

        // (1) 22.05 kHz mono WAV, 0.5 s of constant non-zero samples:
        // converter path, exact source frames, ~8 000 normalized frames.
        let sourceRate = 22_050
        let sourceFrames = 11_025
        let wavURL = sources.appending(path: "memo-22050.wav")
        let wavData = syntheticWAV(sampleRate: sourceRate, frameCount: sourceFrames, amplitude: 12_000)
        try wavData.write(to: wavURL)
        let staged = try await store.stage(AudioImportRequest(url: wavURL))
        _ = try await store.commit(candidateID: staged.candidateID)

        let prepared = try await normalizer.normalizeCommittedImport(
            candidateID: staged.candidateID,
            expectedSHA256: staged.sha256,
            expectedByteCount: staged.byteCount
        )
        try expect(prepared.sourceDecodedFrames == Int64(sourceFrames),
                   "source decoded frames must be exact, got \(prepared.sourceDecodedFrames)")
        try expect(prepared.sourceSampleRate == Double(sourceRate), "source rate must be reported exactly")
        try expect(prepared.sourceChannels == 1, "source channels must be reported exactly")
        try expect(abs(prepared.normalizedFrames - 8_000) <= 160,
                   "0.5 s at 22.05 kHz must normalize to ~8 000 frames at 16 kHz, got \(prepared.normalizedFrames)")
        try expect(prepared.partCount == 1, "a short import must fit one part")
        try expect(prepared.scratchCaptureSourceID != prepared.candidateID
                    && prepared.scratchCaptureSourceID != prepared.sourceID,
                   "scratch source must be fresh per attempt")
        try expect(prepared.originalSHA256 == staged.sha256
                    && prepared.originalByteCount == staged.byteCount,
                   "verified original fingerprint/size must be reported")

        let recovery = try CapturePartStore.recover(
            captureSourceID: prepared.scratchSourceID, root: partsRoot
        )
        try expect(recovery.parts.count == 1 && recovery.parts[0].isCommitted,
                   "the single part must be committed")
        try expect(recovery.inprogressPart == nil && recovery.discardedTailBytes == 0,
                   "no partial tail or stray bytes may remain")
        try expect(recovery.totalRecoveredFrames == prepared.normalizedFrames,
                   "recovered frames must equal reported normalized frames")

        // Converted audio is real signal, not substituted silence: the
        // middle of a constant-amplitude source stays large in magnitude.
        let reader = try CapturePartReader(recovery: recovery, includeInprogress: false)
        let middle = prepared.normalizedFrames / 2
        let samples = try reader.int16Samples(in: middle..<(middle + 1))
        try expect(samples.count == 1 && abs(Int(samples[0])) > 4_000,
                   "normalized middle sample must carry the source signal, got \(samples)")

        // The original is read-only throughout.
        let originalAfter = try Data(contentsOf: staged.fileURL)
        try expect(originalAfter == wavData, "the staged original must be unchanged")
        try expect(FileManager.default.fileExists(atPath: scratchDirectory(prepared.scratchCaptureSourceID).path),
                   "prepared scratch must be handed back durable, not cleaned up")

        // (2) Exact 16 kHz bypass: normalized frames equal source frames.
        let exactURL = sources.appending(path: "memo-16000.wav")
        try syntheticWAV(sampleRate: 16_000, frameCount: 8_000, amplitude: 9_000).write(to: exactURL)
        let exactStaged = try await store.stage(AudioImportRequest(url: exactURL))
        _ = try await store.commit(candidateID: exactStaged.candidateID)
        let exact = try await normalizer.normalizeCommittedImport(
            candidateID: exactStaged.candidateID,
            expectedSHA256: exactStaged.sha256,
            expectedByteCount: exactStaged.byteCount
        )
        try expect(exact.sourceDecodedFrames == 8_000 && exact.normalizedFrames == 8_000,
                   "16 kHz mono Int16 must bypass-convert frame-exactly")

        // (3) Wrong expectations are refused before any scratch is created.
        let listingBeforeMismatches = partsListing()
        do {
            _ = try await normalizer.normalizeCommittedImport(
                candidateID: staged.candidateID,
                expectedSHA256: String(repeating: "0", count: 64),
                expectedByteCount: staged.byteCount
            )
            throw SelfTestError.failed("a wrong SHA-256 must be refused")
        } catch let error as ImportNormalizationError {
            guard case .fingerprintMismatch = error else {
                throw SelfTestError.failed("a wrong SHA-256 must fail as fingerprintMismatch, got \(error)")
            }
        }
        do {
            _ = try await normalizer.normalizeCommittedImport(
                candidateID: staged.candidateID,
                expectedSHA256: staged.sha256,
                expectedByteCount: staged.byteCount + 1
            )
            throw SelfTestError.failed("a wrong byte count must be refused")
        } catch let error as ImportNormalizationError {
            guard case .byteCountMismatch = error else {
                throw SelfTestError.failed("a wrong byte count must fail as byteCountMismatch, got \(error)")
            }
        }
        try expect(partsListing() == listingBeforeMismatches,
                   "refused verifications must not create scratch directories")

        // (4) Cancellation race: either the attempt wins outright (its
        // prepared scratch legitimately exists) or it is cancelled and
        // leaves no new scratch behind. The original is intact either way.
        let listingBeforeCancel = partsListing()
        let racedTask = Task {
            try await normalizer.normalizeCommittedImport(
                candidateID: staged.candidateID,
                expectedSHA256: staged.sha256,
                expectedByteCount: staged.byteCount
            )
        }
        racedTask.cancel()
        do {
            let raced = try await racedTask.value
            try expect(raced.normalizedFrames > 0, "a raced-to-completion attempt must be whole")
            try expect(FileManager.default.fileExists(atPath: scratchDirectory(raced.scratchCaptureSourceID).path),
                       "a raced-to-completion attempt hands back durable scratch")
        } catch let error as ImportNormalizationError {
            guard case .cancelled = error else {
                throw SelfTestError.failed("the raced attempt must fail as cancelled, got \(error)")
            }
            try expect(partsListing() == listingBeforeCancel,
                       "a cancelled attempt must remove only its own scratch")
        }
        let originalFinal = try Data(contentsOf: staged.fileURL)
        try expect(originalFinal == wavData, "the staged original must survive every attempt unchanged")
    }

    /// 16-bit mono PCM WAV with constant-amplitude samples.
    private static func syntheticWAV(sampleRate: Int, frameCount: Int, amplitude: Int16) -> Data {
        let bytesPerSample = 2
        let dataBytes = frameCount * bytesPerSample
        var data = Data()
        func appendASCII(_ string: String) { data.append(contentsOf: Array(string.utf8)) }
        func appendUInt32(_ value: UInt32) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        func appendUInt16(_ value: UInt16) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        appendASCII("RIFF")
        appendUInt32(UInt32(36 + dataBytes))
        appendASCII("WAVE")
        appendASCII("fmt ")
        appendUInt32(16)
        appendUInt16(1)
        appendUInt16(1)
        appendUInt32(UInt32(sampleRate))
        appendUInt32(UInt32(sampleRate * bytesPerSample))
        appendUInt16(UInt16(bytesPerSample))
        appendUInt16(16)
        appendASCII("data")
        appendUInt32(UInt32(dataBytes))
        var sample = amplitude.littleEndian
        for _ in 0..<frameCount {
            withUnsafeBytes(of: &sample) { data.append(contentsOf: $0) }
        }
        return data
    }
}
