//  Hootz — PartAudioRecorder.swift
//  Build 16 · C3 second increment (AVAudioEngine capture coordinator).
//
//  Owns the live capture pipeline for `CapturePartWriter`:
//
//      input node tap  →  bounded pending queue  →  serial owner queue  →
//      AVAudioConverter (native → 16 kHz mono Int16)  →  CapturePartWriter
//
//  Isolation (same discipline as CapturePartStore.swift): engine production
//  state stays on one serial queue and never calls SwiftUI/SQLite. Wiring:
//  `SpeechProbe.start()` owns one recorder for the live capture (all engines
//  in the personal builds), forwards privacy pause/resume, interruptions and
//  route changes, and finishes it on Stop / timed stop / failure. This file
//  consumes `CapturePartStore.swift` and never modifies it.
//
//  Design rules honored in this file:
//    · **One serial owner**: engine, converter and writer are only touched
//      on `queue`. The tap callback runs on an audio thread and does the
//      minimum: copy the buffer and enqueue it under a small lock. It never
//      calls SwiftUI, SQLite, or the writer.
//    · **Bounded work**: at most `maxPendingInputSeconds` of input audio
//      (or `maxPendingBuffers` buffers) may sit between tap and writer.
//      Exceeding the bound is a loud failure (`.schedulingOverrun`), never a
//      silent drop: the tap is removed, the capture stops safely, and the
//      audio already accepted is preserved through `finish(kind:.interruption)`.
//    · **Proper converter use**: one persistent `AVAudioConverter` per input
//      format streams an arbitrary sequence of buffers (multi-buffer, rate
//      change handled internally with priming state kept between calls; the
//      input block returns `.noDataNow` after the current buffer so the
//      converter knows more input may follow). Converter errors are surfaced,
//      not swallowed.
//    · **No invented continuity**: the part timeline is *captured frames*
//      only. A privacy pause / interruption appends no silence; the wall-clock
//      gap is reported (`privacyPauses`, `privacyPausedSeconds`, `routeChanges`)
//      so the integration can surface it. A failure leaves `state == .failed`
//      with `stopReason == .failure` so no caller can honestly label the
//      capture continuous afterwards.
//    · **Privacy pause**: the tap is removed and the engine stopped *before*
//      `pauseForPrivacy()` returns (all pre-pause accepted samples drain
//      first — FIFO on the serial queue — then the partial is flushed). No
//      sample captured after the pause call is ever written.
//
//  Integration call order (mirrors SpeechProbe.start()/stop()):
//      1. request record permission (SpeechProbe already does this)
//      2. PartAudioRecorder(captureSourceID:).start(durationLimit:)
//      3. pauseForPrivacy() / resume() from the privacy toggle
//      4. handleInterruption(began:) / handleInterruptionEnded(shouldResume:)
//         from AVAudioSession.interruptionNotification
//      5. handleRouteChange(reason:) from routeChangeNotification
//      6. finish() from Stop / timed stop / delegate-finish paths
//      7. read `status` for progress (capturedFrames, parts, gaps)
//
//  Device verification still required (cannot be done from this host):
//  converter behavior on 48 kHz hardware input, route-change rebuilds,
//  locked-device flush of `.completeUnlessOpen` partials, and overrun paths.

import AVFoundation
import Foundation

// MARK: - Errors

enum PartAudioRecorderError: Error, LocalizedError, Sendable {
    /// The AVAudioSession could not be configured or activated.
    case sessionFailed(String)
    /// AVAudioEngine.start() threw or the tap could not be installed.
    case engineStartFailed(String)
    /// The input node exposed a format this recorder cannot convert
    /// (it must be non-interleaved Float32 with a positive rate).
    case inputFormatUnsupported(String)
    /// AVAudioConverter reported an error or a fatal status.
    case converterFailed(String)
    /// The bounded pending queue between tap and writer overflowed: the
    /// capture stopped instead of dropping samples silently.
    case schedulingOverrun(pendingFrames: Int, limitFrames: Int)
    /// CapturePartWriter append/flush/finish failed. Committed parts and the
    /// partial tail are preserved on disk per CapturePartStore guarantees.
    case writeFailed(String)
    /// The recorder is in a state that rejects the requested operation.
    case invalidState(PartAudioRecorderState)

    var errorDescription: String? {
        switch self {
        case .sessionFailed(let why):
            "The audio session could not be prepared: \(why)."
        case .engineStartFailed(let why):
            "The audio engine could not start: \(why)."
        case .inputFormatUnsupported(let why):
            "The microphone format is not convertible to 16 kHz mono: \(why)."
        case .converterFailed(let why):
            "Converting microphone audio to 16 kHz failed: \(why). The capture stopped; accepted audio is preserved."
        case .schedulingOverrun(let pending, let limit):
            "Capture fell behind (\(pending) frames pending, limit \(limit)); it stopped instead of dropping audio. Accepted audio is preserved."
        case .writeFailed(let why):
            "Writing captured audio failed: \(why). Committed parts and the partial tail are preserved."
        case .invalidState(let state):
            "The recorder is \(state.rawValue); the requested operation is not valid in this state."
        }
    }
}

