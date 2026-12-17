//  Hootz — CapturePartStore.swift
//  Build 16 · C3 first increment (standalone part storage/writer).
//
//  Isolated on purpose: this file has no dependency on Gate1Sections /
//  SpeechProbe / the live recorder, and they have no dependency on it. The
//  existing C2 recorder (sample.caf via AVAudioRecorder) is untouched, so C2
//  bugs can be patched while this lands. The next increment swaps
//  AVAudioRecorder for AVAudioEngine capture feeding `CapturePartWriter`.
//
//  Part file format (fixed, documented):
//    · Raw **headerless** signed little-endian 16-bit PCM, mono.
//    · Exactly 16 000 frames/second — matches `SpeechProbe.audioSampleRate`
//      and every existing reader/slice bookkeeping (duplicate constant kept
//      local so this file compiles standalone; keep them in sync).
//    · One frame == 2 bytes, so any byte length maps to a whole-frame count
//      by `count / 2`. No header, no trailing metadata: everything about a
//      part (duration, boundaries, order) is derived from its file size and
//      name, so recovery never trusts a finalized container header and no
//      protected durable metadata is stored as plaintext.
//    · Part names are deterministic and ordered:
//        in progress:  part-000001.partial.pcm
//        committed:    part-000001.pcm
//      A `.partial` name changes to the committed name via an atomic rename
//      only after the file was flushed and closed, so a committed name always
//      implies durable bytes.
//
//  Protection: a part is exclusively created and opened, then set to
//  `.completeUnlessOpen` and verified before any samples are written.
//  A protection failure leaves no unprotected audio. Keep the initial
//  descriptor open; closing and reopening a Class B file can fail while locked.
//  Note `.completeUnlessOpen` semantics: such files can be **created** while
//  the device is locked, and a file open before locking stays writable; once
//  closed, it cannot be reopened until unlock — so a locked-device reopen of
//  an existing partial fails closed via `FileHandle(forWritingTo:)` throwing,
//  which is exactly what this writer does (no attribute change is attempted
//  on reopen). The parts directory is excluded from backup; failure to set
//  that exclusion throws (fail closed — audio must never ride a device
//  backup). A best-effort upgrade to `.complete` is attempted after a part
//  is committed; failure is ignored because a closed Class B file is already
//  encrypted at rest.

import Darwin
import Foundation

// MARK: - Errors

enum CapturePartStoreError: Error, LocalizedError, Sendable {
    case invalidIdentifier(String)
    case framesNotAligned(Int)
    case partAlreadyFinalized(index: Int)
    case unexpectedPartCollision(index: Int)
    case protectionNotApplied(index: Int)
    case unreadablePart(index: Int)
    case nonContiguousParts
    case multipleInprogressParts(count: Int)
    case writeFailed(index: Int, underlying: String)
    case finalizeFailed(index: Int, underlying: String)

    var errorDescription: String? {
        switch self {
        case .invalidIdentifier(let id):
            "Capture source ID “\(id)” is not a safe single path component."
        case .framesNotAligned(let bytes):
            "Capture data is not a whole number of 16-bit frames (\(bytes) bytes)."
        case .partAlreadyFinalized(let index):
            "Part \(index) is already committed; it is never rewritten or truncated."
        case .unexpectedPartCollision(let index):
            "An unexpected file already exists where part \(index) was about to be created."
        case .protectionNotApplied(let index):
            "Part \(index) could not be created with completeUnlessOpen protection; it was removed and the capture stopped."
        case .unreadablePart(let index):
            "Part \(index) exists but its size could not be read; the capture is not continued with missing parts."
        case .nonContiguousParts:
            "The part sequence has a gap; the capture is not continued with missing parts."
        case .multipleInprogressParts(let count):
            "\(count) in-progress parts exist; at most one is valid."
        case .writeFailed(let index, let underlying):
            "Writing part \(index) failed: \(underlying). Committed parts and the partial tail are preserved."
        case .finalizeFailed(let index, let underlying):
            "Finalizing part \(index) failed: \(underlying). The flushed partial file is preserved for recovery."
        }
    }
}

// MARK: - Recovery model

