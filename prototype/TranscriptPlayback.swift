//  Hootz — TranscriptPlayback.swift
//  Tap-to-play for a meeting's retained audio.
//
//  Retained capture audio is not a single playable container: it lives as raw
//  headerless signed little-endian 16-bit mono PCM at exactly 16 000 frames/s
//  in `CapturePartStore` parts (15-minute `.pcm` files under
//  `HootzCaptureParts/<captureSourceID>/`, or the verified normalized scratch
//  parts for an imported recording). A meeting addresses that directory
//  through `MeetingRecord.resolvedCaptureSourceID` — the same identity
//  `SpeechProbe.transcriptionJobHasAudio` resolves with `CapturePartStore`
//  before allowing re-transcription.
//
//  Playback streams the frozen `CapturePartReader` timeline directly into an
//  `AVAudioPlayerNode` in bounded 20-second chunks. Nothing is copied, no
//  temporary container is written, the microphone is never touched, and the
//  audio session is `.playback` only: it is activated for the duration of a
//  play request and deactivated as soon as the last buffer has played or the
//  caller stops. No trailing silence is scheduled, so the controller never
//  keeps the app alive with silent audio.
//
//  Transcript timestamps are captured-timeline seconds (pauses never insert
//  silence and never shift stamps — see `MeetingRecord.occurrenceDate(forCapturedSeconds:)`),
//  so the playback offset in frames is simply `seconds * CapturePartStore.sampleRate`.
//  `captureGaps` only affect wall-clock mapping, not audio seek position.

import Foundation

#if canImport(AVFAudio)
import AVFAudio
#endif
#if canImport(UIKit)
import UIKit
#endif

/// One meeting's read-only retained-audio view: the parts directory that
/// `audioURL(for:)` reports plus the frozen committed-parts reader playback
/// streams from. The in-progress partial tail is never included (capture is
/// finished for a committed meeting, and a rotating tail must never be read).
private struct RetainedMeetingAudio: Sendable {
    let meetingID: UUID
    let directoryURL: URL
    let reader: CapturePartReader
}

/// Main-actor playback controller for retained meeting audio.
///
/// Two public entry points:
/// - `audioURL(for:)` answers whether retained audio is still on disk and
///   returns its `CapturePartStore` parts directory (nil when removed, never
///   captured in parts form, or unreadable).
/// - `play(meeting:at:)` starts or restarts playback at a captured-seconds
///   offset (nil-safe: returns `false` when no retained audio is present).
///
/// `stop()` releases the audio session immediately; the meeting detail screen
/// calls it on disappear.
@MainActor
final class TranscriptPlayback {

    /// Process-wide controller. All state lives on the main actor.
    static let shared = TranscriptPlayback()

    /// Frames per scheduled PCM buffer: 20 s at the single 16 kHz capture rate
    /// (320 000 frames ≈ 1.28 MB as mono Float32). Bounded working set.
    private static let chunkSeconds: Double = 20
    private static let chunkFrames = Int(CapturePartStore.sampleRate * TranscriptPlayback.chunkSeconds)
    /// Buffers kept queued ahead of the player so completion-handler refills
    /// stay gapless while bounded.
    private static let prefetchDepth = 2

    /// The meeting currently playing, if any. Read by `isPlaying`.
    private(set) var activeMeetingID: UUID?

    #if canImport(AVFAudio)
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var engineConfigured = false
    private var reader: CapturePartReader?
    private var playbackFormat: AVAudioFormat?
    private var nextFrame = 0
    private var totalFrames = 0
    private var outstandingBuffers = 0
    /// Bumped on every stop/start so late buffer completions from a previous
    /// playback can never schedule into or stop the current one.
    private var generation = 0
    private var sessionActive = false
    private var interruptionObserver: NSObjectProtocol?
    private var backgroundObserver: NSObjectProtocol?
    #endif

