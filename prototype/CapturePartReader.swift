//  Hootz — CapturePartReader.swift
//  Build 16 · C3 second increment (bounded, seekable logical PCM reader).
//
//  Reads a logical, gapless PCM timeline out of recovered `CapturePartStore`
//  parts: raw headerless signed little-endian 16-bit mono PCM at exactly
//  16 000 frames/s, so a logical sample index maps to a (part, byte offset)
//  pair by pure arithmetic. A reader is built from a **frozen Sendable
//  snapshot** of ordered parts (`CaptureRecovery` or an explicit array), so
//  no read ever consults the live directory and no file can rotate under a
//  read in flight: the caller (the next app integration) decides when to
//  freeze, exactly as the Build 16 slice plan requires.
//
//  Memory stays bounded: only the requested sample range is materialized
//  (≤ the 25 s Polyglot window = 400 000 frames = 800 000 bytes on disk,
//  1.6 MB as Float). No part file is ever copied, converted or rewritten —
//  no temporary CAF, no AVAudioFile container.
//
//  Reads are exact: a missing or short file **throws**; silence is never
//  substituted. Every byte count is overflow-checked before it touches
//  `FileHandle`, and a read that would cross a part boundary simply
//  continues at the next part's byte 0, because recovery guarantees the
//  part sequence is chronological and gapless.
//
//  By default the in-progress `.partial` tail is **excluded**: its path can
//  rotate (partial → committed atomic rename) at any moment while capture
//  runs, so raw live-partial reads are refused unless the next app
//  integration explicitly freezes one via `includeInprogress: true`.

import Foundation

// MARK: - Errors

enum CapturePartReaderError: Error, LocalizedError, Sendable {
    case invalidPartOrder(index: Int)
    case emptyRange
    case rangeOutOfBounds(lower: Int, upper: Int, totalFrames: Int)
    case byteCountOverflow(frames: Int)
    case partMissing(index: Int, underlying: String)
    case seekFailed(index: Int, underlying: String)
    case shortRead(index: Int, expectedBytes: Int, actualBytes: Int)

    var errorDescription: String? {
        switch self {
        case .invalidPartOrder(let index):
            "Audio part \(index) is out of order, missing a predecessor, or not finalized."
        case .emptyRange:
            "An empty audio range was requested."
        case .rangeOutOfBounds(let lower, let upper, let total):
            "Audio range \(lower)..<\(upper) is beyond the captured \(total) frames."
        case .byteCountOverflow(let frames):
            "\(frames) frames would overflow the byte-count math."
        case .partMissing(let index, let underlying):
            "Part \(index) could not be opened: \(underlying). No silence is substituted."
        case .seekFailed(let index, let underlying):
            "Seeking in part \(index) failed: \(underlying)."
        case .shortRead(let index, let expected, let actual):
            "Part \(index) is short: \(actual) of \(expected) bytes could be read; the range is not trusted."
        }
    }
}

// MARK: - Reader

/// A frozen, ordered view over recovered capture parts, addressable as one
/// logical frame timeline starting at frame 0 (global captured-frame offset,
/// the same coordinate system the Polyglot window/slice bookkeeping uses).
struct CapturePartReader: Sendable, Equatable {

    /// One part's placement on the logical timeline.
    struct PartSegment: Sendable, Equatable {
        let part: RecoveredCapturePart
        /// First logical frame (global offset) covered by this part.
        let startFrame: Int
        var endFrame: Int { startFrame + part.frameCount }
    }

    private let segments: [PartSegment]
    /// Whether the (single) in-progress partial was explicitly included by
    /// the freezer. `false` (the default) means the rotating tail is never read.
    let includeInprogress: Bool

    /// Whole frames on the logical timeline (0 when the snapshot is empty).
    var totalFrames: Int { segments.last?.endFrame ?? 0 }
    var totalSeconds: Double { Double(totalFrames) / CapturePartStore.sampleRate }
    var isEmpty: Bool { segments.isEmpty }

    /// Builds a reader from a frozen recovery snapshot. The in-progress
    /// partial is dropped unless the caller explicitly froze it.
    init(recovery: CaptureRecovery, includeInprogress: Bool = false) throws {
        try self.init(parts: recovery.parts, includeInprogress: includeInprogress)
    }