/// One recovered part, in chronological order. `frameCount` describes the
/// session timeline in captured frames (not wall-clock time), so the
/// existing 15-minute slice bookkeeping can map ranges onto parts directly.
struct RecoveredCapturePart: Sendable, Equatable {
    /// 1-based chronological part index, from the file name.
    let index: Int
    /// File URL (committed `.pcm`, or the single live `.partial.pcm`).
    let url: URL
    /// True when the file carries a committed (atomically renamed) name.
    let isCommitted: Bool
    /// Whole 16-bit frames recovered from the file size.
    let frameCount: Int
    /// Stray trailing bytes beyond the last whole frame (0 or 1), reported
    /// rather than trusted.
    let strayTailBytes: Int
    var byteCount: Int { frameCount * CapturePartStore.bytesPerFrame }
    var seconds: Double { Double(frameCount) / CapturePartStore.sampleRate }
}

struct CaptureRecovery: Sendable, Equatable {
    let captureSourceID: String
    /// Chronologically ordered parts: committed parts 1…N plus at most one
    /// in-progress part N+1.
    let parts: [RecoveredCapturePart]
    /// Stray trailing bytes recovered nowhere (at most one per part),
    /// reported so the caller can surface an honest "≤1 frame may be lost"
    /// note after a torn write.
    var discardedTailBytes: Int { parts.reduce(0) { $0 + $1.strayTailBytes } }
    /// Whole frames of audio recovered in total.
    var totalRecoveredFrames: Int { parts.reduce(0) { $0 + $1.frameCount } }
    /// The in-progress part, if one exists.
    var inprogressPart: RecoveredCapturePart? {
        guard let last = parts.last, !last.isCommitted else { return nil }
        return last
    }
}

// MARK: - Store (directory layout + recovery)

enum CapturePartStore {

    /// 16 kHz — the single recorder/transcriber rate. Kept as a local
    /// duplicate of `SpeechProbe.audioSampleRate` so this file stays
    /// standalone; the values must stay equal.
    static let sampleRate: Double = 16_000
    static let bytesPerFrame = 2
    /// C3: one part covers exactly 15 minutes = 900 s of captured frames.
    static let partSeconds: Double = 900
    /// 900 × 16 000 = 14 400 000 frames per part.
    static let partFrameCount = Int(sampleRate * partSeconds) // 14_400_000
    /// 14 400 000 frames × 2 bytes = 28 800 000 bytes per part.
    static let partByteCount = partFrameCount * bytesPerFrame // 28_800_000
    /// The in-progress suffix; committed parts drop it. Checked BEFORE
    /// `committedSuffix` because ".partial.pcm" also ends in ".pcm".
    static let partialSuffix = ".partial.pcm"
    static let committedSuffix = ".pcm"

    /// All parts for every capture source live here, one subdirectory per
    /// capture-source ID. Sibling to the existing `HootzSpeechProbe`
    /// directory so the C2 snapshot is untouched.
    static let defaultRootDirectory = URL.applicationSupportDirectory
        .appending(path: "HootzCaptureParts", directoryHint: .isDirectory)