    private init() {
        #if canImport(AVFAudio)
        // A phone call / Siri / another app taking the session ends playback
        // cleanly and deactivates our session instead of leaving stale state.
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.stopPlayback()
            }
        }
        #if canImport(UIKit)
        // No background audio mode exists in this unsigned build: leaving the
        // foreground stops playback and releases the session explicitly.
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.stopPlayback()
            }
        }
        #endif
        #endif
    }

    // MARK: - Public API

    /// The retained-audio parts directory for `meeting`, or nil when no
    /// retained audio is still present.
    ///
    /// Resolution mirrors `SpeechProbe.transcriptionJobHasAudio` /
    /// `partsDirectoryHasFrames` in `Gate1Sections.swift`: the address is
    /// `meeting.resolvedCaptureSourceID` under `CapturePartStore`'s protected,
    /// backup-excluded application-support root, validated by
    /// `CapturePartStore.partsDirectory(for:)`, recovered with
    /// `CapturePartStore.recover(captureSourceID:)`, and accepted only when
    /// committed parts hold at least one frame. The returned URL is that
    /// directory (of raw 16 kHz mono 16-bit little-endian `.pcm` parts), not a
    /// single playable media file. Legacy `sample.caf` recordings resolve to
    /// nil because this path never addresses the legacy probe directory.
    static func audioURL(for meeting: MeetingRecord) -> URL? {
        retainedAudio(for: meeting)?.directoryURL
    }

    /// Starts playback of `meeting`'s retained audio at `seconds` on the
    /// captured-frame timeline (for a transcript segment, `timing.start`).
    /// Replaces any playback already in progress. Returns `true` only when
    /// audio actually started; returns `false` when no retained audio exists
    /// (removed or never retained), the offset is outside the audio, or the
    /// audio session/engine could not start. Never records and never accesses
    /// the microphone: the session category is `.playback`.
    @discardableResult
    static func play(meeting: MeetingRecord, at seconds: Double) async -> Bool {
        #if canImport(AVFAudio)
        return await shared.start(meeting: meeting, at: seconds)
        #else
        return false
        #endif
    }

    /// Stops playback, releases the audio engine and deactivates the playback
    /// audio session. Safe to call when nothing is playing.
    static func stop() {
        shared.stopPlayback()
    }

    /// Whether a play request is currently active.
    static var isPlaying: Bool { shared.activeMeetingID != nil }

    // MARK: - Retained-audio resolution

    /// Resolves the meeting's retained capture parts exactly like the
    /// retranscription gate: only the default protected `HootzCaptureParts`
    /// root is addressed (the validated single path component is additionally
    /// checked for containment), the directory must exist, recovery must
    /// yield frames, and the frozen committed-parts reader must be non-empty.
    /// Read-only: nothing is created, repaired, or rewritten here.
    private static func retainedAudio(for meeting: MeetingRecord) -> RetainedMeetingAudio? {
        let captureSourceID = meeting.resolvedCaptureSourceID
        guard let rawDirectory = try? CapturePartStore.partsDirectory(
            for: captureSourceID.uuidString
        ) else { return nil }
        let directory = rawDirectory.standardizedFileURL
        let root = CapturePartStore.defaultRootDirectory.standardizedFileURL
        let rootPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard directory.path.hasPrefix(rootPrefix) else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return nil }
        guard let recovery = try? CapturePartStore.recover(
            captureSourceID: captureSourceID.uuidString
        ), recovery.totalRecoveredFrames > 0 else { return nil }
        guard let reader = try? CapturePartReader(
            recovery: recovery, includeInprogress: false
        ), reader.totalFrames > 0 else { return nil }
        return RetainedMeetingAudio(
            meetingID: meeting.id,
            directoryURL: directory,
            reader: reader
        )
    }

    // MARK: - Playback (AVFAudio)

    #if canImport(AVFAudio)

    /// Starts playback from `seconds` of captured audio. Returns false without
    /// touching the audio session when no retained audio or no valid offset is
    /// available.
    private func start(meeting: MeetingRecord, at seconds: Double) async -> Bool {
        stopPlayback()
        guard let audio = Self.retainedAudio(for: meeting) else { return false }
        let total = audio.reader.totalFrames
        guard total > 0 else { return false }
        let requested = seconds.isFinite ? max(0, seconds) : 0
        let durationSeconds = Double(total) / CapturePartStore.sampleRate
        guard requested < durationSeconds else { return false }
        let startFrame = max(0, Int(requested * CapturePartStore.sampleRate))
        guard startFrame < total else { return false }
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: CapturePartStore.sampleRate,
            channels: 1,
            interleaved: false
        ) else { return false }

        // Playback-only session: no record category, no microphone access.
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .spokenAudio, options: [])
            try session.setActive(true, options: [])
        } catch {
            return false
        }
        sessionActive = true

        if !engineConfigured {
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            engineConfigured = true
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            stopPlayback()
            return false
        }

        generation &+= 1
        let token = generation
        reader = audio.reader
        playbackFormat = format
        nextFrame = startFrame
        totalFrames = total
        outstandingBuffers = 0
        activeMeetingID = audio.meetingID

        for _ in 0..<Self.prefetchDepth {
            if !scheduleNextChunk(token: token) { break }
        }
        guard outstandingBuffers > 0 else {
            stopPlayback()
            return false
        }
        player.play()
        return true
    }

    /// Reads the next bounded frame range from the frozen parts timeline,
    /// converts it to a mono Float32 PCM buffer and queues it on the player.
    /// Returns false when the range could not be read or queued; the caller
    /// decides whether playback ends.
    @discardableResult
    private func scheduleNextChunk(token: Int) -> Bool {
        guard token == generation,
              let reader,
              let format = playbackFormat,
              nextFrame < totalFrames else { return false }
        let count = min(Self.chunkFrames, totalFrames - nextFrame)
        guard count > 0 else { return false }
        let samples: [Float]
        do {
            samples = try reader.floatSamples(in: nextFrame..<(nextFrame + count))
        } catch {
            return false
        }
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(count)
        ), let channel = buffer.floatChannelData?[0] else { return false }
        buffer.frameLength = AVAudioFrameCount(count)
        samples.withUnsafeBufferPointer { source in
            if let base = source.baseAddress {
                channel.update(from: base, count: count)
            }
        }
        nextFrame += count
        outstandingBuffers += 1
        player.scheduleBuffer(
            buffer,
            at: nil,
            options: [],
            completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == token else { return }
                self.outstandingBuffers = max(0, self.outstandingBuffers - 1)
                if self.nextFrame < self.totalFrames {
                    if !self.scheduleNextChunk(token: token), self.outstandingBuffers == 0 {
                        self.stopPlayback()
                    }
                } else if self.outstandingBuffers == 0 {
                    self.stopPlayback()
                }
            }
        }
        return true
    }

    /// Ends playback, stops the engine and deactivates the session. Also
    /// invalidates any queued buffer completion callbacks from this run.
    private func stopPlayback() {
        generation &+= 1
        reader = nil
        playbackFormat = nil
        nextFrame = 0
        totalFrames = 0
        outstandingBuffers = 0
        if engineConfigured {
            player.stop()
            if engine.isRunning { engine.stop() }
        }
        if sessionActive {
            sessionActive = false
            try? AVAudioSession.sharedInstance().setActive(
                false, options: [.notifyOthersOnDeactivation]
            )
        }
        activeMeetingID = nil
    }

    #else

    private func stopPlayback() {
        activeMeetingID = nil
    }

    #endif
}