// MARK: - State / status

enum PartAudioRecorderState: String, Sendable {
    case idle
    case running
    case pausedForPrivacy
    case interrupted
    case finishing
    case finished
    case failed
}

enum PartAudioRecorderStopReason: Sendable, Equatable {
    case userFinish
    /// The optional capture timer (duration limit) was reached.
    case limitReached
    /// Free space reached the configured safety reserve. The capture was
    /// finalized normally (captured audio preserved and queued); this is not
    /// an audio-integrity failure.
    case lowStorage
    /// AVAudioSession interruption ended the capture without resume.
    case interruption
    /// A converter / overrun / I/O failure stopped the capture. Audio
    /// accepted before the failure is preserved, but the capture must not
    /// be reported as continuous.
    case failure(String)
}

/// Callable snapshot for progress and error surfacing. `capturedFrames` is
/// the single-timeline frame count (16 kHz, one frame == one Int16 sample),
/// i.e. what the parts on disk plus the still-open partial add up to.
struct PartAudioRecorderStatus: Sendable, Equatable {
    var state: PartAudioRecorderState = .idle
    var stopReason: PartAudioRecorderStopReason?
    /// Frames handed to the writer (committed + in-progress part).
    var capturedFrames: Int = 0
    /// Input frames accepted by the tap but not yet converted/appended.
    /// Informational: bounded by `maxPendingInputFrames`.
    var acceptedPendingFrames: Int = 0
    var committedFrames: Int = 0
    var currentPartFrames: Int = 0
    var currentPartIndex: Int = 1
    /// Stray torn-write bytes reported by the writer (≤1 per adopted part).
    var discardedStrayBytes: Int = 0
    /// Number of privacy pauses (each is a real gap in wall-clock time that
    /// the part timeline cannot represent; surface it, don't hide it).
    var privacyPauses: Int = 0
    /// Wall-clock seconds spent paused (privacy + interruption), reported so
    /// the integration can present an honest gap.
    var pausedSeconds: Double = 0
    /// Audio route changes observed (converter may have been rebuilt).
    var routeChanges: Int = 0
    var converterRebuilds: Int = 0
    /// Most recent usable free-space reading for the capture volume, when a
    /// storage reserve is armed. Informational for the recorder card.
    var storageAvailableBytes: Int64? = nil
    /// True when the armed storage reserve was reached and the capture stopped
    /// safely (see `stopReason == .lowStorage`).
    var storageLow: Bool = false
    var lastErrorDescription: String?

    var capturedSeconds: Double { Double(capturedFrames) / CapturePartStore.sampleRate }
}

// MARK: - Recorder

/// AVAudioEngine capture coordinator feeding `CapturePartWriter` with
/// normalized 16 kHz mono Int16. One instance owns one capture source's
/// live pipeline; all engine/converter/writer state is confined to one
/// serial queue. Thread-safety: `@unchecked Sendable` because every
/// touchable property is either guarded by `pendingLock` or only accessed
/// on `queue` behind synchronous entry points.
final class PartAudioRecorder: @unchecked Sendable {