    /// A capture-source ID must be a safe single path component: non-empty,
    /// not "." or "..", and restricted to letters, digits, "-", "." and "_"
    /// (the C1 `StableIdentity` namespaces already produce this shape).
    static func isValidIdentifier(_ id: String) -> Bool {
        !id.isEmpty && id != "." && id != ".."
            && id.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "." || $0 == "_" }
    }

    static func partsDirectory(for captureSourceID: String, root: URL = defaultRootDirectory) throws -> URL {
        guard Self.isValidIdentifier(captureSourceID) else {
            throw CapturePartStoreError.invalidIdentifier(captureSourceID)
        }
        return root.appending(path: captureSourceID, directoryHint: .isDirectory)
    }

    static func partialURL(index: Int) -> String { "part-\(String(format: "%06d", index))\(partialSuffix)" }
    static func committedURL(index: Int) -> String { "part-\(String(format: "%06d", index))\(committedSuffix)" }

    /// Creates (idempotently) the per-capture-source directory, excluded
    /// from backup. Backup exclusion failure throws: audio must never be
    /// silently included in a device backup.
    static func prepareDirectory(for captureSourceID: String, root: URL = defaultRootDirectory) throws -> URL {
        var dir = try partsDirectory(for: captureSourceID, root: root)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try dir.setResourceValues(values)
        return dir
    }

    /// Recovers an in-progress capture after termination. Trusts only actual
    /// complete PCM frames (file sizes), never a finalized header: every
    /// part contributes `bytes / 2` frames and a trailing odd byte is
    /// reported in `discardedTailBytes`, not trusted. Anything unexpected
    /// **throws** rather than producing a timeline with missing parts: an
    /// unreadable part, a gap in the committed sequence, or more than one
    /// in-progress part.
    static func recover(captureSourceID: String, root: URL = defaultRootDirectory) throws -> CaptureRecovery {
        let dir = try partsDirectory(for: captureSourceID, root: root)
        guard FileManager.default.fileExists(atPath: dir.path) else {
            return CaptureRecovery(captureSourceID: captureSourceID, parts: [])
        }
        var committed: [(Int, URL, Int)] = []
        var partials: [(Int, URL, Int)] = []
        for entry in (try FileManager.default.contentsOfDirectory(atPath: dir.path)) {
            // The partial suffix must be tested first: ".partial.pcm" also
            // ends with ".pcm", so the committed test alone would classify
            // every in-progress part as committed.
            let isPartial = entry.hasSuffix(partialSuffix)
            let isCommitted = !isPartial && entry.hasSuffix(committedSuffix)
            guard isPartial || isCommitted else { continue }
            let nameNumber = isPartial
                ? entry.dropLast(partialSuffix.count)
                : entry.dropLast(committedSuffix.count)
            guard nameNumber.hasPrefix("part-"),
                  let index = Int(nameNumber.dropFirst("part-".count)), index >= 1 else { continue }
            let url = dir.appending(path: entry)
            // A missing size/permission failure must not be swallowed: the
            // capture must not continue with a part missing from the
            // timeline. (While the device is locked this can throw for a
            // closed protected file; recovery then fails closed and is
            // retried once accessible.)
            let attributes: [FileAttributeKey: Any]
            do {
                attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            } catch {
                throw CapturePartStoreError.unreadablePart(index: index)
            }
            guard let bytes = attributes[.size] as? NSNumber else {
                throw CapturePartStoreError.unreadablePart(index: index)
            }
            if isPartial { partials.append((index, url, bytes.intValue)) }
            else { committed.append((index, url, bytes.intValue)) }
        }
        // Exactly one in-progress part may exist.
        guard partials.count <= 1 else {
            throw CapturePartStoreError.multipleInprogressParts(count: partials.count)
        }
        // Committed parts must be contiguous 1…N with no gap, and the one
        // in-progress part (if any) must be the next index N+1.
        let sortedCommitted = committed.sorted(by: { $0.0 < $1.0 })
        for (position, entry) in sortedCommitted.enumerated() where entry.0 != position + 1 {
            throw CapturePartStoreError.nonContiguousParts
        }
        if let partial = partials.first, partial.0 != sortedCommitted.count + 1 {
            throw CapturePartStoreError.nonContiguousParts
        }
        var parts: [RecoveredCapturePart] = []
        for (index, url, bytes) in sortedCommitted {
            parts.append(RecoveredCapturePart(
                index: index, url: url, isCommitted: true,
                frameCount: bytes / bytesPerFrame, strayTailBytes: bytes % bytesPerFrame
            ))
        }
        for (index, url, bytes) in partials {
            parts.append(RecoveredCapturePart(
                index: index, url: url, isCommitted: false,
                frameCount: bytes / bytesPerFrame, strayTailBytes: bytes % bytesPerFrame
            ))
        }
        return CaptureRecovery(captureSourceID: captureSourceID, parts: parts)
    }

    /// The protection class actually applied to a file, as its raw string
    /// (`NSFileProtectionCompleteUnlessOpen`, …), or nil when unreadable.
    /// Accepts both `FileProtectionType` and `String`-bridged values so the
    /// verification cannot silently pass on a bridging difference.
    static func appliedProtectionRawValue(atPath path: String) -> String? {
        guard let raw = (try? FileManager.default.attributesOfItem(atPath: path))?[.protectionKey] else {
            return nil
        }
        if let type = raw as? FileProtectionType { return type.rawValue }
        if let string = raw as? String { return string }
        return nil
    }
}