    /// Builds a reader from a frozen, ordered part list. `parts` must be
    /// chronological with contiguous 1…N indices (what `CapturePartStore.recover`
    /// produces). The trailing in-progress partial is **excluded by default**
    /// because its file may rotate (atomic rename) while capture continues;
    /// only an integration that has explicitly frozen it passes
    /// `includeInprogress: true`.
    init(parts: [RecoveredCapturePart], includeInprogress: Bool = false) throws {
        self.includeInprogress = includeInprogress
        var segments: [PartSegment] = []
        segments.reserveCapacity(parts.count)
        var nextFrame = 0
        for (offset, part) in parts.enumerated() {
            guard part.index == offset + 1, part.isCommitted || offset == parts.count - 1 else {
                throw CapturePartReaderError.invalidPartOrder(index: part.index)
            }
            guard part.frameCount >= 0 else {
                throw CapturePartReaderError.byteCountOverflow(frames: part.frameCount)
            }
            if !part.isCommitted && !includeInprogress { break }
            let (end, overflow) = nextFrame.addingReportingOverflow(part.frameCount)
            guard !overflow else { throw CapturePartReaderError.byteCountOverflow(frames: part.frameCount) }
            segments.append(PartSegment(part: part, startFrame: nextFrame))
            nextFrame = end
        }
        self.segments = segments
    }

    /// The part covering a logical frame, if any.
    func segment(containing frame: Int) -> PartSegment? {
        guard frame >= 0, frame < totalFrames else { return nil }
        return segments.first { $0.startFrame <= frame && frame < $0.endFrame }
    }

    /// Global logical frame range covered by one part, for callers mapping
    /// part boundaries onto their own slice bookkeeping.
    func frames(of index: Int) -> Range<Int>? {
        guard let segment = segments.first(where: { $0.part.index == index }) else { return nil }
        return segment.startFrame..<segment.endFrame
    }

    // MARK: Bounded PCM reads

    /// Raw signed little-endian 16-bit mono PCM bytes for a logical frame
    /// range, exactly as stored (no conversion). Bounded to the requested
    /// range; this is what the Apple `SpeechAnalyzer` adapter streams in
    /// bounded windows (`SpeechProbe.analyze(parts:module:analyzer:)`).
    func pcmData(in frames: Range<Int>) throws -> Data {
        try validate(frames)
        let byteCount = try Self.checkedByteCount(frames.count)
        var data = Data(capacity: byteCount)
        var cursor = frames.lowerBound
        for segment in segments {
            guard cursor < frames.upperBound else { break }
            guard segment.endFrame > cursor else { continue }
            let localFrameOffset = cursor - segment.startFrame
            let take = min(segment.endFrame, frames.upperBound) - cursor
            try readExact(into: &data, from: segment.part, localFrameOffset: localFrameOffset, frameCount: take)
            cursor += take
        }
        precondition(cursor == frames.upperBound, "validated range must be fully covered by the snapshot")
        return data
    }

    /// Decoded 16-bit samples for a logical frame range (little-endian →
    /// native Int16), bounded to the requested range.
    func int16Samples(in frames: Range<Int>) throws -> [Int16] {
        let data = try pcmData(in: frames)
        var samples = [Int16]()
        samples.reserveCapacity(frames.count)
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var offset = 0
            while offset + CapturePartStore.bytesPerFrame <= raw.count {
                // loadUnaligned: Data's backing store carries no 2-byte
                // alignment guarantee.
                samples.append(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: Int16.self)))
                offset += CapturePartStore.bytesPerFrame
            }
        }
        precondition(samples.count == frames.count, "exact read must decode exactly the requested frames")
        return samples
    }

    /// Float samples in [-1, 1) for a logical frame range, matching the
    /// AVAudioFile `.pcmFormatFloat32` int16 → float scaling (÷ 32 768) the
    /// existing Polyglot path produces. Bounded to the requested range.
    func floatSamples(in frames: Range<Int>) throws -> [Float] {
        try int16Samples(in: frames).map { Float($0) / 32_768.0 }
    }

    // MARK: Internals

    private func validate(_ frames: Range<Int>) throws {
        guard !frames.isEmpty else { throw CapturePartReaderError.emptyRange }
        guard frames.lowerBound >= 0 else {
            throw CapturePartReaderError.rangeOutOfBounds(
                lower: frames.lowerBound, upper: frames.upperBound, totalFrames: totalFrames)
        }
        guard frames.upperBound <= totalFrames else {
            // Same honest "not readable yet" shape as the AVAudioFile path:
            // never a short buffer, never padded silence.
            throw CapturePartReaderError.rangeOutOfBounds(
                lower: frames.lowerBound, upper: frames.upperBound, totalFrames: totalFrames)
        }
    }

    /// Frames → bytes with explicit overflow checking; a negative or
    /// overflowed byte count must never reach `FileHandle`.
    private static func checkedByteCount(_ frames: Int) throws -> Int {
        guard frames >= 0 else { throw CapturePartReaderError.byteCountOverflow(frames: frames) }
        let (bytes, overflow) = frames.multipliedReportingOverflow(by: CapturePartStore.bytesPerFrame)
        guard !overflow, bytes >= 0 else { throw CapturePartReaderError.byteCountOverflow(frames: frames) }
        return bytes
    }

    /// Opens the part, seeks to `localFrameOffset * 2` and reads exactly
    /// `frameCount` frames. Missing file → throw; short read → throw (the
    /// range is not trusted and no silence is substituted).
    private func readExact(into data: inout Data, from part: RecoveredCapturePart, localFrameOffset: Int, frameCount: Int) throws {
        guard frameCount > 0, localFrameOffset >= 0 else {
            throw CapturePartReaderError.byteCountOverflow(frames: frameCount + localFrameOffset)
        }
        let byteOffset = try Self.checkedByteCount(localFrameOffset)
        let byteLength = try Self.checkedByteCount(frameCount)
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: part.url)
        } catch {
            throw CapturePartReaderError.partMissing(index: part.index, underlying: error.localizedDescription)
        }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: UInt64(byteOffset))
        } catch {
            throw CapturePartReaderError.seekFailed(index: part.index, underlying: error.localizedDescription)
        }
        var bytesRead = 0
        while bytesRead < byteLength {
            let remaining = byteLength - bytesRead
            guard let chunk = try handle.read(upToCount: remaining), !chunk.isEmpty else {
                throw CapturePartReaderError.shortRead(
                    index: part.index, expectedBytes: byteLength, actualBytes: bytesRead)
            }
            data.append(chunk)
            bytesRead += chunk.count
        }
    }
}