    /// 16 kHz mono Int16, interleaved (mono ⇒ interleaving is a no-op).
    /// Kept equal to `CapturePartStore.sampleRate`; one timeline, one rate.
    static let outputFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: CapturePartStore.sampleRate,
        channels: 1, interleaved: true
    )!

    /// Bound on the tap→writer pipeline: 4 seconds of **input** audio, by
    /// wall-clock duration. Tap buffers arrive at the hardware input rate
    /// (44.1/48 kHz, or an aggregated route); counting their frames against a
    /// 16 kHz constant would silently turn this into a ~1.3 s bound at 48 kHz.
    /// Each accepted buffer is therefore accounted in seconds
    /// (`frameLength / format.sampleRate`) and the bound is enforced on that
    /// sum. Beyond it the capture fails loudly instead of buffering without
    /// limit.
    static let maxPendingInputSeconds: Double = 4
    /// The same 4 seconds expressed at the 16 kHz writer rate (kept for
    /// callers/tests that refer to the old 16 kHz frame constant). Runtime
    /// enforcement uses `maxPendingInputSeconds`, never this value.
    static let maxPendingInputFrames = Int(CapturePartStore.sampleRate) * 4
    /// Secondary bound so pathological tiny buffers cannot queue unbounded
    /// buffer objects under the time budget.
    static let maxPendingBuffers = 256
    /// Tap buffer size requested from the engine (advisory).
    static let tapBufferFrames: AVAudioFrameCount = 4096

    let captureSourceID: String
    private let root: URL
    /// Free space that must remain on the capture volume. Zero disables the
    /// in-recorder guard (default, for standalone recorder use); SpeechProbe
    /// arms it with `HootzStoragePolicy.safetyReserveBytes`.
    let storageReserveBytes: Int64
    private static let storageCheckInterval: TimeInterval = 1

    /// The single serial owner of engine / converter / writer.
    private let queue = DispatchQueue(label: "com.hootz.part-audio-recorder", qos: .userInitiated)
    /// Guards `accepting` + pending counters shared with the tap thread.
    private let pendingLock = NSLock()

    // pendingLock-guarded (tap thread + queue):
    private var accepting = false
    private var pendingBufferCount = 0
    private var pendingInputFrames = 0
    /// Total duration of accepted-but-not-yet-drained tap input, in seconds.
    /// Signed sum of `frameLength / format.sampleRate` (same rate for each
    /// buffer's add and subtract), so mixed input rates remain truthful.
    private var pendingInputSeconds: Double = 0

    // queue-confined:
    private var engine: AVAudioEngine?
    private var writer: CapturePartWriter?
    private var converter: AVAudioConverter?
    private var tapFormat: AVAudioFormat?
    /// Set when a route change happened while paused; the tap is rebuilt on
    /// resume instead.
    private var tapNeedsRebuild = false
    private var statusValue = PartAudioRecorderStatus()
    private var durationLimitFrames: Int?
    private var pauseStartedAtNanos: UInt64?
    /// True while a failure is being handled so `fail` stays single-shot.
    private var failing = false
    /// Queue-confined throttle for the capture-volume free-space check.
    private var lastStorageCheckAt = Date.distantPast
    private var storageStopScheduled = false

    /// Optional observer invoked on `queue` after every state change with a
    /// fresh status snapshot. Never calls into the recorder synchronously
    /// from here (that would deadlock); keep it cheap — no SwiftUI/SQLite.
    var onStateChange: (@Sendable (PartAudioRecorderStatus) -> Void)?

    init(
        captureSourceID: String,
        root: URL = CapturePartStore.defaultRootDirectory,
        storageReserveBytes: Int64 = 0
    ) {
        self.captureSourceID = captureSourceID
        self.root = root
        self.storageReserveBytes = max(0, storageReserveBytes)
    }

    // MARK: Lifecycle

    /// Starts capturing. `durationLimit` (seconds, optional) arms the
    /// capture timer: once `capturedFrames` reaches the limit the recorder
    /// stops itself exactly like a user Finish (the limit applies to
    /// *captured* audio, matching the C2 timer semantics — paused time does
    /// not consume the budget). Throws on session/engine/writer failure and
    /// leaves the recorder idle-safe (nothing running, nothing lost).
    func start(durationLimit: Double? = nil) throws {
        try queue.sync {
            guard statusValue.state != .running,
                  statusValue.state != .finishing,
                  statusValue.state != .pausedForPrivacy,
                  statusValue.state != .interrupted else {
                throw PartAudioRecorderError.invalidState(statusValue.state)
            }
            // SpeechProbe currently owns the session; when wired, the
            // integration may instead pre-activate it and this call becomes
            // an idempotent no-op check.
            do {
                try AVAudioSession.sharedInstance().setCategory(.record, mode: .default)
                try AVAudioSession.sharedInstance().setActive(true)
            } catch {
                throw PartAudioRecorderError.sessionFailed(error.localizedDescription)
            }
            do {
                self.writer = try CapturePartWriter(captureSourceID: captureSourceID, root: root)
                // Force adoption of any on-disk state now (fail closed while
                // locked) so the status below is honest from the first frame
                // and the capture never continues over an unreadable part.
                try self.writer?.flush()
            } catch {
                // Drop the reference only: the partial on disk is prior
                // recoverable audio and must never be discarded here.
                self.writer = nil
                throw PartAudioRecorderError.writeFailed(error.localizedDescription)
            }
            let engine = AVAudioEngine()
            let input = engine.inputNode
            let format = input.inputFormat(forBus: 0)
            do {
                try validateInputFormat(format)
            } catch {
                // Reference drop only (deinit closes the adopted handle);
                // the prior partial stays on disk for recovery.
                self.writer = nil
                throw error
            }
            let converter = AVAudioConverter(from: format, to: Self.outputFormat)
            guard let converter else {
                throw PartAudioRecorderError.converterFailed("AVAudioConverter init returned nil")
            }
            self.engine = engine
            self.tapFormat = format
            self.converter = converter
            self.durationLimitFrames = durationLimit.map {
                max(0, Int(($0 * CapturePartStore.sampleRate).rounded()))
            }
            do {
                try installTap(format: format)
            } catch {
                engine.inputNode.removeTap(onBus: 0)
                stopAccepting()
                self.engine = nil
                self.converter = nil
                self.tapFormat = nil
                self.writer = nil
                throw error
            }
            do {
                try engine.start()
            } catch {
                engine.inputNode.removeTap(onBus: 0)
                stopAccepting()
                self.engine = nil
                self.converter = nil
                self.tapFormat = nil
                self.writer = nil
                throw PartAudioRecorderError.engineStartFailed(error.localizedDescription)
            }
            // Progress restarts per capture session; committed parts on disk
            // were already folded into `writer.progress` via adoption.
            statusValue = PartAudioRecorderStatus()
            failing = false
            storageStopScheduled = false
            lastStorageCheckAt = .distantPast
            statusValue.currentPartIndex = writer?.progress.currentPartIndex ?? 1
            statusValue.committedFrames = writer?.progress.committedFrames ?? 0
            statusValue.state = .running
            publish()
        }
    }

    /// Explicit privacy pause. When it returns: the tap is gone, the engine
    /// is stopped, every sample accepted before the pause is durably
    /// flushed, and no sample captured after the pause call can ever be
    /// written. The partial stays open (not finalized): the part timeline
    /// counts captured frames only, so the resume simply continues the same
    /// single timeline. The wall-clock gap is reported through
    /// `privacyPauses` / `pausedSeconds` — surface it; never call this
    /// capture continuous across the gap without that context.
    func pauseForPrivacy() throws {
        try queue.sync {
            guard statusValue.state == .running else {
                throw PartAudioRecorderError.invalidState(statusValue.state)
            }
            // Ordering: stop accepting first, then remove the tap. A buffer
            // whose enqueue critical section completed before this line is
            // already queued ahead of this block (FIFO) and drains first.
            stopAccepting()
            removeTap()
            stopEngine()
            do {
                try writer?.flush()
            } catch {
                fail(PartAudioRecorderError.writeFailed(error.localizedDescription))
                throw PartAudioRecorderError.writeFailed(error.localizedDescription)
            }
            statusValue.state = .pausedForPrivacy
            statusValue.privacyPauses += 1
            pauseStartedAtNanos = DispatchTime.now().uptimeNanoseconds
            publish()
        }
    }

    /// Resumes from a privacy pause: same writer, same part timeline, same
    /// capture session. Rebuilds the tap (and converter, if the input format
    /// changed on a route change during the pause). Throws and stays paused
    /// if the engine cannot restart — the captured audio is already flushed
    /// and remains recoverable.
    func resume() throws {
        try queue.sync {
            guard statusValue.state == .pausedForPrivacy else {
                throw PartAudioRecorderError.invalidState(statusValue.state)
            }
            try resumeCaptureLocked()
            publish()
        }
    }

    /// Stops and finalizes: drains every accepted sample (they are already
    /// ahead of this block on the serial queue), then commits the partial
    /// under its deterministic final name. Returns the final status. After
    /// `finish`, `start()` may be called again; the writer adopts the
    /// committed parts and continues with the next part index.
    @discardableResult
    func finish() throws -> PartAudioRecorderStatus {
        try queue.sync {
            guard statusValue.state == .running
                || statusValue.state == .pausedForPrivacy
                || statusValue.state == .interrupted else {
                throw PartAudioRecorderError.invalidState(statusValue.state)
            }
            statusValue.state = .finishing
            stopAccepting()
            removeTap()
            stopEngine()
            closePauseInterval()
            do {
                _ = try writer?.finish(kind: .userFinish)
            } catch {
                fail(PartAudioRecorderError.writeFailed(error.localizedDescription))
                throw PartAudioRecorderError.writeFailed(error.localizedDescription)
            }
            absorbWriterProgress()
            statusValue.state = .finished
            statusValue.stopReason = .userFinish
            deactivateSessionBestEffort()
            publish()
            return statusValue
        }
    }

    // MARK: Interruption / route hooks (call from the controller's
    // notification handlers; mirrors C2's SpeechProbe obligations)

    /// AVAudioSession interruption began: stop writing immediately (same
    /// guarantees as a privacy pause — nothing captured after this call is
    /// written), flush the partial, and mark the state interrupted. The
    /// capture is NOT finalized: finalizing would imply the session ended,
    /// and whether the integration can represent the gap is its call. If it
    /// cannot, it calls `finish()` from `.interrupted`.
    func handleInterruption(began: Bool) {
        queue.sync {
            guard began, statusValue.state == .running else { return }
            stopAccepting()
            removeTap()
            stopEngine()
            do {
                try writer?.flush()
            } catch {
                // Flush failing does not discard accepted audio: the partial
                // tail is preserved for recovery. Surface, don't crash.
                statusValue.lastErrorDescription =
                    PartAudioRecorderError.writeFailed(error.localizedDescription).errorDescription
            }
            statusValue.state = .interrupted
            pauseStartedAtNanos = DispatchTime.now().uptimeNanoseconds
            publish()
        }
    }

    /// Interruption ended. With `shouldResume` true and no user privacy
    /// pause in between, capture resumes on the same single timeline. With
    /// `shouldResume` false, the capture stays interrupted until the
    /// integration calls `finish()` (interruption stop reason).
    func handleInterruptionEnded(shouldResume: Bool) {
        queue.sync {
            guard statusValue.state == .interrupted else { return }
            guard shouldResume else { return }
            do {
                try resumeCaptureLocked()
            } catch {
                // Could not resume: stay interrupted, surfaced, finishable.
                statusValue.lastErrorDescription = error.localizedDescription
            }
            publish()
        }
    }

    /// AVAudioSession route change. While running, a changed input format
    /// rebuilds the converter + tap in place (the frame timeline is
    /// unaffected — the converter re-targets 16 kHz from whatever the new
    /// input rate is; the resampler filter restarts, which can introduce a
    /// sub-millisecond discontinuity in the conversion, never inserted
    /// silence). While paused, the rebuild is deferred to `resume()`.
    /// An unusable new format fails the capture loudly.
    func handleRouteChange(reason: String) {
        queue.sync {
            defer { publish() }
            statusValue.routeChanges += 1
            switch statusValue.state {
            case .running:
                guard let engine else { return }
                let newFormat = engine.inputNode.inputFormat(forBus: 0)
                guard newFormat != tapFormat else { return }
                removeTap()
                do {
                    try validateInputFormat(newFormat)
                } catch {
                    fail(error)
                    return
                }
                guard let rebuilt = AVAudioConverter(from: newFormat, to: Self.outputFormat) else {
                    fail(PartAudioRecorderError.converterFailed("AVAudioConverter init returned nil after route change"))
                    return
                }
                tapFormat = newFormat
                converter = rebuilt
                statusValue.converterRebuilds += 1
                do {
                    try installTap(format: newFormat)
                } catch {
                    fail(error)
                    return
                }
                if !engine.isRunning {
                    do { try engine.start() }
                    catch { fail(PartAudioRecorderError.engineStartFailed(error.localizedDescription)) }
                }
            case .pausedForPrivacy, .interrupted:
                tapNeedsRebuild = true
            default:
                break
            }
        }
    }

    // MARK: Progress / state

    /// Callable progress snapshot (safe from any thread).
    var status: PartAudioRecorderStatus {
        queue.sync {
            pendingLock.lock()
            let pending = pendingInputFrames
            pendingLock.unlock()
            var snapshot = statusValue
            snapshot.acceptedPendingFrames = pending
            return snapshot
        }
    }

    /// Captured frames on the single timeline (committed + partial).
    var capturedFrames: Int { status.capturedFrames }

    // MARK: - Internals (all queue-confined unless noted)

    private func publish() {
        onStateChange?(statusValue)
    }

    private func absorbWriterProgress() {
        guard let progress = writer?.progress else { return }
        statusValue.capturedFrames = progress.totalFrames
        statusValue.committedFrames = progress.committedFrames
        statusValue.currentPartFrames = progress.currentPartFrames
        statusValue.currentPartIndex = progress.currentPartIndex
        statusValue.discardedStrayBytes = progress.discardedStrayBytes
    }

    /// Rejects formats this converter path cannot handle. The input node
    /// hands out non-interleaved Float32; anything else fails loudly
    /// instead of guessing.
    private func validateInputFormat(_ format: AVAudioFormat) throws {
        guard format.sampleRate > 0, format.channelCount >= 1, format.channelCount <= 8 else {
            throw PartAudioRecorderError.inputFormatUnsupported(
                "rate \(format.sampleRate), \(format.channelCount) channels"
            )
        }
        guard format.commonFormat == .pcmFormatFloat32, !format.isInterleaved else {
            throw PartAudioRecorderError.inputFormatUnsupported(
                "expected non-interleaved Float32, got \(format.description)"
            )
        }
    }

    private func installTap(format: AVAudioFormat) throws {
        guard let engine else {
            throw PartAudioRecorderError.invalidState(statusValue.state)
        }
        engine.inputNode.installTap(onBus: 0, bufferSize: Self.tapBufferFrames, format: format) {
            [weak self] buffer, _ in
            self?.enqueueTapBuffer(buffer)
        }
        pendingLock.lock()
        accepting = true
        pendingLock.unlock()
    }

    private func removeTap() {
        engine?.inputNode.removeTap(onBus: 0)
    }

    private func stopEngine() {
        engine?.stop()
    }

    /// Flips `accepting` off under the shared lock. After this returns, no
    /// tap callback can pass its check→copy→enqueue critical section, so no
    /// post-call sample can ever be written.
    private func stopAccepting() {
        pendingLock.lock()
        accepting = false
        pendingLock.unlock()
    }

    private func deactivateSessionBestEffort() {
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    private func closePauseInterval() {
        if let started = pauseStartedAtNanos {
            let now = DispatchTime.now().uptimeNanoseconds
            statusValue.pausedSeconds += Double(now >= started ? now - started : 0) / 1_000_000_000
            pauseStartedAtNanos = nil
        }
    }

    /// Reliable monotonic duration of the currently open privacy/interruption
    /// pause up to now (zero when no pause is open), without changing recorder
    /// state. Callers stamp it on the matching resume gap event BEFORE
    /// resuming capture writes, so pause wall-clock time is durable, measured
    /// on a monotonic clock, and unaffected by wall-clock adjustments.
    func currentPauseDurationUntilNow() -> Double {
        queue.sync {
            guard let started = pauseStartedAtNanos else { return 0 }
            let now = DispatchTime.now().uptimeNanoseconds
            return max(0, Double(now >= started ? now - started : 0) / 1_000_000_000)
        }
    }

    /// Shared resume path (privacy resume + interruption resume). Queue-confined.
    private func resumeCaptureLocked() throws {
        closePauseInterval()
        let engine = self.engine ?? AVAudioEngine()
        let input = engine.inputNode
        let format = input.inputFormat(forBus: 0)
        if tapNeedsRebuild || format != tapFormat || converter == nil {
            removeTap()
            try validateInputFormat(format)
            guard let rebuilt = AVAudioConverter(from: format, to: Self.outputFormat) else {
                throw PartAudioRecorderError.converterFailed("AVAudioConverter init returned nil on resume")
            }
            tapFormat = format
            converter = rebuilt
            tapNeedsRebuild = false
            statusValue.converterRebuilds += 1
        }
        self.engine = engine
        let priorState = statusValue.state
        do {
            try installTap(format: format)
        } catch {
            // Stay in the prior (paused/interrupted) state: still owned,
            // still finishable, honestly reported.
            statusValue.state = priorState
            throw error
        }
        if !engine.isRunning {
            do {
                try engine.start()
            } catch {
                removeTap()
                stopAccepting()
                throw PartAudioRecorderError.engineStartFailed(error.localizedDescription)
            }
        }
        statusValue.state = .running
    }

    // MARK: Tap → bounded queue → drain

    /// Tap thread. Minimal, bounded, never blocking: copy the buffer under
    /// the shared lock and hand it to the serial queue. If the bound is
    /// exceeded the capture fails loudly (no silent drop) — `accepting` is
    /// flipped off first so the overrun cannot cascade.
    private func enqueueTapBuffer(_ buffer: AVAudioPCMBuffer) {
        pendingLock.lock()
        // One critical section: check + copy + enqueue + account. A control
        // block (pause/finish/fail) scheduled on the queue can therefore only
        // land before or after this whole buffer, never between its check
        // and its write — the "accepted samples drain first" guarantee.
        guard accepting, buffer.floatChannelData != nil, buffer.frameLength > 0 else {
            pendingLock.unlock()
            return
        }
        let inputRate = buffer.format.sampleRate
        let bufferSeconds = inputRate.isFinite && inputRate > 0
            ? Double(buffer.frameLength) / inputRate
            : Double.infinity
        let overrun = !bufferSeconds.isFinite
            || pendingInputSeconds + bufferSeconds > Self.maxPendingInputSeconds + 0.000_1
            || pendingBufferCount + 1 > Self.maxPendingBuffers
        if overrun {
            accepting = false
            let pending = pendingInputFrames
            let limit = inputRate.isFinite && inputRate > 0
                ? Int((Self.maxPendingInputSeconds * inputRate).rounded())
                : Self.maxPendingInputFrames
            pendingLock.unlock()
            // Off the tap thread path: queue the failure handling. Buffers
            // already accepted sit ahead of it and drain into the writer.
            queue.async { [weak self] in
                self?.fail(PartAudioRecorderError.schedulingOverrun(pendingFrames: pending, limitFrames: limit))
            }
            return
        }
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else {
            accepting = false
            pendingLock.unlock()
            queue.async { [weak self] in
                self?.fail(PartAudioRecorderError.converterFailed("tap buffer allocation failed"))
            }
            return
        }
        // Copy channel data (buffer is only valid inside this callback).
        if let src = buffer.floatChannelData, let dst = copy.floatChannelData {
            let bytes = Int(buffer.frameLength) * MemoryLayout<Float>.size
            for channel in 0..<Int(buffer.format.channelCount) {
                memcpy(dst[channel], src[channel], bytes)
            }
        }
        copy.frameLength = buffer.frameLength
        pendingInputFrames += Int(buffer.frameLength)
        pendingInputSeconds += bufferSeconds
        pendingBufferCount += 1
        pendingLock.unlock()
        queue.async { [weak self] in
            self?.drainTapBuffer(copy)
        }
    }

    /// Queue-confined: convert one accepted input buffer to 16 kHz mono
    /// Int16 and append to the writer. Failures are surfaced and stop the
    /// capture safely; committed parts and the partial tail are preserved.
    private func drainTapBuffer(_ input: AVAudioPCMBuffer) {
        pendingLock.lock()
        pendingInputFrames -= Int(input.frameLength)
        let inputRate = input.format.sampleRate
        if inputRate.isFinite, inputRate > 0 {
            pendingInputSeconds = max(0, pendingInputSeconds - Double(input.frameLength) / inputRate)
        }
        pendingBufferCount -= 1
        pendingLock.unlock()
        // Whatever the current control state, this buffer was accepted
        // before the pause/failure flip (control blocks land behind already
        // enqueued buffers on the FIFO queue), so it is pre-flip audio and
        // must be written, never dropped — including while a failure is
        // unwinding ("preserve recoverable audio").
        guard let converter, let writer, let tapFormat else { return }
        // Capacity: input frames scaled to the output rate, plus slack for
        // converter priming/history release.
        let ratio = Self.outputFormat.sampleRate / tapFormat.sampleRate
        let capacity = Int((Double(input.frameLength) * ratio).rounded(.up)) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: Self.outputFormat, frameCapacity: AVAudioFrameCount(capacity)) else {
            fail(PartAudioRecorderError.converterFailed("output buffer allocation failed"))
            return
        }
        var conversionError: NSError?
        // Multi-buffer streaming: this converter persists across calls, so
        // its resampler state carries between buffers; the input block hands
        // over exactly this buffer once, then reports no more data *for now*
        // (never .endOfStream — the stream continues with the next tap).
        var inputConsumed = false
        let status = converter.convert(to: out, error: &conversionError) { _, inputStatus in
            if inputConsumed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            inputConsumed = true
            inputStatus.pointee = .haveData
            return input
        }
        switch status {
        case .haveData:
            break
        case .inputRanDry:
            // Converter is priming at a rate boundary; output frame count
            // (possibly 0) is still correct to append. Not an error, not a
            // drop: unconverted samples live in the converter's state and
            // are emitted by later conversions.
            break
        case .endOfStream:
            // We never signal endOfStream from the input block; reaching it
            // means the converter terminated itself — surface, don't drop.
            fail(PartAudioRecorderError.converterFailed("converter reported endOfStream mid-stream"))
            return
        case .error:
            let reason = conversionError?.localizedDescription ?? "unknown converter error"
            fail(PartAudioRecorderError.converterFailed(reason))
            return
        @unknown default:
            fail(PartAudioRecorderError.converterFailed("unknown converter status \(status.rawValue)"))
            return
        }
        guard let channel = out.int16ChannelData?[0], out.frameLength > 0 else { return }
        let byteCount = Int(out.frameLength) * CapturePartStore.bytesPerFrame
        let data = Data(bytes: channel, count: byteCount)
        do {
            try writer.append(data)
        } catch {
            fail(PartAudioRecorderError.writeFailed(error.localizedDescription))
            return
        }
        absorbWriterProgress()
        if enforceStorageReserveIfNeeded() { return }
        if let limit = durationLimitFrames, statusValue.state == .running,
           writer.progress.totalFrames >= limit {
            // Capture timer: stop exactly like a user Finish once the
            // accepted audio drains. Do it asynchronously so this drain
            // block completes first.
            queue.async { [weak self] in
                try? self?.finishFromLimit()
            }
        }
    }

    /// Queue-confined capture-volume guard. Returns true when the reserve was
    /// reached and a safe stop was scheduled. The free-space check is
    /// throttled and its result is surfaced through `status`; an unavailable
    /// capacity reading never invents a low-storage stop.
    private func enforceStorageReserveIfNeeded() -> Bool {
        guard storageReserveBytes > 0, statusValue.state == .running else { return false }
        if storageStopScheduled { return true }
        let now = Date()
        guard now.timeIntervalSince(lastStorageCheckAt) >= Self.storageCheckInterval else {
            return false
        }
        lastStorageCheckAt = now
        let capacities = HootzStorageProbe.volumeCapacities(for: root)
        let available = capacities.important ?? capacities.available
        statusValue.storageAvailableBytes = available
        guard let available else { return false }
        let low = available < storageReserveBytes
        if low {
            statusValue.storageLow = true
            storageStopScheduled = true
            // Stop accepting immediately; already accepted buffers sit ahead
            // of this block on the serial queue and drain into the writer.
            stopAccepting()
            queue.async { [weak self] in
                self?.finishFromLowStorage()
            }
            return true
        }
        return false
    }

    /// Queue-confined safe stop when the storage reserve is reached: same
    /// finalize path as a timed stop, with captured audio preserved and the
    /// honest `.lowStorage` reason (not `.failure`).
    private func finishFromLowStorage() {
        guard statusValue.state == .running else { return }
        // Wait until every already-accepted buffer has drained (a tap
        // callback may have passed its pendingLock section just before
        // `stopAccepting` and enqueue its drain block behind this one).
        pendingLock.lock()
        let stillPending = pendingBufferCount
        pendingLock.unlock()
        if stillPending > 0 {
            queue.asyncAfter(deadline: .now() + 0.01) { [weak self] in
                self?.finishFromLowStorage()
            }
            return
        }
        statusValue.state = .finishing
        stopAccepting()
        removeTap()
        stopEngine()
        closePauseInterval()
        do {
            _ = try writer?.finish(kind: .interruption)
        } catch {
            fail(PartAudioRecorderError.writeFailed(error.localizedDescription))
            return
        }
        absorbWriterProgress()
        statusValue.state = .finished
        statusValue.stopReason = .lowStorage
        deactivateSessionBestEffort()
        publish()
    }

    /// Queue-confined timed stop.
    private func finishFromLimit() throws {
        guard statusValue.state == .running else { return }
        statusValue.state = .finishing
        stopAccepting()
        removeTap()
        stopEngine()
        closePauseInterval()
        do {
            _ = try writer?.finish(kind: .userFinish)
        } catch {
            fail(PartAudioRecorderError.writeFailed(error.localizedDescription))
            return
        }
        absorbWriterProgress()
        statusValue.state = .finished
        statusValue.stopReason = .limitReached
        deactivateSessionBestEffort()
        publish()
    }

    /// Queue-confined single-shot failure path: stop everything, preserve
    /// all recoverable audio (finish the writer like an interruption so the
    /// partial is durable and recoverable), and record why. The capture is
    /// left in `.failed` with a `.failure` stop reason so no caller can
    /// label it continuous; `status` keeps the honest progress.
    private func fail(_ error: any Error) {
        guard !failing else { return }
        failing = true
        statusValue.lastErrorDescription = error.localizedDescription
        stopAccepting()
        removeTap()
        stopEngine()
        closePauseInterval()
        // Accepted samples already queued ahead of this block have drained.
        // Make the tail durable; a finish failure is reported but the
        // partial stays on disk for recovery either way.
        do {
            _ = try writer?.finish(kind: .interruption)
        } catch let finishError {
            statusValue.lastErrorDescription =
                "\(error.localizedDescription) — Could not finalize the audio part: \(finishError.localizedDescription)"
        }
        absorbWriterProgress()
        statusValue.state = .failed
        statusValue.stopReason = .failure(error.localizedDescription)
        deactivateSessionBestEffort()
        publish()
    }

    deinit {
        // Never block in deinit, and never capture a deallocating self in an
        // escaping closure: capture the queue-owned objects by value instead.
        let liveWriter = writer
        let liveEngine = engine
        let wasLive = statusValue.state == .running || statusValue.state == .interrupted
            || statusValue.state == .pausedForPrivacy
        queue.async { [liveWriter, liveEngine, wasLive] in
            guard wasLive, let liveWriter else { return }
            liveEngine?.inputNode.removeTap(onBus: 0)
            liveEngine?.stop()
            // Best-effort durability for a dropped owner; a later writer
            // still adopts whatever is on disk.
            try? liveWriter.flush()
        }
    }
}


// MARK: - Capture-volume free-space probe

/// Attribute-only volume capacity read used by the recorder's own storage
/// guard. Mirrors `HootzStorageAccounting.volumeCapacities` so the recorder
/// stays standalone (it does not import the store/UI layer).
enum HootzStorageProbe {
    static func volumeCapacities(for url: URL) -> (available: Int64?, important: Int64?) {
        guard let values = try? url.resourceValues(
            forKeys: [.volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey]
        ) else { return (nil, nil) }
        return (
            values.volumeAvailableCapacity.map { Int64($0) },
            values.volumeAvailableCapacityForImportantUsage
        )
    }
}