// MARK: - Writer

/// Append-only writer for one capture source's parts. Serialized by the
/// caller (the recorder owns it on one queue/actor); the class itself does
/// not need to be Sendable in this increment because nothing shares it yet.
final class CapturePartWriter {

    enum FinishKind { case userFinish, interruption }

    struct Progress: Sendable, Equatable {
        /// Frames in committed (atomically renamed) parts.
        var committedFrames: Int = 0
        /// Frames written to the current in-progress part.
        var currentPartFrames: Int = 0
        var currentPartIndex: Int = 1
        /// Stray trailing bytes discarded while finalizing an adopted
        /// in-progress part (a torn write's ≤1 byte per part).
        var discardedStrayBytes: Int = 0
        var totalFrames: Int { committedFrames + currentPartFrames }
    }

    private(set) var captureSourceID: String
    private let directory: URL
    private var handle: FileHandle?
    private var currentURL: URL?
    private var progressValue = Progress()
    /// True only once on-disk adoption has fully succeeded.
    private var synchronized = false
    /// A trailing odd byte carried by an adopted in-progress part.
    private var adoptedStrayBytes = 0
    var progress: Progress { progressValue }

    /// Largest single append accepted at once, so callers cannot hand an
    /// unbounded buffer through the write path. Larger appends are split
    /// internally into bounded writes; a failure mid-append keeps everything
    /// already written and reports the unwritten remainder via a thrown
    /// error (committed parts and the partial tail are preserved).
    static let maxAppendBytes = 4 * 1024 * 1024

    init(captureSourceID: String, root: URL = CapturePartStore.defaultRootDirectory) throws {
        self.captureSourceID = captureSourceID
        self.directory = try CapturePartStore.prepareDirectory(for: captureSourceID, root: root)
    }

    // MARK: Appending

    /// Appends captured frames. `data.count` must be a whole number of
    /// frames. Audio that would cross a part boundary is split exactly on
    /// 15-minute captured-frame boundaries: the current part is filled to
    /// exactly `partFrameCount` frames, flushed, closed and committed by
    /// atomic rename, and the remainder starts the next part.
    func append(_ data: Data) throws {
        guard !data.isEmpty else { return }
        guard data.count % CapturePartStore.bytesPerFrame == 0 else {
            throw CapturePartStoreError.framesNotAligned(data.count)
        }
        // Adopt any on-disk state (including a recovered part that is
        // already exactly full) BEFORE computing room in the current part.
        try ensureSynchronized()
        if progressValue.currentPartFrames >= CapturePartStore.partFrameCount {
            // A recovered part that was filled but never renamed: commit it
            // now, so the write loop below always has room and cannot spin.
            try commitCurrentPart()
        }
        var offset = 0
        // Data slices are index-based, and `data` may not start at index 0.
        let base = data.startIndex
        while offset < data.count {
            let roomInPart = CapturePartStore.partFrameCount - progressValue.currentPartFrames
            let bytesLeft = data.count - offset
            let take = min(bytesLeft, roomInPart * CapturePartStore.bytesPerFrame, Self.maxAppendBytes)
            precondition(take > 0, "append loop must always make progress")
            try writeChunk(data.subdata(in: (base + offset)..<(base + offset + take)))
            progressValue.currentPartFrames += take / CapturePartStore.bytesPerFrame
            offset += take
            if progressValue.currentPartFrames == CapturePartStore.partFrameCount {
                try commitCurrentPart() // flush + close + atomic rename + rotate
            }
        }
    }

    /// Convenience for engine tap buffers already converted to Int16.
    func append(samples: [Int16]) throws {
        guard !samples.isEmpty else { return }
        try samples.withUnsafeBufferPointer { buffer in
            try append(Data(bytes: buffer.baseAddress!, count: buffer.count * CapturePartStore.bytesPerFrame))
        }
    }

    // MARK: Flush / finish

    /// Durable flush of the in-progress part (e.g. when the app is about to
    /// be suspended). Never truncates, never renames: an interruption here
    /// leaves a `.partial` file whose whole frames recovery still trusts.
    func flush() throws {
        try ensureSynchronized()
        try handle?.synchronize()
    }