// MARK: - Synthetic self-check (exact cross-boundary reads)

/// Focused synthetic check for this increment, mirroring
/// `CapturePartStoreSelfTest`'s conventions: its own directory under `root`,
/// cleanup of only what it created, not wired into any app entrypoint, and
/// throwing on any failure. Uses small synthetic parts (the reader is pure
/// arithmetic over sizes — it does not require the 15-minute part size).
enum CapturePartReaderSelfTest {

    enum SelfTestError: Error, CustomStringConvertible {
        case failed(String)
        var description: String {
            switch self { case .failed(let message): "CapturePartReader self-check failed: \(message)" }
        }
    }

    private static func expect(_ condition: Bool, _ message: String) throws {
        if !condition { throw SelfTestError.failed(message) }
    }

    static func run(root: URL) throws {
        let id = "readerselftest-\(UUID().uuidString)"
        let dir = root.appending(path: id, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Two small committed parts forming one logical timeline:
        // frames 0..<1_500 in part 1, frames 1_500..<3_200 in part 2.
        // Sample n (logical) carries the Int16 value `n % 1_000 - 500`.
        let part1Frames = 1_500
        let part2Frames = 1_700
        func sampleValue(_ logicalFrame: Int) -> Int16 { Int16((logicalFrame % 1_000) - 500) }
        func pcmBytes(_ logicalRange: Range<Int>) -> Data {
            var data = Data(capacity: logicalRange.count * 2)
            for frame in logicalRange {
                var value = sampleValue(frame).littleEndian
                withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
            }
            return data
        }
        let part1URL = dir.appending(path: CapturePartStore.committedURL(index: 1))
        let part2URL = dir.appending(path: CapturePartStore.committedURL(index: 2))
        try pcmBytes(0..<part1Frames).write(to: part1URL)
        try pcmBytes(part1Frames..<(part1Frames + part2Frames)).write(to: part2URL)

        func part(index: Int, url: URL, frames: Int, committed: Bool = true) -> RecoveredCapturePart {
            RecoveredCapturePart(index: index, url: url, isCommitted: committed, frameCount: frames, strayTailBytes: 0)
        }

        let reader = try CapturePartReader(parts: [
            part(index: 1, url: part1URL, frames: part1Frames),
            part(index: 2, url: part2URL, frames: part2Frames),
        ])
        try expect(reader.totalFrames == part1Frames + part2Frames, "logical total frames must combine both parts")
        try expect(reader.totalSeconds == Double(part1Frames + part2Frames) / 16_000, "total seconds must use 16 kHz")

        // Exact cross-boundary values: a window straddling the part boundary.
        let crossing = 1_495..<1_510
        let crossFloats = try reader.floatSamples(in: crossing)
        try expect(crossFloats.count == crossing.count, "cross-boundary read must return the exact count")
        for (offset, frame) in crossing.enumerated() {
            try expect(crossFloats[offset] == Float(sampleValue(frame)) / 32_768.0,
                        "cross-boundary frame \(frame) must decode to its exact stored value")
        }
        let crossInts = try reader.int16Samples(in: crossing)
        try expect(crossInts == (crossing.map(sampleValue)), "Int16 read must round-trip stored samples exactly")
        let crossPCM = try reader.pcmData(in: crossing)
        try expect(crossPCM == pcmBytes(crossing), "raw PCM read must be byte-identical to the stored bytes")

        // Reads fully inside one part and at both timeline edges.
        try expect(try reader.int16Samples(in: 0..<4) == [0, 1, 2, 3].map { sampleValue($0) },
                    "read at frame 0 must start at the very first stored sample")
        let tail = reader.totalFrames - 3 ..< reader.totalFrames
        try expect(try reader.int16Samples(in: tail) == tail.map(sampleValue),
                    "read at the last frame must not run past the timeline")

        // Range validation: empty, negative, and out-of-bounds all throw.
        do { _ = try reader.floatSamples(in: 5..<5); throw SelfTestError.failed("empty range must throw") }
        catch is CapturePartReaderError {}
        do { _ = try reader.floatSamples(in: -2..<4); throw SelfTestError.failed("negative range must throw") }
        catch is CapturePartReaderError {}
        do { _ = try reader.floatSamples(in: 0..<(reader.totalFrames + 1)); throw SelfTestError.failed("out-of-bounds range must throw") }
        catch is CapturePartReaderError {}

        // Short file: claiming more frames than the file holds must throw,
        // never a short/zero-padded buffer.
        let lying = try CapturePartReader(parts: [
            part(index: 1, url: part1URL, frames: part1Frames),
            part(index: 2, url: part2URL, frames: part2Frames * 2), // lies about size
        ])
        do {
            _ = try lying.floatSamples(in: part1Frames..<(part1Frames + part2Frames * 2))
            throw SelfTestError.failed("a short part file must throw, not substitute silence")
        } catch let error as CapturePartReaderError {
            guard case .shortRead = error else {
                throw SelfTestError.failed("short file must throw shortRead, got \(error)")
            }
        }

        // Missing file: removing part 1 must throw on any read that touches it.
        try FileManager.default.removeItem(at: part1URL)
        do {
            _ = try reader.floatSamples(in: 0..<10)
            throw SelfTestError.failed("a missing part file must throw, not substitute silence")
        } catch let error as CapturePartReaderError {
            guard case .partMissing = error else {
                throw SelfTestError.failed("missing file must throw partMissing, got \(error)")
            }
        }
        // A range entirely inside the still-present part 2 keeps working.
        try expect(try reader.int16Samples(in: part1Frames..<(part1Frames + 4)) == (part1Frames..<(part1Frames + 4)).map(sampleValue),
                    "reads avoiding the missing part must still succeed")

        // The in-progress tail is excluded by default, included when frozen.
        try pcmBytes(0..<part1Frames).write(to: part1URL)
        let partialURL = dir.appending(path: CapturePartStore.partialURL(index: 3))
        try pcmBytes(0..<100).write(to: partialURL)
        let partsWithTail = [
            part(index: 1, url: part1URL, frames: part1Frames),
            part(index: 2, url: part2URL, frames: part2Frames),
            part(index: 3, url: partialURL, frames: 100, committed: false),
        ]
        let committedFrames = part1Frames + part2Frames
        let withPartial = try CapturePartReader(parts: partsWithTail)
        try expect(withPartial.totalFrames == committedFrames, "the rotating partial must be excluded by default")
        let frozen = try CapturePartReader(parts: partsWithTail, includeInprogress: true)
        try expect(frozen.totalFrames == committedFrames + 100, "an explicitly frozen partial must join the timeline")
        try expect(try frozen.int16Samples(in: committedFrames..<committedFrames + 100) == (0..<100).map(sampleValue),
                    "frozen partial frames must be readable across its own boundary")

        // Digital silence is read honestly (all-zero file), never injected.
        let silenceURL = dir.appending(path: CapturePartStore.committedURL(index: 5))
        try Data(count: 64).write(to: silenceURL)
        let silenceReader = try CapturePartReader(parts: [part(index: 1, url: silenceURL, frames: 32)])
        let zeros = try silenceReader.floatSamples(in: 0..<32)
        try expect(zeros.allSatisfy { $0 == 0 }, "a stored all-zero file must read back as real zeros")
    }
}