    /// Finishes the capture: flush, close and commit the in-progress part
    /// under its deterministic final name (even when shorter than 15
    /// minutes), so `Finish` and interruption both leave a closed, named,
    /// recoverable tail. A previously abandoned partial (including one with
    /// a torn trailing byte) is adopted first: its stray byte is truncated
    /// from this still-open in-progress file — never from any closed part —
    /// so committed files stay whole-frame aligned, and the loss is reported
    /// through `Progress.discardedStrayBytes`. Returns nil when there is
    /// nothing in progress. Committed parts are never rewritten.
    @discardableResult
    func finish(kind: FinishKind) throws -> Progress? {
        _ = kind // both kinds commit identically; kept for call-site clarity
        try ensureSynchronized() // adopt a crashed writer's tail first
        guard handle != nil else { return nil } // nothing in progress
        try commitCurrentPart(finalPart: true)
        return progressValue
    }

    /// Abandonment path for "discard": closes the file without committing
    /// and removes only this writer's in-progress part. Committed parts are
    /// never touched by this call.
    func discardInProgressPart() {
        try? handle?.close()
        handle = nil
        if let url = currentURL, url.lastPathComponent.hasSuffix(CapturePartStore.partialSuffix) {
            try? FileManager.default.removeItem(at: url)
        }
        currentURL = nil
        progressValue = Progress(
            committedFrames: progressValue.committedFrames,
            currentPartIndex: progressValue.currentPartIndex
        )
    }

    deinit { try? handle?.close() }

    // MARK: Internals

    /// Bounded write. `FileHandle.write(contentsOf:)` either writes
    /// everything or throws; the bound keeps each write small enough to fail
    /// atomically, and a throw keeps the already-written prefix as the
    /// salvageable tail (no truncation, no rollback of committed parts).
    private func writeChunk(_ chunk: Data) throws {
        let handle = try ensureOpenPart()
        do {
            try handle.write(contentsOf: chunk)
        } catch {
            // Never truncate on failure: committed parts and the partial tail
            // stay on disk; recovery salvages whole frames from the tail.
            throw CapturePartStoreError.writeFailed(
                index: progressValue.currentPartIndex, underlying: error.localizedDescription
            )
        }
    }

    private func ensureOpenPart() throws -> FileHandle {
        try ensureSynchronized()
        if let handle { return handle }
        let index = progressValue.currentPartIndex
        let url = directory.appending(path: CapturePartStore.partialURL(index: index))
        let committed = directory.appending(path: CapturePartStore.committedURL(index: index))
        if FileManager.default.fileExists(atPath: committed.path) {
            // A committed part is immutable for this writer's lifetime.
            throw CapturePartStoreError.partAlreadyFinalized(index: index)
        }
        let descriptor = url.path.withCString {
            Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(S_IRUSR | S_IWUSR))
        }
        guard descriptor >= 0 else {
            let code = errno
            if code == EEXIST { throw CapturePartStoreError.unexpectedPartCollision(index: index) }
            let error = NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            throw CapturePartStoreError.writeFailed(index: index, underlying: error.localizedDescription)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUnlessOpen], ofItemAtPath: url.path
            )
            guard CapturePartStore.appliedProtectionRawValue(atPath: url.path)
                == FileProtectionType.completeUnlessOpen.rawValue else {
                throw CapturePartStoreError.protectionNotApplied(index: index)
            }
            self.handle = handle
            self.currentURL = url
            return handle
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: url) // This writer exclusively created the empty file.
            throw CapturePartStoreError.protectionNotApplied(index: index)
        }
    }

    /// One-time adoption of whatever a previous (terminated) writer left on
    /// disk. File sizes only — no header, no metadata file. The live partial
    /// is reopened and its write offset aligned to the last whole frame, so
    /// a torn trailing byte is overwritten by the next appended frame rather
    /// than shifting all later frames; nothing on disk is truncated or
    /// deleted here, and no attribute is changed on reopen (a closed Class B
    /// file simply cannot be reopened while locked — `FileHandle` throws,
    /// which fails closed until the device is accessible). `synchronized`
    /// becomes true only after the whole adoption succeeded, so a failure
    /// leaves the writer unsynchronized and every later call retries.
    private func ensureSynchronized() throws {
        guard !synchronized else { return }
        let recovery = try CapturePartStore.recover(
            captureSourceID: captureSourceID, root: directory.deletingLastPathComponent()
        )
        progressValue.committedFrames = recovery.parts.filter(\.isCommitted).reduce(0) { $0 + $1.frameCount }
        if let live = recovery.inprogressPart {
            progressValue.currentPartIndex = live.index
            progressValue.currentPartFrames = live.frameCount
            adoptedStrayBytes = live.strayTailBytes
            let handle = try FileHandle(forWritingTo: live.url) // fails closed while locked
            // Align to the last whole frame: a stray trailing byte from a torn
            // write is left in place but overwritten by the next frame, so
            // recovered and continued audio stay frame-aligned.
            _ = try handle.seek(toOffset: UInt64(live.frameCount * CapturePartStore.bytesPerFrame))
            self.handle = handle
            self.currentURL = live.url
        } else {
            progressValue.currentPartIndex = (recovery.parts.map(\.index).max() ?? 0) + 1
            progressValue.currentPartFrames = 0
            adoptedStrayBytes = 0
        }
        synchronized = true
    }

    /// Flush → close → atomic rename → open next part. The committed name
    /// only ever appears after a successful flush, so a crash mid-rename
    /// leaves the fully flushed `.partial` file, which recovery salvages.
    /// Never truncates a closed nonfinal part: the only truncation is the
    /// stray torn-write byte of the still-open in-progress file, and the
    /// `partAlreadyFinalized` guard refuses to touch a committed name.
    private func commitCurrentPart(finalPart: Bool = false) throws {
        try ensureSynchronized()
        if handle == nil, progressValue.currentPartFrames > 0 {
            // Defensive: a closed in-progress part with frames on disk (a
            // state adoption normally opens directly). Reopen it, which
            // fails closed if it is not accessible.
            _ = try ensureOpenPart()
        }
        guard let handle else { return }
        let index = progressValue.currentPartIndex
        let partial = currentURL ?? directory.appending(path: CapturePartStore.partialURL(index: index))
        do {
            if adoptedStrayBytes > 0 {
                // Discard the torn-write byte from THIS in-progress file only.
                try handle.truncate(atOffset: UInt64(progressValue.currentPartFrames) * UInt64(CapturePartStore.bytesPerFrame))
                progressValue.discardedStrayBytes += adoptedStrayBytes
                adoptedStrayBytes = 0
            }
            try handle.synchronize()
            try handle.close()
        } catch {
            self.handle = nil
            throw CapturePartStoreError.finalizeFailed(index: index, underlying: error.localizedDescription)
        }
        self.handle = nil
        let committed = directory.appending(path: CapturePartStore.committedURL(index: index))
        do {
            try FileManager.default.moveItem(at: partial, to: committed) // atomic rename, same directory
        } catch {
            // Rename failed (e.g. disk trouble): the flushed .partial file
            // stays put and recovery still salvages it. Do not delete it.
            throw CapturePartStoreError.finalizeFailed(index: index, underlying: error.localizedDescription)
        }
        currentURL = nil
        progressValue.committedFrames += progressValue.currentPartFrames
        progressValue.currentPartFrames = 0
        if !finalPart {
            progressValue.currentPartIndex += 1
        }
        // Best-effort at-rest upgrade; a closed completeUnlessOpen file is
        // already encrypted at rest if this fails while locked.
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.complete], ofItemAtPath: committed.path
        )
    }
}

// MARK: - Synthetic self-check (recoverability proof)

/// Focused synthetic check for the C3 first increment, in its own passed
/// directory (it never touches the real app-support root) and cleaning up
/// only the files it created. Not wired into any app entrypoint; the next
/// increment (recorder integration) or a test target calls `run`. Throws on
/// any failure.
enum CapturePartStoreSelfTest {

    enum SelfTestError: Error, CustomStringConvertible {
        case failed(String)
        var description: String {
            switch self { case .failed(let message): "CapturePartStore self-check failed: \(message)" }
        }
    }

    private static func expect(_ condition: Bool, _ message: String) throws {
        if !condition { throw SelfTestError.failed(message) }
    }

    static func run(root: URL) throws {
        let id = "selftest-\(UUID().uuidString)"
        let own = try CapturePartStore.prepareDirectory(for: id, root: root)
        defer { try? FileManager.default.removeItem(at: own) }

        // Format math: 900 s × 16 000 frames/s = 14 400 000 frames,
        // × 2 bytes = 28 800 000 bytes per part.
        try expect(CapturePartStore.partFrameCount == 900 * 16_000, "part frame count must be 900 × 16 000")
        try expect(CapturePartStore.partByteCount == 28_800_000, "part byte count must be 28 800 000")

        // ONE append crossing the 15-minute boundary: part 1 is committed
        // exactly full and the remainder becomes part 2's partial tail.
        let tailFrames = CapturePartStore.partFrameCount / 3
        var writer: CapturePartWriter? = try CapturePartWriter(captureSourceID: id, root: root)
        try writer?.append(Data(count: CapturePartStore.partByteCount + tailFrames * CapturePartStore.bytesPerFrame))
        try expect(writer?.progress.currentPartIndex == 2, "the crossing append must rotate to part 2")
        try expect(writer?.progress.currentPartFrames == tailFrames, "the tail must land in part 2")
        try writer?.flush()

        // "Termination": no finish; drop the writer so its handle closes with
        // a .partial left on disk, exactly as after a real crash.
        writer = nil
        let partial2 = own.appending(path: CapturePartStore.partialURL(index: 2))
        let committed1 = own.appending(path: CapturePartStore.committedURL(index: 1))
        try expect(FileManager.default.fileExists(atPath: committed1.path), "part 1 must be committed on rotation")
        try expect(FileManager.default.fileExists(atPath: partial2.path), "part 2 must remain a partial")

        let crashed = try CapturePartStore.recover(captureSourceID: id, root: root)
        try expect(crashed.parts.count == 2, "expected committed part + partial tail, got \(crashed.parts.count)")
        try expect(crashed.parts[0].isCommitted && crashed.parts[0].frameCount == CapturePartStore.partFrameCount,
                    "part 1 must be exactly full")
        try expect(!crashed.parts[1].isCommitted && crashed.parts[1].frameCount == tailFrames, "part 2 must hold the tail")
        try expect(crashed.discardedTailBytes == 0, "no stray bytes in the clean-crash case")
        try expect(crashed.totalRecoveredFrames == CapturePartStore.partFrameCount + tailFrames, "recovered total must match")

        // Torn write: append one stray byte to the closed partial.
        let torn = try FileHandle(forWritingTo: partial2)
        _ = try torn.seekToEnd()
        try torn.write(contentsOf: Data([0xAB]))
        try torn.close()
        let tornState = try CapturePartStore.recover(captureSourceID: id, root: root)
        try expect(tornState.discardedTailBytes == 1, "the stray byte must be reported")
        try expect(tornState.parts[1].frameCount == tailFrames, "the stray byte must not cost a frame")

        // Resume-style finish on a fresh writer for the same source: it must
        // adopt the crashed tail from file sizes, truncate the torn byte from
        // the in-progress file only, and commit it under its final name.
        let finisher = try CapturePartWriter(captureSourceID: id, root: root)
        guard let finalProgress = try finisher.finish(kind: .interruption) else {
            throw SelfTestError.failed("crashed tail must be adopted and committed")
        }
        try expect(finalProgress.committedFrames == CapturePartStore.partFrameCount + tailFrames, "all frames must commit")
        try expect(finalProgress.currentPartFrames == 0, "nothing may remain in progress")
        try expect(finalProgress.discardedStrayBytes == 1, "the torn byte must be reported through progress")

        let after = try CapturePartStore.recover(captureSourceID: id, root: root)
        try expect(after.parts.count == 2 && after.parts.allSatisfy(\.isCommitted), "both parts must be committed")
        try expect(after.parts[1].frameCount == tailFrames, "part 2 must keep exactly the tail")
        try expect(after.parts[1].byteCount == tailFrames * CapturePartStore.bytesPerFrame, "committed part 2 must be frame-aligned")
        try expect(after.totalRecoveredFrames == CapturePartStore.partFrameCount + tailFrames, "final total must match")
        try expect(after.discardedTailBytes == 0, "the torn byte must be gone after finalization")
    }
}
